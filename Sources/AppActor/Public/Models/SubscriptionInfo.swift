import Foundation

/// Top-level subscription record returned in payment mode.
///
/// Replaces the old nested `AppActorCustomerInfo.Subscription`. Contains
/// the full server-authoritative subscription state for a single subscription key.
/// Dates accept both ISO-8601 strings from legacy caches and native Codable dates.
public struct AppActorSubscriptionInfo: Sendable, Codable, Equatable {

    /// Opaque subscription key used by the backend map. Can be compound on Android.
    public let subscriptionKey: String
    public let productIdentifier: String
    public let basePlanId: String?
    public let offerId: String?
    private let storedIsActive: Bool
    public var isActive: Bool { isActive(at: AppActorClock.calibratedNow()) }

    func isActive(at date: Date) -> Bool {
        guard storedIsActive else { return false }
        if let state = AppActorSubscriptionStatus(serverStatus: status), state != .unknown, !state.isEntitled {
            return false
        }
        if isInGracePeriod {
            guard let gracePeriodExpiresAt else { return true }
            return max(expiresDate ?? .distantPast, gracePeriodExpiresAt) > date
        }
        return expiresDate.map { $0 > date } ?? true
    }
    public let expiresDate: Date?
    public let purchaseDate: Date?
    public let startsAt: Date?
    public let periodType: AppActorPeriodType?
    public let store: AppActorStore?
    public let status: String?
    public let autoRenew: Bool?
    public let isSandbox: Bool?
    public let gracePeriodExpiresAt: Date?
    public let unsubscribeDetectedAt: Date?
    public let cancellationReason: AppActorCancellationReason?
    public let renewedAt: Date?
    public let originalTransactionId: String?
    public let latestTransactionId: String?
    public let activePromotionalOfferType: String?
    public let activePromotionalOfferId: String?

    // MARK: - Computed Date Helpers

    /// Compatibility alias for `expiresDate`.
    public var expires: Date? { expiresDate }

    /// Compatibility alias for `purchaseDate`.
    public var purchased: Date? { purchaseDate }

    /// Compatibility alias for `startsAt`.
    public var starts: Date? { startsAt }

    /// Compatibility alias for `gracePeriodExpiresAt`.
    public var gracePeriodExpires: Date? { gracePeriodExpiresAt }

    /// Compatibility alias for `unsubscribeDetectedAt`.
    public var unsubscribeDetected: Date? { unsubscribeDetectedAt }

    /// Compatibility alias for `renewedAt`.
    public var renewed: Date? { renewedAt }

    // MARK: - Computed Convenience

    /// Whether this subscription will auto-renew.
    public var willRenew: Bool { autoRenew ?? false }

    /// Whether this subscription is currently in a grace period.
    public var isInGracePeriod: Bool { AppActorSubscriptionStatus(serverStatus: status) == .gracePeriod }

    /// Whether this subscription is a free trial.
    public var isTrial: Bool { periodType == .trial }

    // MARK: - Initializer

    public init(
        subscriptionKey: String? = nil,
        productIdentifier: String,
        basePlanId: String? = nil,
        offerId: String? = nil,
        isActive: Bool,
        expiresDate: Date? = nil,
        purchaseDate: Date? = nil,
        startsAt: Date? = nil,
        periodType: AppActorPeriodType? = nil,
        store: AppActorStore? = nil,
        status: String? = nil,
        autoRenew: Bool? = nil,
        isSandbox: Bool? = nil,
        gracePeriodExpiresAt: Date? = nil,
        unsubscribeDetectedAt: Date? = nil,
        cancellationReason: AppActorCancellationReason? = nil,
        renewedAt: Date? = nil,
        originalTransactionId: String? = nil,
        latestTransactionId: String? = nil,
        activePromotionalOfferType: String? = nil,
        activePromotionalOfferId: String? = nil
    ) {
        self.subscriptionKey = subscriptionKey ?? productIdentifier
        self.productIdentifier = productIdentifier
        self.basePlanId = basePlanId
        self.offerId = offerId
        self.storedIsActive = isActive
        self.expiresDate = expiresDate
        self.purchaseDate = purchaseDate
        self.startsAt = startsAt
        self.periodType = periodType
        self.store = store
        self.status = status
        self.autoRenew = autoRenew
        self.isSandbox = isSandbox
        self.gracePeriodExpiresAt = gracePeriodExpiresAt
        self.unsubscribeDetectedAt = unsubscribeDetectedAt
        self.cancellationReason = cancellationReason
        self.renewedAt = renewedAt
        self.originalTransactionId = originalTransactionId
        self.latestTransactionId = latestTransactionId
        self.activePromotionalOfferType = activePromotionalOfferType
        self.activePromotionalOfferId = activePromotionalOfferId
    }

    private enum CodingKeys: String, CodingKey {
        case subscriptionKey
        case productIdentifier
        case productId
        case basePlanId
        case offerId
        case isActive
        case expiresDate
        case purchaseDate
        case startsAt
        case periodType
        case store
        case status
        case autoRenew
        case isSandbox
        case gracePeriodExpiresAt
        case unsubscribeDetectedAt
        case cancellationReason
        case renewedAt
        case originalTransactionId
        case latestTransactionId
        case activePromotionalOfferType
        case activePromotionalOfferId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProductIdentifier = try container.decodeIfPresent(String.self, forKey: .productIdentifier)
            ?? container.decodeIfPresent(String.self, forKey: .productId)
            ?? ""

        self.init(
            subscriptionKey: try container.decodeIfPresent(String.self, forKey: .subscriptionKey) ?? decodedProductIdentifier,
            productIdentifier: decodedProductIdentifier,
            basePlanId: try container.decodeIfPresent(String.self, forKey: .basePlanId),
            offerId: try container.decodeIfPresent(String.self, forKey: .offerId),
            isActive: try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? false,
            expiresDate: container.customerDate(forKey: .expiresDate),
            purchaseDate: container.customerDate(forKey: .purchaseDate),
            startsAt: container.customerDate(forKey: .startsAt),
            periodType: try container.decodeIfPresent(AppActorPeriodType.self, forKey: .periodType),
            store: try container.decodeIfPresent(AppActorStore.self, forKey: .store),
            status: try container.decodeIfPresent(String.self, forKey: .status),
            autoRenew: try container.decodeIfPresent(Bool.self, forKey: .autoRenew),
            isSandbox: try container.decodeIfPresent(Bool.self, forKey: .isSandbox),
            gracePeriodExpiresAt: container.customerDate(forKey: .gracePeriodExpiresAt),
            unsubscribeDetectedAt: container.customerDate(forKey: .unsubscribeDetectedAt),
            cancellationReason: try container.decodeIfPresent(AppActorCancellationReason.self, forKey: .cancellationReason),
            renewedAt: container.customerDate(forKey: .renewedAt),
            originalTransactionId: try container.decodeIfPresent(String.self, forKey: .originalTransactionId),
            latestTransactionId: try container.decodeIfPresent(String.self, forKey: .latestTransactionId),
            activePromotionalOfferType: try container.decodeIfPresent(String.self, forKey: .activePromotionalOfferType),
            activePromotionalOfferId: try container.decodeIfPresent(String.self, forKey: .activePromotionalOfferId)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(subscriptionKey, forKey: .subscriptionKey)
        try container.encode(productIdentifier, forKey: .productIdentifier)
        try container.encodeIfPresent(basePlanId, forKey: .basePlanId)
        try container.encodeIfPresent(offerId, forKey: .offerId)
        try container.encode(storedIsActive, forKey: .isActive)
        try container.encodeIfPresent(expiresDate, forKey: .expiresDate)
        try container.encodeIfPresent(purchaseDate, forKey: .purchaseDate)
        try container.encodeIfPresent(startsAt, forKey: .startsAt)
        try container.encodeIfPresent(periodType, forKey: .periodType)
        try container.encodeIfPresent(store, forKey: .store)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(autoRenew, forKey: .autoRenew)
        try container.encodeIfPresent(isSandbox, forKey: .isSandbox)
        try container.encodeIfPresent(gracePeriodExpiresAt, forKey: .gracePeriodExpiresAt)
        try container.encodeIfPresent(unsubscribeDetectedAt, forKey: .unsubscribeDetectedAt)
        try container.encodeIfPresent(cancellationReason, forKey: .cancellationReason)
        try container.encodeIfPresent(renewedAt, forKey: .renewedAt)
        try container.encodeIfPresent(originalTransactionId, forKey: .originalTransactionId)
        try container.encodeIfPresent(latestTransactionId, forKey: .latestTransactionId)
        try container.encodeIfPresent(activePromotionalOfferType, forKey: .activePromotionalOfferType)
        try container.encodeIfPresent(activePromotionalOfferId, forKey: .activePromotionalOfferId)
    }
}
