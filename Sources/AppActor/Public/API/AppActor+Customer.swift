import Foundation

// MARK: - Customer Public API

extension AppActor {

    func invalidateCustomerInfoCache(appUserId: String) async {
        await customerManager?.resetFreshness(appUserId: appUserId)
    }

    /// Fetches the current customer's entitlement and subscription info from the server.
    ///
    /// Shares an anonymous first launch's customer request while it is pending.
    /// Otherwise makes a network request. Uses conditional requests (`If-None-Match` / `ETag`)
    /// to minimize data transfer when info hasn't changed (server returns 304).
    /// Concurrent calls are coalesced into a single network request.
    ///
    /// Before presenting a paywall or re-selling to a user who currently appears free in memory
    /// (for example, after an out-of-band web/Stripe purchase without a bounce link), call
    /// `try await AppActor.shared.getCustomerInfo()` to fetch current server state.
    ///
    /// - Returns: The latest `AppActorCustomerInfo`.
    /// - Throws: `AppActorError` on network, decode, or server failures.
    @discardableResult
    public func getCustomerInfo() async throws -> AppActorCustomerInfo {
        guard let user = paymentContext.launchCustomerUserID, paymentStorage?.currentAppUserId == user,
              paymentContext.identityTokenProvider == nil,
              !paymentContext.identityGate.busy else {
            return try await getCustomerInfo(launch: nil)
        }
        try Task.checkCancellation()
        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        let id = UUID()
        let info: AppActorCustomerInfo = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { paymentContext.launchCustomerWaiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.paymentContext.launchCustomerWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
        guard isSessionCurrent(session), identity == paymentContext.identityGeneration,
              !paymentContext.identityGate.busy, paymentStorage?.currentAppUserId == user,
              info.appUserId == user else { throw AppActorError.stateChangedDuringOperation }
        return customerInfo.appUserId == user ? customerInfo : info
    }

    /// Settle at the customer step, without waiting for offerings or the rest of bootstrap.
    func finishLaunchCustomer(_ result: Result<AppActorCustomerInfo, Error>) {
        paymentContext.launchCustomerUserID = nil
        let waiters = paymentContext.launchCustomerWaiters.values
        paymentContext.launchCustomerWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }

    func getCustomerInfo(
        launch: AppActorLaunchProfile?,
        onTransientFailure: ((String) -> Void)? = nil
    ) async throws -> AppActorCustomerInfo {
        guard paymentLifecycle == .configured else {
            throw AppActorError.notConfigured
        }
        guard let manager = customerManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            throw AppActorError.notConfigured
        }
        guard !paymentContext.identityGate.busy else {
            throw AppActorError.stateChangedDuringOperation
        }
        let startSession = sessionGeneration
        let startMutationGen = paymentContext.customerMutationGeneration
        let startIdentityGen = paymentContext.identityGeneration
        do {
            let outcome = try await manager.getCustomerInfoWithSource(appUserId: appUserId, launch: launch)
            guard isSessionCurrent(startSession),
                  customerManager === manager,
                  paymentContext.identityGeneration == startIdentityGen,
                  paymentStorage?.currentAppUserId == appUserId else {
                throw AppActorError.stateChangedDuringOperation
            }
            if outcome.fromOfflineCacheFallback {
                onTransientFailure?(appUserId)
                if customerInfo.appUserId == appUserId &&
                    (customerInfo.isComputedOffline
                     || (paymentContext.customerInfoSourceUserId == appUserId && paymentContext.customerInfoSource == .mutation)
                     || paymentContext.customerMutationGeneration != startMutationGen) {
                    await paymentProcessor?.kick()
                    return customerInfo
                }
                let accepted = await setCustomerInfoIfIdentityMatches(
                    outcome.info,
                    expectedAppUserId: appUserId,
                    isMutation: false,
                    expectedMutationGeneration: startMutationGen,
                    fromOfflineCacheFallback: true
                )
                await paymentProcessor?.kick()
                return accepted ? outcome.info : (customerInfo.appUserId == appUserId ? customerInfo : outcome.info)
            }
            if !outcome.fromOfflineCacheFallback, outcome.info.verification == .verified {
                integrationContextManager?.clearFreshlyMintedAnonymousAppUserId(matching: appUserId)
            }
            if paymentContext.customerMutationGeneration != startMutationGen &&
                customerInfo.appUserId == appUserId {
                // A mutation occurred while this GET was in flight; never overwrite or return
                // stale pre-mutation state (including verified-on-device `.queued` entitlements).
                await paymentProcessor?.kick()
                return customerInfo
            }
            let afterRevocations = await applyingUnresolvedVerifiedAppleRevocationsIfNeeded(
                to: outcome.info,
                appUserId: appUserId
            )
            guard isSessionCurrent(startSession),
                  customerManager === manager,
                  paymentContext.identityGeneration == startIdentityGen,
                  paymentStorage?.currentAppUserId == appUserId else {
                throw AppActorError.stateChangedDuringOperation
            }
            if paymentContext.customerMutationGeneration != startMutationGen &&
                customerInfo.appUserId == appUserId {
                await paymentProcessor?.kick()
                return customerInfo
            }
            let resolved = await preservingQueuedOfflineEntitlementsIfPending(
                over: afterRevocations.info,
                appUserId: appUserId
            )
            guard isSessionCurrent(startSession),
                  customerManager === manager,
                  paymentContext.identityGeneration == startIdentityGen,
                  paymentStorage?.currentAppUserId == appUserId else {
                throw AppActorError.stateChangedDuringOperation
            }
            if paymentContext.customerMutationGeneration != startMutationGen &&
                customerInfo.appUserId == appUserId {
                await paymentProcessor?.kick()
                return customerInfo
            }
            if afterRevocations.appliedRevocation || resolved.preservedQueued {
                await invalidateCustomerInfoCache(appUserId: appUserId)
                guard isSessionCurrent(startSession),
                      customerManager === manager,
                      paymentContext.identityGeneration == startIdentityGen,
                      paymentStorage?.currentAppUserId == appUserId else {
                    throw AppActorError.stateChangedDuringOperation
                }
                if paymentContext.customerMutationGeneration != startMutationGen &&
                    customerInfo.appUserId == appUserId {
                    await paymentProcessor?.kick()
                    return customerInfo
                }
            }
            let accepted = await setCustomerInfoIfIdentityMatches(
                resolved.info,
                expectedAppUserId: appUserId,
                isMutation: false,
                expectedMutationGeneration: startMutationGen,
                fromOfflineCacheFallback: false
            )
            await paymentProcessor?.kick()
            return accepted ? resolved.info : (customerInfo.appUserId == appUserId ? customerInfo : resolved.info)
        } catch let appError as AppActorError where appError.isTransient {
            onTransientFailure?(appUserId)
            // Clear cache timestamp so staleness timer/foreground handler retries immediately
            if customerManager === manager { await invalidateCustomerInfoCache(appUserId: appUserId) }
            if paymentContext.identityGeneration == startIdentityGen,
               paymentContext.customerMutationGeneration != startMutationGen,
               customerInfo.appUserId == appUserId {
                return customerInfo
            }
            let snapshot = await manager.offlineStoreKitSnapshot(
                appUserId: appUserId,
                offeringsManager: offeringsManager
            )
            guard customerManager === manager else { throw appError }
            if let offlineInfo = await offlineCustomerInfoIfIdentityMatches(
                expectedAppUserId: appUserId,
                offlineKeys: snapshot.offlineEntitlementKeys,
                storeKitSnapshot: snapshot
            ) {
                if paymentContext.identityGeneration == startIdentityGen,
                   customerInfo.appUserId == appUserId,
                   !customerInfo.isComputedOffline {
                    return customerInfo
                }
                await setCustomerInfoIfIdentityMatches(offlineInfo, expectedAppUserId: appUserId)
                Log.customer.info("Server unreachable — offline entitlements: \(snapshot.offlineEntitlementKeys)")
                return offlineInfo
            }
            throw appError
        } catch {
            // Non-transient errors (401, 403, decode, signature) — rethrow directly
            throw error
        }
    }

    /// Derives active entitlement keys offline using StoreKit 2 transactions and the
    /// cached offerings `productEntitlements` mapping.
    ///
    /// Fallback order:
    /// 1. SK2 active product IDs + offerings mapping → entitlement keys.
    /// 2. Cached `CustomerInfo` within TTL → `activeEntitlementKeys`.
    /// 3. Empty set (no data available).
    ///
    /// Use this when the device is offline or as a fast local check.
    /// For authoritative data, use ``getCustomerInfo()`` instead.
    ///
    /// - Returns: Set of entitlement keys that are active offline.
    public func activeEntitlementKeysOffline() async -> Set<String> {
        guard let manager = customerManager else { return [] }
        // The SDK's identity, not the user the manager last fetched for: after a logOut that is
        // still the previous user until the next customer call, and their cache would answer.
        guard let userId = paymentStorage?.currentAppUserId else { return [] }
        let keys = await manager.activeEntitlementKeysOffline(appUserId: userId)
        guard customerManager === manager, paymentStorage?.currentAppUserId == userId else { return [] }
        return keys
    }

    func pruneUnresolvedVerifiedAppleRevocations(appUserId: String, settledTransactionIds: Set<String>) {
        guard !settledTransactionIds.isEmpty,
              var existing = paymentContext.unresolvedVerifiedAppleRevocations[appUserId] else {
            return
        }
        existing.removeAll { settledTransactionIds.contains($0.transactionId) }
        if existing.isEmpty {
            paymentContext.unresolvedVerifiedAppleRevocations.removeValue(forKey: appUserId)
        } else {
            paymentContext.unresolvedVerifiedAppleRevocations[appUserId] = existing
        }
    }

    func resolveProductEntitlementMapping(serverInfo: AppActorCustomerInfo?) async -> [String: [String]] {
        if let fromOfferings = await offeringsManager?.currentProductEntitlements(), !fromOfferings.isEmpty {
            return fromOfferings
        }
        if let fromCache = await customerManager?.cachedProductEntitlementMapping(), !fromCache.isEmpty {
            return fromCache
        }
        if let fromServer = serverInfo?.productEntitlements, !fromServer.isEmpty {
            return fromServer
        }
        if let fromCurrent = customerInfo.productEntitlements, !fromCurrent.isEmpty {
            return fromCurrent
        }
        return [:]
    }

    func applyingUnresolvedVerifiedAppleRevocationsIfNeeded(
        to serverInfo: AppActorCustomerInfo,
        appUserId: String
    ) async -> (info: AppActorCustomerInfo, appliedRevocation: Bool) {
        guard let unresolved = paymentContext.unresolvedVerifiedAppleRevocations[appUserId],
              !unresolved.isEmpty else {
            return (serverInfo, false)
        }
        var settledIds = Set<String>()
        var remaining: [AppActorSilentSyncTransaction] = []
        if let processor = paymentProcessor {
            for tx in unresolved {
                let ledgerKey = AppActorPaymentQueueItem.makeLedgerKey(
                    appUserId: appUserId,
                    transactionId: tx.transactionId,
                    isRevoked: true
                )
                if await processor.isPostedInLedger(key: ledgerKey) {
                    settledIds.insert(tx.transactionId)
                } else {
                    remaining.append(tx)
                }
            }
        } else {
            remaining = unresolved
        }
        guard let storage = paymentStorage,
              storage.currentAppUserId == appUserId else {
            return (serverInfo, false)
        }
        if !settledIds.isEmpty {
            pruneUnresolvedVerifiedAppleRevocations(appUserId: appUserId, settledTransactionIds: settledIds)
        }
        guard !remaining.isEmpty else {
            return (serverInfo, false)
        }
        let activeAppleIds = await customerManager?.activeAppleProductIds(expectedAppAccountToken: storage.appAccountToken) ?? []
        let productEntitlements = await resolveProductEntitlementMapping(serverInfo: serverInfo)
        guard paymentStorage?.currentAppUserId == appUserId else {
            return (serverInfo, false)
        }
        if let adjusted = serverInfo.applyingVerifiedAppleRevocations(
            revokedTransactions: remaining,
            activeAppleProductIds: activeAppleIds,
            productEntitlements: productEntitlements
        ) {
            return (adjusted, true)
        }
        return (serverInfo, false)
    }

    private static func isQueuedAppleEntitlementStronger(
        _ queued: AppActorEntitlementInfo,
        than server: AppActorEntitlementInfo
    ) -> Bool {
        func isLifetime(_ entitlement: AppActorEntitlementInfo) -> Bool {
            entitlement.periodType == .lifetime
                || (entitlement.expirationDate == nil && entitlement.subscriptionStatus == nil && entitlement.productID != nil)
        }
        if isLifetime(server) {
            return false
        }
        if isLifetime(queued) {
            return server.expirationDate != nil
        }
        if let queuedExp = queued.expirationDate, let serverExp = server.expirationDate {
            return queuedExp > serverExp
        }
        return false
    }

    func preservingQueuedOfflineEntitlementsIfPending(
        over serverInfo: AppActorCustomerInfo,
        appUserId: String
    ) async -> (info: AppActorCustomerInfo, preservedQueued: Bool) {
        guard customerInfo.appUserId == appUserId,
              customerInfo.isComputedOffline,
              customerInfo.verification == .verifiedOnDevice else {
            return (serverInfo, false)
        }
        guard let processor = paymentProcessor else {
            return (serverInfo, false)
        }
        let pending = await processor.pendingEntitlementReceipts(for: appUserId)
        guard !pending.isEmpty else {
            return (serverInfo, false)
        }
        let productEntitlements = await resolveProductEntitlementMapping(serverInfo: serverInfo)
        guard paymentStorage?.currentAppUserId == appUserId,
              customerInfo.appUserId == appUserId,
              customerInfo.isComputedOffline,
              customerInfo.verification == .verifiedOnDevice else {
            return (serverInfo, false)
        }

        let queuedSnapshot = customerInfo
        var eligiblePendingProductIds = pending.confirmedNonConsumableProductIds
        for pid in pending.legacyUnknownConsumableProductIds {
            let oneTimeKind = await offeringsManager?.currentOneTimeProductKind(productId: pid)
            guard paymentStorage?.currentAppUserId == appUserId,
                  customerInfo.appUserId == appUserId,
                  customerInfo.isComputedOffline,
                  customerInfo.verification == .verifiedOnDevice else {
                return (serverInfo, false)
            }
            if oneTimeKind == .consumable {
                continue
            }
            let mappedForPid = productEntitlements["ios:\(pid)"] ?? productEntitlements[pid] ?? []
            let hasActiveAppleEntitlement = queuedSnapshot.entitlements.values.contains {
                $0.isActive && ($0.store == nil || $0.store == .appStore) && $0.productID == pid
            }
            if oneTimeKind == .nonConsumable || !mappedForPid.isEmpty || hasActiveAppleEntitlement {
                eligiblePendingProductIds.insert(pid)
            }
        }
        guard !eligiblePendingProductIds.isEmpty else {
            return (serverInfo, false)
        }

        let mappedPendingKeys = Set(eligiblePendingProductIds.flatMap {
            productEntitlements["ios:\($0)"] ?? productEntitlements[$0] ?? []
        })
        var eligibleNonSubProductIds = Set<String>()
        for pid in eligiblePendingProductIds where queuedSnapshot.nonSubscriptions[pid] != nil {
            let oneTimeKind = await offeringsManager?.currentOneTimeProductKind(productId: pid)
            if oneTimeKind != .consumable {
                eligibleNonSubProductIds.insert(pid)
            }
        }
        guard paymentStorage?.currentAppUserId == appUserId,
              customerInfo.appUserId == appUserId,
              customerInfo.isComputedOffline,
              customerInfo.verification == .verifiedOnDevice else {
            return (serverInfo, false)
        }

        let currentQueued = customerInfo
        let now = AppActorClock.calibratedNow()
        var mergedEntitlements = serverInfo.entitlements
        var addedAnyActive = false
        var derivedStoreKitEntitlements: [String: AppActorEntitlementInfo]?
        for key in currentQueued.activeEntitlementKeys {
            guard let queued = currentQueued.entitlements[key], queued.isActive(at: now) else {
                continue
            }
            let activeServer = serverInfo.entitlements[key].flatMap { $0.isActive(at: now) ? $0 : nil }
            if queued.store == nil || queued.store == .appStore {
                let matchesProductId = queued.productID.map(eligiblePendingProductIds.contains) == true
                guard mappedPendingKeys.contains(key) || matchesProductId else {
                    continue
                }
                if let activeServer {
                    guard Self.isQueuedAppleEntitlementStronger(queued, than: activeServer) else {
                        continue
                    }
                }
                mergedEntitlements[key] = queued
                addedAnyActive = true
            } else if mappedPendingKeys.contains(key) {
                if derivedStoreKitEntitlements == nil {
                    derivedStoreKitEntitlements = await customerManager?.derivedOfflineEntitlementsFromStoreKit(appUserId: appUserId) ?? [:]
                    guard paymentStorage?.currentAppUserId == appUserId,
                          customerInfo.appUserId == appUserId,
                          customerInfo.isComputedOffline,
                          customerInfo.verification == .verifiedOnDevice else {
                        return (serverInfo, false)
                    }
                }
                if let derived = derivedStoreKitEntitlements?[key], derived.isActive(at: now) {
                    if let activeServer {
                        guard Self.isQueuedAppleEntitlementStronger(derived, than: activeServer) else {
                            continue
                        }
                    }
                    mergedEntitlements[key] = derived
                    addedAnyActive = true
                }
            }
        }

        var mergedNonSubscriptions = serverInfo.nonSubscriptions
        var addedAnyNonSub = false
        for pid in eligibleNonSubProductIds {
            if mergedNonSubscriptions[pid] == nil, let localEntries = currentQueued.nonSubscriptions[pid] {
                mergedNonSubscriptions[pid] = localEntries
                addedAnyNonSub = true
            }
        }

        guard addedAnyActive || addedAnyNonSub else {
            return (serverInfo, false)
        }

        let preservedInfo = AppActorCustomerInfo(
            entitlements: mergedEntitlements,
            subscriptions: serverInfo.subscriptions,
            nonSubscriptions: mergedNonSubscriptions,
            consumableBalances: serverInfo.consumableBalances,
            tokenBalance: serverInfo.tokenBalance,
            snapshotDate: max(serverInfo.snapshotDate, currentQueued.snapshotDate),
            appUserId: serverInfo.appUserId ?? appUserId,
            requestId: serverInfo.requestId,
            requestDate: serverInfo.requestDate ?? currentQueued.requestDate,
            firstSeen: serverInfo.firstSeen,
            lastSeen: serverInfo.lastSeen,
            managementUrl: serverInfo.managementUrl,
            duplicateSubscriptionStores: serverInfo.duplicateSubscriptionStores,
            isComputedOffline: true,
            verification: .verifiedOnDevice,
            productEntitlements: serverInfo.productEntitlements ?? currentQueued.productEntitlements
        )
        return (preservedInfo, true)
    }

    func offlineCustomerInfoIfIdentityMatches(
        expectedAppUserId: String,
        offlineKeys: Set<String>,
        extraTransactions: [AppActorOfflineStoreKitEntitlement] = [],
        storeKitSnapshot: AppActorOfflineStoreKitSnapshot? = nil
    ) async -> AppActorCustomerInfo? {
        guard paymentStorage?.currentAppUserId == expectedAppUserId else {
            return nil
        }

        let richFromStoreKit: [String: AppActorEntitlementInfo]
        let offlineNonSubscriptions: [String: [AppActorNonSubscription]]
        if let provided = storeKitSnapshot {
            richFromStoreKit = provided.entitlements
            offlineNonSubscriptions = provided.nonSubscriptions
        } else if let manager = customerManager {
            let snapshot = await manager.offlineStoreKitSnapshot(
                appUserId: expectedAppUserId,
                offeringsManager: offeringsManager,
                extraTransactions: extraTransactions
            )
            guard paymentStorage?.currentAppUserId == expectedAppUserId else {
                return nil
            }
            richFromStoreKit = snapshot.entitlements
            offlineNonSubscriptions = snapshot.nonSubscriptions
        } else {
            richFromStoreKit = [:]
            offlineNonSubscriptions = [:]
        }

        let allKeys = offlineKeys.union(richFromStoreKit.keys)
        guard !allKeys.isEmpty || !offlineNonSubscriptions.isEmpty else {
            return nil
        }

        let missingFromStoreKit = offlineKeys.subtracting(richFromStoreKit.keys)
        let cached: AppActorCustomerInfo?
        if missingFromStoreKit.isEmpty {
            cached = nil
        } else {
            cached = await customerManager?.cachedInfo(appUserId: expectedAppUserId)
            guard paymentStorage?.currentAppUserId == expectedAppUserId else {
                return nil
            }
        }

        var offlineEntitlements: [String: AppActorEntitlementInfo] = [:]
        offlineEntitlements.reserveCapacity(allKeys.count)
        for key in allKeys {
            if let rich = richFromStoreKit[key] {
                offlineEntitlements[key] = rich
            } else if let cachedEnt = cached?.entitlements[key], cachedEnt.isActive {
                offlineEntitlements[key] = cachedEnt
            } else {
                offlineEntitlements[key] = AppActorEntitlementInfo(id: key, isActive: true)
            }
        }

        return AppActorCustomerInfo(
            entitlements: offlineEntitlements,
            subscriptions: [:],
            nonSubscriptions: offlineNonSubscriptions,
            snapshotDate: Date(),
            appUserId: expectedAppUserId,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
    }

    /// Publishes cached or StoreKit-derived entitlements on launch before network bootstrap completes.
    func seedCustomerInfoFromCacheOnLaunch() async {
        guard let manager = customerManager,
              let appUserId = paymentStorage?.currentAppUserId else { return }
        // Only seed when nothing real is published yet (avoid racing/downgrading bootstrap).
        guard customerInfo.appUserId == nil else { return }

        let totalStart = CFAbsoluteTimeGetCurrent()
        // 1. Disk cache (survives relaunch within offline grace) — renders active premium instantly.
        let diskStart = CFAbsoluteTimeGetCurrent()
        let cached = await manager.cachedInfo(appUserId: appUserId)
        let diskMs = ms(since: diskStart)
        guard customerManager === manager else { return }
        if let cached, !cached.activeEntitlementKeys.isEmpty {
            publishLaunchSeed(cached, expectedAppUserId: appUserId)
            Log.sdk.debug("  ⏱ configure/customerSeed: \(ms(since: totalStart)) ms (disk: \(diskMs) ms, storekit: 0 ms)")
            return
        }

        // 2. Check StoreKit for a renewal or a cache miss. A reset can replace
        // the manager with a different project's, even for the same user ID.
        let storekitStart = CFAbsoluteTimeGetCurrent()
        let snapshot = await manager.offlineStoreKitSnapshot(
            appUserId: appUserId,
            offeringsManager: offeringsManager
        )
        guard customerManager === manager else { return }
        if let cached, snapshot.offlineEntitlementKeys.isEmpty {
            let storekitMs = ms(since: storekitStart)
            publishLaunchSeed(cached, expectedAppUserId: appUserId)
            Log.sdk.debug("  ⏱ configure/customerSeed: \(ms(since: totalStart)) ms (disk: \(diskMs) ms, storekit: \(storekitMs) ms)")
            return
        }
        let offlineInfo = await offlineCustomerInfoIfIdentityMatches(
            expectedAppUserId: appUserId,
            offlineKeys: snapshot.offlineEntitlementKeys,
            storeKitSnapshot: snapshot
        )
        let storekitMs = ms(since: storekitStart)
        guard customerManager === manager else { return }
        if let offlineInfo, customerInfo.appUserId == nil {
            await setCustomerInfoIfIdentityMatches(offlineInfo, expectedAppUserId: appUserId)
        }
        Log.sdk.debug("  ⏱ configure/customerSeed: \(ms(since: totalStart)) ms (disk: \(diskMs) ms, storekit: \(storekitMs) ms)")
    }

    /// Publishes the launch snapshot directly so it does not falsely invalidate the cached remote config.
    private func publishLaunchSeed(_ info: AppActorCustomerInfo, expectedAppUserId: String) {
        guard customerInfo.appUserId == nil,
              paymentStorage?.currentAppUserId == expectedAppUserId else { return }
        customerInfo = info
    }
}

// MARK: - Identity-Safe Customer Info Assignment

extension AppActor {
    /// Sets `customerInfo` only if the current user still matches the expected identity.
    /// Discards stale results from async calls that completed after a login/logout.
    @discardableResult
    func setCustomerInfoIfIdentityMatches(
        _ info: AppActorCustomerInfo,
        expectedAppUserId: String,
        isMutation: Bool = false,
        expectedMutationGeneration: UInt64? = nil,
        fromOfflineCacheFallback: Bool = false,
        expectedSession: UInt64? = nil,
        requireIdleIdentityGate: Bool = false
    ) async -> Bool {
        let session = expectedSession ?? sessionGeneration
        let identity = paymentContext.identityGeneration
        // A newer snapshot, a mutation or an identity switch can land during a cache clear.
        func canPublish() -> Bool {
            let sessionCurrent = expectedSession.map(isSessionCurrent) ?? (sessionGeneration == session)
            let gateIdle = !requireIdleIdentityGate || !paymentContext.identityGate.busy
            return sessionCurrent && gateIdle && paymentContext.identityGeneration == identity &&
                isPublishable(
                    info,
                    expectedAppUserId: expectedAppUserId,
                    isMutation: isMutation,
                    expectedMutationGeneration: expectedMutationGeneration,
                    fromOfflineCacheFallback: fromOfflineCacheFallback
                )
        }
        guard canPublish() else { return false }

        let previousActiveKeys = customerInfo.activeEntitlementKeys
        let activeEntitlementsChanged = previousActiveKeys != info.activeEntitlementKeys

        if activeEntitlementsChanged {
            self.paymentRemoteConfigs = nil
            if let remoteConfigManager {
                await remoteConfigManager.clearCache(appUserId: expectedAppUserId)
                guard canPublish() else { return false }
            }
        }

        // A trial started on another device can leave the active entitlement keys unchanged.
        // The first snapshot establishes the baseline. Only compare this user's App Store history.
        if customerInfo.appUserId == expectedAppUserId, !fromOfflineCacheFallback,
           customerInfo.appStoreSubscriptions != info.appStoreSubscriptions {
            await invalidateIntroOfferEligibility(forSession: session)
            guard canPublish() else { return false }
        }

        paymentContext.customerInfoSource = isMutation && !info.isComputedOffline ? .mutation : (isMutation ? .seed : .get)
        paymentContext.customerInfoSourceUserId = expectedAppUserId
        self.customerInfo = info

        if activeEntitlementsChanged {
            Log.customer.debug("Customer entitlements changed — invalidated remote config cache")
        }
        return true
    }

    /// Rejects stale or mismatched snapshots so concurrent responses cannot overwrite newer state.
    private func isPublishable(
        _ info: AppActorCustomerInfo,
        expectedAppUserId: String,
        isMutation: Bool = false,
        expectedMutationGeneration: UInt64? = nil,
        fromOfflineCacheFallback: Bool = false
    ) -> Bool {
        guard paymentStorage?.currentAppUserId == expectedAppUserId else {
            Log.customer.debug("Discarding stale customer info — expected \(expectedAppUserId), current \(paymentStorage?.currentAppUserId ?? "nil")")
            return false
        }
        if let expectedMutationGeneration, paymentContext.customerMutationGeneration != expectedMutationGeneration {
            Log.customer.debug("Discarding stale customer info — mutation generation changed during operation")
            return false
        }
        if customerInfo.appUserId == expectedAppUserId {
            let currentSource: AppActorCacheDiskStore.CustomerWriteSource =
                paymentContext.customerInfoSourceUserId == expectedAppUserId
                ? paymentContext.customerInfoSource
                : .seed
            let skipTimestampCheck: Bool
            if !fromOfflineCacheFallback && customerInfo.isComputedOffline && !info.isComputedOffline {
                skipTimestampCheck = true
            } else {
                skipTimestampCheck = isMutation
                    && currentSource == .get
                    && (expectedMutationGeneration == nil || expectedMutationGeneration == paymentContext.customerMutationGeneration)
            }
            if !skipTimestampCheck, Self.isSnapshot(info, olderThan: customerInfo) {
                Log.customer.debug("Discarding out-of-order customer info — incoming snapshot older than current published snapshot")
                return false
            }
        }
        return true
    }

    /// Compare server dates when both responses supply one. Otherwise use the local
    /// construction dates, keeping server and device clocks separate for legacy responses.
    nonisolated static func isSnapshot(_ incoming: AppActorCustomerInfo, olderThan current: AppActorCustomerInfo) -> Bool {
        if let incomingRequest = incoming.requestDateParsed,
           let currentRequest = current.requestDateParsed {
            return incomingRequest < currentRequest
        }
        return incoming.snapshotDate < current.snapshotDate
    }
}

private extension AppActorCustomerInfo {
    var appStoreSubscriptions: [String: AppActorSubscriptionInfo] {
        subscriptions.filter { $0.value.store == .appStore }
    }
}

// MARK: - Payment State Accessors (delegating to PaymentContext)

extension AppActor {
    var customerManager: AppActorCustomerManager? {
        get { paymentContext.customerManager }
        set { paymentContext.customerManager = newValue }
    }
}
