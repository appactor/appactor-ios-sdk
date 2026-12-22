import Foundation
import AppActor

private func dateString(_ date: Date?) -> String? {
    date.map { AppActorPluginCoder.isoDateFormatter.string(from: $0) }
}

private func subscriptionStatusWireValue(_ value: AppActorSubscriptionStatus?) -> String? {
    guard let value else { return nil }
    switch value {
    case .active: return "active"
    case .gracePeriod: return "grace"
    case .billingRetry: return "billing_retry"
    case .paused: return "paused"
    case .onHold: return "on_hold"
    case .expired: return "expired"
    case .revoked: return "revoked"
    case .upgraded: return "upgraded"
    case .unknown: return "unknown"
    }
}

private func entitlementStatus(_ entitlement: AppActorEntitlementInfo) -> String? {
    subscriptionStatusWireValue(entitlement.subscriptionStatus)
        ?? (entitlement.isActive ? "active" : nil)
}

private func entitlementPurchaseDate(_ entitlement: AppActorEntitlementInfo) -> String? {
    dateString(entitlement.originalPurchaseDate ?? entitlement.renewedAt ?? entitlement.startsAt)
}

private func entitlementLatestPurchaseDate(_ entitlement: AppActorEntitlementInfo) -> String? {
    dateString(entitlement.renewedAt ?? entitlement.originalPurchaseDate ?? entitlement.startsAt)
}

// MARK: - CustomerInfo Surrogate

/// Encodable surrogate that maps `AppActorCustomerInfo` to the wire format
/// expected by the Flutter SDK. Mirrors Android's `CustomerInfoSurrogate`.
struct PluginCustomerInfo: Encodable, Sendable {
    let entitlements: [String: PluginEntitlementInfo]
    let subscriptions: [String: PluginSubscriptionInfo]
    let nonSubscriptions: [String: [PluginNonSubscription]]
    let consumableBalances: [String: Int]?
    let tokenBalance: PluginTokenBalance?
    let snapshotDate: String?
    let appUserId: String?
    let requestId: String?
    let requestDate: String?
    let firstSeen: String?
    let lastSeen: String?
    let managementUrl: String?
    let duplicateSubscriptionStores: [String]?
    let isComputedOffline: Bool
    let verification: String
    let productEntitlements: [String: [String]]?
    let activeEntitlementKeys: Set<String>

    init(from info: AppActorCustomerInfo) {
        self.entitlements = info.entitlements.mapValues { PluginEntitlementInfo(from: $0) }
        self.subscriptions = info.subscriptions.mapValues { PluginSubscriptionInfo(from: $0) }
        self.nonSubscriptions = info.nonSubscriptions.mapValues { $0.map { PluginNonSubscription(from: $0) } }
        self.consumableBalances = info.consumableBalances
        self.tokenBalance = info.tokenBalance.map { PluginTokenBalance(from: $0) }
        self.snapshotDate = dateString(info.snapshotDate)
        self.appUserId = info.appUserId
        self.requestId = info.requestId
        self.requestDate = dateString(info.requestDate)
        self.firstSeen = dateString(info.firstSeen)
        self.lastSeen = dateString(info.lastSeen)
        self.managementUrl = info.managementUrl
        self.duplicateSubscriptionStores = info.duplicateSubscriptionStores
        self.isComputedOffline = info.isComputedOffline
        self.verification = info.verification.rawValue
        self.productEntitlements = info.productEntitlements
        self.activeEntitlementKeys = info.activeEntitlementKeys
    }
}

// MARK: - EntitlementInfo Surrogate

struct PluginEntitlementInfo: Encodable, Sendable {
    let identifier: String
    let isActive: Bool
    let status: String?
    let productIdentifier: String?
    let grantedBy: String?
    let ownershipType: String
    let periodType: String
    let willRenew: Bool
    let subscriptionStatus: String?
    let store: String?
    let basePlanId: String?
    let offerId: String?
    let isSandbox: Bool?
    let cancellationReason: String?
    let purchaseDate: String?
    let startsAt: String?
    let latestPurchaseDate: String?
    let originalPurchaseDate: String?
    let expirationDate: String?
    let gracePeriodExpiresAt: String?
    let billingIssueDetectedAt: String?
    let unsubscribeDetectedAt: String?
    let renewedAt: String?
    let activePromotionalOfferType: String?
    let activePromotionalOfferId: String?

    init(from e: AppActorEntitlementInfo) {
        self.identifier = e.id
        self.isActive = e.isActive
        self.status = entitlementStatus(e)
        self.productIdentifier = e.productID
        self.grantedBy = e.grantedBy
        self.ownershipType = e.ownershipType.rawValue
        self.periodType = e.periodType.rawValue
        self.willRenew = e.willRenew
        self.subscriptionStatus = subscriptionStatusWireValue(e.subscriptionStatus)
        self.store = e.store?.rawValue
        self.basePlanId = e.basePlanId
        self.offerId = e.offerId
        self.isSandbox = e.isSandbox
        self.cancellationReason = e.cancellationReason?.rawValue
        self.purchaseDate = entitlementPurchaseDate(e)
        self.startsAt = dateString(e.startsAt)
        self.latestPurchaseDate = entitlementLatestPurchaseDate(e)
        self.originalPurchaseDate = dateString(e.originalPurchaseDate)
        self.expirationDate = dateString(e.expirationDate)
        self.gracePeriodExpiresAt = dateString(e.gracePeriodExpiresAt)
        self.billingIssueDetectedAt = dateString(e.billingIssueDetectedAt)
        self.unsubscribeDetectedAt = dateString(e.unsubscribeDetectedAt)
        self.renewedAt = dateString(e.renewedAt)
        self.activePromotionalOfferType = e.activePromotionalOfferType
        self.activePromotionalOfferId = e.activePromotionalOfferId
    }
}

// MARK: - SubscriptionInfo Surrogate

struct PluginSubscriptionInfo: Encodable, Sendable {
    let subscriptionKey: String
    let productIdentifier: String
    let store: String?
    let basePlanId: String?
    let offerId: String?
    let isActive: Bool
    let expiresDate: String?
    let purchaseDate: String?
    let startsAt: String?
    let periodType: String?
    let status: String?
    let autoRenew: Bool?
    let isSandbox: Bool?
    let gracePeriodExpiresAt: String?
    let unsubscribeDetectedAt: String?
    let cancellationReason: String?
    let renewedAt: String?
    let originalTransactionId: String?
    let latestTransactionId: String?
    let activePromotionalOfferType: String?
    let activePromotionalOfferId: String?

    init(from s: AppActorSubscriptionInfo) {
        self.subscriptionKey = s.subscriptionKey
        self.productIdentifier = s.productIdentifier
        self.store = s.store?.rawValue
        self.basePlanId = s.basePlanId
        self.offerId = s.offerId
        self.isActive = s.isActive
        self.expiresDate = dateString(s.expiresDate)
        self.purchaseDate = dateString(s.purchaseDate)
        self.startsAt = dateString(s.startsAt)
        self.periodType = s.periodType?.rawValue
        self.status = s.isInGracePeriod ? "grace" : s.status
        self.autoRenew = s.autoRenew
        self.isSandbox = s.isSandbox
        self.gracePeriodExpiresAt = dateString(s.gracePeriodExpiresAt)
        self.unsubscribeDetectedAt = dateString(s.unsubscribeDetectedAt)
        self.cancellationReason = s.cancellationReason?.rawValue
        self.renewedAt = dateString(s.renewedAt)
        self.originalTransactionId = s.originalTransactionId
        self.latestTransactionId = s.latestTransactionId
        self.activePromotionalOfferType = s.activePromotionalOfferType
        self.activePromotionalOfferId = s.activePromotionalOfferId
    }
}

// MARK: - NonSubscription Surrogate

struct PluginNonSubscription: Encodable, Sendable {
    let productIdentifier: String
    let basePlanId: String?
    let offerId: String?
    let store: String?
    let purchaseDate: String?
    let storeTransactionIdentifier: String?
    // Emits the `original_transaction_identifier` wire key (via convertToSnakeCase)
    // to match the Android surrogate and the Dart model (flutter-6).
    let originalTransactionIdentifier: String?
    let isSandbox: Bool?
    let isConsumable: Bool?
    let isRefund: Bool?

    init(from n: AppActorNonSubscription) {
        self.productIdentifier = n.productIdentifier
        self.basePlanId = n.basePlanId
        self.offerId = n.offerId
        self.store = n.store?.rawValue
        self.purchaseDate = dateString(n.purchaseDate)
        self.storeTransactionIdentifier = n.storeTransactionIdentifier
        self.originalTransactionIdentifier = n.originalTransactionIdentifier
        self.isSandbox = n.isSandbox
        self.isConsumable = n.isConsumable
        self.isRefund = n.isRefund
    }
}

// MARK: - TokenBalance Surrogate

struct PluginTokenBalance: Encodable, Sendable {
    let renewable: Int
    let nonRenewable: Int
    let total: Int

    init(from t: AppActorTokenBalance) {
        self.renewable = t.renewable
        self.nonRenewable = t.nonRenewable
        self.total = t.total
    }
}

// MARK: - PurchaseInfo Surrogate

struct PluginPurchaseInfo: Encodable, Sendable {
    let store: String
    let productId: String
    let transactionId: String?
    let originalTransactionId: String?
    let purchaseDate: String?
    let isSandbox: Bool
    let quantity: Int

    init(from p: AppActorPurchaseInfo) {
        self.store = p.store.rawValue
        self.productId = p.productId
        self.transactionId = p.transactionId
        self.originalTransactionId = p.originalTransactionId
        self.purchaseDate = dateString(p.purchaseDate)
        self.isSandbox = p.isSandbox
        self.quantity = p.quantity
    }
}
