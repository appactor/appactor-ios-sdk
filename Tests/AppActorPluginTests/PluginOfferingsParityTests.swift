import XCTest
@testable import AppActorPlugin
@testable import AppActor

@MainActor
final class PluginOfferingsParityTests: XCTestCase {

    override func tearDown() async throws {
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    func testPluginOfferingsSerializesPackageLookupKeyAsSnakeCase() throws {
        let monthly = makePackage(
            id: "pkg_monthly_1",
            lookupKey: "pro_monthly",
            packageType: .monthly,
            productId: "com.app.monthly",
            offeringId: "off_main"
        )
        let keylessAnnual = makePackage(
            id: "pkg_annual_1",
            lookupKey: nil,
            packageType: .annual,
            productId: "com.app.annual",
            offeringId: "off_main"
        )
        let offering = AppActorOffering(
            id: "off_main",
            displayName: "Main Offering",
            isCurrent: true,
            lookupKey: "default_offering",
            metadata: ["tier": "pro"],
            packages: [monthly, keylessAnnual]
        )
        let offerings = AppActorOfferings(
            current: offering,
            all: [offering.offeringKey: offering],
            productEntitlements: ["com.app.monthly": ["premium"]],
            verification: .verified
        )

        let data = try AppActorPluginCoder.encoder.encode(PluginOfferings(from: offerings))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        let current = try XCTUnwrap(json["current"] as? [String: Any])
        XCTAssertEqual(current["lookup_key"] as? String, "default_offering")

        let currentPackages = try XCTUnwrap(current["packages"] as? [[String: Any]])
        XCTAssertEqual(currentPackages.count, 2)
        XCTAssertEqual(currentPackages[0]["id"] as? String, "pkg_monthly_1")
        XCTAssertEqual(currentPackages[0]["lookup_key"] as? String, "pro_monthly")
        XCTAssertNil(currentPackages[0]["lookupKey"], "Bridge wire format must use snake_case lookup_key")

        XCTAssertEqual(currentPackages[1]["id"] as? String, "pkg_annual_1")
        XCTAssertFalse(
            currentPackages[1].keys.contains("lookup_key"),
            "Nil package lookupKey should be omitted, matching PluginOffering.lookupKey and other optional fields"
        )

        let all = try XCTUnwrap(json["all"] as? [String: Any])
        let allMain = try XCTUnwrap(all["default_offering"] as? [String: Any])
        let allPackages = try XCTUnwrap(allMain["packages"] as? [[String: Any]])
        XCTAssertEqual(allPackages[0]["lookup_key"] as? String, "pro_monthly")
    }

    func testGetCachedOfferingsPluginMethodEmitsPackageLookupKey() async throws {
        let monthly = makePackage(
            id: "pkg_monthly_cached",
            lookupKey: "starter_monthly",
            packageType: .monthly,
            productId: "com.app.starter.monthly",
            offeringId: "off_cached"
        )
        let offering = AppActorOffering(
            id: "off_cached",
            displayName: "Cached",
            isCurrent: true,
            lookupKey: "cached_offering",
            metadata: nil,
            packages: [monthly]
        )
        AppActor.shared.paymentOfferings = AppActorOfferings(
            current: offering,
            all: [offering.offeringKey: offering],
            productEntitlements: nil,
            verification: .verified
        )

        let responseJSON = await AppActorPlugin.shared.execute(
            method: "get_cached_offerings",
            withJson: "{}"
        )
        let envelope = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(responseJSON.utf8)) as? [String: Any]
        )
        let success = try XCTUnwrap(envelope["success"] as? [String: Any])
        let current = try XCTUnwrap(success["current"] as? [String: Any])
        let packages = try XCTUnwrap(current["packages"] as? [[String: Any]])
        XCTAssertEqual(packages.count, 1)
        XCTAssertEqual(packages[0]["id"] as? String, "pkg_monthly_cached")
        XCTAssertEqual(packages[0]["lookup_key"] as? String, "starter_monthly")
    }

    func testPurchasePackageRequestFailsSafelyWhenPackageIdDoesNotMatch() async throws {
        let monthly = makePackage(
            id: "pkg_monthly_only",
            lookupKey: "pro_monthly",
            packageType: .monthly,
            productId: "com.app.monthly",
            offeringId: "off_main"
        )
        let offering = AppActorOffering(
            id: "off_main",
            displayName: "Main",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [monthly]
        )
        AppActor.shared.paymentOfferings = AppActorOfferings(
            current: offering,
            all: [offering.offeringKey: offering],
            productEntitlements: nil,
            verification: .verified
        )

        let responseJSON = await AppActorPlugin.shared.execute(
            method: "purchase_package",
            withJson: #"{"package_id":"nonexistent_pkg","offering_id":"off_main"}"#
        )
        let envelope = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(responseJSON.utf8)) as? [String: Any]
        )
        XCTAssertNil(envelope["success"])
        let error = try XCTUnwrap(envelope["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, AppActorPluginError.sdkValidation)
    }

    func testCheckIntroOfferEligibilityAwaitsSharedCheckAndHandlesMissingState() async throws {
        XCTAssertTrue(AppActorPlugin.shared.registeredMethods.contains("check_intro_offer_eligibility"))

        let uncached = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"pkg_eligible"}"#
        )
        XCTAssertFalse(uncached)

        let gate = PluginAsyncGate()
        let eligibleCheck = AppActorIntroOfferCheck(priority: .utility) {
            await gate.wait()
            return true
        }
        let ineligibleCheck = AppActorIntroOfferCheck(priority: .utility) { false }

        let eligiblePkg = makePackage(
            id: "pkg_eligible",
            lookupKey: "pro_monthly",
            packageType: .monthly,
            productId: "com.app.monthly",
            offeringId: "off_main",
            introductoryOffer: makeFreeTrialOffer(),
            introOfferCheck: eligibleCheck
        )
        let ineligiblePkg = makePackage(
            id: "pkg_ineligible",
            lookupKey: "pro_annual",
            packageType: .annual,
            productId: "com.app.annual",
            offeringId: "off_main",
            introductoryOffer: makeFreeTrialOffer(),
            introOfferCheck: ineligibleCheck
        )
        let noOfferPkg = makePackage(
            id: "pkg_no_offer",
            lookupKey: "pro_lifetime",
            packageType: .lifetime,
            productId: "com.app.lifetime",
            offeringId: "off_main"
        )
        let offering = AppActorOffering(
            id: "off_main",
            displayName: "Main",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [eligiblePkg, ineligiblePkg, noOfferPkg]
        )
        AppActor.shared.paymentOfferings = AppActorOfferings(
            current: offering,
            all: [offering.offeringKey: offering],
            productEntitlements: nil,
            verification: .verified
        )

        let pendingCall = Task { @MainActor in
            try await self.executeBool(
                method: "check_intro_offer_eligibility",
                json: #"{"package_id":"pkg_eligible","offering_id":"off_main"}"#
            )
        }
        await Task.yield()
        await gate.open()
        let eligibleByOfferingId = try await pendingCall.value
        XCTAssertTrue(eligibleByOfferingId)

        let eligibleByLookupKey = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"pkg_eligible","offering_id":"default"}"#
        )
        XCTAssertTrue(eligibleByLookupKey)

        let eligibleWithoutOfferingId = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"pkg_eligible"}"#
        )
        XCTAssertTrue(eligibleWithoutOfferingId)

        let ineligible = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"pkg_ineligible","offering_id":"off_main"}"#
        )
        XCTAssertFalse(ineligible)

        let noOffer = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"pkg_no_offer","offering_id":"off_main"}"#
        )
        XCTAssertFalse(noOffer)

        let missing = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"missing_pkg","offering_id":"off_main"}"#
        )
        XCTAssertFalse(missing)
    }

    func testGetOfferingsReturnsImmediatelyWithoutWaitingForIntroEligibility() async throws {
        let gate = PluginAsyncGate()
        let blockedCheck = AppActorIntroOfferCheck(priority: .utility) {
            await gate.wait()
            return true
        }
        let monthly = makePackage(
            id: "pkg_monthly_async",
            lookupKey: "pro_monthly",
            packageType: .monthly,
            productId: "com.app.monthly",
            offeringId: "off_main",
            introductoryOffer: makeFreeTrialOffer(),
            introOfferCheck: blockedCheck
        )
        let offering = AppActorOffering(
            id: "off_main",
            displayName: "Main",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [monthly]
        )
        let offerings = AppActorOfferings(
            current: offering,
            all: [offering.offeringKey: offering],
            productEntitlements: nil,
            verification: .verified
        )

        let client = PluginOfferingsTestClient()
        let manager = AppActorOfferingsManager(
            client: client,
            etagManager: AppActorETagManager(),
            storefrontIdProvider: { "US" }
        )
        await manager.seedCachedOfferingsForTesting(offerings, storefrontId: "US")
        AppActor.shared.configureForTesting(
            config: AppActorPaymentConfiguration(apiKey: "pk_test_offerings_plugin"),
            client: client,
            storage: PluginOfferingsTestStorage(),
            offeringsManager: manager
        )

        let responseJSON = await AppActorPlugin.shared.execute(
            method: "get_offerings",
            withJson: "{}"
        )
        let envelope = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(responseJSON.utf8)) as? [String: Any]
        )
        let success = try XCTUnwrap(envelope["success"] as? [String: Any])
        let current = try XCTUnwrap(success["current"] as? [String: Any])
        let packages = try XCTUnwrap(current["packages"] as? [[String: Any]])
        XCTAssertEqual(packages.first?["localized_price_string"] as? String, "$9.99")
        XCTAssertEqual(packages.first?["is_eligible_for_intro_offer"] as? Bool, false)

        await gate.open()
        let resolved = try await executeBool(
            method: "check_intro_offer_eligibility",
            json: #"{"package_id":"pkg_monthly_async","offering_id":"off_main"}"#
        )
        XCTAssertTrue(resolved)
    }

    private func executeBool(method: String, json: String) async throws -> Bool {
        let responseJSON = await AppActorPlugin.shared.execute(method: method, withJson: json)
        let envelope = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(responseJSON.utf8)) as? [String: Any]
        )
        XCTAssertNil(envelope["error"], "Unexpected error envelope: \(responseJSON)")
        return try XCTUnwrap(envelope["success"] as? Bool)
    }

    private func makeFreeTrialOffer() -> AppActorSubscriptionOffer {
        AppActorSubscriptionOffer(
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
    }

    private func makePackage(
        id: String,
        lookupKey: String?,
        packageType: AppActorPackageType,
        productId: String,
        offeringId: String,
        introductoryOffer: AppActorSubscriptionOffer? = nil,
        introOfferCheck: AppActorIntroOfferCheck? = nil
    ) -> AppActorPackage {
        var package = AppActorPackage(
            id: id,
            lookupKey: lookupKey,
            packageType: packageType,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: productId,
            storeProductId: productId,
            localizedPriceString: "$9.99",
            offeringId: offeringId,
            displayName: "Plan",
            metadata: nil,
            tokenAmount: nil,
            position: 0,
            price: Decimal(9.99),
            currencyCode: "USD",
            productType: "subscription",
            productName: "Plan",
            productDescription: "Plan description",
            introductoryOffer: introductoryOffer
        )
        package.introOfferCheck = introOfferCheck
        return package
    }
}

private actor PluginAsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class PluginOfferingsTestStorage: AppActorPaymentStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = ["appactor_billing_app_user_id": "plugin_offerings_user"]

    func string(forKey key: String) -> String? { lock.withLock { values[key] } }
    func set(_ value: String?, forKey key: String) { lock.withLock { values[key] = value } }
    func remove(forKey key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
}

private final class PluginOfferingsTestClient: AppActorPaymentClientProtocol, @unchecked Sendable {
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
        .success(AppActorExperimentsEvaluateResponseDTO(assignments: [:]), requestId: nil, signatureVerified: true)
    }
    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool { true }
}
