import XCTest
@testable import AppActorPlugin
@testable import AppActor

@MainActor
final class PluginBlock3ParityTests: XCTestCase {

    override func tearDown() async throws {
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    func testPluginOfferingsSerializes312SubscriptionPeriodAndOffersWithoutStoreProduct() throws {
        let package = AppActorPackage(
            id: "pkg_annual",
            lookupKey: "pro_annual",
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "com.app.pro.annual",
            storeProductId: "com.app.pro.annual",
            localizedPriceString: "$49.99",
            offeringId: "off_main",
            displayName: "Pro Annual",
            metadata: nil,
            tokenAmount: nil,
            position: 0,
            price: Decimal(string: "49.99"),
            currencyCode: "USD",
            productType: "auto_renewable",
            productName: "Pro Annual",
            productDescription: "Annual subscription",
            subscriptionGroupId: "grp_main",
            subscriptionPeriod: AppActorSubscriptionPeriod(value: 1, unit: .year),
            introductoryOffer: AppActorSubscriptionOffer(
                id: nil,
                type: .introductory,
                paymentMode: .freeTrial,
                price: 0,
                localizedPriceString: "$0.00",
                period: AppActorSubscriptionPeriod(value: 7, unit: .day),
                periodCount: 1
            ),
            isEligibleForIntroOffer: true,
            promotionalOffers: [
                AppActorSubscriptionOffer(
                    id: "promo_1",
                    type: .promotional,
                    paymentMode: .payAsYouGo,
                    price: Decimal(string: "4.99")!,
                    localizedPriceString: "$4.99",
                    period: AppActorSubscriptionPeriod(value: 1, unit: .month),
                    periodCount: 3
                )
            ],
            storeProduct: nil
        )
        let offering = AppActorOffering(
            id: "off_uuid_main",
            displayName: "Main",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [package]
        )
        let offerings = AppActorOfferings(
            current: offering,
            all: [offering.offeringKey: offering],
            productEntitlements: nil,
            verification: .verified
        )

        let data = try AppActorPluginCoder.encoder.encode(PluginOfferings(from: offerings))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let all = try XCTUnwrap(json["all"] as? [String: Any])
        XCTAssertNotNil(all["default"], "PluginOfferings.all must be keyed by offeringKey")
        let defaultOff = try XCTUnwrap(all["default"] as? [String: Any])
        let packages = try XCTUnwrap(defaultOff["packages"] as? [[String: Any]])
        let firstPkg = try XCTUnwrap(packages.first)

        XCTAssertTrue(firstPkg["is_eligible_for_intro_offer"] as? Bool == true)
        XCTAssertNil(firstPkg["store_product"])
        let period = try XCTUnwrap(firstPkg["subscription_period"] as? [String: Any])
        XCTAssertEqual(period["value"] as? Int, 1)
        XCTAssertEqual(period["unit"] as? String, "year")
        let intro = try XCTUnwrap(firstPkg["introductory_offer"] as? [String: Any])
        XCTAssertEqual(intro["payment_mode"] as? String, "freeTrial")
        let promos = try XCTUnwrap(firstPkg["promotional_offers"] as? [[String: Any]])
        XCTAssertEqual(promos.first?["id"] as? String, "promo_1")
    }

    func testPluginTracksCachedExposureOnce() async throws {
        let client = MockPluginExperimentClient()
        AppActor.shared.configureForTesting(config: .init(apiKey: "pk_test_track"), client: client, storage: MockPluginStorage())
        try await AppActor.shared.refreshExperimentsForBootstrap()
        for expected in [true, false] {
            let json = await AppActorPlugin.shared.execute(
                method: "track_experiment_exposure", withJson: #"{"experiment_key":"paywall_v2"}"#
            )
            let result = try JSONDecoder().decode([String: [String: Bool]].self, from: Data(json.utf8))
            XCTAssertEqual(result["success"]?["reported"], expected)
        }
        XCTAssertEqual(client.evaluateCallsCount, 1)
        XCTAssertEqual(client.exposureCalls.count, 1)
    }

    func testPluginExposureResolvesDeliveryFailuresAndRejectsInvalidCalls() async throws {
        let method = "track_experiment_exposure"
        let input = #"{"experiment_key":"paywall_v2"}"#
        for (body, code) in [(input, AppActorPluginError.sdkNotConfigured),
                             (#"{"experiment_key":" "}"#, AppActorPluginError.sdkValidation)] {
            let json = await AppActorPlugin.shared.execute(method: method, withJson: body)
            let envelope = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]]
            XCTAssertEqual(envelope?["error"]?["code"] as? Int, code)
        }

        let failures: [Error] = [URLError(.notConnectedToInternet)] + [503, 429, 400, 404].map {
            AppActorError.serverError(httpStatus: $0, code: nil, message: nil, details: nil, requestId: nil)
        }
        let client = MockPluginExperimentClient(exposureFailures: failures)
        AppActor.shared.configureForTesting(config: .init(apiKey: "pk_test_track"), client: client, storage: MockPluginStorage())
        try await AppActor.shared.refreshExperimentsForBootstrap()
        for _ in failures {
            let json = await AppActorPlugin.shared.execute(method: method, withJson: input)
            let result = try JSONDecoder().decode([String: [String: Bool]].self, from: Data(json.utf8))
            XCTAssertEqual(result, ["success": ["reported": false]])
        }
        XCTAssertEqual(client.exposureCalls.count, failures.count)
    }

    func testPluginRoutesGetExperimentAssignment() async throws {
        let client = MockPluginExperimentClient()
        let storage = MockPluginStorage()
        AppActor.shared.configureForTesting(
            config: AppActorPaymentConfiguration(apiKey: "pk_test_plugin_exp"),
            client: client,
            storage: storage
        )

        let experimentMethods = AppActorPlugin.shared.registeredMethods.filter { $0.contains("experiment") }
        XCTAssertEqual(experimentMethods, ["get_experiment_assignment", "track_experiment_exposure"])

        // First call evaluates batch, returns enriched assignment (target & exposure flags), and emits explicit exposure once
        let firstJSON = await AppActorPlugin.shared.execute(
            method: "get_experiment_assignment",
            withJson: #"{"experiment_key":"paywall_v2"}"#
        )
        let firstDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(firstJSON.utf8)) as? [String: Any])
        let payload = try XCTUnwrap(firstDict["success"] as? [String: Any])
        XCTAssertEqual(payload["variant_key"] as? String, "annual_hero")
        XCTAssertEqual(payload["exposure_token"] as? String, "proof")
        XCTAssertEqual(payload["is_holdout"] as? Bool, false)
        XCTAssertEqual(payload["exposure_mode"] as? String, "explicit")
        XCTAssertEqual(payload["should_report_exposure"] as? Bool, true)
        let target = try XCTUnwrap(payload["target"] as? [String: Any])
        XCTAssertEqual(target["type"] as? String, "offering")
        XCTAssertEqual(target["offering_id"] as? String, "off_variant_id")
        XCTAssertEqual(client.evaluateCallsCount, 1)

        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(client.exposureCalls.count, 1)

        // Subsequent call hits 5m batch cache and deduplicates explicit exposure
        let secondJSON = await AppActorPlugin.shared.execute(
            method: "get_experiment_assignment",
            withJson: #"{"experiment_key":"paywall_v2"}"#
        )
        let secondDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(secondJSON.utf8)) as? [String: Any])
        XCTAssertEqual((secondDict["success"] as? [String: Any])?["variant_key"] as? String, "annual_hero")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(client.evaluateCallsCount, 1)
        XCTAssertEqual(client.exposureCalls.count, 1)

        // Holdout assignment returns holdout metadata without emitting exposure
        let holdoutJSON = await AppActorPlugin.shared.execute(
            method: "get_experiment_assignment",
            withJson: #"{"experiment_key":"holdout_exp"}"#
        )
        let holdoutDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(holdoutJSON.utf8)) as? [String: Any])
        let holdoutPayload = try XCTUnwrap(holdoutDict["success"] as? [String: Any])
        XCTAssertEqual(holdoutPayload["variant_key"] as? String, "holdout")
        XCTAssertEqual(holdoutPayload["is_holdout"] as? Bool, true)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(client.evaluateCallsCount, 1)
        XCTAssertEqual(client.exposureCalls.count, 1)

        // Non-enrolled key returns null without extra network call
        let missingJSON = await AppActorPlugin.shared.execute(
            method: "get_experiment_assignment",
            withJson: #"{"experiment_key":"not_enrolled"}"#
        )
        let missingDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(missingJSON.utf8)) as? [String: Any])
        XCTAssertTrue(missingDict["success"] is NSNull)
        XCTAssertEqual(client.evaluateCallsCount, 1)
    }

    func testPluginCustomerInfoSerializesPausedAndOnHoldStatuses() throws {
        let info = AppActorCustomerInfo(
            entitlements: [
                "paused_ent": AppActorEntitlementInfo(
                    id: "paused_ent",
                    isActive: false,
                    productID: "com.app.paused",
                    subscriptionStatus: .paused
                ),
                "hold_ent": AppActorEntitlementInfo(
                    id: "hold_ent",
                    isActive: false,
                    productID: "com.app.hold",
                    subscriptionStatus: .onHold
                )
            ],
            subscriptions: [:],
            nonSubscriptions: [:],
            appUserId: "status_user"
        )
        let data = try AppActorPluginCoder.encoder.encode(PluginCustomerInfo(from: info))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entitlements = try XCTUnwrap(json["entitlements"] as? [String: [String: Any]])
        XCTAssertEqual(entitlements["paused_ent"]?["status"] as? String, "paused")
        XCTAssertEqual(entitlements["paused_ent"]?["subscription_status"] as? String, "paused")
        XCTAssertEqual(entitlements["hold_ent"]?["status"] as? String, "on_hold")
        XCTAssertEqual(entitlements["hold_ent"]?["subscription_status"] as? String, "on_hold")
    }
}

private final class MockPluginStorage: AppActorPaymentStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = ["appactor_billing_app_user_id": "plugin_exp_user"]

    func string(forKey key: String) -> String? {
        lock.withLock { values[key] }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    func remove(forKey key: String) {
        lock.withLock { _ = values.removeValue(forKey: key) }
    }
}

private final class MockPluginExperimentClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _evaluateCallsCount = 0
    private var _exposureCalls: [(String, AppActorExperimentExposureRequestDTO)] = []
    private let exposureFailures: [Error]

    init(exposureFailures: [Error] = []) {
        self.exposureFailures = exposureFailures
    }

    var evaluateCallsCount: Int { lock.withLock { _evaluateCallsCount } }
    var exposureCalls: [(String, AppActorExperimentExposureRequestDTO)] { lock.withLock { _exposureCalls } }

    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult { fatalError("unused") }
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult { fatalError("unused") }
    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult { fatalError("unused") }
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult { fatalError("unused") }
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse { fatalError("unused") }
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult { fatalError("unused") }
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse { fatalError("unused") }
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult { AppActorMutationResult(requestId: nil) }
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult { AppActorMutationResult(requestId: nil) }
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO { fatalError("unused") }

    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult {
        lock.withLock { _evaluateCallsCount += 1 }
        return .success(
            AppActorExperimentsEvaluateResponseDTO(assignments: [
                "paywall_v2": AppActorExperimentEvaluationEntryDTO(
                    inExperiment: true,
                    reason: nil,
                    experiment: .init(id: "exp_1", key: "paywall_v2", exposureMode: "explicit", shouldReportExposure: true),
                    variant: .init(
                        id: "var_1",
                        key: "annual_hero",
                        valueType: "string",
                        payload: .string("annual"),
                        target: .init(type: "offering", offeringId: "off_variant_id"),
                        isHoldout: false
                    ),
                    assignedAt: "2026-12-01T00:00:00.000Z", exposureToken: "proof"
                ),
                "holdout_exp": AppActorExperimentEvaluationEntryDTO(
                    inExperiment: true,
                    reason: nil,
                    experiment: .init(id: "exp_holdout", key: "holdout_exp", exposureMode: "explicit", shouldReportExposure: false),
                    variant: .init(
                        id: "var_holdout",
                        key: "holdout",
                        valueType: "boolean",
                        payload: .bool(false),
                        target: nil,
                        isHoldout: true
                    ),
                    assignedAt: "2026-12-01T00:00:00.000Z"
                )
            ]),
            requestId: "req_plugin_exp",
            signatureVerified: true
        )
    }

    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool {
        try lock.withLock {
            _exposureCalls.append((appUserId, request))
            if _exposureCalls.count <= exposureFailures.count { throw exposureFailures[_exposureCalls.count - 1] }
        }
        return true
    }
}
