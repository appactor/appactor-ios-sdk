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
            refreshCachedScreensConfigurationSnapshot()
            onCustomerInfoChanged?(customerInfo)
            paymentContext.yieldCustomerInfo(customerInfo)
        }
    }

    /// Multi-subscriber stream of `customerInfo` updates.
    /// Immediately emits the current snapshot when configured (or non-empty),
    /// then emits every subsequent change until the consumer cancels or exits iteration.
    public var customerInfoStream: AsyncStream<AppActorCustomerInfo> {
        let initial: AppActorCustomerInfo? = (isConfigured || customerInfo != .empty) ? customerInfo : nil
        return paymentContext.makeCustomerInfoStream(initial: initial)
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
    /// - Returns: A `PurchaseResult` with the updated `CustomerInfo` on success.
    public func purchase(package: AppActorPackage, quantity: Int = 1) async throws -> AppActorPurchaseResult {
        try await executePackagePurchase(package: package, quantity: quantity, screenContext: nil)
    }

    struct CapturedBuyerIdentity: Sendable, Equatable {
        let appUserId: String
        let identityGeneration: UInt64
        let sessionGeneration: UInt64
    }

    func captureBuyerIdentity() throws -> CapturedBuyerIdentity {
        guard paymentLifecycle == .configured, let storage = paymentStorage else {
            throw AppActorError.notConfigured
        }
        guard !paymentContext.identityGate.busy else {
            throw AppActorError.stateChangedDuringOperation
        }
        return CapturedBuyerIdentity(
            appUserId: storage.ensureAppUserId(),
            identityGeneration: paymentContext.identityGeneration,
            sessionGeneration: sessionGeneration
        )
    }

    func verifyCapturedBuyerIdentity(_ expected: CapturedBuyerIdentity) throws {
        guard isSessionCurrent(expected.sessionGeneration) else {
            throw AppActorError.notConfigured
        }
        guard !paymentContext.identityGate.busy,
              paymentContext.identityGeneration == expected.identityGeneration,
              paymentStorage?.currentAppUserId == expected.appUserId else {
            throw AppActorError.stateChangedDuringOperation
        }
    }

    func executePackagePurchase(
        package: AppActorPackage,
        quantity: Int = 1,
        screenContext: AppActorScreenContext? = nil
    ) async throws -> AppActorPurchaseResult {
        guard package.store == .appStore else {
            throw AppActorError.validationError("Package '\(package.id)' is not purchasable via StoreKit on iOS")
        }
        guard quantity >= 1 else {
            throw AppActorError.validationError("Quantity must be at least 1")
        }
        guard paymentLifecycle == .configured, let storage = paymentStorage else {
            throw AppActorError.notConfigured
        }
        guard !paymentContext.identityGate.busy else {
            throw AppActorError.stateChangedDuringOperation
        }
        let capturedBuyer = CapturedBuyerIdentity(
            appUserId: storage.ensureAppUserId(),
            identityGeneration: paymentContext.identityGeneration,
            sessionGeneration: sessionGeneration
        )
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
                try verifyCapturedBuyerIdentity(capturedBuyer)
                product = try await Product.products(for: [lookupId]).first { $0.id == lookupId }
            }
        } catch let error where !(error is AppActorError) && !(error is CancellationError) {
            // StoreKit's own error, from loading the product.
            throw AppActorError.fromPurchaseError(error)
        }
        try verifyCapturedBuyerIdentity(capturedBuyer)
        guard let product else {
            throw AppActorError.validationError("StoreKit product '\(lookupId)' not found for package '\(package.id)'")
        }
        return try await executePaymentPurchase(
            product: product,
            options: options,
            offeringId: package.offeringId,
            packageId: package.id,
            screenContext: screenContext,
            expectedBuyer: capturedBuyer
        )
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
    var identityTokenProvider: AppActorIdentityTokenProvider?
    var etagManager: AppActorETagManager?
    var lifecycleObservers: [NSObjectProtocol] = []
    var asaTask: Task<Void, Never>?
    var foregroundTask: Task<Void, Never>?
    var startupTask: Task<Void, Never>?
    var isRevertingStartup: Bool = false
    var stalenessTimerTask: Task<Void, Never>?
    var offeringsPrefetchTask: Task<Void, Never>?
    var profileContextSyncTask: Task<Void, Never>?
    var receiptPreparationGeneration: UInt64 = 0
    var queuedLaunchReceipt: (userID: String, keys: Set<String>)?
    var launchCustomerUserID: String?
    var launchCustomerWaiters: [UUID: CheckedContinuation<AppActorCustomerInfo, Error>] = [:]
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
    /// Duration of `configureAndStart` recorded for the startup readiness summary log.
    var startupConfigureMs: Int = 0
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
    private var customerInfoContinuations: [UUID: AsyncStream<AppActorCustomerInfo>.Continuation] = [:]

    func makeCustomerInfoStream(initial: AppActorCustomerInfo?) -> AsyncStream<AppActorCustomerInfo> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if let initial {
                continuation.yield(initial)
            }
            self.customerInfoContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.customerInfoContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    func yieldCustomerInfo(_ info: AppActorCustomerInfo) {
        for continuation in customerInfoContinuations.values {
            continuation.yield(info)
        }
    }
    /// Bundled fallback offerings DTO for first-launch offline scenarios.
    var fallbackOfferingsDTO: AppActorOfferingsResponseDTO?

    var customerManager: AppActorCustomerManager?
    var offeringsManager: AppActorOfferingsManager?
    var remoteConfigManager: AppActorRemoteConfigManager?
    var customerAttributesManager = AppActorCustomerAttributesManager()
    var integrationContextManager: AppActorIntegrationContextManager?
    var installIdStore: AppActorInstallIdStore?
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

    // nonisolated bridges — used by nonisolated accessors (appUserId, isAnonymous, getRemoteConfig, etc.)
    // These stay synchronous for API ergonomics, but route through lock-backed storage.
    nonisolated private static let _lifecycleBox = AppActorLockedBox<AppActorPaymentLifecycle>(.idle)
    nonisolated private static let _storageBox = AppActorLockedBox<(any AppActorPaymentStorage)?>(nil)
    nonisolated private static let _bootstrapCompleteBox = AppActorLockedBox<Bool>(false)
    nonisolated private static let _integrationInstallIdBox = AppActorLockedBox<String?>(nil)
    nonisolated private static let _installIdStoreBox = AppActorLockedBox<AppActorInstallIdStore?>(nil)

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

    nonisolated static var _installIdStore: AppActorInstallIdStore? {
        get { _installIdStoreBox.get() }
        set { _installIdStoreBox.set(newValue) }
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
