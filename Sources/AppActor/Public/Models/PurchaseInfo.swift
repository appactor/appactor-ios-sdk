import Foundation

/// Store-agnostic purchase metadata returned after a successful native purchase.
public struct AppActorPurchaseInfo: Sendable, Codable, Equatable {
    public let store: AppActorStore
    public let productId: String
    public let transactionId: String?
    public let originalTransactionId: String?
    public let purchaseDate: Date?
    public let isSandbox: Bool
    public let quantity: Int

    public init(
        store: AppActorStore,
        productId: String,
        transactionId: String? = nil,
        originalTransactionId: String? = nil,
        purchaseDate: Date? = nil,
        isSandbox: Bool = false,
        quantity: Int = 1
    ) {
        self.store = store
        self.productId = productId
        self.transactionId = transactionId
        self.originalTransactionId = originalTransactionId
        self.purchaseDate = purchaseDate
        self.isSandbox = isSandbox
        self.quantity = quantity
    }

    private enum CodingKeys: String, CodingKey {
        case store, productId, transactionId, originalTransactionId, purchaseDate, isSandbox, quantity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        store = try c.decode(AppActorStore.self, forKey: .store)
        productId = try c.decode(String.self, forKey: .productId)
        transactionId = try c.decodeIfPresent(String.self, forKey: .transactionId)
        originalTransactionId = try c.decodeIfPresent(String.self, forKey: .originalTransactionId)
        purchaseDate = try c.decodeIfPresent(Date.self, forKey: .purchaseDate)
        isSandbox = (try? c.decodeIfPresent(Bool.self, forKey: .isSandbox)) ?? false
        quantity = (try? c.decodeIfPresent(Int.self, forKey: .quantity)) ?? 1
    }
}
