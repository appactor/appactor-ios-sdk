import Foundation

extension AppActor {
    /// Drains the local receipt queue and refreshes customer info from the server.
    ///
    /// Intentionally separate from quiet StoreKit 2 sync.
    ///
    /// - Throws: ``AppActorError`` if payment mode is not configured.
    /// - Returns: The latest customer info from the server.
    @discardableResult
    @_spi(AppActorPlugin) public func drainReceiptQueueAndRefreshCustomer() async throws -> AppActorCustomerInfo {
        guard paymentLifecycle == .configured else {
            throw AppActorError.notConfigured
        }
        guard let processor = paymentProcessor else {
            throw AppActorError.notConfigured
        }
        await processor.drainAll()
        return try await getCustomerInfo()
    }

    /// Quietly syncs StoreKit 2 purchases to the backend.
    ///
    /// Tries one verified transaction first, then falls back to an AppTransaction post
    /// before finally using sufficient cached customer info or fetching customer info from the server.
    ///
    /// It does not scan `Transaction.currentEntitlements` and it does not call
    /// `AppStore.sync()`. For a user-initiated restore flow, use ``restorePurchases()``.
    ///
    /// - Throws: ``AppActorError`` if payment mode is not configured or the server
    ///   rejects the quiet sync attempt.
    /// - Returns: The latest customer info from the server.
    @discardableResult
    public func syncPurchases() async throws -> AppActorCustomerInfo {
        guard paymentLifecycle == .configured else {
            throw AppActorError.notConfigured
        }
        guard let client = paymentClient,
              let storage = paymentStorage,
              let customerManager = customerManager,
              let silentSyncFetcher = storeKitSilentSyncFetcher else {
            throw AppActorError.notConfigured
        }

        let appUserId = storage.ensureAppUserId()
        let session = sessionGeneration
        let identity = IdentityTransition(self)
        try identity.check(appUserId: appUserId)
        async let firstVerifiedTransaction = silentSyncFetcher.firstVerifiedTransaction()
        async let silentAppTransaction = silentSyncFetcher.appTransaction()
        let expectedToken = storage.appAccountToken
        let unledgeredRevoked = await unledgeredRevokedTransactions(
            appUserId: appUserId,
            expectedAppAccountToken: expectedToken,
            previousTokens: storage.previousTokens(for: expectedToken),
            fetcher: silentSyncFetcher,
            processor: paymentProcessor
        )

        let first = await firstVerifiedTransaction
        let appTransaction = await silentAppTransaction
        try identity.check(appUserId: appUserId)

        if !unledgeredRevoked.isEmpty {
            var seenIds = Set<String>()
            var syncItems: [AppActorRestoreTransactionItem] = []
            if let first, seenIds.insert(first.transactionId).inserted {
                syncItems.append(
                    AppActorRestoreTransactionItem(
                        transactionId: first.transactionId,
                        jwsRepresentation: first.jwsRepresentation
                    )
                )
            }
            for revoked in unledgeredRevoked where seenIds.insert(revoked.transactionId).inserted {
                syncItems.append(
                    AppActorRestoreTransactionItem(
                        transactionId: revoked.transactionId,
                        jwsRepresentation: revoked.jwsRepresentation
                    )
                )
            }
            let context = AppActorClientPurchaseContext.foregroundSync()
            let request = AppActorRestoreRequest(
                appUserId: appUserId,
                sourceIntent: "sync",
                transactions: Array(syncItems.prefix(Self.restoreBulkTransactionLimit)),
                signedAppTransactionInfo: appTransaction?.jwsRepresentation,
                clientPurchaseAttemptStartedAt: context.clientPurchaseAttemptStartedAtString,
                clientObservedAt: context.clientObservedAtString,
                clientDeliverySource: context.clientDeliverySource.rawValue,
                clientPurchaseAttemptId: context.clientPurchaseAttemptId,
                sdkOriginated: context.sdkOriginated,
                sdkVersion: context.sdkVersion
            )
            await prepareReceipt(appUserId: appUserId)
            try identity.check(appUserId: appUserId)
            let startMutationGen = paymentContext.customerMutationGeneration
            let startDiskEpoch = await customerManager.mutationGeneration(for: appUserId)
            try identity.check(appUserId: appUserId)
            let result = try await client.postRestore(request)
            try identity.check(appUserId: appUserId)
            let settledRevoked = unledgeredRevoked.filter { result.recordedTransactionIds.contains($0.transactionId) }
            let recordedKeys = settledRevoked.map {
                AppActorPaymentQueueItem.makeLedgerKey(
                    appUserId: appUserId,
                    transactionId: $0.transactionId,
                    isRevoked: true
                )
            }
            if !recordedKeys.isEmpty {
                await paymentProcessor?.markPostedAndReconcile(keys: recordedKeys)
                pruneUnresolvedVerifiedAppleRevocations(
                    appUserId: appUserId,
                    settledTransactionIds: Set(settledRevoked.map(\.transactionId))
                )
            }
            try identity.check(appUserId: appUserId)
            if paymentContext.customerMutationGeneration != startMutationGen {
                let reconciled = try await reconcileAfterConcurrentMutation(
                    appUserId: appUserId,
                    customerManager: customerManager,
                    identity: identity
                )
                if result.transferred || result.restoredCount > 0 || !result.recordedTransactionIds.isEmpty {
                    await invalidateIntroOfferEligibility(forSession: session)
                }
                return reconciled
            }
            let verification = AppActorVerificationResult.from(signatureVerified: result.signatureVerified)
            let info = result.customerInfo.withVerification(verification)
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
            if result.transferred || result.restoredCount > 0 || !result.recordedTransactionIds.isEmpty {
                await invalidateIntroOfferEligibility(forSession: session)
            }
            return info
        }

        let request: AppActorReceiptPostRequest?
        if let first {
            request = makeSilentSyncRequest(from: first, appUserId: appUserId, appTransaction: appTransaction)
        } else if let appTransaction {
            request = makeSilentSyncAppTransactionRequest(appTransaction: appTransaction, appUserId: appUserId)
        } else {
            request = nil
        }
        if let request {
            await prepareReceipt(appUserId: appUserId)
            try identity.check(appUserId: appUserId)
            let startMutationGen = paymentContext.customerMutationGeneration
            let startDiskEpoch = await customerManager.mutationGeneration(for: appUserId)
            try identity.check(appUserId: appUserId)
            let response = try await client.postReceipt(request)
            try identity.check(appUserId: appUserId)
            let (info, wasReconciled) = try await resolveSilentSyncCustomerInfo(
                from: response,
                appUserId: appUserId,
                customerManager: customerManager,
                startMutationGen: startMutationGen,
                startDiskEpoch: startDiskEpoch,
                identity: identity
            )
            try identity.check(appUserId: appUserId)
            if !wasReconciled {
                paymentContext.customerMutationGeneration &+= 1
                await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId, isMutation: true)
            }
            await invalidateIntroOfferEligibility(forSession: session)
            return info
        }

        if let cachedInfo = await customerManager.cachedInfo(appUserId: appUserId),
           shouldReturnCachedCustomerInfoForQuietSync(cachedInfo, expectedAppUserId: appUserId) {
            Log.customer.debug("Quiet sync: returning cached customer info after store sync candidates were exhausted")
            try identity.check(appUserId: appUserId)
            await setCustomerInfoIfIdentityMatches(cachedInfo, expectedAppUserId: appUserId)
            return cachedInfo
        }

        try identity.check(appUserId: appUserId)
        let info = try await customerManager.getCustomerInfo(appUserId: appUserId)
        try identity.check(appUserId: appUserId)
        await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId)
        return info
    }

    private func makeSilentSyncRequest(
        from transaction: AppActorSilentSyncTransaction,
        appUserId: String,
        appTransaction: AppActorSilentSyncAppTransaction?
    ) -> AppActorReceiptPostRequest {
        let context = AppActorClientPurchaseContext.foregroundSync()
        return AppActorReceiptPostRequest(
            appUserId: appUserId,
            appId: transaction.bundleId,
            environment: transaction.environment,
            bundleId: transaction.bundleId,
            storefront: transaction.storefront,
            sourceIntent: "sync",
            signedTransactionInfo: transaction.jwsRepresentation,
            signedAppTransactionInfo: appTransaction?.jwsRepresentation,
            transactionId: transaction.transactionId,
            productId: transaction.productId,
            idempotencyKey: AppActorPaymentQueueItem.makeKey(transactionId: transaction.transactionId),
            originalTransactionId: transaction.originalTransactionId,
            offeringId: nil,
            packageId: nil,
            screenContext: nil,
            clientPurchaseAttemptStartedAt: context.clientPurchaseAttemptStartedAtString,
            clientObservedAt: context.clientObservedAtString,
            clientDeliverySource: context.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: context.clientPurchaseAttemptId,
            sdkOriginated: context.sdkOriginated,
            sdkVersion: context.sdkVersion,
            integrationInstallId: currentIntegrationInstallId()
        )
    }

    private func makeSilentSyncAppTransactionRequest(
        appTransaction: AppActorSilentSyncAppTransaction,
        appUserId: String
    ) -> AppActorReceiptPostRequest {
        let context = AppActorClientPurchaseContext.foregroundSync()
        return AppActorReceiptPostRequest(
            appUserId: appUserId,
            appId: appTransaction.bundleId,
            environment: appTransaction.environment,
            bundleId: appTransaction.bundleId,
            storefront: nil,
            sourceIntent: "sync",
            signedTransactionInfo: nil,
            signedAppTransactionInfo: appTransaction.jwsRepresentation,
            transactionId: nil,
            productId: nil,
            idempotencyKey: nil,
            originalTransactionId: nil,
            offeringId: nil,
            packageId: nil,
            screenContext: nil,
            clientPurchaseAttemptStartedAt: context.clientPurchaseAttemptStartedAtString,
            clientObservedAt: context.clientObservedAtString,
            clientDeliverySource: context.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: context.clientPurchaseAttemptId,
            sdkOriginated: context.sdkOriginated,
            sdkVersion: context.sdkVersion,
            integrationInstallId: currentIntegrationInstallId()
        )
    }

    private func shouldReturnCachedCustomerInfoForQuietSync(
        _ info: AppActorCustomerInfo,
        expectedAppUserId: String
    ) -> Bool {
        guard info.appUserId == expectedAppUserId, !info.isComputedOffline else {
            return false
        }

        if info.requestDate != nil || info.requestId != nil || info.firstSeen != nil || info.lastSeen != nil || info.managementUrl != nil {
            return true
        }

        if !info.activeEntitlements.isEmpty || !info.subscriptions.isEmpty || !info.nonSubscriptions.isEmpty || info.tokenBalance != nil {
            return true
        }

        return false
    }

    func reconcileAfterConcurrentMutation(
        appUserId: String,
        customerManager: AppActorCustomerManager,
        identity: IdentityTransition
    ) async throws -> AppActorCustomerInfo {
        let preFetchMutationGen = paymentContext.customerMutationGeneration
        let reconciled = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
        try identity.check(appUserId: appUserId)
        let afterRevocations = await applyingUnresolvedVerifiedAppleRevocationsIfNeeded(
            to: reconciled,
            appUserId: appUserId
        )
        try identity.check(appUserId: appUserId)
        let resolved = await preservingQueuedOfflineEntitlementsIfPending(
            over: afterRevocations.info,
            appUserId: appUserId
        )
        try identity.check(appUserId: appUserId)
        if paymentContext.customerMutationGeneration != preFetchMutationGen && customerInfo.appUserId == appUserId {
            return customerInfo
        }
        if afterRevocations.appliedRevocation || resolved.preservedQueued {
            await invalidateCustomerInfoCache(appUserId: appUserId)
            try identity.check(appUserId: appUserId)
            if paymentContext.customerMutationGeneration != preFetchMutationGen && customerInfo.appUserId == appUserId {
                return customerInfo
            }
        }
        let accepted = await setCustomerInfoIfIdentityMatches(
            resolved.info,
            expectedAppUserId: appUserId,
            isMutation: false,
            expectedMutationGeneration: preFetchMutationGen,
            fromOfflineCacheFallback: false
        )
        try identity.check(appUserId: appUserId)
        return accepted ? resolved.info : (customerInfo.appUserId == appUserId ? customerInfo : resolved.info)
    }

    private func resolveSilentSyncCustomerInfo(
        from response: AppActorReceiptPostResponse,
        appUserId: String,
        customerManager: AppActorCustomerManager,
        startMutationGen: UInt64,
        startDiskEpoch: UInt64,
        identity: IdentityTransition
    ) async throws -> (info: AppActorCustomerInfo, wasReconciled: Bool) {
        let verification = AppActorVerificationResult.from(signatureVerified: response.signatureVerified)
        switch response.status {
        case "ok":
            if paymentContext.customerMutationGeneration != startMutationGen {
                let reconciled = try await reconcileAfterConcurrentMutation(
                    appUserId: appUserId,
                    customerManager: customerManager,
                    identity: identity
                )
                return (info: reconciled, wasReconciled: true)
            }
            if let customer = response.customer {
                let info = AppActorCustomerInfo(dto: customer, appUserId: appUserId, requestDate: response.requestDate,
                                                requestId: response.requestId)
                    .withVerification(verification)
                await customerManager.seedCacheFromMutation(
                    info: info,
                    eTag: nil,
                    appUserId: appUserId,
                    verified: response.signatureVerified,
                    expectedBaseEpoch: startDiskEpoch
                )
                return (info: info, wasReconciled: false)
            }

            await customerManager.recordMutation(appUserId: appUserId)
            let info = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
            return (info: info, wasReconciled: false)

        case "retryable_error":
            throw AppActorError.serverError(
                httpStatus: 503,
                code: response.error?.code ?? "QUIET_SYNC_RETRYABLE",
                message: response.error?.message ?? "Store sync temporarily failed. Retry again shortly.",
                details: nil,
                requestId: response.requestId,
                retryAfterSeconds: response.retryAfterSeconds
            )

        case "permanent_error":
            throw AppActorError.clientError(
                kind: .receiptPostFailed,
                code: response.error?.code,
                message: response.error?.message ?? "Server permanently rejected the quiet sync receipt",
                requestId: response.requestId
            )

        default:
            throw AppActorError.receiptPostFailed("Unexpected quiet sync response status: \(response.status)")
        }
    }

    func unledgeredRevokedTransactions(
        appUserId: String,
        expectedAppAccountToken: UUID? = nil,
        previousTokens: Set<UUID> = [],
        fetcher: any AppActorStoreKitSilentSyncFetcherProtocol,
        processor: AppActorPaymentProcessor?
    ) async -> [AppActorSilentSyncTransaction] {
        let candidates: [AppActorSilentSyncTransaction]
        if let expectedAppAccountToken {
            candidates = await fetcher.revokedTransactions(
                expectedAppAccountToken: expectedAppAccountToken,
                previousTokens: previousTokens
            )
        } else {
            candidates = await fetcher.revokedTransactions()
        }
        guard !candidates.isEmpty else { return [] }
        guard let processor else { return candidates }
        var filtered: [AppActorSilentSyncTransaction] = []
        for candidate in candidates {
            let ledgerKey = AppActorPaymentQueueItem.makeLedgerKey(
                appUserId: appUserId,
                transactionId: candidate.transactionId,
                isRevoked: true
            )
            if !(await processor.isPostedInLedger(key: ledgerKey)) {
                filtered.append(candidate)
            }
        }
        return filtered
    }
}
