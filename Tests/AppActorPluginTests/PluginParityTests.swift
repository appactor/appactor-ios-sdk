import XCTest
@testable import AppActorPlugin
@testable import AppActor

@MainActor
final class PluginParityTests: XCTestCase {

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

    func testPluginRemovesLegacyExperimentMethods() {
        let experimentMethods = AppActorPlugin.shared.registeredMethods.filter { $0.contains("experiment") }
        XCTAssertTrue(experimentMethods.isEmpty)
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
