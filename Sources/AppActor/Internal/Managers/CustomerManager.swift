import Foundation

struct AppActorOfflineStoreKitSnapshot: Sendable {
    let offlineEntitlementKeys: Set<String>
    let entitlements: [String: AppActorEntitlementInfo]
    let nonSubscriptions: [String: [AppActorNonSubscription]]
}

struct AppActorCustomerFetchOutcome: Sendable {
    let info: AppActorCustomerInfo
    let fromOfflineCacheFallback: Bool
}

/// Actor responsible for fetching and caching customer info.
///
/// Features:
/// - **Conditional requests**: sends `If-None-Match` ETag to avoid redundant data transfer.
/// - **In-flight deduplication**: concurrent callers share a single network request.
/// - **Offline entitlement derivation**: StoreKit 2 + offerings mapping → entitlement keys.
actor AppActorCustomerManager {

    /// TTL used for foreground staleness checks (matches OfferingsManager pattern).
    static let foregroundTTL: TimeInterval = 5 * 60
    /// Bounded 3-day offline grace window for cached customer snapshots.
    static let defaultOfflineCacheGraceTTL: TimeInterval = 3 * 24 * 60 * 60

    private let client: any AppActorPaymentClientProtocol
    private let etagManager: AppActorETagManager
    private let entitlementChecker: any AppActorStoreKitEntitlementCheckerProtocol
    private let cacheTTL: TimeInterval
    private let offlineCacheGraceTTL: TimeInterval

    /// The app user ID this manager is currently caching for.
    private var currentAppUserId: String?

    /// Every fetch still running, keyed by generation. The newest is the one callers coalesce on
    /// (keyed by userId and mutation epoch to prevent cross-user or pre-mutation coalescing); older
    /// ones, replaced by a force refresh, a mutation, or another user's fetch, keep running for the
    /// callers already waiting on them.
    private var runningFetches: [UInt64: (userId: String, mutationGeneration: UInt64, task: Task<AppActorCustomerInfo, Error>)] = [:]
    /// Generation of the newest fetch (avoids `===` on Task).
    private var inflightGeneration: UInt64 = 0
    /// Per-user mutation epoch used to fence pre-mutation GET/304 responses against newer writes.
    private var userMutationGenerations: [String: UInt64] = [:]
    /// Highest mutation epoch whose snapshot actually committed to disk for `appUserId`.
    private var lastDiskMutationEpoch: [String: UInt64] = [:]

    /// Last `request_id` from the server, for debugging.
    private(set) var lastRequestId: String?

    init(
        client: any AppActorPaymentClientProtocol,
        etagManager: AppActorETagManager,
        entitlementChecker: any AppActorStoreKitEntitlementCheckerProtocol = AppActorStoreKitEntitlementChecker(),
        cacheTTL: TimeInterval = 24 * 60 * 60,
        offlineCacheGraceTTL: TimeInterval = defaultOfflineCacheGraceTTL
    ) {
        self.client = client
        self.etagManager = etagManager
        self.entitlementChecker = entitlementChecker
        self.cacheTTL = cacheTTL
        self.offlineCacheGraceTTL = offlineCacheGraceTTL
    }

    /// The currently cached customer info, if any.
    func cachedInfo() async -> AppActorCustomerInfo? {
        guard let userId = currentAppUserId else { return nil }
        return await cachedInfo(appUserId: userId)
    }

    /// Reads the persisted customer cache for a specific user within the offline grace window,
    /// without rebinding the manager's active user (a pure read).
    func cachedInfo(appUserId: String) async -> AppActorCustomerInfo? {
        let resource = AppActorCacheResource.customer(appUserId: appUserId)
        guard await etagManager.isWithinOfflineGrace(for: resource, ttl: offlineCacheGraceTTL),
              let cached = await etagManager.cached(AppActorCustomerInfo.self, for: resource) else {
            return nil
        }
        return cached.value.withVerification(cached.verification)
    }

    /// Whether the customer cache is fresh enough to skip a network fetch on foreground.
    static func fallbackPollTTL(_ info: AppActorCustomerInfo, appUserId: String) -> TimeInterval {
        guard appUserId.hasPrefix("appactor-anon-"), info.activeEntitlementKeys.isEmpty,
              !info.subscriptions.values.contains(where: {
                  ["grace", "grace_period", "billing_retry"].contains($0.status?.lowercased() ?? "")
              }) else { return foregroundTTL }
        return 21600
    }

    func mutationGeneration(for appUserId: String) -> UInt64 {
        userMutationGenerations[appUserId] ?? 0
    }

    /// Advances the mutation epoch for `appUserId` so in-flight pre-mutation GET/304 responses
    /// cannot overwrite disk or coalesce with subsequent callers.
    func recordMutation(appUserId: String) {
        userMutationGenerations[appUserId, default: 0] &+= 1
    }

    func isCustomerCacheFresh(appUserId: String, ttl: TimeInterval? = nil) async -> Bool {
        let resource = AppActorCacheResource.customer(appUserId: appUserId)
        guard let entry = await etagManager.cached(AppActorCustomerInfo.self, for: resource),
              !etagManager.responseVerificationEnabled || entry.verification == .verified,
              entry.value.appUserId == nil || entry.value.appUserId == appUserId else { return false }
        let now = AppActorClock.calibratedNow()
        if entry.value.hasCrossedTimeBoundary(between: entry.cachedAt, and: now) {
            return false
        }
        let interval = ttl ?? entry.metadata?.pollTTL ?? Self.fallbackPollTTL(entry.value, appUserId: appUserId)
        let age = now.timeIntervalSince(entry.cachedAt)
        return age >= -AppActorETagManager.maxClockBackwardDrift && age < interval
    }

    /// Seeds the customer cache from an external source (e.g. test setup or non-mutation seed).
    ///
    /// This allows callers to populate the customer cache so that a subsequent
    /// `getCustomerInfo()` can benefit from ETag/304 responses.
    func seedCache(info: AppActorCustomerInfo, eTag: String?, appUserId: String, verified: Bool = false) async {
        guard info.appUserId == nil || info.appUserId == appUserId else { return }
        currentAppUserId = appUserId
        await etagManager.storeCustomer(info, for: .customer(appUserId: appUserId), eTag: eTag, verified: verified)
    }

    /// Seeds the customer cache from a purchase/restore/sync/login mutation.
    /// Advances the per-user mutation epoch BEFORE suspending on disk I/O so concurrent
    /// pre-mutation GET/304 responses cannot overwrite this newer snapshot.
    @discardableResult
    func seedCacheFromMutation(
        info: AppActorCustomerInfo,
        eTag: String?,
        appUserId: String,
        verified: Bool = false,
        expectedBaseEpoch: UInt64? = nil
    ) async -> Bool {
        guard info.appUserId == nil || info.appUserId == appUserId else { return false }
        userMutationGenerations[appUserId, default: 0] &+= 1
        let epoch = userMutationGenerations[appUserId] ?? 0
        currentAppUserId = appUserId
        let written = await etagManager.storeCustomer(
            info,
            for: .customer(appUserId: appUserId),
            eTag: eTag,
            verified: verified,
            source: .mutation,
            mutationEpoch: epoch,
            expectedBaseEpoch: expectedBaseEpoch
        )
        if written {
            lastDiskMutationEpoch[appUserId] = max(lastDiskMutationEpoch[appUserId] ?? 0, epoch)
        }
        return written
    }

    /// Resets the cache freshness timestamp so the next fetch goes to the server.
    /// Preserves cached data and ETag for conditional requests (304 optimization).
    /// Cancels any in-flight fetch to prevent stale writes after the reset.
    func clearCache(appUserId: String) async {
        recordMutation(appUserId: appUserId)
        lastDiskMutationEpoch.removeValue(forKey: appUserId)
        cancelInFlight()
        await resetFreshness(appUserId: appUserId)
    }

    /// Marks the cache stale so the next foreground or staleness check fetches, without touching
    /// fetches that are running.
    func resetFreshness(appUserId: String) async {
        await etagManager.resetFreshness(for: .customer(appUserId: appUserId))
    }

    /// Cancels every fetch still running, whoever started it. The fetches are unstructured tasks
    /// shared by every caller for the user, so a caller's own cancellation never reaches them, and
    /// one a cancelled caller started would run to the end of its retry cycle with nobody to
    /// cancel it. Called when an identity or a session ends (logOut(), reset(), a cancelled
    /// startup); waiters get a `CancellationError`, unless the fetch had its answer already and
    /// is writing it.
    func cancelInFlight() {
        runningFetches.values.forEach { $0.task.cancel() }
        runningFetches.removeAll()
    }

    // MARK: - Public API

    /// Fetches customer info, using conditional requests and in-flight dedup.
    ///
    /// Always makes a network request (with `If-None-Match` ETag for 304 optimization).
    /// Concurrent callers for the same user are coalesced into a single request.
    ///
    /// - Parameters:
    ///   - appUserId: The user ID to fetch info for.
    ///   - forceRefresh: If `true`, skips the conditional ETag (always fetches fresh 200).
    /// - Returns: The latest `AppActorCustomerInfo`.
    func getCustomerInfo(appUserId: String, forceRefresh: Bool = false) async throws -> AppActorCustomerInfo {
        try await getCustomerInfoWithSource(appUserId: appUserId, forceRefresh: forceRefresh).info
    }

    func getCustomerInfoWithSource(appUserId: String, forceRefresh: Bool = false) async throws -> AppActorCustomerFetchOutcome {
        currentAppUserId = appUserId
        let resource = AppActorCacheResource.customer(appUserId: appUserId)
        // A cancelled caller neither starts nor waits on a fetch (see cancelInFlight()).
        try Task.checkCancellation()

        let startEpoch = mutationGeneration(for: appUserId)

        // Coalesce only if same userId, same mutation epoch, and not a force refresh.
        if !forceRefresh,
           let newest = runningFetches[inflightGeneration],
           newest.userId == appUserId,
           newest.mutationGeneration == startEpoch {
            return try await value(of: newest.task, appUserId: appUserId, forceRefresh: false)
        }

        let client = self.client
        let etagManager = self.etagManager

        let task = Task<AppActorCustomerInfo, Error> {
            try await self.fetchCustomerWithFencing(
                appUserId: appUserId,
                resource: resource,
                forceRefresh: forceRefresh,
                initialEpoch: startEpoch,
                client: client,
                etagManager: etagManager,
                allowRetry: true
            )
        }

        inflightGeneration &+= 1
        let generation = inflightGeneration
        runningFetches[generation] = (userId: appUserId, mutationGeneration: startEpoch, task: task)
        defer { runningFetches[generation] = nil }
        return try await value(of: task, appUserId: appUserId, forceRefresh: forceRefresh)
    }

    private func fetchCustomerWithFencing(
        appUserId: String,
        resource: AppActorCacheResource,
        forceRefresh: Bool,
        initialEpoch: UInt64,
        client: any AppActorPaymentClientProtocol,
        etagManager: AppActorETagManager,
        allowRetry: Bool
    ) async throws -> AppActorCustomerInfo {
        // Send conditional eTag if we have cached data (even expired).
        // forceRefresh always skips the eTag to guarantee a fresh 200.
        let lastETag = await etagManager.eTag(for: resource, forceRefresh: forceRefresh)

        let (result, metadata) = try await client.fetchCustomer(appUserId: appUserId, eTag: lastETag)
        // Cancelled while the response was on its way: the teardown is deleting this cache.
        try Task.checkCancellation()

        let epochChanged = self.mutationGeneration(for: appUserId) != initialEpoch

        switch result {
        case .fresh(let info, let eTag, let requestId, let signatureVerified):
            if epochChanged {
                // Mutation advanced while this GET was in flight — never overwrite disk or lastRequestId.
                // Only serve disk cache if a newer mutation actually committed to disk.
                let hasNewerDiskMutation = (self.lastDiskMutationEpoch[appUserId] ?? 0) > initialEpoch
                if hasNewerDiskMutation, let newer = await self.cachedInfo(appUserId: appUserId) {
                    return newer
                }
                if allowRetry {
                    let retryEpoch = self.mutationGeneration(for: appUserId)
                    return try await self.fetchCustomerWithFencing(
                        appUserId: appUserId,
                        resource: resource,
                        forceRefresh: true,
                        initialEpoch: retryEpoch,
                        client: client,
                        etagManager: etagManager,
                        allowRetry: false
                    )
                }
                let verification = AppActorVerificationResult.from(signatureVerified: signatureVerified)
                return info.withVerification(verification)
            }
            self.lastRequestId = requestId
            await etagManager.storeCustomer(
                info,
                for: resource,
                eTag: eTag,
                verified: signatureVerified,
                metadata: metadata,
                source: .get,
                mutationEpoch: initialEpoch
            )
            let verification = AppActorVerificationResult.from(signatureVerified: signatureVerified)
            return info.withVerification(verification)

        case .notModified(let eTag, let requestId):
            if epochChanged {
                // Mutation advanced while this 304 was in flight — never touch disk ETag or timestamp.
                // Only serve disk cache if a newer mutation actually committed to disk.
                let hasNewerDiskMutation = (self.lastDiskMutationEpoch[appUserId] ?? 0) > initialEpoch
                if hasNewerDiskMutation, let newer = await self.cachedInfo(appUserId: appUserId) {
                    return newer
                }
                if allowRetry {
                    let retryEpoch = self.mutationGeneration(for: appUserId)
                    return try await self.fetchCustomerWithFencing(
                        appUserId: appUserId,
                        resource: resource,
                        forceRefresh: true,
                        initialEpoch: retryEpoch,
                        client: client,
                        etagManager: etagManager,
                        allowRetry: false
                    )
                }
                throw AppActorError.serverError(
                    httpStatus: 304,
                    code: "CACHE_INCONSISTENCY",
                    message: "Server returned 304 but local cache is unavailable",
                    details: nil,
                    requestId: nil
                )
            }
            self.lastRequestId = requestId
            let outcome = await etagManager.handleNotModifiedResult(
                AppActorCustomerInfo.self,
                for: resource,
                rotatedETag: eTag,
                metadata: metadata,
                expectedETag: lastETag
            )
            switch outcome {
            case .updated(let value, let verification):
                return value.withVerification(verification)
            case .etagMismatch:
                // Disk ETag changed concurrently — never overwrite the newer entry.
                if let newer = await self.cachedInfo(appUserId: appUserId) {
                    return newer
                }
                fallthrough
            case .missingOrCorrupt:
                // 304 but cache is missing/corrupt — force a fresh fetch (no eTag)
                let retryEpoch = self.mutationGeneration(for: appUserId)
                let (retry, retryMetadata) = try await client.fetchCustomer(appUserId: appUserId, eTag: nil)
                try Task.checkCancellation()
                guard case .fresh(let info, let retryETag, let retryRequestId, let retryVerified) = retry else {
                    throw AppActorError.serverError(
                        httpStatus: 304,
                        code: "CACHE_INCONSISTENCY",
                        message: "Server returned 304 but local cache is unavailable",
                        details: nil,
                        requestId: nil
                    )
                }
                if self.mutationGeneration(for: appUserId) != retryEpoch {
                    let hasNewerDiskMutation = (self.lastDiskMutationEpoch[appUserId] ?? 0) > retryEpoch
                    if hasNewerDiskMutation, let newer = await self.cachedInfo(appUserId: appUserId) {
                        return newer
                    }
                    if allowRetry {
                        let nextEpoch = self.mutationGeneration(for: appUserId)
                        return try await self.fetchCustomerWithFencing(
                            appUserId: appUserId,
                            resource: resource,
                            forceRefresh: true,
                            initialEpoch: nextEpoch,
                            client: client,
                            etagManager: etagManager,
                            allowRetry: false
                        )
                    }
                } else {
                    self.lastRequestId = retryRequestId
                    await etagManager.storeCustomer(
                        info,
                        for: resource,
                        eTag: retryETag,
                        verified: retryVerified,
                        metadata: retryMetadata,
                        source: .get,
                        mutationEpoch: retryEpoch
                    )
                }
                let retryVerification = AppActorVerificationResult.from(signatureVerified: retryVerified)
                return info.withVerification(retryVerification)
            }
        }
    }

    /// Awaits a fetch, answering a transient failure from the cache unless the caller forced a
    /// refresh. Per caller: one that joined a forced fetch still gets its own cache fallback.
    private func value(
        of task: Task<AppActorCustomerInfo, Error>,
        appUserId: String,
        forceRefresh: Bool
    ) async throws -> AppActorCustomerFetchOutcome {
        do {
            return AppActorCustomerFetchOutcome(info: try await task.value, fromOfflineCacheFallback: false)
        } catch {
            if !forceRefresh, Self.shouldFallbackToCache(error), let cached = await cachedInfo(appUserId: appUserId) {
                return AppActorCustomerFetchOutcome(info: cached, fromOfflineCacheFallback: true)
            }
            throw error
        }
    }

    /// Derives active entitlement keys offline from StoreKit 2 transactions and
    /// the cached offerings `productEntitlements` mapping.
    ///
    /// Fallback order:
    /// 1. SK2 `Transaction.currentEntitlements` → product IDs + offerings mapping → entitlement keys.
    /// 2. Cached `CustomerInfo` within TTL → `activeEntitlementKeys`.
    /// 3. Empty set (no data available).
    ///
    /// - Important: Offline entitlements are derived from StoreKit 2 local transaction state
    ///   and the cached offerings mapping. They may disagree with the server-authoritative state
    ///   (e.g., server-side revocations, promotional entitlements, grace periods). Always prefer
    ///   ``getCustomerInfo(appUserId:forceRefresh:)`` for authoritative entitlement checks.
    ///
    /// The StoreKit derivation remains global, but the cached-customer fallback is
    /// explicitly bound to the provided `appUserId` (the caller's identity, never the user
    /// this manager last fetched for) so callers can avoid cross-user offline snapshots
    /// during login/logout races.
    ///
    /// - Returns: Set of entitlement keys that are active offline.
    func activeEntitlementKeysOffline(appUserId: String?) async -> Set<String> {
        // 1. SK2 product IDs + offerings mapping → derive entitlement keys (scoped by appAccountToken when user known)
        let derivedKeys = await derivedEntitlementKeysFromStoreKit(appUserId: appUserId)
        if !derivedKeys.isEmpty {
            return derivedKeys
        }

        // 2. Cached customer info within TTL
        if let appUserId, let cachedKeys = await cachedActiveEntitlementKeys(appUserId: appUserId) {
            return cachedKeys
        }

        // 3. No data available
        return []
    }

    func activeAppleProductIds(expectedAppAccountToken: UUID?) async -> Set<String> {
        await entitlementChecker.activeProductIds(expectedAppAccountToken: expectedAppAccountToken)
    }

    func offlineStoreKitSnapshot(
        appUserId: String,
        offeringsManager: AppActorOfferingsManager?,
        extraTransactions: [AppActorOfflineStoreKitEntitlement] = []
    ) async -> AppActorOfflineStoreKitSnapshot {
        let expectedToken = AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: appUserId)
        let now = AppActorClock.calibratedNow()
        let activeTransactions = await entitlementChecker.activeTransactions(expectedAppAccountToken: expectedToken)
        let mapping: [String: [String]]?
        if !activeTransactions.isEmpty || !extraTransactions.isEmpty {
            mapping = await cachedProductEntitlementMapping()
        } else {
            mapping = nil
        }

        let activeProductIds = Set(activeTransactions.map(\.productId))
        let storeKitKeys: Set<String>
        if let mapping, !activeProductIds.isEmpty {
            storeKitKeys = Set(activeProductIds.flatMap { productId in
                mapping["ios:\(productId)"] ?? mapping[productId] ?? []
            })
        } else {
            storeKitKeys = []
        }

        let offlineEntitlementKeys: Set<String>
        if !storeKitKeys.isEmpty {
            offlineEntitlementKeys = storeKitKeys
        } else {
            offlineEntitlementKeys = await cachedActiveEntitlementKeys(appUserId: appUserId) ?? []
        }

        let entitlements = Self.deriveOfflineEntitlements(
            from: activeTransactions,
            extraTransactions: extraTransactions,
            mapping: mapping,
            now: now
        )
        let nonSubscriptions = await Self.deriveNonSubscriptions(
            fromProductIds: activeProductIds,
            offeringsManager: offeringsManager
        )
        return AppActorOfflineStoreKitSnapshot(
            offlineEntitlementKeys: offlineEntitlementKeys,
            entitlements: entitlements,
            nonSubscriptions: nonSubscriptions
        )
    }

    func derivedOfflineEntitlementsFromStoreKit(
        appUserId: String?,
        extraTransactions: [AppActorOfflineStoreKitEntitlement] = []
    ) async -> [String: AppActorEntitlementInfo] {
        let expectedToken = appUserId.map { AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: $0) }
        let now = AppActorClock.calibratedNow()
        let activeTransactions = await entitlementChecker.activeTransactions(expectedAppAccountToken: expectedToken)
        let hasAnyTransactions = !activeTransactions.isEmpty || extraTransactions.contains { tx in
            if let expirationDate = tx.expirationDate, expirationDate <= now {
                return false
            }
            return true
        }
        guard hasAnyTransactions else {
            return [:]
        }
        let mapping = await cachedProductEntitlementMapping()
        return Self.deriveOfflineEntitlements(
            from: activeTransactions,
            extraTransactions: extraTransactions,
            mapping: mapping,
            now: now
        )
    }

    private static func deriveOfflineEntitlements(
        from activeTransactions: [AppActorOfflineStoreKitEntitlement],
        extraTransactions: [AppActorOfflineStoreKitEntitlement],
        mapping: [String: [String]]?,
        now: Date
    ) -> [String: AppActorEntitlementInfo] {
        var transactions = activeTransactions
        transactions.append(contentsOf: extraTransactions.filter { tx in
            if let expirationDate = tx.expirationDate, expirationDate <= now {
                return false
            }
            return true
        })
        guard !transactions.isEmpty,
              let mapping,
              !mapping.isEmpty else {
            return [:]
        }

        var bestByKey: [String: AppActorOfflineStoreKitEntitlement] = [:]
        for tx in transactions {
            let keys = mapping["ios:\(tx.productId)"] ?? mapping[tx.productId] ?? []
            for key in keys {
                if let existing = bestByKey[key] {
                    if isStrongerOfflineTransaction(tx, than: existing) {
                        bestByKey[key] = tx
                    }
                } else {
                    bestByKey[key] = tx
                }
            }
        }

        var result: [String: AppActorEntitlementInfo] = [:]
        result.reserveCapacity(bestByKey.count)
        for (key, tx) in bestByKey {
            result[key] = AppActorEntitlementInfo(
                id: key,
                isActive: true,
                productID: tx.productId,
                originalPurchaseDate: tx.originalPurchaseDate,
                expirationDate: tx.expirationDate,
                ownershipType: tx.ownershipType,
                periodType: tx.periodType,
                willRenew: false,
                subscriptionStatus: tx.isSubscription ? .active : nil,
                store: .appStore,
                isSandbox: tx.isSandbox
            )
        }
        return result
    }

    private func derivedEntitlementKeysFromStoreKit(appUserId: String?) async -> Set<String> {
        let expectedToken = appUserId.map { AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: $0) }
        let activeIds = await entitlementChecker.activeProductIds(expectedAppAccountToken: expectedToken)
        guard !activeIds.isEmpty,
              let mapping = await cachedProductEntitlementMapping() else {
            return []
        }

        return Set(activeIds.flatMap { productId in
            mapping["ios:\(productId)"] ?? mapping[productId] ?? []
        })
    }

    func cachedProductEntitlementMapping() async -> [String: [String]]? {
        if let offlineCatalog = await etagManager.cached(AppActorOfflineProductCatalog.self, for: .offlineProductCatalog) {
            return offlineCatalog.value.productEntitlements
        } else if let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings) {
            return entry.value.productEntitlements ?? [:]
        } else {
            return nil
        }
    }

    private static func isStrongerOfflineTransaction(
        _ candidate: AppActorOfflineStoreKitEntitlement,
        than current: AppActorOfflineStoreKitEntitlement
    ) -> Bool {
        // Require `.lifetime` so bare fallback skeletons (`activeProductIds` mocks) never outrank real subscriptions.
        let candidateLifetime = candidate.expirationDate == nil && !candidate.isSubscription && candidate.periodType == .lifetime
        let currentLifetime = current.expirationDate == nil && !current.isSubscription && current.periodType == .lifetime
        if candidateLifetime != currentLifetime {
            return candidateLifetime
        }
        switch (candidate.expirationDate, current.expirationDate) {
        case let (candExp?, currExp?):
            if candExp != currExp { return candExp > currExp }
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            break
        }
        return offlineMetadataScore(candidate) > offlineMetadataScore(current)
    }

    private static func offlineMetadataScore(_ tx: AppActorOfflineStoreKitEntitlement) -> Int {
        var score = 0
        if tx.originalPurchaseDate != nil { score += 1 }
        if tx.isSandbox != nil { score += 1 }
        if tx.ownershipType != .unknown { score += 1 }
        if tx.periodType != .unknown { score += 1 }
        if tx.isSubscription { score += 1 }
        return score
    }

    func derivedNonSubscriptionsFromStoreKit(
        offeringsManager: AppActorOfferingsManager?,
        appUserId: String
    ) async -> [String: [AppActorNonSubscription]] {
        guard let offeringsManager else { return [:] }

        let expectedToken = AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: appUserId)
        let activeIds = await entitlementChecker.activeProductIds(expectedAppAccountToken: expectedToken)
        return await Self.deriveNonSubscriptions(fromProductIds: activeIds, offeringsManager: offeringsManager)
    }

    private static func deriveNonSubscriptions(
        fromProductIds activeIds: Set<String>,
        offeringsManager: AppActorOfferingsManager?
    ) async -> [String: [AppActorNonSubscription]] {
        guard let offeringsManager, !activeIds.isEmpty else {
            return [:]
        }

        var nonSubscriptions: [String: [AppActorNonSubscription]] = [:]
        for productId in activeIds.sorted() {
            guard let kind = await offeringsManager.currentOneTimeProductKind(productId: productId) else {
                continue
            }
            nonSubscriptions[productId, default: []].append(
                AppActorNonSubscription(
                    productIdentifier: productId,
                    store: .appStore,
                    isConsumable: kind == .consumable
                )
            )
        }
        return nonSubscriptions
    }

    private static func shouldFallbackToCache(_ error: Error) -> Bool {
        if let appError = error as? AppActorError {
            return appError.isTransient
        }
        return error is URLError
    }

    private func cachedActiveEntitlementKeys(appUserId: String) async -> Set<String>? {
        let resource = AppActorCacheResource.customer(appUserId: appUserId)
        let effectiveTTL = min(cacheTTL, offlineCacheGraceTTL)
        guard await etagManager.isFresh(for: resource, ttl: effectiveTTL),
              await etagManager.isWithinOfflineGrace(for: resource, ttl: offlineCacheGraceTTL),
              let cached = await etagManager.cached(AppActorCustomerInfo.self, for: resource) else {
            return nil
        }
        return cached.value.activeEntitlementKeys
    }
}
