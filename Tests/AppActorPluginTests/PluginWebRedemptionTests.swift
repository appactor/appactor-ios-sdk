import XCTest
@testable import AppActorPlugin
import AppActor

@MainActor
final class PluginWebRedemptionTests: XCTestCase {

    func testPluginCustomerInfoEncodesDuplicateSubscriptionStoresAndOmitsWhenNil() throws {
        let withDuplicates = AppActorCustomerInfo(
            snapshotDate: .distantPast,
            managementUrl: "https://billing.stripe.com/p",
            duplicateSubscriptionStores: ["app_store", "stripe"]
        )
        let encodedWith = try encodedJSONObject(PluginCustomerInfo(from: withDuplicates))
        XCTAssertEqual(encodedWith["management_url"] as? String, "https://billing.stripe.com/p")
        XCTAssertEqual(encodedWith["duplicate_subscription_stores"] as? [String], ["app_store", "stripe"])

        let withoutDuplicates = AppActorCustomerInfo(snapshotDate: .distantPast)
        let encodedWithout = try encodedJSONObject(PluginCustomerInfo(from: withoutDuplicates))
        XCTAssertFalse(encodedWithout.keys.contains("duplicate_subscription_stores"))
    }

    func testRedeemWebPurchaseMethodRegisteredAndValidatesInput() async throws {
        XCTAssertTrue(AppActorPlugin.shared.registeredMethods.contains("redeem_web_purchase"))

        // Missing both url and token -> error envelope
        let missing = await AppActorPluginRequestRouter.route(method: "redeem_web_purchase", jsonData: Data("{}".utf8))
        if case .error(let error) = missing {
            XCTAssertEqual(error.code, AppActorPluginError.decodingFailed)
        } else {
            XCTFail("Expected decoding error when neither url nor token provided")
        }

        // Invalid url -> structured invalid_token result
        let invalid = await AppActorPluginRequestRouter.route(
            method: "redeem_web_purchase",
            jsonData: Data("{\"url\":\"https://shop.example/open\"}".utf8)
        )
        guard case .success(let data) = invalid else {
            return XCTFail("Expected success envelope with invalid_token")
        }
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["result"] as? String, "invalid_token")
        XCTAssertNil(json["customer_info"])
    }

    private func encodedJSONObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try AppActorPluginCoder.encoder.encode(value)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
