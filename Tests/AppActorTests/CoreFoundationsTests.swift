import Foundation
import XCTest
@_spi(AppActorInternal) @_spi(AppActorScreens) @testable import AppActor

final class CoreFoundationsTests: XCTestCase {

    private struct BucketingFixture: Decodable {
        let seed: UInt32
        let modulo: UInt32
        let vectors: [Vector]

        struct Vector: Decodable {
            let id: String
            let installId: String
            let salt: String
            let expectedHash: UInt32
            let expectedBucket: Int
            let variants: [MurmurHash3.VariantWeight]
            let expectedVariantId: String
        }
    }

    // MARK: - MurmurHash3 24-Vector Cross-Platform Parity

    func testMurmurHash3MatchesAll24ContractVectors() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // AppActorTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let fixtureURL = repoRoot.appendingPathComponent("contract/bucketing-vectors.json")
        let fixture = try JSONDecoder().decode(BucketingFixture.self, from: Data(contentsOf: fixtureURL))

        XCTAssertEqual(fixture.vectors.count, 24)
        XCTAssertEqual(fixture.modulo, MurmurHash3.bucketModulo)

        for vector in fixture.vectors {
            let input = "\(vector.installId):\(vector.salt)"
            let hash = MurmurHash3.hash32(input, seed: fixture.seed)
            let bucket = MurmurHash3.bucket(installId: vector.installId, salt: vector.salt)
            let selected = MurmurHash3.selectVariant(
                installId: vector.installId,
                salt: vector.salt,
                variants: vector.variants
            )

            XCTAssertEqual(hash, vector.expectedHash, "hash mismatch for vector '\(vector.id)'")
            XCTAssertEqual(bucket, vector.expectedBucket, "bucket mismatch for vector '\(vector.id)'")
            XCTAssertEqual(selected, vector.expectedVariantId, "variant mismatch for vector '\(vector.id)'")
        }
    }

    func testSelectVariantBreaksPositionTiesByAscendingId() {
        let variantsReversed = [
            MurmurHash3.VariantWeight(id: "var_b", weightBp: 5_000, position: 0),
            MurmurHash3.VariantWeight(id: "var_a", weightBp: 5_000, position: 0),
        ]
        let variantsOrdered = Array(variantsReversed.reversed())
        let bucket = MurmurHash3.bucket(installId: "tie-user", salt: "tie-salt")
        let expected = bucket < 5_000 ? "var_a" : "var_b"

        XCTAssertEqual(
            MurmurHash3.selectVariant(installId: "tie-user", salt: "tie-salt", variants: variantsReversed),
            expected
        )
        XCTAssertEqual(
            MurmurHash3.selectVariant(installId: "tie-user", salt: "tie-salt", variants: variantsOrdered),
            expected
        )
    }

    // MARK: - Project-Scoped noBackup Core installId

    @MainActor
    func testInstallIdIsProjectScopedBackupExcludedAndSurvivesIdentityTransitions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("core-install-id-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeA = AppActorInstallIdStore(apiKey: "pk_project_a", baseDirectory: tempDir)
        let storeB = AppActorInstallIdStore(apiKey: "pk_project_b", baseDirectory: tempDir)

        let idA = storeA.installId
        let idB = storeB.installId
        XCTAssertNotEqual(idA, idB)

        let uuidPattern = #"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#
        XCTAssertNotNil(idA.range(of: uuidPattern, options: .regularExpression), "Expected lowercase UUIDv4, got \(idA)")
        XCTAssertNotNil(idB.range(of: uuidPattern, options: .regularExpression), "Expected lowercase UUIDv4, got \(idB)")

        // Verify isExcludedFromBackup = true on both project directory and file.
        let scopeA = AppActorCacheResource.apiKeyHash("pk_project_a")
        let dirA = tempDir.appendingPathComponent("projects/\(scopeA)", isDirectory: true)
        let fileA = dirA.appendingPathComponent("install_id", isDirectory: false)
        XCTAssertEqual(try dirA.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try fileA.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // Verify persistence across AppActor configure, logIn, logOut, anonymous reset, and reset().
        let sdk = AppActor.shared
        let storage = InMemoryPaymentStorage()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_project_a",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        sdk.configureForTesting(
            config: config,
            client: MockPaymentClient(),
            storage: storage,
            paymentQueueStore: InMemoryPaymentQueueStore(),
            directory: tempDir
        )
        XCTAssertEqual(sdk.installId, idA)

        _ = try await sdk.logIn(newAppUserId: "user_signed_in")
        XCTAssertEqual(sdk.installId, idA)

        try await sdk.logOut()
        XCTAssertEqual(sdk.installId, idA)

        // Simulate anonymous identity reset + full SDK reset() + reconfigure.
        _ = storage.generateAnonymousAppUserId()
        XCTAssertEqual(sdk.installId, idA)

        await sdk.reset()
        XCTAssertNil(sdk.installId)

        sdk.configureForTesting(
            config: config,
            client: MockPaymentClient(),
            storage: storage,
            paymentQueueStore: InMemoryPaymentQueueStore(),
            directory: tempDir
        )
        XCTAssertEqual(sdk.installId, idA)
        await sdk.reset()
    }

    // MARK: - AppActorScreenContext & 0.0.3 Receipt Queue Backwards Compatibility

    func testScreenContextEncodesExactCamelCaseKeysAndOmitsNils() throws {
        let context = AppActorScreenContext(
            placementId: "paywall_main",
            campaignId: "11111111-1111-4111-8111-111111111111",
            splitVersion: 2,
            screenId: "scr_onboarding"
        )
        let data = try JSONEncoder().encode(context)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json.keys.sorted(), ["campaignId", "placementId", "screenId", "splitVersion"])
        XCTAssertEqual(json["placementId"] as? String, "paywall_main")
        XCTAssertEqual(json["campaignId"] as? String, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(json["splitVersion"] as? Int, 2)
        XCTAssertEqual(json["screenId"] as? String, "scr_onboarding")
        XCTAssertNil(json["buildId"])
        XCTAssertNil(json["environment"])
        XCTAssertNil(json["packageKey"])

        let extended = AppActorScreenContext(
            placementId: "paywall_main",
            buildId: "44444444-4444-4444-8444-444444444444",
            environment: "production",
            packageKey: "$rc_annual"
        )
        let extendedData = try JSONEncoder().encode(extended)
        let extendedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: extendedData) as? [String: Any])
        XCTAssertEqual(extendedJSON.keys.sorted(), ["buildId", "environment", "packageKey", "placementId"])
        let decoded = try JSONDecoder().decode(AppActorScreenContext.self, from: extendedData)
        XCTAssertEqual(decoded, extended)
    }

    func testLegacy003QueuedReceiptDecodesWithNilScreenContextAndPropagatesNewContext() throws {
        let legacyJSON = """
        {
          "key": "apple:tx_legacy",
          "bundleId": "com.test.app",
          "environment": "sandbox",
          "transactionId": "tx_legacy",
          "jws": "jws_legacy",
          "appUserId": "user_legacy",
          "productId": "com.test.pro",
          "originalTransactionId": "tx_legacy",
          "storefront": "USA",
          "offeringId": "off_1",
          "packageId": "pkg_1",
          "clientPurchaseContext": {
            "clientPurchaseAttemptStartedAt": 1700000000,
            "clientObservedAt": 1700000000,
            "clientDeliverySource": "purchase_flow",
            "clientPurchaseAttemptId": "attempt-legacy",
            "placement": "legacy.paywall",
            "sdkOriginated": true,
            "sdkVersion": "0.0.3"
          },
          "phase": "needsPost",
          "attemptCount": 0,
          "nextRetryAt": 1700000000,
          "firstSeenAt": 1700000000,
          "lastSeenAt": 1700000000,
          "sources": ["purchase"]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var item = try decoder.decode(AppActorPaymentQueueItem.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(item.screenContext)
        XCTAssertNil(AppActorPaymentProcessor.makeRequest(from: item).screenContext)

        let screenContext = AppActorScreenContext(
            placementId: "paywall_main",
            campaignId: "11111111-1111-4111-8111-111111111111",
            variantId: "22222222-2222-4222-8222-222222222222",
            splitVersion: 3,
            presentationId: "pres_1",
            screenId: "scr_1",
            revisionId: "33333333-3333-4333-8333-333333333333"
        )
        item.screenContext = screenContext
        let request = AppActorPaymentProcessor.makeRequest(from: item)
        XCTAssertEqual(request.screenContext, screenContext)
    }

    func testSDKVersionIs0114() {
        XCTAssertEqual(AppActor.sdkVersion, "0.1.19")
    }
}
