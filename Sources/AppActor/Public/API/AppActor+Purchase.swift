import Foundation
import StoreKit

// MARK: - Payment Purchase Public API

extension AppActor {
    func makePaymentProcessor(
        store: AppActorPaymentQueueStoreProtocol, client: AppActorPaymentClientProtocol
    ) -> AppActorPaymentProcessor {
        let session = sessionGeneration
        // The watcher can win the race with purchase(). Gate the shared POST path.
        // Attach receipt callbacks at init so immediate logIn/getCustomerInfo cannot drain
        // queued receipts before handlers are wired.
        return AppActorPaymentProcessor(
            store: store,
            client: client,
            beforeReceipt: { [weak self] user in
                guard let self, await self.isSessionCurrent(session) else { return }
                await self.prepareReceipt(appUserId: user)
            },
            onCustomerInfoUpdated: makeReceiptCustomerInfoUpdateHandler(session: session),
            onRevokedTransaction: makeRevokedTransactionHandler(session: session)
        )
    }

    func prepareReceipt(appUserId: String, timeout: Duration = .milliseconds(2500)) async {
        let manager = customerAttributesManager
        let currentUser = paymentStorage?.currentAppUserId == appUserId
        // Claim the pending profile before scheduling the flush. A later identify ACK
        // must neither clear this receipt's fields nor arm another receipt replay.
        if currentUser { paymentContext.receiptPreparationGeneration &+= 1 }
        let profile = currentUser ? profileContextSyncTask : nil
        let asa = asaTask
        // A task group would wait for an uncooperative network call even after cancellation.
        // End only this wait on timeout. Shared attribution and flush tasks can still finish.
        let (completion, signal) = AsyncStream<Void>.makeStream()
        // Queue admission is not a PG commit. Use already collected fields before the first
        // receipt, without a second StoreKit lookup. A failed enqueue remains eligible for retry.
        if currentUser, let launch = paymentContext.queuedLaunchReceipt, launch.userID == appUserId {
            do {
                try manager.requeueLaunchFields(appUserId: appUserId, keys: launch.keys)
                paymentContext.queuedLaunchReceipt = nil
            } catch {
                Log.customer.warn("Could not queue launch profile before receipt, will retry")
            }
        }
        let work = Task {
            try? await manager.flush(appUserId: appUserId)
            await profile?.value
            await asa?.value
            // A setter may have started during attribution. Join it under the same deadline.
            if !Task.isCancelled, manager.pendingBucket(appUserId: appUserId) != nil {
                try? await manager.flush(appUserId: appUserId)
            }
            signal.finish()
        }
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            signal.finish()
        }
        for await _ in completion {}
        deadline.cancel()
        work.cancel()
    }

    @inline(__always)
    func attachAppAccountToken(
        to options: Set<Product.PurchaseOption>,
        storage: AppActorPaymentStorage
    ) -> (options: Set<Product.PurchaseOption>, token: UUID) {
        let token = storage.ensureAppAccountToken()
        var nextOptions = options
        nextOptions.insert(.appAccountToken(token))
        return (nextOptions, token)
    }

    /// Purchases a StoreKit `Product` directly.
    ///
    /// - Parameter product: A StoreKit 2 `Product`.
    /// - Returns: The purchase result.
    /// - Throws: `AppActorError` if payment is not configured.
    public func purchase(product: Product) async throws -> AppActorPurchaseResult {
        let capturedBuyer = try captureBuyerIdentity()
        return try await executePaymentPurchase(product: product, expectedBuyer: capturedBuyer)
    }

    /// Purchases a product from a `PurchaseIntent` (promoted IAP or win-back offer).
    ///
    /// **Payment mode only.** If the intent contains a win-back offer (iOS 18+),
    /// it is automatically applied as a `.winBackOffer` purchase option.
    ///
    /// - Parameter intent: The `PurchaseIntent` received from `PurchaseIntent.intents`
    ///   or the `onPurchaseIntent` callback.
    /// - Returns: The purchase result.
    /// - Throws: `AppActorError` if payment is not configured.
    @available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *)
    public func purchase(intent: PurchaseIntent) async throws -> AppActorPurchaseResult {
        let capturedBuyer = try captureBuyerIdentity()
        var options: Set<Product.PurchaseOption> = []

        if #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) {
            if let offer = intent.offer, offer.type == .winBack {
                options.insert(.winBackOffer(offer))
            }
        }

        return try await executePaymentPurchase(
            product: intent.product,
            options: options,
            expectedBuyer: capturedBuyer
        )
    }

    /// Callback invoked when the receipt pipeline processes an event.
    ///
    /// Each event includes the `productId` and `appUserId` for diagnostics.
    ///
    /// ```swift
    /// AppActor.shared.onReceiptPipelineEvent = { detail in
    ///     switch detail.event {
    ///     case .postedOk(let txId):
    ///         logger.info("Receipt posted: \(txId) (product: \(detail.productId))")
    ///     case .deadLettered(let txId, let attempts, _):
    ///         logger.error("Dead-lettered: \(txId) after \(attempts) attempts")
    ///     default: break
    ///     }
    /// }
    /// ```
    public var onReceiptPipelineEvent: (@Sendable (AppActorReceiptPipelineEventDetail) -> Void)? {
        get { paymentContext.pipelineEventHandler }
        set {
            paymentContext.pipelineEventHandler = newValue
            if let processor = paymentProcessor {
                Task { await processor.setPipelineEventHandler(newValue) }
            }
        }
    }

    // MARK: - Internal Purchase Flow

    /// Core purchase execution: SK2 purchase → verify → enqueue receipt → post to server.
    ///
    /// Only one purchase may be in-flight at a time. Concurrent calls throw
    /// `AppActorError.purchaseAlreadyInProgress`.
    func executePaymentPurchase(
        product: Product,
        options: Set<Product.PurchaseOption> = [],
        offeringId: String? = nil,
        packageId: String? = nil,
        screenContext: AppActorScreenContext? = nil,
        expectedBuyer: CapturedBuyerIdentity? = nil
    ) async throws -> AppActorPurchaseResult {
        guard paymentLifecycle == .configured else {
            throw AppActorError.notConfigured
        }
        guard let processor = paymentProcessor,
              let storage = paymentStorage else {
            throw AppActorError.notConfigured
        }
        if let expectedBuyer {
            try verifyCapturedBuyerIdentity(expectedBuyer)
        }

        // Single-flight guard: only one purchase at a time
        guard !isPurchaseInProgress else {
            throw AppActorError.purchaseAlreadyInProgress
        }
        isPurchaseInProgress = true
        let session = expectedBuyer?.sessionGeneration ?? sessionGeneration
        defer {
            if isSessionCurrent(session) {
                isPurchaseInProgress = false
            }
        }

        // Attach appAccountToken so Apple embeds it in the transaction JWS.
        // This binds the transaction to the current user for server-side reconciliation.
        let purchaseIdentity = attachAppAccountToken(to: options, storage: storage)
        let options = purchaseIdentity.options
        let purchaseAppUserId = expectedBuyer?.appUserId ?? storage.ensureAppUserId()
        let clientPurchaseContext = AppActorClientPurchaseContext.purchaseAttempt(
            screenContext: screenContext
        )
        var handledForegroundTransactionId: String?
        var preserveForegroundContextForPending = false
        Log.receipts.debug("Purchase with appAccountToken: \(String(purchaseIdentity.token.uuidString.lowercased().prefix(8)))…")

        let foregroundPurchase = await AppActorForegroundPurchaseScope.begin(
            watcher: transactionWatcher,
            productId: product.id,
            appUserId: purchaseAppUserId,
            appAccountToken: purchaseIdentity.token,
            clientPurchaseContext: clientPurchaseContext
        )

        func endForegroundPurchase() async {
            await foregroundPurchase.end(
                handledTransactionId: handledForegroundTransactionId,
                preserveContextForPending: preserveForegroundContextForPending
            )
        }

        // Execute the StoreKit purchase
        let result: Product.PurchaseResult
        let purchaseResult: AppActorPurchaseResult
        do {
            result = try await product.purchase(options: options)
        } catch {
            if let skError = error as? StoreKitError, case .userCancelled = skError {
                await endForegroundPurchase()
                return .cancelled
            }
            await endForegroundPurchase()
            throw AppActorError.fromPurchaseError(error)
        }

        do {
            switch result {
            case .success(let verificationResult):
                switch verificationResult {
                case .verified(let transaction):
                    handledForegroundTransactionId = String(transaction.id)
                    await invalidateIntroOfferEligibility(forSession: session)
                    let appTransaction = await storeKitSilentSyncFetcher?.appTransaction()

                    let jws = verificationResult.jwsRepresentation
                    let jwsPayload = AppActorASATransactionSupport.decodeJWSPayload(jws)

                    let item = AppActorPaymentProcessor.makePaymentQueueItem(
                        from: transaction,
                        jws: jws,
                        source: .purchase,
                        appUserId: purchaseAppUserId,
                        jwsPayload: jwsPayload,
                        signedAppTransactionInfo: appTransaction?.jwsRepresentation,
                        offeringId: offeringId,
                        packageId: packageId,
                        screenContext: screenContext,
                        clientPurchaseContext: clientPurchaseContext,
                        integrationInstallId: currentIntegrationInstallId()
                    )

                    let postResult = await processor.enqueueAndAwait(
                        item: item,
                        transaction: transaction
                    )
                    guard isSessionCurrent(session), paymentProcessor === processor else {
                        throw AppActorError.notConfigured
                    }

                    switch postResult {
                    case .success(let customerInfo):
                        guard let customerInfo else {
                            throw AppActorError.clientError(
                                kind: .receiptPostFailed,
                                code: "NO_CUSTOMER_INFO",
                                message: "Server returned ok but no customer info"
                            )
                        }
                        if !(await processor.hasCustomerInfoUpdateHandler) {
                            await commitReceiptCustomerInfo(customerInfo, appUserId: purchaseAppUserId, session: session)
                        }
                        let resolvedInfo = (paymentStorage?.currentAppUserId == purchaseAppUserId && self.customerInfo.appUserId == purchaseAppUserId)
                            ? self.customerInfo
                            : customerInfo
                        purchaseResult = .success(
                            customerInfo: resolvedInfo,
                            purchaseInfo: purchaseInfo(for: transaction)
                        )
                    case .alreadyPosted:
                        // Another code path already finished the POST and we no longer
                        // have an in-memory terminal result for this key. Re-fetch the
                        // latest customer snapshot without coalescing onto a pre-purchase GET.
                        // Fall back to cached customerInfo if the network call fails.
                        await customerManager?.recordMutation(appUserId: purchaseAppUserId)
                        let info = (try? await getCustomerInfo()) ?? self.customerInfo
                        guard isSessionCurrent(session), paymentProcessor === processor else {
                            throw AppActorError.notConfigured
                        }
                        paymentContext.customerMutationGeneration &+= 1
                        await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: purchaseAppUserId, isMutation: true)
                        purchaseResult = .success(
                            customerInfo: info,
                            purchaseInfo: purchaseInfo(for: transaction)
                        )
                    case .permanentlyRejected(let errorCode, let message, let requestId):
                        throw AppActorError.clientError(
                            kind: .receiptPostFailed,
                            code: errorCode,
                            message: message ?? "Server permanently rejected the receipt",
                            requestId: requestId
                        )
                    case .queued:
                        // Server didn't confirm in time — surface `.queued` instead of `.success`
                        // so callers never treat an unconfirmed/queued transaction as server-confirmed.
                        await customerManager?.recordMutation(appUserId: purchaseAppUserId)
                        let isConsumable = transaction.productType == .consumable
                        let isEligible = AppActorStoreKitEntitlementChecker.isTransactionEligible(
                            revocationDate: transaction.revocationDate,
                            isUpgraded: transaction.isUpgraded,
                            expirationDate: transaction.expirationDate,
                            transactionAppAccountToken: transaction.appAccountToken,
                            expectedAppAccountToken: purchaseIdentity.token,
                            previousTokens: storage.previousTokens(for: purchaseIdentity.token)
                        )
                        let offlineInfo: AppActorCustomerInfo? = if !isConsumable,
                            let derived = await queuedPurchaseOfflineCustomerInfo(
                                appUserId: purchaseAppUserId,
                                queuedTransaction: isEligible ? AppActorOfflineStoreKitEntitlement(transaction: transaction) : nil
                            ) {
                            derived
                        } else {
                            nil
                        }
                        guard isSessionCurrent(session), paymentProcessor === processor else {
                            throw AppActorError.notConfigured
                        }
                        if let offlineInfo {
                            paymentContext.customerMutationGeneration &+= 1
                            await setCustomerInfoIfIdentityMatches(offlineInfo, expectedAppUserId: purchaseAppUserId, isMutation: true)
                        }
                        purchaseResult = .queued(
                            customerInfo: offlineInfo,
                            purchaseInfo: purchaseInfo(for: transaction)
                        )
                    }

                case .unverified(_, let error):
                    Log.receipts.error("Purchase verification failed: \(error.localizedDescription)")
                    throw AppActorError.clientError(
                        kind: .receiptPostFailed,
                        code: "VERIFICATION_FAILED",
                        message: "Transaction verification failed: \(error.localizedDescription)",
                        underlying: error
                    )
                }

            case .userCancelled:
                purchaseResult = .cancelled

            case .pending:
                preserveForegroundContextForPending = true
                paymentContext.pendingProductCounts[product.id, default: 0] += 1
                Log.receipts.debug("Purchase deferred (pending): \(product.id)")
                purchaseResult = .pending

            @unknown default:
                Log.receipts.warn("Unknown PurchaseResult case for product \(product.id) — treating as pending")
                purchaseResult = .pending
            }
        } catch {
            await endForegroundPurchase()
            throw error
        }
        await endForegroundPurchase()
        return purchaseResult
    }

    private func purchaseInfo(for transaction: Transaction) -> AppActorPurchaseInfo {
        AppActorPurchaseInfo(
            store: .appStore,
            productId: transaction.productID,
            transactionId: String(transaction.id),
            originalTransactionId: String(transaction.originalID),
            purchaseDate: transaction.purchaseDate,
            isSandbox: isSandbox(transaction),
            quantity: transaction.purchasedQuantity
        )
    }

    private func isSandbox(_ transaction: Transaction) -> Bool {
        AppActorASATransactionSupport.resolveEnvironment(
            for: transaction,
            jwsPayload: nil
        ) == .sandbox
    }

    func queuedPurchaseOfflineCustomerInfo(
        appUserId: String,
        queuedTransaction: AppActorOfflineStoreKitEntitlement? = nil
    ) async -> AppActorCustomerInfo? {
        guard let manager = customerManager else { return nil }
        let snapshot = await manager.offlineStoreKitSnapshot(
            appUserId: appUserId,
            offeringsManager: offeringsManager,
            extraTransactions: queuedTransaction.map { [$0] } ?? []
        )
        guard customerManager === manager else { return nil }
        guard let offlineInfo = await offlineCustomerInfoIfIdentityMatches(
            expectedAppUserId: appUserId,
            offlineKeys: snapshot.offlineEntitlementKeys,
            storeKitSnapshot: snapshot
        ) else {
            return nil
        }
        Log.receipts.info("Purchase queued — offline entitlements: \(offlineInfo.activeEntitlementKeys)")
        guard customerInfo.appUserId == appUserId else {
            return offlineInfo
        }
        var mergedEntitlements = customerInfo.entitlements
        for (key, entitlement) in offlineInfo.entitlements {
            if let existing = mergedEntitlements[key], existing.isActive {
                if existing.store != nil && existing.store != .appStore {
                    continue
                }
                if entitlement.productID == nil && entitlement.expirationDate == nil {
                    continue
                }
                let existingIsLifetime = existing.periodType == .lifetime
                    || (existing.expirationDate == nil && existing.subscriptionStatus == nil && existing.productID != nil)
                if existingIsLifetime && entitlement.expirationDate != nil {
                    continue
                }
                if entitlement.expirationDate == nil,
                   existing.expirationDate != nil,
                   entitlement.periodType != .lifetime {
                    continue
                }
                if let incomingExpiration = entitlement.expirationDate,
                   let existingExpiration = existing.expirationDate,
                   incomingExpiration <= existingExpiration,
                   entitlement.productID == existing.productID {
                    continue
                }
            }
            mergedEntitlements[key] = entitlement
        }
        let mergedNonSubscriptions = offlineInfo.nonSubscriptions.isEmpty
            ? customerInfo.nonSubscriptions
            : customerInfo.nonSubscriptions.merging(offlineInfo.nonSubscriptions) { _, new in new }
        return AppActorCustomerInfo(
            entitlements: mergedEntitlements,
            subscriptions: customerInfo.subscriptions,
            nonSubscriptions: mergedNonSubscriptions,
            consumableBalances: customerInfo.consumableBalances,
            tokenBalance: customerInfo.tokenBalance,
            snapshotDate: offlineInfo.snapshotDate,
            appUserId: offlineInfo.appUserId,
            requestId: customerInfo.requestId,
            requestDate: customerInfo.requestDate,
            firstSeen: customerInfo.firstSeen,
            lastSeen: customerInfo.lastSeen,
            managementUrl: customerInfo.managementUrl,
            duplicateSubscriptionStores: customerInfo.duplicateSubscriptionStores,
            isComputedOffline: true,
            verification: .verifiedOnDevice,
            productEntitlements: customerInfo.productEntitlements
        )
    }
}

// MARK: - Payment State Accessors (delegating to PaymentContext)

extension AppActor {
    var paymentProcessor: AppActorPaymentProcessor? {
        get { paymentContext.paymentProcessor }
        set {
            paymentContext.paymentProcessor = newValue
            // Wire up pipeline event handler if already set
            if let handler = paymentContext.pipelineEventHandler, let processor = newValue {
                Task { await processor.setPipelineEventHandler(handler) }
            }
        }
    }

    var paymentQueueStore: AppActorPaymentQueueStoreProtocol? {
        get { paymentContext.paymentQueueStore }
        set { paymentContext.paymentQueueStore = newValue }
    }

    var transactionWatcher: AppActorTransactionWatcher? {
        get { paymentContext.transactionWatcher }
        set { paymentContext.transactionWatcher = newValue }
    }

    var isPurchaseInProgress: Bool {
        get { paymentContext.isPurchaseInProgress }
        set { paymentContext.isPurchaseInProgress = newValue }
    }

    var isBootstrapComplete: Bool {
        get { paymentContext.isBootstrapComplete }
        set {
            paymentContext.isBootstrapComplete = newValue
            AppActorPaymentContext._isBootstrapComplete = newValue
        }
    }

    var purchaseIntentWatcher: Any? {
        get { paymentContext.purchaseIntentWatcher }
        set { paymentContext.purchaseIntentWatcher = newValue }
    }

    var pendingPurchaseIntents: [Any] {
        get { paymentContext.pendingPurchaseIntents }
        set { paymentContext.pendingPurchaseIntents = newValue }
    }
}

// MARK: - StoreKit Error Mapping

extension AppActorError {

    /// An error from loading products from StoreKit, whose `Product.products(for:)` throws
    /// `StoreKitError` for system errors: a network failure stays transient.
    static func fromProductLookupError(_ error: Error) -> AppActorError {
        if case .networkError(let urlError)? = error as? StoreKitError {
            return .networkError(urlError)
        }
        if let urlError = error as? URLError {
            return .networkError(urlError)
        }
        return .clientError(
            kind: .storeKitProductsMissing,
            code: "STOREKIT_PRODUCTS_UNAVAILABLE",
            message: "StoreKit could not load the products: \(error.localizedDescription)",
            underlying: error
        )
    }

    /// Maps any purchase-time error (StoreKit or generic) to a specific `AppActorError`.
    static func fromPurchaseError(_ error: Error) -> AppActorError {
        // iOS 16.4+ purchase-specific errors
        if #available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *) {
            if let purchaseError = error as? Product.PurchaseError {
                switch purchaseError {
                case .invalidOfferIdentifier:
                    return .clientError(
                        kind: .invalidOffer,
                        code: "INVALID_OFFER_IDENTIFIER",
                        message: "The offer identifier is invalid",
                        underlying: purchaseError
                    )
                case .invalidOfferPrice:
                    return .clientError(
                        kind: .invalidOffer,
                        code: "INVALID_OFFER_PRICE",
                        message: "The offer price is invalid",
                        underlying: purchaseError
                    )
                case .invalidOfferSignature:
                    return .clientError(
                        kind: .invalidOffer,
                        code: "INVALID_OFFER_SIGNATURE",
                        message: "The offer signature is invalid",
                        underlying: purchaseError
                    )
                case .missingOfferParameters:
                    return .clientError(
                        kind: .invalidOffer,
                        code: "MISSING_OFFER_PARAMETERS",
                        message: "Required offer parameters are missing",
                        underlying: purchaseError
                    )
                case .ineligibleForOffer:
                    return .clientError(
                        kind: .purchaseIneligible,
                        code: "INELIGIBLE_FOR_OFFER",
                        message: "The user is not eligible for this offer",
                        underlying: purchaseError
                    )
                default:
                    break
                }
            }
        }

        if let skError = error as? StoreKitError {
            switch skError {
            case .networkError(let urlError):
                return .networkError(urlError)
            case .notAvailableInStorefront:
                return .clientError(
                    kind: .productNotAvailableInStorefront,
                    code: "NOT_AVAILABLE_IN_STOREFRONT",
                    message: "Product is not available in the current storefront",
                    underlying: skError
                )
            case .systemError(let systemError):
                return .clientError(
                    kind: .purchaseFailed,
                    code: "STOREKIT_SYSTEM_ERROR",
                    message: "StoreKit system error: \(systemError.localizedDescription)",
                    underlying: systemError
                )
            default:
                break
            }
        }
        return .clientError(
            kind: .purchaseFailed,
            code: "PURCHASE_FAILED",
            message: "Purchase failed: \(error.localizedDescription)",
            underlying: error
        )
    }
}
