import XCTest
@testable import AppActorPlugin
import AppActor

@MainActor
final class PluginCustomerInfoParityTests: XCTestCase {

    func testEntitlementEncodingUsesCanonicalStatusAndPurchaseDates() throws {
        let originalPurchaseDate = Date(timeIntervalSince1970: 1_710_000_000)
        let renewedAt = Date(timeIntervalSince1970: 1_712_000_000)
        let entitlement = AppActorEntitlementInfo(
            id: "premium",
            isActive: true,
            productID: "com.app.monthly",
            originalPurchaseDate: originalPurchaseDate,
            ownershipType: .purchased,
            periodType: .monthly,
            willRenew: true,
            subscriptionStatus: .gracePeriod,
            store: .appStore,
            renewedAt: renewedAt
        )
        let payload = try encodedEntitlement(from: entitlement)

        XCTAssertEqual(payload["status"] as? String, "grace")
        XCTAssertEqual(payload["subscription_status"] as? String, "grace")
        XCTAssertEqual(payload["purchase_date"] as? String, AppActorPluginCoder.isoDateFormatter.string(from: originalPurchaseDate))
        XCTAssertEqual(payload["latest_purchase_date"] as? String, AppActorPluginCoder.isoDateFormatter.string(from: renewedAt))
        XCTAssertEqual(payload["original_purchase_date"] as? String, AppActorPluginCoder.isoDateFormatter.string(from: originalPurchaseDate))
    }

    func testActiveEntitlementWithoutSubscriptionStatusFallsBackToActiveAndOriginalPurchaseDate() throws {
        let originalPurchaseDate = Date(timeIntervalSince1970: 1_710_000_000)
        let entitlement = AppActorEntitlementInfo(
            id: "premium",
            isActive: true,
            productID: "com.app.lifetime",
            originalPurchaseDate: originalPurchaseDate,
            ownershipType: .purchased,
            periodType: .lifetime,
            willRenew: false,
            store: .appStore
        )
        let payload = try encodedEntitlement(from: entitlement)
        let expectedDate = AppActorPluginCoder.isoDateFormatter.string(from: originalPurchaseDate)

        XCTAssertEqual(payload["status"] as? String, "active")
        XCTAssertEqual(payload["purchase_date"] as? String, expectedDate)
        XCTAssertEqual(payload["latest_purchase_date"] as? String, expectedDate)
    }

    func testGraceAliasAndNonSubscriptionBasePlan() throws {
        let sub = AppActorSubscriptionInfo(productIdentifier: "monthly", isActive: true, status: "grace_period")
        XCTAssertEqual(PluginSubscriptionInfo(from: sub).status, "grace")
        let purchase = AppActorNonSubscription(productIdentifier: "coins", basePlanId: "pack")
        let payload = try encodedJSONObject(PluginNonSubscription(from: purchase))
        XCTAssertEqual(payload["base_plan_id"] as? String, "pack")
    }

    func testNonSubscriptionEncodesOriginalTransactionIdentifierForParity() throws {
        let nonSubscription = AppActorNonSubscription(
            productIdentifier: "com.app.coins",
            storeTransactionIdentifier: "txn_123",
            originalTransactionIdentifier: "orig_456"
        )
        let payload = try encodedJSONObject(PluginNonSubscription(from: nonSubscription))

        // Mirrors the Android surrogate + Dart model wire key (flutter-6).
        XCTAssertEqual(payload["original_transaction_identifier"] as? String, "orig_456")
        XCTAssertEqual(payload["store_transaction_identifier"] as? String, "txn_123")
    }

    func testNonSubscriptionOmitsOriginalTransactionIdentifierWhenNil() throws {
        let nonSubscription = AppActorNonSubscription(productIdentifier: "com.app.coins")
        let payload = try encodedJSONObject(PluginNonSubscription(from: nonSubscription))

        // The additive field must stay byte-identical to the pre-flutter-6 wire when
        // nil: the key is omitted, not emitted as null (every backend non-subscription
        // leaves originalTransactionIdentifier nil today).
        XCTAssertFalse(payload.keys.contains("base_plan_id"))
        XCTAssertFalse(payload.keys.contains("original_transaction_identifier"))
    }

    func testPurchaseResultQueuedSerializesStatusQueuedAndQuantity() throws {
        let purchaseInfo = AppActorPurchaseInfo(
            store: .appStore,
            productId: "com.app.coins",
            transactionId: "tx_q1",
            originalTransactionId: "tx_q1",
            purchaseDate: Date(timeIntervalSince1970: 1_710_000_000),
            isSandbox: false,
            quantity: 3
        )
        let payload = try encodedJSONObject(
            PluginPurchaseResult(from: .queued(customerInfo: nil, purchaseInfo: purchaseInfo))
        )
        XCTAssertEqual(payload["status"] as? String, "queued")
        let infoPayload = try XCTUnwrap(payload["purchase_info"] as? [String: Any])
        XCTAssertEqual(infoPayload["product_id"] as? String, "com.app.coins")
        XCTAssertEqual(infoPayload["quantity"] as? Int, 3)
    }

    private func encodedEntitlement(from entitlement: AppActorEntitlementInfo) throws -> [String: Any] {
        let customerInfo = AppActorCustomerInfo(
            entitlements: [entitlement.id: entitlement],
            snapshotDate: .distantPast
        )
        let payload = try encodedJSONObject(PluginCustomerInfo(from: customerInfo))
        let entitlements = try XCTUnwrap(payload["entitlements"] as? [String: Any])
        return try XCTUnwrap(entitlements[entitlement.id] as? [String: Any])
    }

    private func encodedJSONObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try AppActorPluginCoder.encoder.encode(value)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
