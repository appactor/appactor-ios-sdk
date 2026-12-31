import Foundation
import StoreKit
@_spi(AppActorScreens) import AppActor
import AppActorScreens

/// Fresh StoreKit product and live pricing terms returned by checkout revalidation.
struct ScreenFreshCheckoutPayload: Sendable {
    let package: AppActorPackage
    let terms: AppActorScreenPackageTerms
    let freshProduct: AppActorFreshScreenProduct?

    var productId: String { terms.storeProductId ?? package.storeProductId ?? package.productId }

    init(
        package: AppActorPackage,
        terms: AppActorScreenPackageTerms,
        freshProduct: AppActorFreshScreenProduct? = nil
    ) {
        self.package = package
        self.terms = terms
        self.freshProduct = freshProduct
    }
}

/// Confirmation state presented in a native SwiftUI `.alert` when refreshed live StoreKit terms
/// differ from the displayed terms (or when no displayed snapshot was available).
struct ScreenPriceChangeConfirmation: Identifiable, Sendable, Equatable {
    let id: String
    let packageKey: String
    let offeringKey: String?
    let packageName: String
    let previousTerms: AppActorScreenPackageTerms?
    let liveTerms: AppActorScreenPackageTerms
    let language: String

    init(
        id: String = UUID().uuidString,
        packageKey: String,
        offeringKey: String?,
        packageName: String,
        previousTerms: AppActorScreenPackageTerms?,
        liveTerms: AppActorScreenPackageTerms,
        language: String = "en"
    ) {
        self.id = id
        self.packageKey = packageKey
        self.offeringKey = offeringKey
        self.packageName = packageName
        self.previousTerms = previousTerms
        self.liveTerms = liveTerms
        self.language = language
    }

    var title: String {
        previousTerms == nil
            ? ScreenLocalizedStrings.priceConfirmTitle(language: language)
            : ScreenLocalizedStrings.priceUpdatedTitle(language: language)
    }

    var message: String {
        let updated = Self.describe(liveTerms, language: language)
        if let previousTerms {
            let old = Self.describe(previousTerms, language: language)
            return ScreenLocalizedStrings.priceUpdatedBody(
                packageName: packageName,
                previous: old,
                current: updated,
                language: language
            )
        }
        return ScreenLocalizedStrings.priceConfirmBody(
            packageName: packageName,
            current: updated,
            language: language
        )
    }

    static func describe(_ terms: AppActorScreenPackageTerms, language: String = "en") -> String {
        var parts: [String] = ["\(terms.displayPrice) (\(terms.currencyCode))"]
        if let period = terms.subscriptionPeriod {
            parts.append(
                ScreenLocalizedStrings.formatPeriod(
                    value: period.value,
                    unit: period.unit.rawValue,
                    language: language
                )
            )
        }
        if let intro = terms.introductoryOffer {
            if terms.isEligibleForIntroOffer {
                parts.append(
                    ScreenLocalizedStrings.formatIntroSummary(
                        paymentMode: intro.paymentMode.rawValue,
                        localizedPrice: intro.localizedPriceString,
                        periodCount: intro.periodCount,
                        periodValue: intro.period.value,
                        periodUnit: intro.period.unit.rawValue,
                        language: language
                    )
                )
            } else {
                parts.append(ScreenLocalizedStrings.introIneligible(language: language))
            }
        }
        if !terms.promotionalOffers.isEmpty {
            parts.append(ScreenLocalizedStrings.promoOffersCount(terms.promotionalOffers.count, language: language))
        }
        return parts.joined(separator: " · ")
    }
}

/// Injectable checkout adapter connecting `ScreenPresentationSession` to StoreKit 2 SPI calls.
@MainActor
struct ScreenCheckoutClient {
    let resolvePackage: @MainActor (_ offeringKey: String?, _ packageKey: String) -> AppActorPackage?
    let fetchFreshTerms: @MainActor (AppActorPackage) async throws -> ScreenFreshCheckoutPayload
    let executePurchase: @MainActor (ScreenFreshCheckoutPayload, AppActorScreenContext?) async throws -> AppActorPurchaseResult
    let restorePurchases: @MainActor () async throws -> AppActorCustomerInfo

    init(
        resolvePackage: @escaping @MainActor (_ offeringKey: String?, _ packageKey: String) -> AppActorPackage?,
        fetchFreshTerms: @escaping @MainActor (AppActorPackage) async throws -> ScreenFreshCheckoutPayload,
        executePurchase: @escaping @MainActor (ScreenFreshCheckoutPayload, AppActorScreenContext?) async throws -> AppActorPurchaseResult,
        restorePurchases: @escaping @MainActor () async throws -> AppActorCustomerInfo
    ) {
        self.resolvePackage = resolvePackage
        self.fetchFreshTerms = fetchFreshTerms
        self.executePurchase = executePurchase
        self.restorePurchases = restorePurchases
    }

    static var live: ScreenCheckoutClient {
        ScreenCheckoutClient(
            resolvePackage: { offeringKey, packageKey in
                guard let offerings = AppActor.shared.cachedOfferings else { return nil }
                return Self.lookupPackage(in: offerings, offeringKey: offeringKey, packageKey: packageKey)
            },
            fetchFreshTerms: { package in
                let fresh = try await AppActor.shared.fetchFreshScreenProduct(for: package)
                return ScreenFreshCheckoutPayload(
                    package: fresh.package,
                    terms: fresh.terms,
                    freshProduct: fresh
                )
            },
            executePurchase: { payload, screenContext in
                guard let freshProduct = payload.freshProduct else {
                    throw AppActorScreens.ScreenError.failed("Fresh StoreKit product unavailable for checkout")
                }
                return try await AppActor.shared.purchaseFreshProductForScreens(
                    freshProduct,
                    quantity: 1,
                    screenContext: screenContext
                )
            },
            restorePurchases: {
                try await AppActor.shared.restorePurchases()
            }
        )
    }

    /// Strict lookup matching `offeringKey` (or `.current`) and `AppActorPackage.lookupKey` only.
    /// Never falls back to `package.id`, `productId`, or `packageType`.
    nonisolated static func lookupPackage(
        in offerings: AppActorOfferings,
        offeringKey: String?,
        packageKey: String
    ) -> AppActorPackage? {
        let trimmedKey = packageKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return nil }
        let trimmedOffering = offeringKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let offering: AppActorOffering?
        if let trimmedOffering, !trimmedOffering.isEmpty {
            offering = offerings.offering(trimmedOffering)
        } else {
            offering = offerings.current
        }
        return offering?.package(lookupKey: trimmedKey)
    }

    /// Compares actual SKU identity (`storeProductId`), displayed price, currency, renewal period,
    /// intro offer, eligibility, and promo offers. Never compares `package.id`.
    /// Returns `false` when `displayed` is missing so unverified terms require confirmation.
    nonisolated static func termsMatch(
        displayed: AppActorScreenPackageTerms?,
        live: AppActorScreenPackageTerms
    ) -> Bool {
        guard let displayed else { return false }
        guard displayed.storeProductId == live.storeProductId else { return false }
        return displayed == live
    }

    nonisolated static func mapPurchaseResult(
        _ result: AppActorPurchaseResult,
        packageKey: String,
        productId: String
    ) -> ScreenPurchaseOutcome {
        switch result {
        case .success(let customer, let purchase):
            return .init(
                status: .success, packageKey: packageKey, productId: purchase?.productId ?? productId,
                transactionId: purchase?.transactionId, activeEntitlementKeys: customer.activeEntitlementKeys
            )
        case .queued(let customer, let purchase):
            return .init(
                status: .queued, packageKey: packageKey, productId: purchase?.productId ?? productId,
                transactionId: purchase?.transactionId, activeEntitlementKeys: customer?.activeEntitlementKeys
            )
        case .pending:
            return .init(status: .pending, packageKey: packageKey, productId: productId)
        case .cancelled:
            return .init(status: .cancelled, packageKey: packageKey, productId: productId)
        }
    }

    nonisolated static func mapPurchaseError(
        _ error: Error, packageKey: String, productId: String
    ) -> ScreenPurchaseOutcome {
        if isCancellation(error) {
            return .init(status: .cancelled, packageKey: packageKey, productId: productId)
        }
        let sdkError = error as? AppActorError
        return .init(
            status: .failed, packageKey: packageKey, productId: productId,
            code: sdkError.map(checkoutErrorCode), message: sdkError?.message ?? error.localizedDescription
        )
    }

    nonisolated static func mapRestoreError(_ error: Error) -> ScreenRestoreOutcome {
        if isCancellation(error) {
            return .init(status: .cancelled)
        }
        let sdkError = error as? AppActorError
        return .init(
            status: .failed, code: sdkError.map(checkoutErrorCode),
            message: sdkError?.message ?? error.localizedDescription
        )
    }

    private nonisolated static func checkoutErrorCode(_ error: AppActorError) -> String {
        if let code = error.code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return code
        }
        return AppActorBridgeError(from: error).code
    }

    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        if case .userCancelled? = error as? StoreKitError { return true }
        return error is CancellationError
    }
}
