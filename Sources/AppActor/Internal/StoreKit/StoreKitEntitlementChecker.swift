import Foundation
import StoreKit

/// Lightweight snapshot of a verified StoreKit 2 entitlement transaction for offline derivation.
struct AppActorOfflineStoreKitEntitlement: Sendable, Equatable {
    let productId: String
    let originalPurchaseDate: Date?
    let expirationDate: Date?
    let ownershipType: AppActorOwnershipType
    let periodType: AppActorPeriodType
    let isSandbox: Bool?
    let isSubscription: Bool

    init(
        productId: String,
        originalPurchaseDate: Date? = nil,
        expirationDate: Date? = nil,
        ownershipType: AppActorOwnershipType = .unknown,
        periodType: AppActorPeriodType = .unknown,
        isSandbox: Bool? = nil,
        isSubscription: Bool = false
    ) {
        self.productId = productId
        self.originalPurchaseDate = originalPurchaseDate
        self.expirationDate = expirationDate
        self.ownershipType = ownershipType
        self.periodType = periodType
        self.isSandbox = isSandbox
        self.isSubscription = isSubscription
    }

    static func resolvePeriodType(
        productType: Product.ProductType,
        offerType: Transaction.OfferType?,
        offerPaymentModeRaw: String?,
        price: Decimal? = nil
    ) -> AppActorPeriodType {
        if productType == .nonConsumable {
            return .lifetime
        }
        if let normalizedMode = offerPaymentModeRaw?.uppercased().replacingOccurrences(of: "_", with: "") {
            switch normalizedMode {
            case "FREETRIAL":
                return .trial
            case "PAYASYOUGO", "PAYUPFRONT":
                return .intro
            default:
                break
            }
        }
        guard let offerType else {
            return .normal
        }
        switch offerType {
        case .introductory:
            if let price, price > 0 {
                return .intro
            }
            return .trial
        case .promotional, .code:
            return .intro
        default:
            return .normal
        }
    }

    init(transaction txn: Transaction) {
        let offerType: Transaction.OfferType?
        let offerPaymentModeRaw: String?
        if #available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, *) {
            offerType = txn.offer?.type
            offerPaymentModeRaw = txn.offer?.paymentMode?.rawValue
        } else {
            offerType = txn.offerType
            offerPaymentModeRaw = txn.offerPaymentModeStringRepresentation
        }
        let resolvedPeriodType = Self.resolvePeriodType(
            productType: txn.productType,
            offerType: offerType,
            offerPaymentModeRaw: offerPaymentModeRaw,
            price: txn.price
        )
        self.init(
            productId: txn.productID,
            originalPurchaseDate: txn.originalPurchaseDate,
            expirationDate: txn.expirationDate,
            ownershipType: txn.ownershipType == .familyShared ? .familyShared : .purchased,
            periodType: resolvedPeriodType,
            isSandbox: AppActorASATransactionSupport.resolveEnvironment(for: txn, jwsPayload: nil) == .sandbox,
            isSubscription: txn.productType == .autoRenewable || txn.productType == .nonRenewable
        )
    }
}

/// Protocol for checking active entitlements via StoreKit 2.
/// Enables mocking in tests (real SK2 transactions aren't available in unit tests).
protocol AppActorStoreKitEntitlementCheckerProtocol: Sendable {
    /// Returns `true` if there is at least one active, verified entitlement for `expectedAppAccountToken`.
    func hasActiveEntitlement(expectedAppAccountToken: UUID?) async -> Bool
    /// Returns the set of product IDs with active, verified entitlements for `expectedAppAccountToken`.
    func activeProductIds(expectedAppAccountToken: UUID?) async -> Set<String>
    /// Returns rich metadata for active, verified entitlements for `expectedAppAccountToken`.
    func activeTransactions(expectedAppAccountToken: UUID?) async -> [AppActorOfflineStoreKitEntitlement]
}

extension AppActorStoreKitEntitlementCheckerProtocol {
    func activeTransactions(expectedAppAccountToken: UUID?) async -> [AppActorOfflineStoreKitEntitlement] {
        await activeProductIds(expectedAppAccountToken: expectedAppAccountToken)
            .sorted()
            .map { AppActorOfflineStoreKitEntitlement(productId: $0) }
    }
}

/// Default implementation that reads `Transaction.currentEntitlements`.
struct AppActorStoreKitEntitlementChecker: AppActorStoreKitEntitlementCheckerProtocol {
    var storage: (any AppActorPaymentStorage)? = nil

    func hasActiveEntitlement(expectedAppAccountToken: UUID?) async -> Bool {
        let previous = storage?.previousTokens(for: expectedAppAccountToken) ?? []
        let now = AppActorClock.calibratedNow()
        for await result in Transaction.currentEntitlements {
            if case .verified(let txn) = result,
               Self.isTransactionEligible(
                   revocationDate: txn.revocationDate,
                   isUpgraded: txn.isUpgraded,
                   expirationDate: txn.expirationDate,
                   transactionAppAccountToken: txn.appAccountToken,
                   expectedAppAccountToken: expectedAppAccountToken,
                   previousTokens: previous,
                   now: now
               ) {
                return true
            }
        }
        return false
    }

    func activeTransactions(expectedAppAccountToken: UUID?) async -> [AppActorOfflineStoreKitEntitlement] {
        let previous = storage?.previousTokens(for: expectedAppAccountToken) ?? []
        let now = AppActorClock.calibratedNow()
        var transactions: [AppActorOfflineStoreKitEntitlement] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let txn) = result,
               Self.isTransactionEligible(
                   revocationDate: txn.revocationDate,
                   isUpgraded: txn.isUpgraded,
                   expirationDate: txn.expirationDate,
                   transactionAppAccountToken: txn.appAccountToken,
                   expectedAppAccountToken: expectedAppAccountToken,
                   previousTokens: previous,
                   now: now
               ) {
                transactions.append(AppActorOfflineStoreKitEntitlement(transaction: txn))
            }
        }
        return transactions
    }

    func activeProductIds(expectedAppAccountToken: UUID?) async -> Set<String> {
        Set(await activeTransactions(expectedAppAccountToken: expectedAppAccountToken).map(\.productId))
    }

    /// Returns whether a verified StoreKit 2 entitlement transaction belongs to the current user
    /// and is non-revoked, non-upgraded, and unexpired at `now`.
    static func isTransactionEligible(
        revocationDate: Date?,
        isUpgraded: Bool,
        expirationDate: Date?,
        transactionAppAccountToken: UUID?,
        expectedAppAccountToken: UUID?,
        previousTokens: Set<UUID> = [],
        now: Date = AppActorClock.calibratedNow()
    ) -> Bool {
        guard revocationDate == nil, !isUpgraded else {
            return false
        }
        if let expirationDate, expirationDate <= now {
            return false
        }
        if let expectedAppAccountToken, let transactionAppAccountToken {
            return transactionAppAccountToken == expectedAppAccountToken || previousTokens.contains(transactionAppAccountToken)
        }
        return true
    }
}
