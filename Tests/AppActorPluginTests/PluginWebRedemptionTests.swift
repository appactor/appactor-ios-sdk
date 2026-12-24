import XCTest
@testable import AppActor
@testable import AppActorPlugin

private final class ExpiredRedeemStubStorage: AppActorPaymentStorage, @unchecked Sendable {
    private var store: [String: String] = [:]
    private let lock = NSLock()
    func string(forKey key: String) -> String? { lock.withLock { store[key] } }
    func set(_ value: String?, forKey key: String) { lock.withLock { store[key] = value } }
    func remove(forKey key: String) { lock.withLock { _ = store.removeValue(forKey: key) } }
    func allKeys() -> [String] { lock.withLock { Array(store.keys) } }
}

private final class ExpiredRedeemStubClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult { fatalError("unused") }
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult { fatalError("unused") }
    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        .fresh(AppActorCustomerInfo(appUserId: appUserId), eTag: nil, requestId: nil, signatureVerified: false)
    }
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult { fatalError("unused") }
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse { fatalError("unused") }
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult { fatalError("unused") }
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse { .expired }
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult { fatalError("unused") }
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult { fatalError("unused") }
    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult { fatalError("unused") }
    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool { fatalError("unused") }
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO { fatalError("unused") }
}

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

    func testRedeemWebPurchaseEncodesExpiredResult() async throws {
        let sdk = AppActor.shared
        await sdk.reset()

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-redeem-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_plugin_redeem", appUserId: "buyer"),
            testClient: ExpiredRedeemStubClient(),
            baseStorage: ExpiredRedeemStubStorage(),
            directory: dir
        )

        let token = String(repeating: "z", count: 43)
        let response = await AppActorPluginRequestRouter.route(
            method: "redeem_web_purchase",
            jsonData: Data("{\"token\":\"\(token)\"}".utf8)
        )
        await sdk.reset()
        guard case .success(let data) = response else {
            return XCTFail("Expected success envelope with expired result")
        }
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["result"] as? String, "expired")
        XCTAssertNil(json["customer_info"])
        XCTAssertNil(json["error"])
    }

    private func encodedJSONObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try AppActorPluginCoder.encoder.encode(value)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
