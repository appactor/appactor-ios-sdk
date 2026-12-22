import Foundation

/// Top-level non-subscription purchase record returned in payment mode.
///
/// Replaces the old nested `AppActorCustomerInfo.NonSubscription`. Represents
/// a one-time purchase (consumable or non-consumable) from the server.
public struct AppActorNonSubscription: Sendable, Codable, Equatable {

    public let productIdentifier: String
    public let basePlanId: String?
    public let offerId: String?
    public let purchaseDate: Date?
    public let store: AppActorStore?
    public let isSandbox: Bool?
    public let isConsumable: Bool?
    public let isRefund: Bool?
    public let storeTransactionIdentifier: String?
    public let originalTransactionIdentifier: String?

    // MARK: - Computed Date Helper

    /// Compatibility alias for `purchaseDate`.
    public var purchased: Date? { purchaseDate }

    // MARK: - Initializer

    public init(
        productIdentifier: String,
        basePlanId: String? = nil,
        offerId: String? = nil,
        purchaseDate: Date? = nil,
        store: AppActorStore? = nil,
        isSandbox: Bool? = nil,
        isConsumable: Bool? = nil,
        isRefund: Bool? = nil,
        storeTransactionIdentifier: String? = nil,
        originalTransactionIdentifier: String? = nil
    ) {
        self.productIdentifier = productIdentifier
        self.basePlanId = basePlanId
        self.offerId = offerId
        self.purchaseDate = purchaseDate
        self.store = store
        self.isSandbox = isSandbox
        self.isConsumable = isConsumable
        self.isRefund = isRefund
        self.storeTransactionIdentifier = storeTransactionIdentifier
        self.originalTransactionIdentifier = originalTransactionIdentifier
    }

    private enum CodingKeys: String, CodingKey {
        case productIdentifier
        case productId
        case basePlanId
        case offerId
        case purchaseDate
        case store
        case isSandbox
        case isConsumable
        case isRefund
        case storeTransactionIdentifier
        case originalTransactionIdentifier
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let productIdentifier = try container.decodeIfPresent(String.self, forKey: .productIdentifier)
            ?? container.decodeIfPresent(String.self, forKey: .productId)
            ?? ""

        self.init(
            productIdentifier: productIdentifier,
            basePlanId: try container.decodeIfPresent(String.self, forKey: .basePlanId),
            offerId: try container.decodeIfPresent(String.self, forKey: .offerId),
            purchaseDate: container.customerDate(forKey: .purchaseDate),
            store: try container.decodeIfPresent(AppActorStore.self, forKey: .store),
            isSandbox: try container.decodeIfPresent(Bool.self, forKey: .isSandbox),
            isConsumable: try container.decodeIfPresent(Bool.self, forKey: .isConsumable),
            isRefund: try container.decodeIfPresent(Bool.self, forKey: .isRefund),
            storeTransactionIdentifier: try container.decodeIfPresent(String.self, forKey: .storeTransactionIdentifier),
            originalTransactionIdentifier: try container.decodeIfPresent(String.self, forKey: .originalTransactionIdentifier)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(productIdentifier, forKey: .productIdentifier)
        try container.encodeIfPresent(basePlanId, forKey: .basePlanId)
        try container.encodeIfPresent(offerId, forKey: .offerId)
        try container.encodeIfPresent(purchaseDate, forKey: .purchaseDate)
        try container.encodeIfPresent(store, forKey: .store)
        try container.encodeIfPresent(isSandbox, forKey: .isSandbox)
        try container.encodeIfPresent(isConsumable, forKey: .isConsumable)
        try container.encodeIfPresent(isRefund, forKey: .isRefund)
        try container.encodeIfPresent(storeTransactionIdentifier, forKey: .storeTransactionIdentifier)
        try container.encodeIfPresent(originalTransactionIdentifier, forKey: .originalTransactionIdentifier)
    }
}
