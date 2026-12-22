import XCTest
import StoreKit
@testable import AppActor

// MARK: - OfferingsUnificationTests
//
// Validates the unified AppActorOffering, AppActorOfferings, and AppActorPurchaseResult
// types introduced in Phase 10 Plan 01. Covers:
// - Codable roundtrip for payment-mode shape (all fields populated)
// - Codable roundtrip for minimal shape (lookupKey nil, metadata nil)
// - Packages inclusion verification (in CodingKeys — round-trip preserves packages)
// - AppActorOfferings container Codable roundtrip with productEntitlements
// - AppActorOfferings init sets current directly (not looked up by id)
// - offering(id:) and offering(_:) lookup correctness
// - AppActorPurchaseResult unified success case with labeled parameters

@MainActor
final class OfferingsUnificationTests: XCTestCase {

    // MARK: - Shared Encoder / Decoder

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // MARK: - Test 1: Payment-Mode Shape Codable Roundtrip

    func testOfferingCodableRoundtripPaymentShape() throws {
        let original = AppActorOffering(
            id: "default",
            displayName: "Premium Plan",
            isCurrent: true,
            lookupKey: "premium",
            metadata: ["tier": "1"],
            packages: []
        )

        let data = try encoder.encode(original)
        let decoded = try decoder.decode(AppActorOffering.self, from: data)

        // All scalar fields must be preserved
        XCTAssertEqual(decoded.id, "default", "id must survive Codable roundtrip")
        XCTAssertEqual(decoded.displayName, "Premium Plan", "displayName must survive Codable roundtrip")
        XCTAssertTrue(decoded.isCurrent, "isCurrent must survive Codable roundtrip")
        XCTAssertEqual(decoded.lookupKey, "premium", "lookupKey must survive Codable roundtrip")
        XCTAssertEqual(decoded.metadata, ["tier": "1"], "metadata must survive Codable roundtrip")

        // No packages were provided, so packages stays empty after decode
        XCTAssertTrue(decoded.packages.isEmpty, "packages must be empty after decode when none were encoded")
    }

    // MARK: - Test 2: Minimal Shape Codable Roundtrip

    func testOfferingCodableRoundtripLocalShape() throws {
        let original = AppActorOffering(
            id: "local_offering",
            displayName: "My App Offering",
            isCurrent: false,
            lookupKey: nil,
            metadata: nil,
            packages: []
        )

        let data = try encoder.encode(original)
        let decoded = try decoder.decode(AppActorOffering.self, from: data)

        XCTAssertEqual(decoded.id, "local_offering")
        XCTAssertEqual(decoded.displayName, "My App Offering")
        XCTAssertFalse(decoded.isCurrent, "isCurrent false must survive roundtrip")
        XCTAssertNil(decoded.lookupKey, "lookupKey nil must survive roundtrip")
        XCTAssertNil(decoded.metadata, "metadata nil must survive roundtrip")
        XCTAssertTrue(decoded.packages.isEmpty, "packages must be empty after decode when none were encoded")
    }

    // MARK: - Test 3: Packages Included in Encoded JSON and Round-Trip

    func testOfferingCodablePackagesRoundtrip() throws {
        // AppActorPackage is fully Codable, so packages are part of the offering's
        // public Codable conformance and must survive a round-trip.
        let package = AppActorPackage(
            id: "pkg_monthly",
            lookupKey: "plan_monthly",
            packageType: .monthly,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "com.app.monthly",
            storeProductId: "com.app.monthly",
            localizedPriceString: "$9.99",
            offeringId: "offering_with_packages_check",
            displayName: "Monthly",
            metadata: ["tier": "1"],
            position: 0,
            price: Decimal(9.99),
            currencyCode: "USD",
            productType: "subscription",
            productName: "Monthly Plan",
            productDescription: "Billed monthly"
        )

        let original = AppActorOffering(
            id: "offering_with_packages_check",
            displayName: "With Packages",
            isCurrent: false,
            lookupKey: nil,
            metadata: nil,
            packages: [package]
        )

        let data = try encoder.encode(original)

        // Parse raw JSON and verify the "packages" key IS present
        let raw = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "Encoded JSON should be a dictionary"
        )
        XCTAssertNotNil(raw["packages"], "packages key must appear in encoded JSON (included in CodingKeys)")

        // Verify the keys that ARE encoded
        XCTAssertNotNil(raw["id"])
        XCTAssertNotNil(raw["displayName"])
        XCTAssertNotNil(raw["isCurrent"])

        // Decode and verify packages round-trip with full fidelity
        let decoded = try decoder.decode(AppActorOffering.self, from: data)
        XCTAssertEqual(decoded.packages.count, 1, "packages must survive the Codable round-trip")
        XCTAssertEqual(decoded.packages.first?.id, "pkg_monthly", "package id must survive round-trip")
        XCTAssertEqual(decoded.packages.first?.lookupKey, "plan_monthly", "package lookupKey must survive round-trip")
        XCTAssertEqual(decoded.packages.first?.packageType, .monthly, "package type must survive round-trip")
        XCTAssertEqual(decoded.packages.first?.localizedPriceString, "$9.99", "package price string must survive round-trip")
    }

    // MARK: - Test 3b: Backward Compatibility — JSON Without packages Key

    func testOfferingDecodeWithoutPackagesKeyDefaultsToEmpty() throws {
        // JSON persisted by older SDK versions omitted the "packages" key entirely.
        // Decoding must still succeed and default packages to [].
        let legacyJSON = """
        {"id":"legacy","displayName":"Legacy Offering","isCurrent":true}
        """.data(using: .utf8)!

        let decoded = try decoder.decode(AppActorOffering.self, from: legacyJSON)
        XCTAssertEqual(decoded.id, "legacy")
        XCTAssertTrue(decoded.packages.isEmpty, "packages must default to [] when the key is absent")
    }

    // MARK: - Test 4: AppActorOfferings Container Codable Roundtrip

    func testOfferingsCodableRoundtrip() throws {
        let offering1 = AppActorOffering(
            id: "default",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default_key",
            metadata: nil,
            packages: []
        )
        let offering2 = AppActorOffering(
            id: "annual",
            displayName: "Annual",
            isCurrent: false,
            lookupKey: "annual_key",
            metadata: ["discount": "20pct"],
            packages: []
        )

        let original = AppActorOfferings(
            current: offering1,
            all: ["default": offering1, "annual": offering2],
            productEntitlements: ["com.app.annual": ["premium"]]
        )

        let data = try encoder.encode(original)
        let decoded = try decoder.decode(AppActorOfferings.self, from: data)

        // current offering id preserved
        XCTAssertEqual(decoded.current?.id, "default", "current offering id must survive roundtrip")
        XCTAssertEqual(decoded.current?.displayName, "Default")
        XCTAssertTrue(decoded.current?.isCurrent == true)

        // all dict count preserved and re-keyed by offeringKey
        XCTAssertEqual(decoded.all.count, 2, "all dict must have 2 offerings after roundtrip")
        XCTAssertNil(decoded.all["annual"])
        XCTAssertNotNil(decoded.all["default_key"])
        XCTAssertNotNil(decoded.all["annual_key"])

        // No packages were provided, so offerings in all stay empty after decode
        XCTAssertTrue(decoded.all["default_key"]?.packages.isEmpty == true, "packages empty after decode when none were encoded")

        // productEntitlements preserved
        XCTAssertEqual(
            decoded.productEntitlements?["com.app.annual"],
            ["premium"],
            "productEntitlements must survive roundtrip"
        )
    }

    // MARK: - Test 5: init(current:all:productEntitlements:) Sets Current Directly

    func testOfferingsInitCurrentDirect() {
        let offering1 = AppActorOffering(
            id: "special",
            displayName: "Special Offering",
            isCurrent: false,  // isCurrent=false in the instance
            lookupKey: nil,
            metadata: nil,
            packages: []
        )
        let offering2 = AppActorOffering(
            id: "other",
            displayName: "Other",
            isCurrent: false,
            lookupKey: nil,
            metadata: nil,
            packages: []
        )

        // Pass offering1 as current directly (not a lookup by id)
        let offerings = AppActorOfferings(
            current: offering1,
            all: ["special": offering1, "other": offering2]
            // productEntitlements omitted — should default to nil
        )

        // current is the exact offering passed (verified by id)
        XCTAssertEqual(offerings.current?.id, "special", "current must be the exact offering passed to init")

        // productEntitlements defaults to nil when omitted
        XCTAssertNil(offerings.productEntitlements, "productEntitlements must be nil when omitted from init")

        // all dict is correctly set
        XCTAssertEqual(offerings.all.count, 2)
    }

    // MARK: - Test 6: offering(id:) and offering(_:) Lookup

    func testOfferingLookupByIdAndKey() {
        let offeringA = AppActorOffering(
            id: "plan_a",
            displayName: "Plan A",
            isCurrent: true,
            lookupKey: "plan_a_key",
            metadata: nil,
            packages: []
        )
        let offeringB = AppActorOffering(
            id: "plan_b",
            displayName: "Plan B",
            isCurrent: false,
            lookupKey: "plan_b_key",
            metadata: nil,
            packages: []
        )

        let offerings = AppActorOfferings(
            current: offeringA,
            all: ["plan_a": offeringA, "plan_b": offeringB]
        )

        // offering(id:) returns the correct offering
        XCTAssertEqual(offerings.offering(id: "plan_a")?.id, "plan_a", "offering(id:) must return correct match")
        XCTAssertEqual(offerings.offering(id: "plan_b")?.id, "plan_b", "offering(id:) must return correct match")
        XCTAssertNil(offerings.offering(id: "nonexistent"), "offering(id:) must return nil for unknown id")

        // offering(_:) returns the correct offering by offeringKey
        XCTAssertEqual(offerings.offering("plan_a_key")?.id, "plan_a", "offering(_:) must return correct match")
        XCTAssertEqual(offerings.offering("plan_b_key")?.id, "plan_b", "offering(_:) must return correct match")
        XCTAssertNil(offerings.offering("nonexistent"), "offering(_:) must return nil for unknown key")
    }

    // MARK: - Test 7: AppActorOffering.package(lookupKey:) Strict Exact Match

    func testOfferingPackageLookupByLookupKeyIsStrictWithNoFallback() {
        let monthly = AppActorPackage(
            id: "pkg_uuid_monthly",
            lookupKey: "plan_monthly",
            packageType: .monthly,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "com.app.monthly",
            storeProductId: "com.app.monthly",
            localizedPriceString: "$9.99",
            offeringId: "off_main",
            displayName: "Monthly",
            metadata: nil,
            position: 0,
            price: Decimal(9.99),
            currencyCode: "USD",
            productType: "subscription",
            productName: "Monthly",
            productDescription: "Monthly"
        )
        let annual = AppActorPackage(
            id: "pkg_uuid_annual",
            lookupKey: "plan_annual",
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "com.app.annual",
            storeProductId: "com.app.annual",
            localizedPriceString: "$79.99",
            offeringId: "off_main",
            displayName: "Annual",
            metadata: nil,
            position: 1,
            price: Decimal(79.99),
            currencyCode: "USD",
            productType: "subscription",
            productName: "Annual",
            productDescription: "Annual"
        )
        let keylessLifetime = AppActorPackage(
            id: "pkg_uuid_lifetime",
            lookupKey: nil,
            packageType: .lifetime,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "com.app.lifetime",
            storeProductId: "com.app.lifetime",
            localizedPriceString: "$199.99",
            offeringId: "off_main",
            displayName: "Lifetime",
            metadata: nil,
            position: 2,
            price: Decimal(199.99),
            currencyCode: "USD",
            productType: "non_consumable",
            productName: "Lifetime",
            productDescription: "Lifetime"
        )

        let offering = AppActorOffering(
            id: "off_main",
            displayName: "Main",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [monthly, annual, keylessLifetime]
        )

        // Exact matches succeed
        XCTAssertEqual(offering.package(lookupKey: "plan_monthly")?.id, "pkg_uuid_monthly")
        XCTAssertEqual(offering.package(lookupKey: "plan_annual")?.id, "pkg_uuid_annual")

        // Never falls back to id, packageType, productId, case-insensitive, padded, blank, or first package
        XCTAssertNil(offering.package(lookupKey: "pkg_uuid_monthly"))
        XCTAssertNil(offering.package(lookupKey: "pkg_uuid_lifetime"))
        XCTAssertNil(offering.package(lookupKey: "monthly"))
        XCTAssertNil(offering.package(lookupKey: "annual"))
        XCTAssertNil(offering.package(lookupKey: "lifetime"))
        XCTAssertNil(offering.package(lookupKey: "com.app.monthly"))
        XCTAssertNil(offering.package(lookupKey: "com.app.lifetime"))
        XCTAssertNil(offering.package(lookupKey: "PLAN_MONTHLY"))
        XCTAssertNil(offering.package(lookupKey: " plan_monthly "))
        XCTAssertNil(offering.package(lookupKey: ""))
        XCTAssertNil(offering.package(lookupKey: "   \t\n "))
        XCTAssertNil(offering.package(lookupKey: "unknown_key"))

        // An offering with only keyless packages never returns a fallback package
        let keylessOnlyOffering = AppActorOffering(
            id: "off_keyless",
            displayName: "Keyless",
            isCurrent: false,
            lookupKey: "keyless",
            metadata: nil,
            packages: [keylessLifetime]
        )
        XCTAssertNil(keylessOnlyOffering.package(lookupKey: "lifetime"))
        XCTAssertNil(keylessOnlyOffering.package(lookupKey: "pkg_uuid_lifetime"))
        XCTAssertNil(keylessOnlyOffering.package(lookupKey: ""))
    }

    // MARK: - Test 8: AppActorPurchaseResult Unified Success Case

    func testPurchaseResultUnifiedSuccessCase() {
        // Test success case with purchaseInfo: nil
        let result = AppActorPurchaseResult.success(customerInfo: .empty, purchaseInfo: nil)

        switch result {
        case .success(let customerInfo, let purchaseInfo):
            XCTAssertEqual(customerInfo.entitlements.count, 0, "customerInfo.empty has no entitlements")
            XCTAssertNil(purchaseInfo, "purchaseInfo must be nil in success case without native purchase metadata")
        case .queued:
            XCTFail("Expected .success but got .queued")
        case .cancelled:
            XCTFail("Expected .success but got .cancelled")
        case .pending:
            XCTFail("Expected .success but got .pending")
        }

        // Test .cancelled switches correctly
        let cancelledResult = AppActorPurchaseResult.cancelled
        if case .cancelled = cancelledResult {
            // correct
        } else {
            XCTFail("Expected .cancelled to switch correctly")
        }

        // Test .pending switches correctly
        let pendingResult = AppActorPurchaseResult.pending
        if case .pending = pendingResult {
            // correct
        } else {
            XCTFail("Expected .pending to switch correctly")
        }
    }
}
