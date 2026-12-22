import Foundation
import StoreKit
@testable import AppActor

/// Mock StoreKit product fetcher for testing.
/// Moved from OfferingsManagerTests to shared location.
final class MockStoreKitProductFetcher: AppActorStoreKitProductFetcherProtocol, @unchecked Sendable {
    var fetchHandler: ((Set<String>) async throws -> [String: Product])?
    var fetchCalls: [Set<String>] = []

    func fetchProducts(for ids: Set<String>) async throws -> [String: Product] {
        fetchCalls.append(ids)
        if let handler = fetchHandler {
            return try await handler(ids)
        }
        // Default: return empty (no real StoreKit products in unit tests)
        return [:]
    }
}

/// Mock StoreKit entitlement checker for testing.
/// Moved from CustomerManagerTests to shared location.
final class MockStoreKitEntitlementChecker: AppActorStoreKitEntitlementCheckerProtocol, @unchecked Sendable {
    var result: Bool = false
    var productIds: Set<String> = []
    var activeProductIdsHandler: (() async -> Set<String>)?
    var activeTransactionsHandler: (@Sendable () async -> [AppActorOfflineStoreKitEntitlement])?
    private let queue = DispatchQueue(label: "mock.sk.checker.lock")
    private var _capturedExpectedTokens: [UUID?] = []
    var capturedExpectedTokens: [UUID?] { queue.sync { _capturedExpectedTokens } }

    func hasActiveEntitlement(expectedAppAccountToken: UUID?) async -> Bool {
        queue.sync { _capturedExpectedTokens.append(expectedAppAccountToken) }
        return result
    }

    func activeProductIds(expectedAppAccountToken: UUID?) async -> Set<String> {
        queue.sync { _capturedExpectedTokens.append(expectedAppAccountToken) }
        if let activeProductIdsHandler {
            return await activeProductIdsHandler()
        }
        return productIds
    }

    func activeTransactions(expectedAppAccountToken: UUID?) async -> [AppActorOfflineStoreKitEntitlement] {
        if let activeTransactionsHandler {
            queue.sync { _capturedExpectedTokens.append(expectedAppAccountToken) }
            return await activeTransactionsHandler()
        }
        return await activeProductIds(expectedAppAccountToken: expectedAppAccountToken)
            .sorted()
            .map { AppActorOfflineStoreKitEntitlement(productId: $0) }
    }
}
