import Foundation
import StoreKit

/// Normalized StoreKit 2 subscription renewal state derived from `Product.SubscriptionInfo.status`.
enum AppActorSK2RenewalState: String, Sendable, Equatable {
    case subscribed
    case expired
    case inGracePeriod = "in_grace_period"
    case inBillingRetryPeriod = "in_billing_retry_period"
    case revoked
    case unknown

    init(storeKitState: Product.SubscriptionInfo.RenewalState) {
        switch storeKitState {
        case .subscribed:
            self = .subscribed
        case .expired:
            self = .expired
        case .inGracePeriod:
            self = .inGracePeriod
        case .inBillingRetryPeriod:
            self = .inBillingRetryPeriod
        case .revoked:
            self = .revoked
        default:
            self = .unknown
        }
    }
}

/// Extracted subscription status and renewal signal from StoreKit 2.
struct AppActorSubscriptionStatusSnapshot: Sendable, Equatable {
    let groupId: String
    let transactionId: String
    let originalTransactionId: String
    let productId: String
    let jwsRepresentation: String
    let state: AppActorSK2RenewalState
    let willAutoRenew: Bool
    let autoRenewPreference: String?
    let isRevoked: Bool

    /// Auto-renew was turned off while still in the active period.
    var isCancelled: Bool {
        !willAutoRenew && state == .subscribed
    }

    /// Subscription is currently in billing grace period.
    var isInGracePeriod: Bool {
        state == .inGracePeriod
    }

    /// Subscription is currently in billing retry.
    var isInBillingRetry: Bool {
        state == .inBillingRetryPeriod
    }

    /// A downgrade or cross-grade is scheduled for the next renewal period.
    var hasScheduledPlanChange: Bool {
        guard let autoRenewPreference, !autoRenewPreference.isEmpty else {
            return false
        }
        return autoRenewPreference != productId
    }

    /// Whether this snapshot carries a lifecycle state transition worth syncing.
    var hasLifecycleAlert: Bool {
        isCancelled || isInGracePeriod || isInBillingRetry || hasScheduledPlanChange || isRevoked
    }

    /// Stable comparison fingerprint used to avoid redundant backend syncs across foreground switches.
    var fingerprint: String {
        "tx=\(transactionId)|state=\(state.rawValue)|renew=\(willAutoRenew)|pref=\(autoRenewPreference ?? "")|rev=\(isRevoked)"
    }
}

/// Abstraction for querying StoreKit 2 subscription status snapshots (testable in unit tests).
protocol AppActorStoreKitSubscriptionStatusProviding: Sendable {
    func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot]
    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?
    ) async -> [AppActorSubscriptionStatusSnapshot]
    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?,
        previousTokens: Set<UUID>
    ) async -> [AppActorSubscriptionStatusSnapshot]
}

extension AppActorStoreKitSubscriptionStatusProviding {
    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken _: UUID?
    ) async -> [AppActorSubscriptionStatusSnapshot] {
        await collectStatusSnapshots(subscriptionGroupIds: subscriptionGroupIds)
    }

    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?,
        previousTokens _: Set<UUID>
    ) async -> [AppActorSubscriptionStatusSnapshot] {
        await collectStatusSnapshots(
            subscriptionGroupIds: subscriptionGroupIds,
            expectedAppAccountToken: expectedAppAccountToken
        )
    }
}

/// Live StoreKit 2 subscription status inspector covering cancellations, grace periods,
/// billing retry periods, scheduled downgrades, and revocations.
struct AppActorLiveStoreKitSubscriptionStatusProvider: AppActorStoreKitSubscriptionStatusProviding {

    func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot] {
        await collectStatusSnapshots(
            subscriptionGroupIds: subscriptionGroupIds,
            expectedAppAccountToken: nil,
            previousTokens: []
        )
    }

    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?
    ) async -> [AppActorSubscriptionStatusSnapshot] {
        await collectStatusSnapshots(
            subscriptionGroupIds: subscriptionGroupIds,
            expectedAppAccountToken: expectedAppAccountToken,
            previousTokens: []
        )
    }

    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?,
        previousTokens: Set<UUID>
    ) async -> [AppActorSubscriptionStatusSnapshot] {
        var resolvedGroupIds = subscriptionGroupIds
        for await result in Transaction.currentEntitlements {
            if case .verified(let txn) = result,
               AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(
                   transactionAppAccountToken: txn.appAccountToken,
                   expectedAppAccountToken: expectedAppAccountToken,
                   previousTokens: previousTokens
               ),
               let groupId = txn.subscriptionGroupID,
               !groupId.isEmpty {
                resolvedGroupIds.insert(groupId)
            }
        }
        guard !resolvedGroupIds.isEmpty else { return [] }

        let sortedGroupIds = resolvedGroupIds.sorted()
        let collectedByGroup = await withTaskGroup(of: (String, [AppActorSubscriptionStatusSnapshot]).self) { group in
            for groupId in sortedGroupIds {
                group.addTask {
                    guard let statuses = try? await Product.SubscriptionInfo.status(for: groupId) else {
                        return (groupId, [])
                    }
                    var groupSnapshots: [AppActorSubscriptionStatusSnapshot] = []
                    for status in statuses {
                        guard case .verified(let renewalInfo) = status.renewalInfo,
                              case .verified(let transaction) = status.transaction,
                              AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(
                                  transactionAppAccountToken: transaction.appAccountToken,
                                  expectedAppAccountToken: expectedAppAccountToken,
                                  previousTokens: previousTokens
                              ) else {
                            continue
                        }
                        let state = AppActorSK2RenewalState(storeKitState: status.state)
                        groupSnapshots.append(
                            AppActorSubscriptionStatusSnapshot(
                                groupId: groupId,
                                transactionId: String(transaction.id),
                                originalTransactionId: String(transaction.originalID),
                                productId: transaction.productID,
                                jwsRepresentation: status.transaction.jwsRepresentation,
                                state: state,
                                willAutoRenew: renewalInfo.willAutoRenew,
                                autoRenewPreference: renewalInfo.autoRenewPreference,
                                isRevoked: state == .revoked || transaction.revocationDate != nil
                            )
                        )
                    }
                    return (groupId, groupSnapshots)
                }
            }

            var results: [(String, [AppActorSubscriptionStatusSnapshot])] = []
            results.reserveCapacity(sortedGroupIds.count)
            for await entry in group {
                results.append(entry)
            }
            return results
        }
        return collectedByGroup
            .sorted { $0.0 < $1.0 }
            .flatMap(\.1)
    }
}

struct AppActorSubscriptionSyncOutcome: Sendable {
    let updatedCustomerInfo: AppActorCustomerInfo?
    let needsCustomerRefresh: Bool
    let settledRevokedTransactionIds: Set<String>

    init(
        updatedCustomerInfo: AppActorCustomerInfo?,
        needsCustomerRefresh: Bool,
        settledRevokedTransactionIds: Set<String> = []
    ) {
        self.updatedCustomerInfo = updatedCustomerInfo
        self.needsCustomerRefresh = needsCustomerRefresh
        self.settledRevokedTransactionIds = settledRevokedTransactionIds
    }
}

/// Coordinates subscription status and revocation synchronization on launch and foreground return.
actor AppActorSubscriptionStatusSyncCoordinator {

    static let defaultCooldown: TimeInterval = 60
    private static let storagePrefix = "appactor_sk2_sub_status_sync_"

    private let storage: any AppActorPaymentStorage
    private let statusProvider: any AppActorStoreKitSubscriptionStatusProviding
    private let minimumSyncInterval: TimeInterval

    private var isSyncing = false
    private var lastSyncedAt: Date?

    init(
        storage: any AppActorPaymentStorage,
        statusProvider: any AppActorStoreKitSubscriptionStatusProviding = AppActorLiveStoreKitSubscriptionStatusProvider(),
        minimumSyncInterval: TimeInterval = defaultCooldown
    ) {
        self.storage = storage
        self.statusProvider = statusProvider
        self.minimumSyncInterval = minimumSyncInterval
    }

    static func fingerprintsStorageKey(appUserId: String) -> String {
        "\(storagePrefix)\(appUserId)"
    }

    static func clearFingerprints(storage: any AppActorPaymentStorage, appUserId: String) {
        storage.remove(forKey: fingerprintsStorageKey(appUserId: appUserId))
    }

    /// Computes which status snapshots represent new or changed states relative to persisted fingerprints.
    static func changedSnapshots(
        _ snapshots: [AppActorSubscriptionStatusSnapshot],
        previousFingerprints: [String: String]
    ) -> [AppActorSubscriptionStatusSnapshot] {
        snapshots.filter { snapshot in
            let prior = previousFingerprints[snapshot.originalTransactionId]
            return prior != snapshot.fingerprint && (snapshot.hasLifecycleAlert || snapshot.state == .subscribed || prior != nil)
        }
    }

    /// Syncs changed subscription statuses and un-ledgered revocations to `/v1/payment/restore/apple`
    /// with `sourceIntent = "sync"`, subject to singleflight + cooldown throttling unless `force == true`.
    func syncIfNeeded(
        appUserId: String,
        expectedAppAccountToken: UUID? = nil,
        knownGroupIds: Set<String>,
        silentSyncFetcher: any AppActorStoreKitSilentSyncFetcherProtocol,
        client: any AppActorPaymentClientProtocol,
        processor: AppActorPaymentProcessor?,
        customerManager: AppActorCustomerManager,
        force: Bool = false,
        now: Date = Date(),
        expectedBaseEpoch: UInt64? = nil,
        isIdentityCurrent: @Sendable () async -> Bool = { true },
        shouldCommitCustomerInfo: @Sendable () async -> Bool = { true },
        onTransientRevocationDetected: (@Sendable ([AppActorSilentSyncTransaction]) async -> Void)? = nil
    ) async -> AppActorCustomerInfo? {
        await syncOutcomeIfNeeded(
            appUserId: appUserId,
            expectedAppAccountToken: expectedAppAccountToken,
            knownGroupIds: knownGroupIds,
            silentSyncFetcher: silentSyncFetcher,
            client: client,
            processor: processor,
            customerManager: customerManager,
            force: force,
            now: now,
            expectedBaseEpoch: expectedBaseEpoch,
            isIdentityCurrent: isIdentityCurrent,
            shouldCommitCustomerInfo: shouldCommitCustomerInfo,
            onTransientRevocationDetected: onTransientRevocationDetected
        ).updatedCustomerInfo
    }

    func syncOutcomeIfNeeded(
        appUserId: String,
        expectedAppAccountToken: UUID? = nil,
        knownGroupIds: Set<String>,
        silentSyncFetcher: any AppActorStoreKitSilentSyncFetcherProtocol,
        client: any AppActorPaymentClientProtocol,
        processor: AppActorPaymentProcessor?,
        customerManager: AppActorCustomerManager,
        force: Bool = false,
        now: Date = Date(),
        expectedBaseEpoch: UInt64? = nil,
        isIdentityCurrent: @Sendable () async -> Bool = { true },
        shouldCommitCustomerInfo: @Sendable () async -> Bool = { true },
        onTransientRevocationDetected: (@Sendable ([AppActorSilentSyncTransaction]) async -> Void)? = nil
    ) async -> AppActorSubscriptionSyncOutcome {
        guard !isSyncing else {
            return AppActorSubscriptionSyncOutcome(updatedCustomerInfo: nil, needsCustomerRefresh: false)
        }
        if !force, let lastSyncedAt, now.timeIntervalSince(lastSyncedAt) < minimumSyncInterval {
            return AppActorSubscriptionSyncOutcome(updatedCustomerInfo: nil, needsCustomerRefresh: false)
        }

        isSyncing = true
        defer { isSyncing = false }

        let totalStart = CFAbsoluteTimeGetCurrent()
        let previousTokens = storage.previousTokens(for: expectedAppAccountToken)
        async let fetchedStatuses = Self.timedCollectStatusSnapshots(
            provider: statusProvider,
            subscriptionGroupIds: knownGroupIds,
            expectedAppAccountToken: expectedAppAccountToken,
            previousTokens: previousTokens
        )
        async let fetchedRevoked = Self.timedRevokedTransactions(
            fetcher: silentSyncFetcher,
            expectedAppAccountToken: expectedAppAccountToken,
            previousTokens: previousTokens
        )
        let (snapshots, statusMs) = await fetchedStatuses
        let (revokedTransactions, revokedMs) = await fetchedRevoked

        let previousFingerprints = loadFingerprints(appUserId: appUserId)
        let changedStatusSnapshots = Self.changedSnapshots(snapshots, previousFingerprints: previousFingerprints)

        var unledgeredRevoked: [AppActorSilentSyncTransaction] = []
        for revoked in revokedTransactions {
            let revokedLedgerKey = AppActorPaymentQueueItem.makeLedgerKey(
                appUserId: appUserId,
                transactionId: revoked.transactionId,
                isRevoked: true
            )
            if let processor {
                if await processor.isPostedInLedger(key: revokedLedgerKey) {
                    continue
                }
            }
            unledgeredRevoked.append(revoked)
        }

        // Deduplicate transaction items by transactionId
        var seenTxIds = Set<String>()
        var restoreItems: [AppActorRestoreTransactionItem] = []

        for snapshot in changedStatusSnapshots where seenTxIds.insert(snapshot.transactionId).inserted {
            restoreItems.append(
                AppActorRestoreTransactionItem(
                    transactionId: snapshot.transactionId,
                    jwsRepresentation: snapshot.jwsRepresentation
                )
            )
        }
        for revoked in unledgeredRevoked where seenTxIds.insert(revoked.transactionId).inserted {
            restoreItems.append(
                AppActorRestoreTransactionItem(
                    transactionId: revoked.transactionId,
                    jwsRepresentation: revoked.jwsRepresentation
                )
            )
        }

        func logDetail(postMs: Int) {
            let totalMs = Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)
            Log.storeKit.debug(
                "  ⏱ subscriptionStatusSync/detail: total=\(totalMs) ms, statusSnapshots=\(statusMs) ms, revokedScan=\(revokedMs) ms, restorePost=\(postMs) ms, changed=\(changedStatusSnapshots.count), revoked=\(unledgeredRevoked.count)"
            )
        }

        guard !restoreItems.isEmpty else {
            lastSyncedAt = now
            logDetail(postMs: 0)
            return AppActorSubscriptionSyncOutcome(updatedCustomerInfo: nil, needsCustomerRefresh: false)
        }

        let appTransaction = await silentSyncFetcher.appTransaction()
        let context = AppActorClientPurchaseContext.foregroundSync()
        let cappedItems = Array(restoreItems.prefix(AppActor.restoreBulkTransactionLimit))
        let request = AppActorRestoreRequest(
            appUserId: appUserId,
            sourceIntent: "sync",
            transactions: cappedItems,
            signedAppTransactionInfo: appTransaction?.jwsRepresentation,
            clientPurchaseAttemptStartedAt: context.clientPurchaseAttemptStartedAtString,
            clientObservedAt: context.clientObservedAtString,
            clientDeliverySource: context.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: context.clientPurchaseAttemptId,
            sdkOriginated: context.sdkOriginated,
            sdkVersion: context.sdkVersion
        )

        let postStart = CFAbsoluteTimeGetCurrent()
        do {
            let result = try await client.postRestore(request)
            let postMs = Int((CFAbsoluteTimeGetCurrent() - postStart) * 1000)
            guard await isIdentityCurrent() else {
                logDetail(postMs: postMs)
                Log.storeKit.debug("Discarding subscription status sync result after identity/session change")
                return AppActorSubscriptionSyncOutcome(updatedCustomerInfo: nil, needsCustomerRefresh: false)
            }
            lastSyncedAt = now

            let settledTransactionIds = result.recordedTransactionIds.union(result.conflictTransactionIds)
            var nextFingerprints = previousFingerprints
            for snapshot in changedStatusSnapshots where settledTransactionIds.contains(snapshot.transactionId) {
                nextFingerprints[snapshot.originalTransactionId] = snapshot.fingerprint
            }
            saveFingerprints(nextFingerprints, appUserId: appUserId)

            let settledRevoked = unledgeredRevoked.filter { settledTransactionIds.contains($0.transactionId) }
            let settledRevokedTransactionIds = Set(settledRevoked.map(\.transactionId))
            if let processor {
                let recordedRevokedLedgerKeys = settledRevoked.map {
                    AppActorPaymentQueueItem.makeLedgerKey(
                        appUserId: appUserId,
                        transactionId: $0.transactionId,
                        isRevoked: true
                    )
                }
                if !recordedRevokedLedgerKeys.isEmpty {
                    await processor.markPostedAndReconcile(keys: recordedRevokedLedgerKeys)
                }
            }

            let cappedIds = Set(cappedItems.map(\.transactionId))
            let hasUnsettledItems = restoreItems.count > cappedItems.count || !cappedIds.isSubset(of: settledTransactionIds)
            let canCommitCustomer = await shouldCommitCustomerInfo()
            var needsCustomerRefresh = !canCommitCustomer
                || !unledgeredRevoked.isEmpty
                || changedStatusSnapshots.contains(where: \.isRevoked)
                || hasUnsettledItems
            let updatedCustomer: AppActorCustomerInfo?
            if canCommitCustomer {
                let verification = AppActorVerificationResult.from(signatureVerified: result.signatureVerified)
                let candidate = result.customerInfo.withVerification(verification)
                let written = await customerManager.seedCacheFromMutation(
                    info: candidate,
                    eTag: result.customerETag,
                    appUserId: appUserId,
                    verified: result.signatureVerified,
                    expectedBaseEpoch: expectedBaseEpoch
                )
                if !written {
                    needsCustomerRefresh = true
                }
                updatedCustomer = candidate
            } else {
                updatedCustomer = nil
            }
            logDetail(postMs: postMs)
            Log.storeKit.info(
                "Subscription status sync completed (\(changedStatusSnapshots.count) status change(s), \(unledgeredRevoked.count) revocation(s))"
            )
            return AppActorSubscriptionSyncOutcome(
                updatedCustomerInfo: updatedCustomer,
                needsCustomerRefresh: needsCustomerRefresh,
                settledRevokedTransactionIds: settledRevokedTransactionIds
            )
        } catch is CancellationError {
            logDetail(postMs: Int((CFAbsoluteTimeGetCurrent() - postStart) * 1000))
            return AppActorSubscriptionSyncOutcome(updatedCustomerInfo: nil, needsCustomerRefresh: false)
        } catch {
            if !unledgeredRevoked.isEmpty, await isIdentityCurrent() {
                await customerManager.resetFreshness(appUserId: appUserId)
                await onTransientRevocationDetected?(unledgeredRevoked)
            }
            logDetail(postMs: Int((CFAbsoluteTimeGetCurrent() - postStart) * 1000))
            Log.storeKit.warn("Subscription status sync deferred: \(error.localizedDescription)")
            return AppActorSubscriptionSyncOutcome(updatedCustomerInfo: nil, needsCustomerRefresh: true)
        }
    }

    private static func timedCollectStatusSnapshots(
        provider: any AppActorStoreKitSubscriptionStatusProviding,
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?,
        previousTokens: Set<UUID>
    ) async -> ([AppActorSubscriptionStatusSnapshot], Int) {
        let start = CFAbsoluteTimeGetCurrent()
        let snapshots = await provider.collectStatusSnapshots(
            subscriptionGroupIds: subscriptionGroupIds,
            expectedAppAccountToken: expectedAppAccountToken,
            previousTokens: previousTokens
        )
        return (snapshots, Int((CFAbsoluteTimeGetCurrent() - start) * 1000))
    }

    private static func timedRevokedTransactions(
        fetcher: any AppActorStoreKitSilentSyncFetcherProtocol,
        expectedAppAccountToken: UUID?,
        previousTokens: Set<UUID>
    ) async -> ([AppActorSilentSyncTransaction], Int) {
        let start = CFAbsoluteTimeGetCurrent()
        let revoked = await fetcher.revokedTransactions(
            expectedAppAccountToken: expectedAppAccountToken,
            previousTokens: previousTokens
        )
        return (revoked, Int((CFAbsoluteTimeGetCurrent() - start) * 1000))
    }

    private func loadFingerprints(appUserId: String) -> [String: String] {
        guard let raw = storage.string(forKey: Self.fingerprintsStorageKey(appUserId: appUserId)),
              let decoded = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)) else {
            return [:]
        }
        return decoded
    }

    private func saveFingerprints(_ fingerprints: [String: String], appUserId: String) {
        guard let data = try? JSONEncoder().encode(fingerprints),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        storage.set(json, forKey: Self.fingerprintsStorageKey(appUserId: appUserId))
    }
}
