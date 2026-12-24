import Foundation
import StoreKit
import Combine
import Security

/// The main entry point for the AppActor SDK.
///
/// `AppActor` is a payment-only SDK singleton that is an `ObservableObject` and can
/// be used directly with SwiftUI's `@ObservedObject` or `@StateObject`.
///
/// ```swift
/// // Setup (call once in App init)
/// try await AppActor.configure(apiKey: "pk_YOUR_PUBLIC_API_KEY")
///
/// // Check entitlements
/// if AppActor.shared.customerInfo.entitlements["premium"]?.isActive == true { ... }
/// ```
@MainActor
public final class AppActor: ObservableObject {

    // MARK: - Singleton

    /// The shared AppActor instance. Only valid after `configure()`.
    ///
    /// Marked `nonisolated(unsafe)` so callers can reference `AppActor.shared`
    /// from any isolation domain without an `await`.  This is safe because
    /// `shared` is a `let` constant (immutable reference, initialised once)
    /// and all nonisolated accessors on the instance read only from
    /// module-internal static storage — never from MainActor-isolated
    /// instance state.
    public nonisolated static let shared = AppActor()

    nonisolated static let restoreBulkTransactionLimit = 100

    // MARK: - Published Properties (SwiftUI-friendly)

    /// The current customer info. Starts as `.empty`. Updated after each server sync.
    @Published public internal(set) var customerInfo: AppActorCustomerInfo = .empty {
        didSet {
            guard oldValue != customerInfo else { return }
            paymentContext.lastObservedActiveEntitlementKeys = customerInfo.activeEntitlementKeys
            onCustomerInfoChanged?(customerInfo)
        }
    }

    // MARK: - Internal Components

    /// Optional callback fired whenever `customerInfo` changes.
    /// UIKit consumers can set this instead of observing the `@Published` property.
    public var onCustomerInfoChanged: ((AppActorCustomerInfo) -> Void)?

    /// Storage for the purchase intent callback (stored as Any? to avoid @available on stored property).
    var _onPurchaseIntent: Any?

    /// Called when a promoted in-app purchase or win-back offer intent arrives.
    ///
    /// **Payment mode only.** Set this callback before calling `configure()` to ensure
    /// no intents are missed. The callback receives a `PurchaseIntent` (iOS 16.4+).
    ///
    /// If not set, intents are still queued and auto-purchased via `purchase(intent:)`.
    ///
    /// ```swift
    /// AppActor.shared.onPurchaseIntent = { intent in
    ///     // Show a confirmation UI, then:
    ///     // try await AppActor.shared.purchase(intent: intent)
    /// }
    /// ```
    @available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *)
    public var onPurchaseIntent: (@Sendable (PurchaseIntent) -> Void)? {
        get { _onPurchaseIntent as? @Sendable (PurchaseIntent) -> Void }
        set { _onPurchaseIntent = newValue }
    }

    @_spi(AppActorPluginSupport)
    public var hasPurchaseIntentStorage: Bool {
        _onPurchaseIntent != nil
    }

    /// Called when a previously deferred (`.pending`) purchase resolves.
    ///
    /// **Payment mode only.** This fires when a transaction arrives via `Transaction.updates`
    /// for a product that was previously returned as `.pending` from `purchase()`.
    ///
    /// ```swift
    /// AppActor.shared.onDeferredPurchaseResolved = { productId, customerInfo in
    ///     // The deferred purchase was approved — update UI
    /// }
    /// ```
    public var onDeferredPurchaseResolved: ((_ productId: String, _ customerInfo: AppActorCustomerInfo) -> Void)? {
        get { paymentContext.deferredPurchaseHandler }
        set { paymentContext.deferredPurchaseHandler = newValue }
    }

    /// Centralized payment-mode state. Replaces scattered static enums.
    private(set) var paymentContext: AppActorPaymentContext

    private nonisolated init() {
        self.paymentContext = AppActorPaymentContext()
    }

    // MARK: - Purchase

    /// Purchases the product in the given package.
    ///
    /// Posts the transaction to the backend for validation.
    /// Entitlements are resolved server-authoritatively.
    ///
    /// - Parameter placement: Optional host-app placement where the purchase was initiated.
    /// - Returns: A `PurchaseResult` with the updated `CustomerInfo` on success.
    public func purchase(package: AppActorPackage, quantity: Int = 1, placement: String? = nil) async throws -> AppActorPurchaseResult {
        guard package.store == .appStore else {
            throw AppActorError.validationError("Package '\(package.id)' is not purchasable via StoreKit on iOS")
        }
        guard quantity >= 1 else {
            throw AppActorError.validationError("Quantity must be at least 1")
        }
        var options: Set<Product.PurchaseOption> = []
        if quantity > 1 {
            options.insert(.quantity(quantity))
        }

        let lookupId = package.storeProductId ?? package.productId
        let product: Product?
        do {
            if let preloaded = package.storeProduct, preloaded.id == lookupId {
                product = preloaded
            } else if let manager = offeringsManager, let managed = try await manager.storeKitProduct(for: lookupId) {
                product = managed
            } else {
                product = try await Product.products(for: [lookupId]).first { $0.id == lookupId }
            }
        } catch let error where !(error is AppActorError) && !(error is CancellationError) {
            // StoreKit's own error, from loading the product.
            throw AppActorError.fromPurchaseError(error)
        }
        guard let product else {
            throw AppActorError.validationError("StoreKit product '\(lookupId)' not found for package '\(package.id)'")
        }
        return try await executePaymentPurchase(
            product: product,
            options: options,
            offeringId: package.offeringId,
            packageId: package.id,
            placement: placement
        )
    }

    // MARK: - Restore & Sync Purchases

    /// Restores purchases by sending current transactions to the server in a backend-sized bulk request.
    ///
    /// **Payment mode only.** Should only be called on explicit user action
    /// (e.g. a "Restore Purchases" button). Reads `Transaction.currentEntitlements` directly
    /// (like RevenueCat's SK2 path) — does **not** call `AppStore.sync()`, so it will
    /// **never** trigger an Apple ID sign-in prompt.
    ///
    /// Uses the bulk `/v1/payment/restore/apple` endpoint for efficiency. On failure,
    /// falls back to the single-receipt pipeline (scanCurrentEntitlements + drainAll).
    ///
    /// - Throws: ``AppActorError`` if payment mode is not configured.
    /// - Returns: The latest customer info from the server.
    /// - Parameter syncWithAppStore: When `true`, validates SDK configuration, then calls
    ///   `AppStore.sync()` before restore logic to refresh transactions from Apple's servers.
    ///   This may prompt for Apple ID sign-in. Defaults to `false` (reads only locally
    ///   available transactions).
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

        // Step 1: Collect verified entitlements + any un-ledgered revoked transactions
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
            if result.transferred {
                // A transfer can change assignment eligibility without changing entitlement keys.
                await experimentManager?.clearCache(appUserId: appUserId)
                try identity.check(appUserId: appUserId)
            }
            return result
        }

        let startMutationGen = paymentContext.customerMutationGeneration
        let startDiskEpoch = await customerManager.mutationGeneration(for: appUserId)
        try identity.check(appUserId: appUserId)

        // Step 2: If no transactions, just refresh customer info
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
                if paymentContext.customerMutationGeneration != startMutationGen {
                    let reconciled = try await reconcileAfterConcurrentMutation(
                        appUserId: appUserId,
                        customerManager: customerManager,
                        identity: identity
                    )
                    await invalidateIntroOfferEligibility(forSession: session)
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
                await invalidateIntroOfferEligibility(forSession: session)
                Log.sdk.info("✅ Purchases restored via AppTransaction fallback")
                return info
            }
            let info = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
            try identity.check(appUserId: appUserId)
            await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId)
            await invalidateIntroOfferEligibility(forSession: session)
            Log.sdk.info("✅ Purchases restored (no transactions)")
            return info
        }

        // Step 3: Build bulk restore request within the backend API contract.
        let (toSend, overflow) = Self.restoreBulkPartition(combinedCandidates)
        if !overflow.isEmpty {
            Log.sdk.warn("Restore: \(combinedCandidates.count) transactions found, sending first \(Self.restoreBulkTransactionLimit) via bulk, remaining \(overflow.count) via single-receipt pipeline")
        }
        let items = toSend.map { candidate in
            AppActorRestoreTransactionItem(
                transactionId: candidate.transactionId,
                jwsRepresentation: candidate.jwsRepresentation
            )
        }
        let restoreContext = AppActorClientPurchaseContext.restoreFlow()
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
            // Step 4: POST bulk restore
            let result = try await postRestore(request)

            // Step 5: Finish only the transactions the server recorded (see
            // AppActorRestoreItemDTO). The rest are not finished, ledgered or dropped from the
            // queue, so an unfinished one is posted again by the receipt queue or the next
            // launch sweep.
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

            // Step 5b: Mark bulk-restored transactions in posted ledger + reconcile queued items.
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

            // Step 6: Route overflow through single-receipt pipeline (and chunked bulk restore for revocations)
            let liveOverflow = overflow.compactMap(\.liveEntry)
            if !liveOverflow.isEmpty {
                didRestoreOrTransfer = true
                if !didInvalidateEligibility {
                    await invalidateIntroOfferEligibility(forSession: session)
                    didInvalidateEligibility = true
                    try identity.check(appUserId: appUserId)
                }
                for entry in liveOverflow {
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
            let hasOverflow = !liveOverflow.isEmpty || !revokedOverflow.isEmpty
            if paymentContext.customerMutationGeneration != startMutationGen {
                let reconciled = try await reconcileAfterConcurrentMutation(
                    appUserId: appUserId,
                    customerManager: customerManager,
                    identity: identity
                )
                if !didInvalidateEligibility {
                    await invalidateIntroOfferEligibility(forSession: session)
                }
                Log.sdk.info("✅ Purchases restored (reconciled after concurrent mutation)")
                return reconciled
            }
            // Step 7: Seed customer cache for ETag reuse
            let restoreVerification = AppActorVerificationResult.from(signatureVerified: result.signatureVerified)
            await customerManager.seedCacheFromMutation(
                info: result.customerInfo.withVerification(restoreVerification),
                eTag: result.customerETag,
                appUserId: appUserId,
                verified: result.signatureVerified,
                expectedBaseEpoch: startDiskEpoch
            )

            try identity.check(appUserId: appUserId)
            // Step 8: If overflow receipts were replayed, force a final authoritative snapshot before returning.
            let finalInfo = try await resolveRestoreCustomerInfo(
                from: result,
                appUserId: appUserId,
                hasOverflow: hasOverflow,
                customerManager: customerManager
            )
            try identity.check(appUserId: appUserId)
            paymentContext.customerMutationGeneration &+= 1
            await setCustomerInfoIfIdentityMatches(finalInfo, expectedAppUserId: appUserId, isMutation: true)
            if !didInvalidateEligibility {
                await invalidateIntroOfferEligibility(forSession: session)
            }
            Log.sdk.info("✅ Purchases restored (bulk: \(result.restoredCount) restored, transferred=\(result.transferred))")
            return finalInfo
        } catch is CancellationError {
            // A logOut(), reset() or cancelled startup ended the session: not a bulk failure, and the
            // fallback's fresh fetch would write back the cache that teardown is deleting.
            throw CancellationError()
        } catch {
            try identity.check(appUserId: appUserId)
            // Fallback: Bulk failed — fall back to single-receipt pipeline
            Log.sdk.warn("Bulk restore failed (\(error.localizedDescription)), falling back to single-receipt pipeline")
            await watcher.scanCurrentEntitlements()
            try identity.check(appUserId: appUserId)
            await processor.drainAll()
            try identity.check(appUserId: appUserId)
            await customerManager.recordMutation(appUserId: appUserId)
            let info = try await customerManager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
            try identity.check(appUserId: appUserId)
            paymentContext.customerMutationGeneration &+= 1
            await setCustomerInfoIfIdentityMatches(info, expectedAppUserId: appUserId, isMutation: true)
            await invalidateIntroOfferEligibility(forSession: session)
            Log.sdk.info("✅ Purchases restored (fallback)")
            return info
        }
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

    /// Drains the local receipt queue and refreshes customer info from the server.
    ///
    /// This preserves the previous AppActor `syncPurchases()` behavior and is
    /// intentionally separate from the new RevenueCat-style quiet store sync.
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
    /// This is the RevenueCat-style SK2 path: try one verified transaction first,
    /// then fall back to an AppTransaction post before finally using sufficient
    /// cached customer info or fetching customer info from the server.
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
        let unledgeredRevoked = await unledgeredRevokedTransactions(
            appUserId: appUserId,
            expectedAppAccountToken: storage.appAccountToken,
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
            placement: nil,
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
            placement: nil,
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

    private func reconcileAfterConcurrentMutation(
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

    private func unledgeredRevokedTransactions(
        appUserId: String,
        expectedAppAccountToken: UUID? = nil,
        fetcher: any AppActorStoreKitSilentSyncFetcherProtocol,
        processor: AppActorPaymentProcessor?
    ) async -> [AppActorSilentSyncTransaction] {
        let candidates: [AppActorSilentSyncTransaction]
        if let expectedAppAccountToken {
            candidates = await fetcher.revokedTransactions(expectedAppAccountToken: expectedAppAccountToken)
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


private final class AppActorLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}



// MARK: - Payment Context

/// Centralized holder for all payment-mode state.
///
/// Replaces the 7+ scattered `private enum` + `nonisolated(unsafe) static` patterns.
/// Lives as a stored property on `AppActor` (MainActor), making state ownership
/// explicit and test isolation straightforward.
@MainActor
final class AppActorPaymentContext {
    nonisolated init() {}
    var lifecycle: AppActorPaymentLifecycle = .idle
    /// Advances each time the lifecycle becomes `.configured` (see `sessionGeneration`).
    var sessionGeneration: UInt64 = 0
    /// Generation whose one-time launch preparation (`prepareSessionIfNeeded`) completed.
    var preparedSessionGeneration: UInt64?
    /// Login and logout can change the user twice in a single configured session.
    var identityGeneration: UInt64 = 0 {
        didSet {
            if identityGeneration != oldValue {
                clearRedemptionRetryKeys()
            }
        }
    }
    private struct WebRedemptionRetryCacheKey: Hashable, Sendable {
        let session: UInt64
        let identity: UInt64
        let appUserId: String
        let token: String
    }
    private static let maxRedemptionRetryKeys = 64
    private var redemptionRetryKeys: [WebRedemptionRetryCacheKey: String] = [:]
    private var redemptionRetryOrder: [WebRedemptionRetryCacheKey] = []

    func redemptionRetryKey(session: UInt64, identity: UInt64, appUserId: String, token: String) -> String? {
        let key = WebRedemptionRetryCacheKey(session: session, identity: identity, appUserId: appUserId, token: token)
        if let existing = redemptionRetryKeys[key] {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let generated = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        if redemptionRetryKeys.count >= Self.maxRedemptionRetryKeys,
           let oldest = redemptionRetryOrder.first {
            redemptionRetryOrder.removeFirst()
            redemptionRetryKeys.removeValue(forKey: oldest)
        }
        redemptionRetryKeys[key] = generated
        redemptionRetryOrder.append(key)
        return generated
    }

    func clearRedemptionRetryKeys() {
        redemptionRetryKeys.removeAll()
        redemptionRetryOrder.removeAll()
    }
    /// Advances on every intro-offer eligibility invalidation so in-flight reads never publish stale flags.
    var introEligibilityInvalidationGeneration: UInt64 = 0
    /// Advances on every customer mutation so pre-mutation GETs cannot overwrite or return stale state.
    var customerMutationGeneration: UInt64 = 0
    /// Tracks whether the published `customerInfo` for this user came from a GET response, a seed,
    /// or a mutation response. Allows a receipt `serverTime` stamped at request start to replace an
    /// earlier GET snapshot while preserving `isSnapshot(_:olderThan:)` against seeds and parallel receipts.
    var customerInfoSource: AppActorCacheDiskStore.CustomerWriteSource = .seed
    var customerInfoSourceUserId: String?
    /// Last active entitlement keys observed by `customerInfo` `didSet` or foreground expiry checks.
    var lastObservedActiveEntitlementKeys: Set<String> = []
    var identityGate = IdentityTransitionGate()
    var resetTask: Task<Void, Never>?
    var storefrontCountryProvider: @MainActor @Sendable () async -> String? = {
        await AppActor.currentStorefrontCountryCode()
    }
    var config: AppActorPaymentConfiguration?
    var storage: (any AppActorPaymentStorage)?
    var client: (any AppActorPaymentClientProtocol)?
    var etagManager: AppActorETagManager?
    var lifecycleObservers: [NSObjectProtocol] = []
    var asaTask: Task<Void, Never>?
    var foregroundTask: Task<Void, Never>?
    var startupTask: Task<Void, Never>?
    var isRevertingStartup: Bool = false
    var stalenessTimerTask: Task<Void, Never>?
    var offeringsPrefetchTask: Task<Void, Never>?
    var profileContextSyncTask: Task<Void, Never>?
    var paymentProcessor: AppActorPaymentProcessor?
    var paymentQueueStore: (any AppActorPaymentQueueStoreProtocol)?
    var transactionWatcher: AppActorTransactionWatcher?
    /// The purchase intent watcher. iOS 16.4+ only; stored as Any? to avoid @available on stored property.
    var purchaseIntentWatcher: Any?
    /// Intents received before bootstrap completes. Drained sequentially after bootstrap.
    var pendingPurchaseIntents: [Any] = []
    var isPurchaseInProgress: Bool = false
    /// Set to `true` when `runBootstrap()` completes. Guards PurchaseIntent
    /// processing and foreground observer from firing before bootstrap finishes.
    var isBootstrapComplete: Bool = false
    /// configure() calls waiting for the startup in flight to settle (see `configureAndStart`).
    var startupWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Advances each time reset() starts, so a configure() that waited across one can tell.
    var resetCount: UInt64 = 0
    var pipelineEventHandler: (@Sendable (AppActorReceiptPipelineEventDetail) -> Void)?
    /// Product IDs for purchases that returned `.pending` (Ask to Buy / SCA).
    /// Keyed by product ID, value is the count of pending purchases for that SKU.
    var pendingProductCounts: [String: Int] = [:]
    /// Verified Apple revocations applied locally after a transient restore/sync failure,
    /// keyed by `appUserId`. Reapplied onto unchanged server GET snapshots until settled.
    var unresolvedVerifiedAppleRevocations: [String: [AppActorSilentSyncTransaction]] = [:]
    /// Called when a previously deferred (`.pending`) purchase resolves via Transaction.updates.
    var deferredPurchaseHandler: ((_ productId: String, _ customerInfo: AppActorCustomerInfo) -> Void)?
    /// Bundled fallback offerings DTO for first-launch offline scenarios.
    var fallbackOfferingsDTO: AppActorOfferingsResponseDTO?

    var customerManager: AppActorCustomerManager?
    var offeringsManager: AppActorOfferingsManager?
    var experimentManager: AppActorExperimentManager?
    var remoteConfigManager: AppActorRemoteConfigManager?
    var customerAttributesManager = AppActorCustomerAttributesManager()
    var integrationContextManager: AppActorIntegrationContextManager?
    var asaManager: AppActorASAManager?
    var storeKitSilentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)?
    var subscriptionStatusSyncCoordinator: AppActorSubscriptionStatusSyncCoordinator?
    var isForegroundMaintenanceInFlight: Bool = false
    var appStoreSync: @Sendable () async throws -> Void = AppActorPaymentContext.defaultAppStoreSync

    func consumeDeferredPurchaseResolution(
        productId: String,
        receiptContext: AppActorReceiptCustomerUpdateContext
    ) -> Bool {
        guard receiptContext.isDeferredPurchaseResolution else {
            return false
        }

        if let count = pendingProductCounts[productId], count > 0 {
            if count <= 1 {
                pendingProductCounts.removeValue(forKey: productId)
            } else {
                pendingProductCounts[productId] = count - 1
            }
        }

        return true
    }

    var baseOfferings: AppActorOfferings?
    var remoteConfigs: AppActorRemoteConfigs?
    var cachedExperiments: [String: AppActorExperimentAssignment] = [:]

    // nonisolated bridges — used by nonisolated accessors (appUserId, isAnonymous, getRemoteConfig, etc.)
    // These stay synchronous for API ergonomics, but route through lock-backed storage.
    nonisolated private static let _lifecycleBox = AppActorLockedBox<AppActorPaymentLifecycle>(.idle)
    nonisolated private static let _storageBox = AppActorLockedBox<(any AppActorPaymentStorage)?>(nil)
    nonisolated private static let _bootstrapCompleteBox = AppActorLockedBox<Bool>(false)
    nonisolated private static let _integrationInstallIdBox = AppActorLockedBox<String?>(nil)

    nonisolated static let defaultAppStoreSync: @Sendable () async throws -> Void = {
        try await AppStore.sync()
    }

    nonisolated static var _lifecycle: AppActorPaymentLifecycle {
        get { _lifecycleBox.get() }
        set { _lifecycleBox.set(newValue) }
    }

    nonisolated static var _storage: (any AppActorPaymentStorage)? {
        get { _storageBox.get() }
        set { _storageBox.set(newValue) }
    }

    nonisolated static var _isBootstrapComplete: Bool {
        get { _bootstrapCompleteBox.get() }
        set { _bootstrapCompleteBox.set(newValue) }
    }

    nonisolated static var _integrationInstallId: String? {
        get { _integrationInstallIdBox.get() }
        set { _integrationInstallIdBox.set(newValue) }
    }

    nonisolated private static let _offeringsBox = AppActorLockedBox<AppActorOfferings?>(nil)

    nonisolated static var _offerings: AppActorOfferings? {
        get { _offeringsBox.get() }
        set { _offeringsBox.set(newValue) }
    }

    // _remoteConfigs is mutated on every fetch + cleared on login/logout/reset → needs lock.
    nonisolated private static let _remoteConfigsLock = NSLock()
    private nonisolated(unsafe) static var _remoteConfigsBacking: AppActorRemoteConfigs?

    nonisolated static var _remoteConfigs: AppActorRemoteConfigs? {
        get { _remoteConfigsLock.withLock { _remoteConfigsBacking } }
        set { _remoteConfigsLock.withLock { _remoteConfigsBacking = newValue } }
    }
}
