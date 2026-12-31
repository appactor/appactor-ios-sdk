import CryptoKit
import Foundation
import StoreKit
import os

private final class AppActorScreensResetRegistry: @unchecked Sendable {
    static let shared = AppActorScreensResetRegistry()

    private let lock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (String?) async -> Void]())

    func register(_ handler: @escaping @Sendable (String?) async -> Void) -> UUID {
        let token = UUID()
        lock.withLock { $0[token] = handler }
        return token
    }

    func unregister(_ token: UUID) {
        lock.withLock { _ = $0.removeValue(forKey: token) }
    }

    func resetAll(apiKeySha256: String?) async {
        let handlers = lock.withLock { Array($0.values) }
        for handler in handlers {
            await handler(apiKeySha256)
        }
    }
}

/// Lock-backed cache allowing `@Sendable` providers to read the latest configuration snapshot
/// from any thread without hopping onto `@MainActor`.
final class AppActorScreensSnapshotCache: @unchecked Sendable {
    static let shared = AppActorScreensSnapshotCache()

    private let lock = OSAllocatedUnfairLock<AppActorScreensConfigurationSnapshot?>(initialState: nil)

    func get() -> AppActorScreensConfigurationSnapshot? {
        lock.withLock { snapshot in
            guard let current = snapshot else { return nil }
            let now = AppActorClock.calibratedNow()
            let liveActiveKeys = Set(current.entitlements.compactMap { key, info in
                info.isActive(at: now) ? key : nil
            })
            guard liveActiveKeys != current.activeEntitlementKeys else {
                return current
            }
            return AppActorScreensConfigurationSnapshot(
                baseURL: current.baseURL,
                apiKey: current.apiKey,
                headerMode: current.headerMode,
                appUserId: current.appUserId,
                installId: current.installId,
                sessionGeneration: current.sessionGeneration,
                identityGeneration: current.identityGeneration,
                activeEntitlementKeys: liveActiveKeys,
                entitlements: current.entitlements,
                pendingCustomerAttributes: current.pendingCustomerAttributes
            )
        }
    }

    func set(_ snapshot: AppActorScreensConfigurationSnapshot?) {
        lock.withLock { $0 = snapshot }
    }

    func clear() {
        lock.withLock { $0 = nil }
    }

    func updatePendingAttributes(from buckets: [String: [String: AppActorAttributeValue]]) {
        lock.withLock { snapshot in
            guard let current = snapshot, let userId = current.appUserId else { return }
            let updated = buckets[userId] ?? [:]
            guard current.pendingCustomerAttributes != updated else { return }
            snapshot = AppActorScreensConfigurationSnapshot(
                baseURL: current.baseURL,
                apiKey: current.apiKey,
                headerMode: current.headerMode,
                appUserId: current.appUserId,
                installId: current.installId,
                sessionGeneration: current.sessionGeneration,
                identityGeneration: current.identityGeneration,
                activeEntitlementKeys: current.activeEntitlementKeys,
                entitlements: current.entitlements,
                pendingCustomerAttributes: updated
            )
        }
    }
}

/// Minimal configuration and state snapshot exposed to `AppActorScreens` via `@_spi(AppActorScreens)`.
@_spi(AppActorScreens)
public struct AppActorScreensConfigurationSnapshot: Sendable, Equatable {
    public let baseURL: URL
    public let apiKey: String
    public let headerMode: AppActorPaymentConfiguration.HeaderMode
    public let appUserId: String?
    public let installId: String?
    public let sessionGeneration: UInt64
    public let identityGeneration: UInt64
    public let activeEntitlementKeys: Set<String>
    public let entitlements: [String: AppActorEntitlementInfo]
    public let pendingCustomerAttributes: [String: AppActorAttributeValue]

    public init(
        baseURL: URL,
        apiKey: String,
        headerMode: AppActorPaymentConfiguration.HeaderMode,
        appUserId: String?,
        installId: String?,
        sessionGeneration: UInt64,
        identityGeneration: UInt64 = 0,
        activeEntitlementKeys: Set<String>,
        entitlements: [String: AppActorEntitlementInfo],
        pendingCustomerAttributes: [String: AppActorAttributeValue]
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.headerMode = headerMode
        self.appUserId = appUserId
        self.installId = installId
        self.sessionGeneration = sessionGeneration
        self.identityGeneration = identityGeneration
        self.activeEntitlementKeys = activeEntitlementKeys
        self.entitlements = entitlements
        self.pendingCustomerAttributes = pendingCustomerAttributes
    }
}

/// Minimal live StoreKit/package pricing terms exposed to `AppActorUI` for fresh-price checkout verification.
/// Equality compares actual price, display string, currency, renewal period, intro eligibility, and offers —
/// never `package.id`.
@_spi(AppActorScreens)
public struct AppActorScreenPackageTerms: Sendable, Equatable {
    public let storeProductId: String?
    public let price: Decimal
    public let displayPrice: String
    public let currencyCode: String
    public let subscriptionPeriod: AppActorSubscriptionPeriod?
    public let introductoryOffer: AppActorSubscriptionOffer?
    public let isEligibleForIntroOffer: Bool
    public let promotionalOffers: [AppActorSubscriptionOffer]

    public init(
        storeProductId: String? = nil,
        price: Decimal,
        displayPrice: String,
        currencyCode: String,
        subscriptionPeriod: AppActorSubscriptionPeriod? = nil,
        introductoryOffer: AppActorSubscriptionOffer? = nil,
        isEligibleForIntroOffer: Bool = false,
        promotionalOffers: [AppActorSubscriptionOffer] = []
    ) {
        self.storeProductId = storeProductId
        self.price = price
        self.displayPrice = displayPrice
        self.currencyCode = currencyCode
        self.subscriptionPeriod = subscriptionPeriod
        self.introductoryOffer = introductoryOffer
        self.isEligibleForIntroOffer = introductoryOffer != nil && isEligibleForIntroOffer
        self.promotionalOffers = promotionalOffers
    }

    public static func from(package: AppActorPackage) -> AppActorScreenPackageTerms? {
        guard let price = package.price,
              let currencyCode = package.currencyCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !currencyCode.isEmpty else {
            return nil
        }
        return AppActorScreenPackageTerms(
            storeProductId: package.storeProductId ?? package.productId,
            price: price,
            displayPrice: package.localizedPriceString,
            currencyCode: currencyCode,
            subscriptionPeriod: package.subscriptionPeriod,
            introductoryOffer: package.introductoryOffer,
            isEligibleForIntroOffer: package.isEligibleForIntroOffer,
            promotionalOffers: package.promotionalOffers
        )
    }

    public static func from(storeKitProduct product: Product) async -> AppActorScreenPackageTerms {
        let subscription = product.subscription
        let introOffer = subscription?.introductoryOffer.map(AppActorSubscriptionOffer.init(storeKitOffer:))
        let isEligible: Bool
        if introOffer != nil, let subscription {
            isEligible = await subscription.isEligibleForIntroOffer
        } else {
            isEligible = false
        }
        return AppActorScreenPackageTerms(
            storeProductId: product.id,
            price: product.price,
            displayPrice: product.displayPrice,
            currencyCode: product.priceFormatStyle.currencyCode,
            subscriptionPeriod: subscription.map { AppActorSubscriptionPeriod(storeKitPeriod: $0.subscriptionPeriod) },
            introductoryOffer: introOffer,
            isEligibleForIntroOffer: isEligible,
            promotionalOffers: subscription?.promotionalOffers.map(AppActorSubscriptionOffer.init(storeKitOffer:)) ?? []
        )
    }
}

/// Verified fresh StoreKit 2 `Product` fetched directly from StoreKit (bypassing cached package products),
/// bound to the buyer identity captured at revalidation time.
@_spi(AppActorScreens)
public struct AppActorFreshScreenProduct: Sendable {
    public let package: AppActorPackage
    public let product: Product
    public let terms: AppActorScreenPackageTerms
    let capturedBuyer: AppActor.CapturedBuyerIdentity
}

extension AppActor {
    /// Registers an async reset callback invoked by `AppActor.reset()` with the lowercase
    /// SHA-256 hex digest of the outgoing API key (or `nil` when unconfigured).
    @_spi(AppActorScreens)
    public nonisolated static func registerScreensResetHandler(
        _ handler: @escaping @Sendable (String?) async -> Void
    ) -> UUID {
        AppActorScreensResetRegistry.shared.register(handler)
    }

    /// Removes a previously registered reset callback.
    @_spi(AppActorScreens)
    public nonisolated static func unregisterScreensResetHandler(_ token: UUID) {
        AppActorScreensResetRegistry.shared.unregister(token)
    }

    static func resetScreensState(apiKey: String?) async {
        clearCachedScreensConfigurationSnapshot()
        let apiKeySha256: String?
        if let apiKey, !apiKey.isEmpty {
            let digest = SHA256.hash(data: Data(apiKey.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            apiKeySha256 = hex
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let screensProjectDir = support
                .appendingPathComponent("appactor/screens", isDirectory: true)
                .appendingPathComponent(hex, isDirectory: true)
            try? FileManager.default.removeItem(at: screensProjectDir)
        } else {
            apiKeySha256 = nil
        }
        await AppActorScreensResetRegistry.shared.resetAll(apiKeySha256: apiKeySha256)
    }

    /// Returns the latest cached configuration snapshot synchronously from any thread
    /// without hopping onto `@MainActor`.
    @_spi(AppActorScreens)
    public nonisolated func cachedScreensConfigurationSnapshot() -> AppActorScreensConfigurationSnapshot? {
        AppActorScreensSnapshotCache.shared.get()
    }

    /// Clears the cached configuration snapshot synchronously.
    @_spi(AppActorScreens)
    public nonisolated static func clearCachedScreensConfigurationSnapshot() {
        AppActorScreensSnapshotCache.shared.clear()
    }

    func refreshCachedScreensConfigurationSnapshot() {
        AppActorScreensSnapshotCache.shared.set(screensConfigurationSnapshot())
    }

    /// Returns a point-in-time configuration and entitlement snapshot when the SDK is configured.
    @_spi(AppActorScreens)
    public func screensConfigurationSnapshot() -> AppActorScreensConfigurationSnapshot? {
        guard paymentLifecycle == .configured, let config = paymentConfig else {
            return nil
        }
        let currentUserId = paymentStorage?.currentAppUserId
        guard customerInfo.appUserId == nil || customerInfo.appUserId == currentUserId else {
            return nil
        }
        let pendingAttributes = currentUserId.map {
            customerAttributesManager.effectiveAttributes(appUserId: $0)
        } ?? [:]
        return AppActorScreensConfigurationSnapshot(
            baseURL: config.baseURL,
            apiKey: config.apiKey,
            headerMode: config.headerMode,
            appUserId: currentUserId,
            installId: paymentContext.installIdStore?.installId,
            sessionGeneration: sessionGeneration,
            identityGeneration: paymentContext.identityGeneration,
            activeEntitlementKeys: customerInfo.activeEntitlementKeys,
            entitlements: customerInfo.entitlements,
            pendingCustomerAttributes: pendingAttributes
        )
    }

    /// Fetches a fresh StoreKit 2 `Product` directly from `Product.products(for:)`, bypassing
    /// stale cached `package.storeProduct` and `offeringsManager` entries, and returns its live terms.
    @_spi(AppActorScreens)
    public func fetchFreshScreenProduct(for package: AppActorPackage) async throws -> AppActorFreshScreenProduct {
        guard package.store == .appStore else {
            throw AppActorError.validationError("Package '\(package.id)' is not purchasable via StoreKit on iOS")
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
        let lookupId = package.storeProductId ?? package.productId
        let product: Product?
        do {
            product = try await Product.products(for: [lookupId]).first { $0.id == lookupId }
        } catch let error where !(error is AppActorError) && !(error is CancellationError) {
            throw AppActorError.fromPurchaseError(error)
        }
        try verifyCapturedBuyerIdentity(capturedBuyer)
        guard let product else {
            throw AppActorError.validationError("StoreKit product '\(lookupId)' not found for package '\(package.id)'")
        }
        let terms = await AppActorScreenPackageTerms.from(storeKitProduct: product)
        try verifyCapturedBuyerIdentity(capturedBuyer)
        return AppActorFreshScreenProduct(
            package: package,
            product: product,
            terms: terms,
            capturedBuyer: capturedBuyer
        )
    }

    /// Executes a purchase using the exact freshly verified StoreKit 2 `Product`, never falling back
    /// to an older cached `Product`.
    @_spi(AppActorScreens)
    public func purchaseFreshProductForScreens(
        _ fresh: AppActorFreshScreenProduct,
        quantity: Int = 1,
        screenContext: AppActorScreenContext? = nil
    ) async throws -> AppActorPurchaseResult {
        guard quantity >= 1 else {
            throw AppActorError.validationError("Quantity must be at least 1")
        }
        try verifyCapturedBuyerIdentity(fresh.capturedBuyer)
        var options: Set<Product.PurchaseOption> = []
        if quantity > 1 {
            options.insert(.quantity(quantity))
        }
        let effectiveContext = Self.resolveScreenContextForPurchase(
            screenContext,
            packageLookupKey: fresh.package.lookupKey
        )
        return try await executePaymentPurchase(
            product: fresh.product,
            options: options,
            offeringId: fresh.package.offeringId,
            packageId: fresh.package.id,
            screenContext: effectiveContext,
            expectedBuyer: fresh.capturedBuyer
        )
    }

    /// Executes a screen-originated package purchase carrying an immutable `AppActorScreenContext`.
    /// Supplies `package.lookupKey` when `screenContext.packageKey` is `nil` or blank, and strips preview contexts.
    @_spi(AppActorScreens)
    public func purchasePackageForScreens(
        package: AppActorPackage,
        quantity: Int = 1,
        screenContext: AppActorScreenContext? = nil
    ) async throws -> AppActorPurchaseResult {
        let effectiveContext = Self.resolveScreenContextForPurchase(
            screenContext,
            packageLookupKey: package.lookupKey
        )
        return try await executePackagePurchase(
            package: package,
            quantity: quantity,
            screenContext: effectiveContext
        )
    }

    static func resolveScreenContextForPurchase(
        _ screenContext: AppActorScreenContext?,
        packageLookupKey: String?
    ) -> AppActorScreenContext? {
        guard let screenContext, screenContext.environment?.lowercased() != "preview" else {
            return nil
        }
        if screenContext.packageKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return screenContext
        }
        return AppActorScreenContext(
            placementId: screenContext.placementId,
            campaignId: screenContext.campaignId,
            variantId: screenContext.variantId,
            splitVersion: screenContext.splitVersion,
            presentationId: screenContext.presentationId,
            screenId: screenContext.screenId,
            revisionId: screenContext.revisionId,
            buildId: screenContext.buildId,
            environment: screenContext.environment,
            packageKey: packageLookupKey,
            stepId: screenContext.stepId
        )
    }
}
