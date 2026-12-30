import Foundation
import StoreKit

extension AppActor {
    // MARK: - Restore & Sync Purchases

    /// Restores current App Store purchases for the active user.
    /// Pass `syncWithAppStore: true` to call `AppStore.sync()` first (may prompt for Apple ID sign-in).
    /// Defaults to `false` so only locally available transactions are read.
    @discardableResult
    public func restorePurchases(syncWithAppStore: Bool = false) async throws -> AppActorCustomerInfo {
        guard paymentLifecycle == .configured else {
            throw AppActorError.notConfigured
        }
        guard let watcher = transactionWatcher,
              let processor = paymentProcessor,
              let client = paymentClient,
              let customerManager = customerManager,
              let silentSyncFetcher = storeKitSilentSyncFetcher,
              let storage = paymentStorage else {
            throw AppActorError.notConfigured
        }
        let appUserId = storage.ensureAppUserId()
        let session = sessionGeneration
        let identity = IdentityTransition(self)
        try identity.check(appUserId: appUserId)
        if syncWithAppStore {
            try await paymentContext.appStoreSync()
            try identity.check(appUserId: appUserId)
        }

        // Collect verified entitlements and any un-ledgered revoked transactions.
        async let silentAppTransaction = silentSyncFetcher.appTransaction()
        let collected = await watcher.collectCurrentEntitlements()
        let unledgeredRevoked = await unledgeredRevokedTransactions(
            appUserId: appUserId,
            fetcher: silentSyncFetcher,
            processor: processor
        )
        let restoreAppTransaction = await silentAppTransaction

        enum RestoreCandidate {
            case live(transaction: Transaction, jws: String)
            case revoked(AppActorSilentSyncTransaction)

            var transactionId: String {
                switch self {
                case .live(let transaction, _): return String(transaction.id)
                case .revoked(let tx): return tx.transactionId
                }
            }

            var jwsRepresentation: String {
                switch self {
                case .live(_, let jws): return jws
                case .revoked(let tx): return tx.jwsRepresentation
                }
            }

            var isRevoked: Bool {
                switch self {
                case .live(let transaction, _): return transaction.revocationDate != nil
                case .revoked: return true
                }
            }

            var liveEntry: (transaction: Transaction, jws: String)? {
                switch self {
                case .live(let transaction, let jws): return (transaction, jws)
                case .revoked: return nil
                }
            }

            var revokedEntry: AppActorSilentSyncTransaction? {
                switch self {
                case .live: return nil
                case .revoked(let tx): return tx
                }
            }
        }

        var seenTransactionIds = Set<String>()
        var combinedCandidates: [RestoreCandidate] = []
        for entry in collected {
            let txId = String(entry.transaction.id)
            if seenTransactionIds.insert(txId).inserted {
                combinedCandidates.append(.live(transaction: entry.transaction, jws: entry.jws))
            }
        }
        for revoked in unledgeredRevoked {
            if seenTransactionIds.insert(revoked.transactionId).inserted {
                combinedCandidates.append(.revoked(revoked))
            }
        }

        try identity.check(appUserId: appUserId)
        if !combinedCandidates.isEmpty || restoreAppTransaction != nil {
            await prepareReceipt(appUserId: appUserId)
            try identity.check(appUserId: appUserId)
        }

        func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult {
            let result = try await client.postRestore(request)
            try identity.check(appUserId: appUserId)
            return result
        }

        let startMutationGen = paymentContext.customerMutationGeneration
        let previousActiveEntitlementKeys = customerInfo.activeEntitlementKeys
        let startDiskEpoch = await customerManager.mutationGeneration(for: appUserId)
        try identity.check(appUserId: appUserId)

        // When no transactions are present, try AppTransaction fallback or refresh customer info.
        if combinedCandidates.isEmpty {
            if let restoreAppTransaction {
                let restoreContext = AppActorClientPurchaseContext.restoreFlow()
                let result = try await postRestore(
                    AppActorRestoreRequest(
                        appUserId: appUserId,
                        sourceIntent: "restore",
                        transactions: [],
                        signedAppTransactionInfo: restoreAppTransaction.jwsRepresentation,
                        clientPurchaseAttemptStartedAt: restoreContext.clientPurchaseAttemptStartedAtString,
                        clientObservedAt: restoreContext.clientObservedAtString,
                        clientDeliverySource: restoreContext.clientDeliverySource.rawValue,
                        clientPurchaseAttemptId: restoreContext.clientPurchaseAttemptId,
                        sdkOriginated: restoreContext.sdkOriginated,
                        sdkVersion: restoreContext.sdkVersion
                    )
                )
                let hasRestoreChange = result.transferred || result.restoredCount > 0 || !result.recordedTransactionIds.isEmpty
                if paymentContext.customerMutationGeneration != startMutationGen {
                    let reconciled = try await reconcileAfterConcurrentMutation(
                        appUserId: appUserId,
                        customerManager: customerManager,
                        identity: identity
                    )
                    if hasRestoreChange || !reconciled.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty {
                        await invalidateIntroOfferEligibility(forSession: session)
                    }
                    Log.sdk.info("✅ Purchases restored via AppTransaction fallback (reconciled after concurrent mutation)")
                    return reconciled
                }
                let info = try await resolveRestoreCustomerInfo(
                    from: result,
                    appUserId: appUserId,
                    hasOverflow: false,
                    customerManager: customerManager
                )
                try identity.check(appUserId: appUserId)
                await customerManager.seedCacheFromMutation(
                    info: info,
                    eTag: result.customerETag,
                    appUserId: appUserId,
                    verified: result.signatureVerified,
                    expectedBaseEpoch: startDiskEpoch
                )
                try identity.check(appUserId: appUserId)
                paymentContext.customerMutationGeneration &+= 1
                await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId, isMutation: true)
                if hasRestoreChange || !info.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty {
                    await invalidateIntroOfferEligibility(forSession: session)
                }
                Log.sdk.info("✅ Purchases restored via AppTransaction fallback")
                return info
            }
            let info = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
            try identity.check(appUserId: appUserId)
            await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId)
            if !info.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty {
                await invalidateIntroOfferEligibility(forSession: session)
            }
            Log.sdk.info("✅ Purchases restored (no transactions)")
            return info
        }

        // Exclude queued unposted attributed receipts from bulk restore so their
        // `/v1/payment/receipt` POST preserves purchase attribution across retries.
        let attributedTxIds = await processor.attributedUnpostedTransactionIds()
        let revokedCandidateIds = combinedCandidates.filter(\.isRevoked).map(\.transactionId)
        var attributedCandidates: [RestoreCandidate] = []
        var bulkEligibleCandidates: [RestoreCandidate] = []
        bulkEligibleCandidates.reserveCapacity(combinedCandidates.count)
        for candidate in combinedCandidates {
            if attributedTxIds.contains(candidate.transactionId) {
                attributedCandidates.append(candidate)
            } else {
                bulkEligibleCandidates.append(candidate)
            }
        }

        let (toSend, overflow) = Self.restoreBulkPartition(bulkEligibleCandidates)
        if !overflow.isEmpty {
            Log.sdk.warn("Restore: \(bulkEligibleCandidates.count) transactions found, sending first \(Self.restoreBulkTransactionLimit) via bulk, remaining \(overflow.count) via single-receipt pipeline")
        }
        if !attributedCandidates.isEmpty {
            Log.sdk.info("Restore: routing \(attributedCandidates.count) attributed queued receipt(s) via single-receipt pipeline to preserve screenContext")
        }
        let restoreContext = AppActorClientPurchaseContext.restoreFlow()

        let attributedIds = Set(attributedCandidates.map(\.transactionId))

        if toSend.isEmpty && !attributedCandidates.isEmpty {
            let drainSummary = try await drainAttributedCandidates(
                liveEntries: attributedCandidates.compactMap(\.liveEntry),
                attributedIds: attributedIds,
                restoreContext: restoreContext,
                watcher: watcher,
                processor: processor,
                identity: identity,
                appUserId: appUserId
            )
            try identity.check(appUserId: appUserId)
            if paymentContext.customerMutationGeneration != startMutationGen {
                let reconciled = try await reconcileAfterConcurrentMutation(
                    appUserId: appUserId,
                    customerManager: customerManager,
                    identity: identity
                )
                if drainSummary.succeededCount > 0 || !reconciled.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty {
                    await invalidateIntroOfferEligibility(forSession: session)
                }
                Log.sdk.info("✅ Purchases restored via single-receipt pipeline (attributed, reconciled after concurrent mutation)")
                return reconciled
            }
            let info = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
            try identity.check(appUserId: appUserId)
            paymentContext.customerMutationGeneration &+= 1
            await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId, isMutation: true)
            if drainSummary.succeededCount > 0 || !info.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty {
                await invalidateIntroOfferEligibility(forSession: session)
            }
            Log.sdk.info("✅ Purchases restored via single-receipt pipeline (attributed)")
            return info
        }

        let items = toSend.map { candidate in
            AppActorRestoreTransactionItem(
                transactionId: candidate.transactionId,
                jwsRepresentation: candidate.jwsRepresentation
            )
        }
        let request = AppActorRestoreRequest(
            appUserId: appUserId,
            sourceIntent: "restore",
            transactions: items,
            signedAppTransactionInfo: restoreAppTransaction?.jwsRepresentation,
            clientPurchaseAttemptStartedAt: restoreContext.clientPurchaseAttemptStartedAtString,
            clientObservedAt: restoreContext.clientObservedAtString,
            clientDeliverySource: restoreContext.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: restoreContext.clientPurchaseAttemptId,
            sdkOriginated: restoreContext.sdkOriginated,
            sdkVersion: restoreContext.sdkVersion
        )

        do {
            // Submit bulk restore request.
            let result = try await postRestore(request)

            // Finish only transactions confirmed as recorded by the server.
            let recorded = toSend.filter { result.recordedTransactionIds.contains($0.transactionId) }
            var didRestoreOrTransfer = result.transferred || result.restoredCount > 0 || !recorded.isEmpty
            var didInvalidateEligibility = false
            if didRestoreOrTransfer {
                await invalidateIntroOfferEligibility(forSession: session)
                didInvalidateEligibility = true
                try identity.check(appUserId: appUserId)
            }
            if recorded.count < toSend.count {
                Log.sdk.warn("Restore: server did not record \(toSend.count - recorded.count) of \(toSend.count) transaction(s); leaving them unfinished")
            }
            for candidate in recorded {
                if let live = candidate.liveEntry {
                    await live.transaction.finish()
                }
            }

            // Record bulk-restored transactions in the posted ledger and reconcile queued items.
            let keysToMark = recorded.map {
                AppActorPaymentQueueItem.makeLedgerKey(
                    appUserId: appUserId,
                    transactionId: $0.transactionId,
                    isRevoked: $0.isRevoked
                )
            }
            await processor.markPostedAndReconcile(keys: keysToMark)
            let settledRevokedIds = Set(recorded.filter(\.isRevoked).map(\.transactionId))
            pruneUnresolvedVerifiedAppleRevocations(appUserId: appUserId, settledTransactionIds: settledRevokedIds)

            // Route attributed queued receipts and overflow through the single-receipt pipeline.
            let liveSingleReceiptEntries = attributedCandidates.compactMap(\.liveEntry) + overflow.compactMap(\.liveEntry)
            if !attributedCandidates.isEmpty {
                let drainSummary: AppActorQueueDrainSummary
                do {
                    drainSummary = try await drainAttributedCandidates(
                        liveEntries: liveSingleReceiptEntries,
                        attributedIds: attributedIds,
                        restoreContext: restoreContext,
                        watcher: watcher,
                        processor: processor,
                        identity: identity,
                        appUserId: appUserId
                    )
                } catch let error as AppActorError {
                    throw AttributedDrainError(underlying: error)
                }
                if drainSummary.succeededCount > 0 {
                    didRestoreOrTransfer = true
                    if !didInvalidateEligibility {
                        await invalidateIntroOfferEligibility(forSession: session)
                        didInvalidateEligibility = true
                        try identity.check(appUserId: appUserId)
                    }
                }
            } else if !liveSingleReceiptEntries.isEmpty {
                didRestoreOrTransfer = true
                if !didInvalidateEligibility {
                    await invalidateIntroOfferEligibility(forSession: session)
                    didInvalidateEligibility = true
                    try identity.check(appUserId: appUserId)
                }
                for entry in liveSingleReceiptEntries {
                    try identity.check(appUserId: appUserId)
                    await watcher.handleVerifiedTransaction(
                        entry.transaction,
                        jws: entry.jws,
                        source: .restore,
                        clientPurchaseContext: restoreContext
                    )
                }
                await processor.drainAll()
            }

            let revokedOverflow = overflow.compactMap(\.revokedEntry)
            if !revokedOverflow.isEmpty {
                var offset = 0
                while offset < revokedOverflow.count {
                    let end = min(offset + Self.restoreBulkTransactionLimit, revokedOverflow.count)
                    let chunk = Array(revokedOverflow[offset..<end])
                    let chunkRequest = AppActorRestoreRequest(
                        appUserId: appUserId,
                        sourceIntent: "restore",
                        transactions: chunk.map {
                            AppActorRestoreTransactionItem(
                                transactionId: $0.transactionId,
                                jwsRepresentation: $0.jwsRepresentation
                            )
                        },
                        signedAppTransactionInfo: restoreAppTransaction?.jwsRepresentation,
                        clientPurchaseAttemptStartedAt: restoreContext.clientPurchaseAttemptStartedAtString,
                        clientObservedAt: restoreContext.clientObservedAtString,
                        clientDeliverySource: restoreContext.clientDeliverySource.rawValue,
                        clientPurchaseAttemptId: restoreContext.clientPurchaseAttemptId,
                        sdkOriginated: restoreContext.sdkOriginated,
                        sdkVersion: restoreContext.sdkVersion
                    )
                    try identity.check(appUserId: appUserId)
                    let chunkResult = try await postRestore(chunkRequest)
                    let chunkRecorded = chunk.filter { chunkResult.recordedTransactionIds.contains($0.transactionId) }
                    let chunkKeys = chunkRecorded.map {
                        AppActorPaymentQueueItem.makeLedgerKey(
                            appUserId: appUserId,
                            transactionId: $0.transactionId,
                            isRevoked: true
                        )
                    }
                    await processor.markPostedAndReconcile(keys: chunkKeys)
                    pruneUnresolvedVerifiedAppleRevocations(
                        appUserId: appUserId,
                        settledTransactionIds: Set(chunkRecorded.map(\.transactionId))
                    )
                    if chunkResult.transferred || chunkResult.restoredCount > 0 || !chunkKeys.isEmpty {
                        didRestoreOrTransfer = true
                        if !didInvalidateEligibility {
                            await invalidateIntroOfferEligibility(forSession: session)
                            didInvalidateEligibility = true
                            try identity.check(appUserId: appUserId)
                        }
                    }
                    offset = end
                }
            }

            try identity.check(appUserId: appUserId)
            let hasOverflow = !attributedCandidates.isEmpty || !liveSingleReceiptEntries.isEmpty || !revokedOverflow.isEmpty
            if paymentContext.customerMutationGeneration != startMutationGen {
                let reconciled = try await reconcileAfterConcurrentMutation(
                    appUserId: appUserId,
                    customerManager: customerManager,
                    identity: identity
                )
                if !didInvalidateEligibility && (didRestoreOrTransfer || !reconciled.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty) {
                    await invalidateIntroOfferEligibility(forSession: session)
                }
                Log.sdk.info("✅ Purchases restored (reconciled after concurrent mutation)")
                return reconciled
            }
            // Seed customer cache for ETag reuse.
            let restoreVerification = AppActorVerificationResult.from(signatureVerified: result.signatureVerified)
            await customerManager.seedCacheFromMutation(
                info: result.customerInfo.withVerification(restoreVerification),
                eTag: result.customerETag,
                appUserId: appUserId,
                verified: result.signatureVerified,
                expectedBaseEpoch: startDiskEpoch
            )

            try identity.check(appUserId: appUserId)
            // Refresh authoritatively when overflow receipts were replayed.
            let finalInfo = try await resolveRestoreCustomerInfo(
                from: result,
                appUserId: appUserId,
                hasOverflow: hasOverflow,
                customerManager: customerManager
            )
            try identity.check(appUserId: appUserId)
            paymentContext.customerMutationGeneration &+= 1
            await setCustomerInfoIfIdentityMatches(finalInfo, expectedAppUserId: appUserId, isMutation: true)
            if !didInvalidateEligibility && (didRestoreOrTransfer || !finalInfo.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty) {
                await invalidateIntroOfferEligibility(forSession: session)
            }
            Log.sdk.info("✅ Purchases restored (bulk: \(result.restoredCount) restored, transferred=\(result.transferred))")
            return finalInfo
        } catch let drainError as AttributedDrainError {
            throw drainError.underlying
        } catch is CancellationError {
            // A logOut(), reset() or cancelled startup ended the session: not a bulk failure, and the
            // fallback's fresh fetch would write back the cache that teardown is deleting.
            throw CancellationError()
        } catch {
            try identity.check(appUserId: appUserId)
            // Fallback: Bulk failed — fall back to single-receipt pipeline
            Log.sdk.warn("Bulk restore failed (\(error.localizedDescription)), falling back to single-receipt pipeline")
            let drainObserverId = await processor.beginDrainObservation()
            let drainSummary: AppActorQueueDrainSummary
            do {
                await watcher.scanCurrentEntitlements()
                try identity.check(appUserId: appUserId)
                drainSummary = await processor.drainAllWithSummary(observerId: drainObserverId)
                try identity.check(appUserId: appUserId)
                if drainSummary.hadFailuresOrRetries || drainSummary.remainingPendingCount > 0 {
                    throw error
                }
                for transactionId in revokedCandidateIds {
                    let ledgerKey = AppActorPaymentQueueItem.makeLedgerKey(
                        appUserId: appUserId,
                        transactionId: transactionId,
                        isRevoked: true
                    )
                    if !(await processor.isPostedInLedger(key: ledgerKey)) {
                        throw error
                    }
                }
            } catch let fallbackError {
                await processor.endDrainObservation(drainObserverId)
                throw fallbackError
            }
            await customerManager.recordMutation(appUserId: appUserId)
            let info = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
            try identity.check(appUserId: appUserId)
            paymentContext.customerMutationGeneration &+= 1
            await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId, isMutation: true)
            if drainSummary.succeededCount > 0 || !info.activeEntitlementKeys.subtracting(previousActiveEntitlementKeys).isEmpty {
                await invalidateIntroOfferEligibility(forSession: session)
            }
            Log.sdk.info("✅ Purchases restored (fallback)")
            return info
        }
    }

    private struct AttributedDrainError: Error {
        let underlying: AppActorError
    }

    private func drainAttributedCandidates(
        liveEntries: [(transaction: Transaction, jws: String)],
        attributedIds: Set<String>,
        restoreContext: AppActorClientPurchaseContext,
        watcher: AppActorTransactionWatcher,
        processor: AppActorPaymentProcessor,
        identity: IdentityTransition,
        appUserId: String
    ) async throws -> AppActorQueueDrainSummary {
        let drainObserverId = await processor.beginDrainObservation()
        let drainSummary: AppActorQueueDrainSummary
        do {
            await processor.makeItemsImmediatelyClaimable(transactionIds: attributedIds)
            for entry in liveEntries {
                try identity.check(appUserId: appUserId)
                await watcher.handleVerifiedTransaction(
                    entry.transaction,
                    jws: entry.jws,
                    source: .restore,
                    clientPurchaseContext: restoreContext
                )
            }
            drainSummary = await processor.drainAllWithSummary(observerId: drainObserverId)
            try identity.check(appUserId: appUserId)
        } catch {
            await processor.endDrainObservation(drainObserverId)
            throw error
        }
        if await processor.hasUnsettledItems(transactionIds: attributedIds, appUserId: appUserId) {
            let lastError = await processor.snapshot()
                .first { item in
                    let txId = item.id.hasPrefix("apple:") ? String(item.id.dropFirst(6)) : item.id
                    return attributedIds.contains(txId) && item.lastError?.isEmpty == false
                }?.lastError
            throw AppActorError.clientError(
                kind: .receiptPostFailed,
                code: "RECEIPT_POST_FAILED",
                message: lastError ?? "Failed to post queued receipt(s) during restore"
            )
        }
        return drainSummary
    }

    func resolveRestoreCustomerInfo(
        from result: AppActorRestoreResult,
        appUserId: String,
        hasOverflow: Bool,
        customerManager: AppActorCustomerManager
    ) async throws -> AppActorCustomerInfo {
        guard hasOverflow else {
            let verification = AppActorVerificationResult.from(signatureVerified: result.signatureVerified)
            return result.customerInfo.withVerification(verification)
        }
        return try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
    }

    static func restoreBulkPartition<T>(_ entries: [T]) -> (bulk: [T], overflow: [T]) {
        let bulk = Array(entries.prefix(restoreBulkTransactionLimit))
        let overflow = entries.count > restoreBulkTransactionLimit
            ? Array(entries.suffix(from: restoreBulkTransactionLimit))
            : []
        return (bulk, overflow)
    }

}
