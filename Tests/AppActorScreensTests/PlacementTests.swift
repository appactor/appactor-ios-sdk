import CryptoKit
import XCTest
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) @testable import AppActorScreens

final class PlacementTests: XCTestCase {
    private let apiKey = "pk_test_placements_01"
    private let appId = "00000000-0000-7000-8000-000000000001"
    private let baseURL = URL(string: "https://api.appactor.test")!
    private let baseNow: TimeInterval = 1_750_000_000

    private var manifestPath: String {
        "/v1/public/catalog/\(ScreensTestCrypto.sha256(Data(apiKey.utf8)))/screens/production/manifest"
    }

    private func encodeManifestBody(_ manifest: PublicScreenManifest) throws -> Data {
        let data = try JSONEncoder().encode(manifest)
        let json = String(data: data, encoding: .utf8)!
        return Data("{\"data\":\(json),\"requestId\":\"req-p\"}".utf8)
    }

    private func makeVariant(
        id: String,
        screenId: String = "paywall",
        entry: ScreenCatalogEntry,
        weightBp: Int = 10_000,
        position: Int = 0
    ) -> PublicScreenManifestVariant {
        PublicScreenManifestVariant(
            id: id,
            name: "Variant \(id)",
            screenId: screenId,
            screenRowId: entry.screenRowId,
            revisionId: entry.revisionId,
            buildId: entry.buildId,
            weightBp: weightBp,
            position: position
        )
    }

    private func makeCampaign(
        id: String,
        priority: Int = 100,
        targetExperimentId: String? = nil,
        salt: String = "salt-v1",
        splitVersion: Int = 1,
        variants: [PublicScreenManifestVariant],
        startsAt: String? = nil,
        endsAt: String? = nil,
        targetingRules: ScreenTargetingRules = ScreenTargetingRules(),
        frequencyCap: ScreenFrequencyCap? = nil
    ) -> PublicScreenManifestCampaign {
        PublicScreenManifestCampaign(
            id: id,
            name: "Campaign \(id)",
            priority: priority,
            targetScreenId: variants.first?.screenRowId,
            targetExperimentId: targetExperimentId,
            salt: salt,
            splitVersion: splitVersion,
            variants: variants,
            startsAt: startsAt,
            endsAt: endsAt,
            targetingRules: targetingRules,
            frequencyCap: frequencyCap
        )
    }

    private func makeFixtureEntry(
        revisionId: String = "00000000-0000-7000-8000-000000000030",
        buildId: String = "00000000-0000-7000-8000-000000000020",
        screenRowId: String = "00000000-0000-7000-8000-000000000010",
        minSdkVersion: String = "0.0.1",
        capabilities: [String] = ["motion@1"],
        jsonText: String = #"{"screen":"paywall"}"#
    ) -> (entry: ScreenCatalogEntry, gzipData: Data) {
        let (artifact, gz) = ScreensTestCrypto.makeArtifact(language: "en-US", json: Data(jsonText.utf8))
        let entry = ScreensTestCrypto.makeEntry(
            screenRowId: screenRowId,
            buildId: buildId,
            revisionId: revisionId,
            minSdkVersion: minSdkVersion,
            capabilities: capabilities,
            artifacts: ["en-US": artifact]
        )
        return (entry, gz)
    }

    // MARK: - PlacementRuleEngine

    func testRuleEngineOrderingLegacySkipCatalogChecksAndReasons() {
        let (entryA, _) = makeFixtureEntry(revisionId: "rev-a", buildId: "bld-a", screenRowId: "row-a")
        let (entryBlocked, _) = makeFixtureEntry(revisionId: "rev-blocked", buildId: "bld-b", screenRowId: "row-b")
        let (entryMismatch, _) = makeFixtureEntry(revisionId: "rev-new", buildId: "bld-c", screenRowId: "row-c")
        let entries = [
            "a": entryA,
            "b": entryBlocked,
            "c": entryMismatch
        ]

        let legacy = makeCampaign(
            id: "01-legacy",
            priority: 1,
            targetExperimentId: "exp-old",
            variants: [makeVariant(id: "v-leg", screenId: "a", entry: entryA)]
        )
        let emptyVariants = makeCampaign(id: "02-empty", priority: 2, variants: [])
        let zeroWeightOnly = makeCampaign(
            id: "03-zero",
            priority: 3,
            variants: [makeVariant(id: "v-z", screenId: "a", entry: entryA, weightBp: 0)]
        )
        let blocked = makeCampaign(
            id: "04-blocked",
            priority: 4,
            variants: [
                makeVariant(id: "v-ok", screenId: "a", entry: entryA, weightBp: 5000, position: 0),
                makeVariant(id: "v-blk", screenId: "b", entry: entryBlocked, weightBp: 5000, position: 1)
            ]
        )
        let missingCatalog = makeCampaign(
            id: "05-missing-cat",
            priority: 5,
            variants: [makeVariant(id: "v-miss", screenId: "absent", entry: entryA)]
        )
        let revMismatch = makeCampaign(
            id: "06-rev-mismatch",
            priority: 6,
            variants: [makeVariant(id: "v-old", screenId: "c", entry: makeFixtureEntry(revisionId: "rev-old").entry)]
        )
        // Zero-weight blocked variant must NOT poison an otherwise valid campaign.
        let winTieA = makeCampaign(
            id: "a-tie",
            priority: 50,
            variants: [
                makeVariant(id: "v-live", screenId: "a", entry: entryA, weightBp: 10_000, position: 0),
                makeVariant(id: "v-dead-0", screenId: "b", entry: entryBlocked, weightBp: 0, position: 1)
            ]
        )
        let winTieB = makeCampaign(
            id: "b-tie",
            priority: 50,
            variants: [makeVariant(id: "v-b", screenId: "a", entry: entryA)]
        )

        let res = PlacementRuleEngine.evaluate(
            campaigns: [winTieB, revMismatch, missingCatalog, blocked, zeroWeightOnly, emptyVariants, legacy, winTieA],
            entries: entries,
            blockedRevisionIds: ["REV-BLOCKED"],
            context: PlacementEvaluationContext(now: baseNow)
        )

        XCTAssertEqual(res.decisionReason, .matched)
        XCTAssertEqual(res.matched?.id, "a-tie")
        XCTAssertEqual(
            res.evaluatedCampaigns.map { [$0.campaignId, $0.reason.rawValue] },
            [
                ["01-legacy", "missing_target"],
                ["02-empty", "missing_target"],
                ["03-zero", "missing_target"],
                ["04-blocked", "blocked_revision"],
                ["05-missing-cat", "not_active_in_catalog"],
                ["06-rev-mismatch", "not_active_in_catalog"],
                ["a-tie", "matched"],
                ["b-tie", "lower_priority_than_match"]
            ]
        )

        // Empty list returns no_campaigns.
        let empty = PlacementRuleEngine.evaluate(
            campaigns: [],
            entries: entries,
            blockedRevisionIds: [],
            context: PlacementEvaluationContext(now: baseNow)
        )
        XCTAssertNil(empty.matched)
        XCTAssertEqual(empty.decisionReason, .noCampaigns)
    }

    func testRuleEngineWindowsTargetingStrictAttributesVersionsAndFrequencyFallthrough() {
        let (entry, _) = makeFixtureEntry(revisionId: "rev-1")
        let entries = ["paywall": entry]
        let variant = [makeVariant(id: "v1", entry: entry)]
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let before = makeCampaign(id: "01-before", priority: 1, variants: variant, startsAt: fmt.string(from: Date(timeIntervalSince1970: baseNow + 0.001)))
        let after = makeCampaign(id: "02-after", priority: 2, variants: variant, endsAt: fmt.string(from: Date(timeIntervalSince1970: baseNow)))
        let badDate = makeCampaign(id: "03-bad-start", priority: 3, variants: variant, startsAt: "not-a-date")
        let country = makeCampaign(id: "04-country", priority: 4, variants: variant, targetingRules: ScreenTargetingRules(countries: ["US"]))
        let platform = makeCampaign(id: "05-platform", priority: 5, variants: variant, targetingRules: ScreenTargetingRules(platforms: ["android"]))
        let verMin = makeCampaign(id: "06-vmin", priority: 6, variants: variant, targetingRules: ScreenTargetingRules(appVersionMin: "2.10.0"))
        let verMax = makeCampaign(id: "07-vmax", priority: 7, variants: variant, targetingRules: ScreenTargetingRules(appVersionMax: "2.0.9"))
        let ent = makeCampaign(id: "08-ent", priority: 8, variants: variant, targetingRules: ScreenTargetingRules(entitlements: ["pro", "vip"]))
        let attrBoolVsInt = makeCampaign(id: "09-attr-int-bool", priority: 9, variants: variant, targetingRules: ScreenTargetingRules(attributes: ["flag": .bool(true)]))
        let attrStrVsBool = makeCampaign(id: "10-attr-str-bool", priority: 10, variants: variant, targetingRules: ScreenTargetingRules(attributes: ["strFlag": .bool(true)]))
        let attrMissing = makeCampaign(id: "11-attr-miss", priority: 11, variants: variant, targetingRules: ScreenTargetingRules(attributes: ["absent": .string("x")]))
        let zeroCap = makeCampaign(id: "12-zero-cap", priority: 12, variants: variant, frequencyCap: ScreenFrequencyCap(maxImpressions: 0, windowSeconds: 60))
        let capped = makeCampaign(id: "13-capped", priority: 13, variants: variant, frequencyCap: ScreenFrequencyCap(maxImpressions: 2, windowSeconds: 3600))
        let winner = makeCampaign(
            id: "14-win",
            priority: 14,
            variants: variant,
            startsAt: fmt.string(from: Date(timeIntervalSince1970: baseNow)),
            endsAt: fmt.string(from: Date(timeIntervalSince1970: baseNow + 0.001)),
            targetingRules: ScreenTargetingRules(
                countries: ["tr"],
                appVersionMin: "2.1.0",
                appVersionMax: "v2.1",
                platforms: ["iOS"],
                entitlements: ["pro"],
                attributes: ["tier": .string("gold"), "count": .int(3), "flag": .int(1)]
            ),
            frequencyCap: ScreenFrequencyCap(maxImpressions: 2, windowSeconds: 3600)
        )

        let res = PlacementRuleEngine.evaluate(
            campaigns: [before, after, badDate, country, platform, verMin, verMax, ent, attrBoolVsInt, attrStrVsBool, attrMissing, zeroCap, capped, winner],
            entries: entries,
            blockedRevisionIds: [],
            context: PlacementEvaluationContext(
                now: baseNow,
                country: " tr ",
                appVersion: "v2.1.0-beta.3",
                platform: "ios",
                entitlements: ["pro"],
                attributes: ["tier": .string("gold"), "count": .double(3.0), "flag": .int(1), "strFlag": .string("true")],
                campaignImpressions: ["13-capped": 2, "14-win": 1]
            )
        )

        XCTAssertEqual(res.matched?.id, "14-win")
        XCTAssertEqual(
            res.evaluatedCampaigns.map { [$0.campaignId, $0.reason.rawValue] },
            [
                ["01-before", "before_start"],
                ["02-after", "after_end"],
                ["03-bad-start", "before_start"],
                ["04-country", "country_mismatch"],
                ["05-platform", "platform_mismatch"],
                ["06-vmin", "version_below_min"],
                ["07-vmax", "version_above_max"],
                ["08-ent", "missing_entitlement"],
                ["09-attr-int-bool", "attribute_mismatch"],
                ["10-attr-str-bool", "attribute_mismatch"],
                ["11-attr-miss", "attribute_mismatch"],
                ["12-zero-cap", "frequency_cap_reached"],
                ["13-capped", "frequency_cap_reached"],
                ["14-win", "matched"]
            ]
        )

        // Version comparator & invalid version fail-closed.
        XCTAssertEqual(PlacementRuleEngine.compareVersions("2.1.0-beta.3", "2.1.0"), 0)
        XCTAssertEqual(PlacementRuleEngine.compareVersions("1.2", "1.2.0"), 0)
        XCTAssertEqual(PlacementRuleEngine.compareVersions("2.10.0", "2.2.0"), 1)
        XCTAssertNil(PlacementRuleEngine.compareVersions("not-a-version", "1.0.0"))
        let invalidMin = PlacementRuleEngine.evaluate(campaigns: [verMin], entries: entries, blockedRevisionIds: [], context: PlacementEvaluationContext(now: baseNow, appVersion: "invalid"))
        XCTAssertEqual(invalidMin.evaluatedCampaigns.first?.reason, .versionBelowMin)
        let invalidMax = PlacementRuleEngine.evaluate(campaigns: [verMax], entries: entries, blockedRevisionIds: [], context: PlacementEvaluationContext(now: baseNow, appVersion: "invalid"))
        XCTAssertEqual(invalidMax.evaluatedCampaigns.first?.reason, .versionAboveMax)
    }

    // MARK: - Bucketing Golden Vectors & Sticky Assignments

    func testMurmurHash3MatchesAll24GoldenVectors() {
        typealias Vector = (id: String, installId: String, salt: String, hash: UInt32, bucket: Int, variants: [MurmurHash3.VariantWeight], expected: String)
        let vectors: [Vector] = [
            ("uuid-01", "550e8400-e29b-41d4-a716-446655440000", "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d", 3129519884, 9884, [.init(id: "v-a", weightBp: 5000, position: 0), .init(id: "v-b", weightBp: 5000, position: 1)], "v-b"),
            ("uuid-02", "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "f47ac10b-58cc-4372-a567-0e02b2c3d479", 3505262022, 2022, [.init(id: "v-ctrl", weightBp: 10000, position: 0)], "v-ctrl"),
            ("uuid-03", "123e4567-e89b-12d3-a456-426614174000", "9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d", 1817927000, 7000, [.init(id: "v-a", weightBp: 3334, position: 0), .init(id: "v-b", weightBp: 3333, position: 1), .init(id: "v-c", weightBp: 3333, position: 2)], "v-c"),
            ("uuid-04", "c9bf9e57-1685-4c89-bafb-ff5af830be8a", "7d444840-9dc0-11d1-b245-5ffdce74fad2", 4294021662, 1662, [.init(id: "v-a", weightBp: 2500, position: 0), .init(id: "v-b", weightBp: 2500, position: 1), .init(id: "v-c", weightBp: 2500, position: 2), .init(id: "v-d", weightBp: 2500, position: 3)], "v-a"),
            ("uuid-05", "d9428888-122b-11e1-b85c-61cd3cbb3210", "00000000-0000-4000-8000-000000000001", 210260420, 420, [.init(id: "v-a", weightBp: 7000, position: 0), .init(id: "v-b", weightBp: 3000, position: 1)], "v-a"),
            ("uuid-06", "f81d4fae-7dec-11d0-a765-00a0c91e6bf6", "3f2504e0-4f89-41d3-9a0c-0305e82c3301", 4051829971, 9971, [.init(id: "v-b", weightBp: 3000, position: 1), .init(id: "v-a", weightBp: 7000, position: 0)], "v-b"),
            ("tail-mod0", "user", "s01", 952559810, 9810, [.init(id: "v-a", weightBp: 5000, position: 0), .init(id: "v-b", weightBp: 5000, position: 1)], "v-b"),
            ("tail-mod1", "user1", "s01", 2648657475, 7475, [.init(id: "v-a", weightBp: 3334, position: 0), .init(id: "v-b", weightBp: 3333, position: 1), .init(id: "v-c", weightBp: 3333, position: 2)], "v-c"),
            ("tail-mod2", "user12", "s01", 628724179, 4179, [.init(id: "v-a", weightBp: 2500, position: 0), .init(id: "v-b", weightBp: 2500, position: 1), .init(id: "v-c", weightBp: 2500, position: 2), .init(id: "v-d", weightBp: 2500, position: 3)], "v-b"),
            ("tail-mod3", "user123", "s01", 1116327374, 7374, [.init(id: "v-a", weightBp: 6000, position: 0), .init(id: "v-b", weightBp: 4000, position: 1)], "v-b"),
            ("utf8-turkish-lower", "ğüşiöç", "salt-tr", 4058213507, 3507, [.init(id: "v-a", weightBp: 5000, position: 0), .init(id: "v-b", weightBp: 5000, position: 1)], "v-a"),
            ("utf8-turkish-full", "ğüşiöçİĞÜŞÖÇ", "deneme-şç", 1676350624, 624, [.init(id: "v-a", weightBp: 3334, position: 0), .init(id: "v-b", weightBp: 3333, position: 1), .init(id: "v-c", weightBp: 3333, position: 2)], "v-a"),
            ("utf8-emoji", "🚀🔥", "launch-🚀", 1460758423, 8423, [.init(id: "v-a", weightBp: 2500, position: 0), .init(id: "v-b", weightBp: 2500, position: 1), .init(id: "v-c", weightBp: 2500, position: 2), .init(id: "v-d", weightBp: 2500, position: 3)], "v-d"),
            ("utf8-cjk", "日本語", "テスト-東京", 1557634665, 4665, [.init(id: "v-a", weightBp: 4000, position: 0), .init(id: "v-b", weightBp: 3000, position: 1), .init(id: "v-c", weightBp: 2000, position: 2), .init(id: "v-d", weightBp: 1000, position: 3)], "v-b"),
            ("utf8-arabic", "مرحبا", "اختبار-1", 83172696, 2696, [.init(id: "v-a", weightBp: 5000, position: 0), .init(id: "v-b", weightBp: 5000, position: 1)], "v-a"),
            ("utf8-mixed", "ıİ🚀日本語مرحبا", "café:naïve:🔥", 2101665987, 5987, [.init(id: "v-a", weightBp: 2500, position: 0), .init(id: "v-b", weightBp: 2500, position: 1), .init(id: "v-c", weightBp: 2500, position: 2), .init(id: "v-d", weightBp: 2500, position: 3)], "v-c"),
            ("edge-single-char", "a", "b", 2722392131, 2131, [.init(id: "v-a", weightBp: 5000, position: 0), .init(id: "v-b", weightBp: 5000, position: 1)], "v-a"),
            ("edge-long-128", "abcdefgh01234567abcdefgh01234567abcdefgh01234567abcdefgh01234567abcdefgh01234567abcdefgh01234567abcdefgh01234567abcdefgh01234567", "ZYXWVUTS98765432ZYXWVUTS98765432ZYXWVUTS98765432ZYXWVUTS98765432ZYXWVUTS98765432ZYXWVUTS98765432ZYXWVUTS98765432ZYXWVUTS98765432", 1485858186, 8186, [.init(id: "v-a", weightBp: 3334, position: 0), .init(id: "v-b", weightBp: 3333, position: 1), .init(id: "v-c", weightBp: 3333, position: 2)], "v-c"),
            ("edge-case-upper", "Case-Sensitive-User-42", "Salt-Case-V1", 2927288062, 8062, [.init(id: "v-a", weightBp: 9000, position: 0), .init(id: "v-b", weightBp: 1000, position: 1)], "v-a"),
            ("edge-case-lower", "case-sensitive-user-42", "Salt-Case-V1", 3506849838, 9838, [.init(id: "v-a", weightBp: 9000, position: 0), .init(id: "v-b", weightBp: 1000, position: 1)], "v-b"),
            ("edge-colon-in-input", "ios:device:abc:123", "placement:paywall:v2", 2036355104, 5104, [.init(id: "v-a", weightBp: 2500, position: 0), .init(id: "v-b", weightBp: 2500, position: 1), .init(id: "v-c", weightBp: 2500, position: 2), .init(id: "v-d", weightBp: 2500, position: 3)], "v-c"),
            ("edge-1bp-hit", "edge-bp-5121", "bp-salt", 3174800000, 0, [.init(id: "v-rare", weightBp: 1, position: 0), .init(id: "v-rest", weightBp: 9999, position: 1)], "v-rare"),
            ("edge-1bp-miss", "edge-bp-5433", "bp-salt", 4202230001, 1, [.init(id: "v-rare", weightBp: 1, position: 0), .init(id: "v-rest", weightBp: 9999, position: 1)], "v-rest"),
            ("edge-9999bp-tail", "edge-bp-32774", "bp-salt", 2738269999, 9999, [.init(id: "v-main", weightBp: 9999, position: 0), .init(id: "v-tail", weightBp: 1, position: 1)], "v-tail")
        ]

        for v in vectors {
            XCTAssertEqual(MurmurHash3.hash32("\(v.installId):\(v.salt)", seed: 0), v.hash, "hash mismatch for \(v.id)")
            XCTAssertEqual(MurmurHash3.bucket(installId: v.installId, salt: v.salt), v.bucket, "bucket mismatch for \(v.id)")
            XCTAssertEqual(MurmurHash3.selectVariant(installId: v.installId, salt: v.salt, variants: v.variants), v.expected, "variant mismatch for \(v.id)")
        }
    }

    func testStickyAssignmentKeepExistingSplitBumpRemovalAndReadOnlySelect() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let store = PlacementAssignmentStore(namespace: namespace)
        let (entry, _) = makeFixtureEntry()

        // Blank installId rejected cleanly.
        let campaignV1 = makeCampaign(
            id: "camp-1",
            salt: "salt-1",
            splitVersion: 1,
            variants: [
                makeVariant(id: "v-a", entry: entry, weightBp: 5000, position: 0),
                makeVariant(id: "v-b", entry: entry, weightBp: 5000, position: 1)
            ]
        )
        let blankSelection = await store.selectVariant(campaign: campaignV1, installId: "   ")
        XCTAssertNil(blankSelection)

        // Selection is strictly read-only (nothing persisted to disk).
        let installId = "550e8400-e29b-41d4-a716-446655440000"
        let firstOpt = await store.selectVariant(campaign: campaignV1, installId: installId)
        let first = try XCTUnwrap(firstOpt)
        XCTAssertFalse(first.usedStickyAssignment)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
        let stickyBeforeCommit = await store.stickyVariantId(campaignId: "camp-1", splitVersion: 1)
        XCTAssertNil(stickyBeforeCommit)

        // Commit persists atomically across a fresh store instance.
        try await store.commitAssignment(campaignId: "camp-1", splitVersion: 1, variantId: "v-a")
        let reloaded = PlacementAssignmentStore(namespace: namespace)
        let stickyAfterReload = await reloaded.stickyVariantId(campaignId: "camp-1", splitVersion: 1)
        XCTAssertEqual(stickyAfterReload, "v-a")

        // Weight tweak keeps surviving sticky variantId (`keep_existing`).
        let reweighted = makeCampaign(
            id: "camp-1",
            salt: "salt-1",
            splitVersion: 1,
            variants: [
                makeVariant(id: "v-a", entry: entry, weightBp: 1, position: 0),
                makeVariant(id: "v-b", entry: entry, weightBp: 9999, position: 1)
            ]
        )
        let keptOpt = await reloaded.selectVariant(campaign: reweighted, installId: installId)
        let kept = try XCTUnwrap(keptOpt)
        XCTAssertTrue(kept.usedStickyAssignment)
        XCTAssertEqual(kept.variant.id, "v-a")

        // Weight becoming 0 forces deterministic reselection.
        let zeroed = makeCampaign(
            id: "camp-1",
            salt: "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d",
            splitVersion: 1,
            variants: [
                makeVariant(id: "v-a", entry: entry, weightBp: 0, position: 0),
                makeVariant(id: "v-b", entry: entry, weightBp: 10_000, position: 1)
            ]
        )
        let reselectedZeroOpt = await reloaded.selectVariant(campaign: zeroed, installId: installId)
        let reselectedZero = try XCTUnwrap(reselectedZeroOpt)
        XCTAssertFalse(reselectedZero.usedStickyAssignment)
        XCTAssertEqual(reselectedZero.variant.id, "v-b")

        // `splitVersion` bump forces deterministic reselection (`uuid-01` -> bucket 9884 -> `v-b`).
        let bumped = makeCampaign(
            id: "camp-1",
            salt: "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d",
            splitVersion: 2,
            variants: [
                makeVariant(id: "v-a", entry: entry, weightBp: 5000, position: 0),
                makeVariant(id: "v-b", entry: entry, weightBp: 5000, position: 1)
            ]
        )
        let reselectedBumpOpt = await reloaded.selectVariant(campaign: bumped, installId: installId)
        let reselectedBump = try XCTUnwrap(reselectedBumpOpt)
        XCTAssertFalse(reselectedBump.usedStickyAssignment)
        XCTAssertEqual(reselectedBump.variant.id, "v-b")
        XCTAssertEqual(reselectedBump.bucket, 9884)
    }

    // MARK: - PlacementFrequencyStore

    func testFrequencyStoreRollingWindowReleaseAndLeaseExpiry() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let store = PlacementFrequencyStore(namespace: namespace, leaseDuration: 30.0)
        let (entry, _) = makeFixtureEntry()
        let camp = makeCampaign(
            id: "camp-cap",
            variants: [makeVariant(id: "v1", entry: entry)],
            frequencyCap: ScreenFrequencyCap(maxImpressions: 1, windowSeconds: 60)
        )

        // Non-positive caps rejected cleanly.
        let invalidCap = makeCampaign(
            id: "camp-invalid",
            variants: [makeVariant(id: "v1", entry: entry)],
            frequencyCap: ScreenFrequencyCap(maxImpressions: 0, windowSeconds: 0)
        )
        let invalidRes = await store.reserve(campaign: invalidCap, now: baseNow, monotonicNow: 100)
        XCTAssertNil(invalidRes)

        // Reserve -> release frees slot with 0 impressions.
        let r1Opt = await store.reserve(campaign: camp, now: baseNow, monotonicNow: 100)
        let r1 = try XCTUnwrap(r1Opt)
        let blockedByR1 = await store.reserve(campaign: camp, now: baseNow, monotonicNow: 105)
        XCTAssertNil(blockedByR1)
        await store.release(reservationId: r1.reservationId)
        let committedAfterRelease = await store.committedTimestamps(campaignId: "camp-cap")
        XCTAssertTrue(committedAfterRelease.isEmpty)

        // Lease expires after 30s monotonic -> new reservation succeeds.
        let r2Opt = await store.reserve(campaign: camp, now: baseNow, monotonicNow: 110)
        let r2 = try XCTUnwrap(r2Opt)
        let beforeExpiry = await store.reserve(campaign: camp, now: baseNow, monotonicNow: 139.9)
        XCTAssertNil(beforeExpiry)
        let r3Opt = await store.reserve(campaign: camp, now: baseNow, monotonicNow: 140.0)
        let r3 = try XCTUnwrap(r3Opt)
        let expiredCommit = try await store.commit(reservationId: r2.reservationId, now: baseNow, monotonicNow: 140.0)
        XCTAssertFalse(expiredCommit)

        // Idempotent commit records exactly 1 impression and persists across reload.
        let didCommit = try await store.commit(reservationId: r3.reservationId, now: baseNow, monotonicNow: 141.0)
        let secondCommit = try await store.commit(reservationId: r3.reservationId, now: baseNow, monotonicNow: 142.0)
        XCTAssertTrue(didCommit)
        XCTAssertFalse(secondCommit)

        let reloaded = PlacementFrequencyStore(namespace: namespace, leaseDuration: 30.0)
        let stillCapped = await reloaded.activeImpressions(for: [camp], now: baseNow + 60, monotonicNow: 200)
        XCTAssertEqual(stillCapped["camp-cap"], 1)
        let outsideWindow = await reloaded.activeImpressions(for: [camp], now: baseNow + 60.1, monotonicNow: 200)
        XCTAssertEqual(outsideWindow["camp-cap"], 0)
    }

    // MARK: - PresentationCoordinator (Concurrency, Preload, Lifecycle, Session, Offline Fallback)

    private func makeHarness(
        manifest: PublicScreenManifest,
        gzipByKey: [String: Data],
        tempDir: URL,
        nowBox: MutableBox<TimeInterval>? = nil,
        monotonicBox: MutableBox<TimeInterval>? = nil,
        configBox: MutableBox<AppActorScreensConfigurationSnapshot?>? = nil,
        manifestStatusOverride: Int? = nil,
        manifestDelayMs: Int = 0,
        offlineFallbackKey: Curve25519.Signing.PrivateKey? = nil,
        onScreenShown: (@Sendable (ScreenShownExposure) -> Void)? = nil
    ) throws -> (
        coordinator: PresentationCoordinator,
        repository: ScreenRepository,
        sessionID: String,
        configBox: MutableBox<AppActorScreensConfigurationSnapshot?>,
        nowBox: MutableBox<TimeInterval>,
        monotonicBox: MutableBox<TimeInterval>
    ) {
        let (session, sessionID) = MockURLProtocol.makeSession()
        let signingKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: signingKey.publicKey)
        var keyring: [String: Curve25519.Signing.PublicKey] = [keyId: signingKey.publicKey]
        if let offlineFallbackKey {
            keyring[ResponseSignatureVerifier.keyId(for: offlineFallbackKey.publicKey)] = offlineFallbackKey.publicKey
        }

        let now = nowBox ?? MutableBox<TimeInterval>(baseNow)
        let mono = monotonicBox ?? MutableBox<TimeInterval>(1_000.0)
        let cfg = configBox ?? MutableBox<AppActorScreensConfigurationSnapshot?>(
            AppActorScreensConfigurationSnapshot(
                baseURL: baseURL,
                apiKey: apiKey,
                headerMode: .apiKey,
                appUserId: "user-1",
                installId: "550e8400-e29b-41d4-a716-446655440000",
                sessionGeneration: 1,
                activeEntitlementKeys: [],
                entitlements: [:],
                pendingCustomerAttributes: ["plan": .string("pending_tier"), "pendingOnly": .bool(true)]
            )
        )

        let body = try encodeManifestBody(manifest)
        let mPath = manifestPath
        let key = apiKey
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path == mPath {
                if let status = manifestStatusOverride {
                    return (status, ["Content-Type": "application/json"], [Data("{}".utf8)], manifestDelayMs)
                }
                let t = Int64(now.value)
                let headers = ScreensTestCrypto.signCatalog(
                    privateKey: signingKey,
                    apiKey: key,
                    target: mPath,
                    body: body,
                    signedAt: t,
                    expiresAt: t + 600
                )
                return (200, headers, [body], manifestDelayMs)
            }
            for (r2Key, gz) in gzipByKey where path.hasSuffix(r2Key) {
                return (200, ["Content-Type": "application/gzip"], [gz], 0)
            }
            return (404, [:], [], 0)
        }

        let repository = ScreenRepository(
            configurationProvider: { cfg.value },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: signingKey.publicKey,
            keyring: keyring,
            nowProvider: { now.value }
        )
        let coordinator = PresentationCoordinator(
            repository: repository,
            configurationProvider: { cfg.value },
            storageBaseDirectory: tempDir,
            environment: .production,
            appId: offlineFallbackKey == nil ? nil : appId,
            countryProvider: { "TR" },
            appVersionProvider: { "2.1.0" },
            nowProvider: { now.value },
            monotonicNowProvider: { mono.value },
            onScreenShown: onScreenShown
        )
        return (coordinator, repository, sessionID, cfg, now, mono)
    }

    func testConcurrentPresentLockIdempotentCommitDismissAndPreloadZeroSideEffects() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entry, gz) = makeFixtureEntry()
        let camp = makeCampaign(
            id: "c1",
            salt: "s1",
            splitVersion: 1,
            variants: [makeVariant(id: "v1", entry: entry)],
            targetingRules: ScreenTargetingRules(attributes: ["plan": .string("override_tier"), "pendingOnly": .bool(true)]),
            frequencyCap: ScreenFrequencyCap(maxImpressions: 1, windowSeconds: 3600)
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [camp])]
        )
        let exposures = MutableBox<[ScreenShownExposure]>([])
        let h = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            manifestDelayMs: 40,
            onScreenShown: { exposure in
                var list = exposures.value
                list.append(exposure)
                exposures.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }

        // 1,000 preloadPlacement() calls record 0 impressions, 0 sticky assignments, 0 exposures.
        for _ in 0..<1_000 {
            let preload = await h.coordinator.preloadPlacement(
                placementKey: "onboarding",
                attributes: ["plan": .string("override_tier")]
            )
            if case .failure(let err) = preload {
                XCTFail("Unexpected preload failure: \(err)")
                return
            }
        }
        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let hasActiveAfterPreload = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActiveAfterPreload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.frequencyFileURL.path))
        XCTAssertTrue(exposures.value.isEmpty)

        // Concurrent presentPlacement calls when maxImpressions == 1: exactly one acquires lock.
        async let callA = h.coordinator.presentPlacement(placementKey: "onboarding", attributes: ["plan": .string("override_tier")])
        async let callB = h.coordinator.presentPlacement(placementKey: "onboarding", attributes: ["plan": .string("override_tier")])
        let (resA, resB) = await (callA, callB)
        let results = [resA, resB]
        let winners = results.compactMap { try? $0.get() }
        let losers = results.compactMap { r -> ScreenError? in
            if case .failure(let e) = r { return e }
            return nil
        }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(losers, [.alreadyPresented])

        let handle = winners[0]
        // Cancel before commit releases lock & reservation with zero exposure/stickiness.
        await handle.cancel()
        let hasActiveAfterCancel = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActiveAfterCancel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.frequencyFileURL.path))
        XCTAssertTrue(exposures.value.isEmpty)

        // Present again, double commitFirstVisibleFrame -> exactly 1 exposure & 1 impression.
        let secondHandle = try await h.coordinator.presentPlacement(
            placementKey: "onboarding",
            attributes: ["plan": .string("override_tier")]
        ).get()
        async let c1 = secondHandle.commitFirstVisibleFrame()
        async let c2 = secondHandle.commitFirstVisibleFrame()
        let (committed1, committed2) = await (c1, c2)
        XCTAssertEqual([committed1, committed2].filter { $0 }.count, 1)
        XCTAssertEqual(exposures.value.count, 1)
        XCTAssertEqual(exposures.value[0].placementId, "onboarding")
        XCTAssertEqual(exposures.value[0].campaignId, "c1")
        XCTAssertEqual(exposures.value[0].variantId, "v1")
        XCTAssertEqual(exposures.value[0].splitVersion, 1)
        XCTAssertEqual(exposures.value[0].presentationId, secondHandle.presentationId)
        XCTAssertEqual(exposures.value[0].appUserId, "user-1")

        let persistedSticky = await PlacementAssignmentStore(namespace: namespace).stickyVariantId(campaignId: "c1", splitVersion: 1)
        XCTAssertEqual(persistedSticky, "v1")
        let persistedImpressions = await PlacementFrequencyStore(namespace: namespace).committedTimestamps(campaignId: "c1")
        XCTAssertEqual(persistedImpressions.count, 1)

        // Dismiss releases lock; next call sees frequency cap reached (no_matching_campaign).
        await secondHandle.dismiss()
        let hasActiveAfterDismiss = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActiveAfterDismiss)
        let afterCap = await h.coordinator.presentPlacement(
            placementKey: "onboarding",
            attributes: ["plan": .string("override_tier")]
        )
        if case .failure(let err) = afterCap {
            XCTAssertEqual(err, .skipped(reason: "no_matching_campaign"))
        } else {
            XCTFail("Expected frequency-capped placement to skip")
        }
    }

    func testSessionChangeDuringPrepAndBeforeCommitAbortsCleanly() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entry, gz) = makeFixtureEntry()
        let camp = makeCampaign(id: "c1", variants: [makeVariant(id: "v1", entry: entry)])
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [camp])]
        )
        let exposures = MutableBox<[ScreenShownExposure]>([])
        let h = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            manifestDelayMs: 60,
            onScreenShown: { e in
                var list = exposures.value
                list.append(e)
                exposures.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }

        // Session generation changes mid-flight during manifest prep.
        let task = Task { await h.coordinator.presentPlacement(placementKey: "onboarding") }
        try await Task.sleep(for: .milliseconds(20))
        let oldCfg = h.configBox.value!
        h.configBox.value = AppActorScreensConfigurationSnapshot(
            baseURL: oldCfg.baseURL,
            apiKey: oldCfg.apiKey,
            headerMode: oldCfg.headerMode,
            appUserId: "user-2",
            installId: oldCfg.installId,
            sessionGeneration: 2,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [:]
        )
        let result = await task.value
        if case .failure(let err) = result {
            XCTAssertEqual(err, .skipped(reason: "session_changed"))
        } else {
            XCTFail("Expected session_changed abort")
        }
        let hasActiveAfterAbort = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActiveAfterAbort)
        XCTAssertTrue(exposures.value.isEmpty)

        // Session generation changes after prepare, before commitFirstVisibleFrame.
        let handle = try await h.coordinator.presentPlacement(placementKey: "onboarding").get()
        h.configBox.value = AppActorScreensConfigurationSnapshot(
            baseURL: oldCfg.baseURL,
            apiKey: oldCfg.apiKey,
            headerMode: oldCfg.headerMode,
            appUserId: "user-3",
            installId: oldCfg.installId,
            sessionGeneration: 3,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [:]
        )
        let didCommit = await handle.commitFirstVisibleFrame()
        XCTAssertFalse(didCommit)
        let hasActiveAfterCommitAbort = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActiveAfterCommitAbort)
        XCTAssertTrue(exposures.value.isEmpty)
        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
    }

    func testExpiredManifestUsesOnlyVerifiedCASOnTransientErrorsAndHonorsRevocation() async throws {
        let dir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (entry, gzip) = makeFixtureEntry(revisionId: "rev-cached")
        let artifact = try XCTUnwrap(entry.artifacts["en-US"])
        let campaign = makeCampaign(id: "c1", variants: [makeVariant(id: "v1", entry: entry)])
        let manifest = PublicScreenManifest(
            schemaVersion: 1, environment: .production, generation: 7,
            packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [],
            entries: ["paywall": entry], placements: [.init(id: "p1", key: "start", campaigns: [campaign])]
        )
        let offlineKey = Curve25519.Signing.PrivateKey()
        let h = try makeHarness(manifest: manifest, gzipByKey: [artifact.r2Key: gzip], tempDir: dir,
                                offlineFallbackKey: offlineKey)
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }
        _ = try await h.coordinator.preloadPlacement(placementKey: "start").get()
        await h.repository.registerFallbackScreen(placementKey: "start", data:
            OfflinePackV2VerifierTests.makeSignedEnvelope(privateKey: offlineKey, appId: appId, now: baseNow))
        h.nowBox.value += 601

        let status = MutableBox(503)
        MockURLProtocol.register(sessionID: h.sessionID) { request in
            XCTAssertEqual(request.url?.path, self.manifestPath, "Stale reads must never download packs")
            switch status.value {
            case -1: throw URLError(.notConnectedToInternet)
            case -2:
                h.monotonicBox.value += 6
                throw URLError(.timedOut)
            default: return (status.value, [:], [], 0)
            }
        }
        for failure in [503, -1, -2] {
            status.value = failure
            let handle = try await h.coordinator.presentPlacement(placementKey: "start").get()
            XCTAssertEqual(handle.pack.source, .cache)
            XCTAssertEqual(handle.pack.manifestGeneration, 7)
            XCTAssertEqual(handle.campaignId, "c1")
            await handle.cancel()
        }
        let active = await h.repository.currentManifest(environment: .production)
        XCTAssertNil(active)

        for failure in [403, 200] { // Neither a client error nor an unsigned 200 permits stale Tier 1.
            status.value = failure
            let pack = try await h.coordinator.preloadPlacement(placementKey: "start").get()
            XCTAssertEqual(pack.source, .offlineFallback)
        }
        status.value = 503
        let namespace = ScreenStorageNamespace(baseDirectory: dir, apiKey: apiKey, environment: .production)
        let cas = ScreenPackDiskCache(directory: namespace.casDirectoryURL)
        let cached = await cas.load(jsonSha256: artifact.jsonSha256)
        try Data("corrupt".utf8).write(to: namespace.casDirectoryURL.appendingPathComponent("\(artifact.jsonSha256).json"))
        let fallback = try await h.coordinator.preloadPlacement(placementKey: "start").get()
        XCTAssertEqual(fallback.source, .offlineFallback)

        try await cas.store(jsonData: XCTUnwrap(cached), jsonSha256: artifact.jsonSha256)
        try await ScreenManifestStore(namespace: namespace).saveBlockedRevisions(["REV-CACHED"])
        let blocked = await h.coordinator.preloadPlacement(placementKey: "start")
        XCTAssertEqual(blocked, .failure(.skipped(reason: "no_matching_campaign")))
    }

    func testOnlineNoMatchNeverFallsBackToOfflineWhileUnavailableDoes() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let offlineKey = Curve25519.Signing.PrivateKey()
        let fallbackEnvelope = OfflinePackV2VerifierTests.makeSignedEnvelope(
            privateKey: offlineKey,
            appId: appId,
            now: baseNow
        )

        let (entry, gz) = makeFixtureEntry(revisionId: "rev-target")
        let rejectedCamp = makeCampaign(
            id: "c-rejected",
            variants: [makeVariant(id: "v1", entry: entry)],
            targetingRules: ScreenTargetingRules(countries: ["JP"])
        )
        let onlineManifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [rejectedCamp])]
        )
        let hOnline = try makeHarness(
            manifest: onlineManifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            offlineFallbackKey: offlineKey
        )
        defer { MockURLProtocol.unregister(sessionID: hOnline.sessionID) }
        await hOnline.repository.registerFallbackScreen(placementKey: "onboarding", data: fallbackEnvelope)

        // Targeting rejected -> ineligible, NEVER falls back to Tier 2 offline pack.
        let rejected = await hOnline.coordinator.presentPlacement(placementKey: "onboarding")
        if case .failure(let err) = rejected {
            XCTAssertEqual(err, .skipped(reason: "no_matching_campaign"))
        } else {
            XCTFail("Expected online no-match without offline fallback")
        }
        let onlineElig = await hOnline.coordinator.lastFallbackEligibility
        XCTAssertEqual(onlineElig, .ineligible)

        // Incompatible capability fails cleanly without silently falling back.
        let tempDirCompat = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDirCompat) }
        let (badEntry, badGz) = makeFixtureEntry(revisionId: "rev-bad", capabilities: ["future_cap@99"])
        let compatManifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": badEntry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [makeCampaign(id: "c-bad", variants: [makeVariant(id: "v1", entry: badEntry)])])]
        )
        let hCompat = try makeHarness(
            manifest: compatManifest,
            gzipByKey: [badEntry.artifacts["en-US"]!.r2Key: badGz],
            tempDir: tempDirCompat,
            offlineFallbackKey: offlineKey
        )
        defer { MockURLProtocol.unregister(sessionID: hCompat.sessionID) }
        await hCompat.repository.registerFallbackScreen(placementKey: "onboarding", data: fallbackEnvelope)
        let compatRes = await hCompat.coordinator.presentPlacement(placementKey: "onboarding")
        if case .failure(.failed) = compatRes {
            let elig = await hCompat.coordinator.lastFallbackEligibility
            XCTAssertEqual(elig, .ineligible)
        } else {
            XCTFail("Expected clean compatibility failure without fallback")
        }

        // Manifest unavailable (HTTP 503) -> FallbackEligibility.unavailable -> Tier 2 offline pack succeeds.
        let tempDirOffline = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDirOffline) }
        let hOffline = try makeHarness(
            manifest: onlineManifest,
            gzipByKey: [:],
            tempDir: tempDirOffline,
            manifestStatusOverride: 503,
            offlineFallbackKey: offlineKey
        )
        defer { MockURLProtocol.unregister(sessionID: hOffline.sessionID) }
        await hOffline.repository.registerFallbackScreen(placementKey: "onboarding", data: fallbackEnvelope)
        let fallbackHandle = try await hOffline.coordinator.presentPlacement(placementKey: "onboarding").get()
        XCTAssertEqual(fallbackHandle.pack.source, .offlineFallback)
        XCTAssertNil(fallbackHandle.campaignId)
        XCTAssertNil(fallbackHandle.variantId)
        let offlineElig = await hOffline.coordinator.lastFallbackEligibility
        XCTAssertEqual(offlineElig, .unavailable)
        let committed = await fallbackHandle.commitFirstVisibleFrame()
        XCTAssertTrue(committed)
        await fallbackHandle.dismiss()
    }

    // MARK: - Presentation Commit & Guard Regression Tests

    func testIdentityChangeWithoutSessionGenerationBumpAbortsCommit() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entry, gz) = makeFixtureEntry()
        let camp = makeCampaign(id: "c1", variants: [makeVariant(id: "v1", entry: entry)])
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [camp])]
        )
        let exposures = MutableBox<[ScreenShownExposure]>([])
        let h = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            onScreenShown: { e in
                var list = exposures.value
                list.append(e)
                exposures.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }

        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)

        // Case 1: identityGeneration bumps (same sessionGeneration, same appUserId).
        let handle1 = try await h.coordinator.presentPlacement(placementKey: "onboarding").get()
        let orig = h.configBox.value!
        h.configBox.value = AppActorScreensConfigurationSnapshot(
            baseURL: orig.baseURL,
            apiKey: orig.apiKey,
            headerMode: orig.headerMode,
            appUserId: orig.appUserId,
            installId: orig.installId,
            sessionGeneration: orig.sessionGeneration,
            identityGeneration: orig.identityGeneration + 1,
            activeEntitlementKeys: orig.activeEntitlementKeys,
            entitlements: orig.entitlements,
            pendingCustomerAttributes: orig.pendingCustomerAttributes
        )
        let commit1 = await handle1.commitFirstVisibleFrame()
        XCTAssertFalse(commit1)
        let active1 = await h.coordinator.hasActivePresentation
        XCTAssertFalse(active1)
        XCTAssertTrue(exposures.value.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))

        // Case 2: appUserId changes (same sessionGeneration, same identityGeneration).
        let handle2 = try await h.coordinator.presentPlacement(placementKey: "onboarding").get()
        let snap2 = h.configBox.value!
        h.configBox.value = AppActorScreensConfigurationSnapshot(
            baseURL: snap2.baseURL,
            apiKey: snap2.apiKey,
            headerMode: snap2.headerMode,
            appUserId: "user-switched",
            installId: snap2.installId,
            sessionGeneration: snap2.sessionGeneration,
            identityGeneration: snap2.identityGeneration,
            activeEntitlementKeys: snap2.activeEntitlementKeys,
            entitlements: snap2.entitlements,
            pendingCustomerAttributes: snap2.pendingCustomerAttributes
        )
        let commit2 = await handle2.commitFirstVisibleFrame()
        XCTAssertFalse(commit2)
        let active2 = await h.coordinator.hasActivePresentation
        XCTAssertFalse(active2)
        XCTAssertTrue(exposures.value.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
    }

    func testTaskCancellationNeverTriggersOfflineFallbackAndReleasesLock() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let offlineKey = Curve25519.Signing.PrivateKey()
        let fallbackEnvelope = OfflinePackV2VerifierTests.makeSignedEnvelope(
            privateKey: offlineKey,
            appId: appId,
            now: baseNow
        )
        let (entry, gz) = makeFixtureEntry()
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [makeCampaign(id: "c1", variants: [makeVariant(id: "v1", entry: entry)])])]
        )
        let h = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            manifestDelayMs: 250,
            offlineFallbackKey: offlineKey
        )
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }
        await h.repository.registerFallbackScreen(placementKey: "onboarding", data: fallbackEnvelope)

        let task = Task { await h.coordinator.presentPlacement(placementKey: "onboarding") }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()

        let result = await task.value
        if case .failure(let err) = result {
            XCTAssertEqual(err, .skipped(reason: "cancelled"))
        } else {
            XCTFail("Expected cancelled skip without offline fallback, got \(result)")
        }
        let hasActive = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActive)
    }

    func testRevocationAddedToBlockedRevisionsBetweenPrepAndCommitBlocksOnlineAndTier2() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let offlineKey = Curve25519.Signing.PrivateKey()
        let offlineRevId = "00000000-0000-7000-8000-000000000099"
        let fallbackEnvelope = OfflinePackV2VerifierTests.makeSignedEnvelope(
            privateKey: offlineKey,
            appId: appId,
            revisionId: offlineRevId,
            now: baseNow
        )

        let (entry, gz) = makeFixtureEntry(revisionId: "rev-live-1")
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [makeCampaign(id: "c1", variants: [makeVariant(id: "v1", entry: entry)])])]
        )
        let exposures = MutableBox<[ScreenShownExposure]>([])
        let hOnline = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            offlineFallbackKey: offlineKey,
            onScreenShown: { e in
                var list = exposures.value
                list.append(e)
                exposures.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: hOnline.sessionID) }

        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let store = ScreenManifestStore(namespace: namespace)

        // Online handle revoked before commitFirstVisibleFrame.
        let onlineHandle = try await hOnline.coordinator.presentPlacement(placementKey: "onboarding").get()
        try await store.saveBlockedRevisions(["REV-LIVE-1"])
        let onlineCommitted = await onlineHandle.commitFirstVisibleFrame()
        XCTAssertFalse(onlineCommitted)
        XCTAssertTrue(exposures.value.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
        let onlineActive = await hOnline.coordinator.hasActivePresentation
        XCTAssertFalse(onlineActive)

        // Tier 2 offline fallback handle revoked before commitFirstVisibleFrame.
        let tempDirOffline = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDirOffline) }
        let offlineExposures = MutableBox<[ScreenShownExposure]>([])
        let hOffline = try makeHarness(
            manifest: manifest,
            gzipByKey: [:],
            tempDir: tempDirOffline,
            manifestStatusOverride: 503,
            offlineFallbackKey: offlineKey,
            onScreenShown: { e in
                var list = offlineExposures.value
                list.append(e)
                offlineExposures.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: hOffline.sessionID) }
        await hOffline.repository.registerFallbackScreen(placementKey: "onboarding", data: fallbackEnvelope)

        let offlineHandle = try await hOffline.coordinator.presentPlacement(placementKey: "onboarding").get()
        XCTAssertEqual(offlineHandle.pack.source, .offlineFallback)
        let offlineNamespace = ScreenStorageNamespace(baseDirectory: tempDirOffline, apiKey: apiKey, environment: .production)
        try await ScreenManifestStore(namespace: offlineNamespace).saveBlockedRevisions([offlineRevId.uppercased()])
        let offlineCommitted = await offlineHandle.commitFirstVisibleFrame()
        XCTAssertFalse(offlineCommitted)
        XCTAssertTrue(offlineExposures.value.isEmpty)
        let offlineActive = await hOffline.coordinator.hasActivePresentation
        XCTAssertFalse(offlineActive)
    }

    func testCommitDoesNotWriteAssignmentsWhenFrequencyCommitFails() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entry, gz) = makeFixtureEntry()
        let camp = makeCampaign(
            id: "c-cap",
            variants: [makeVariant(id: "v1", entry: entry)],
            frequencyCap: ScreenFrequencyCap(maxImpressions: 2, windowSeconds: 3600)
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [camp])]
        )
        let exposures = MutableBox<[ScreenShownExposure]>([])
        let h = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir,
            onScreenShown: { e in
                var list = exposures.value
                list.append(e)
                exposures.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }

        let handle = try await h.coordinator.presentPlacement(placementKey: "onboarding").get()
        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        // Make frequency.json rename fail with EISDIR after reserve() already ran loadIfNeeded().
        try FileManager.default.createDirectory(at: namespace.frequencyFileURL, withIntermediateDirectories: true)

        let didCommit = await handle.commitFirstVisibleFrame()
        XCTAssertFalse(didCommit)
        XCTAssertTrue(exposures.value.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.assignmentsFileURL.path))
        let hasActive = await h.coordinator.hasActivePresentation
        XCTAssertFalse(hasActive)

        // When assignStore.commitAssignment throws (EISDIR on assignments.json), exposure is NOT emitted
        // and the frequency impression is rolled back cleanly.
        let tempDir2 = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir2) }
        let exposures2 = MutableBox<[ScreenShownExposure]>([])
        let h2 = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir2,
            onScreenShown: { e in
                var list = exposures2.value
                list.append(e)
                exposures2.value = list
            }
        )
        defer { MockURLProtocol.unregister(sessionID: h2.sessionID) }
        let handle2 = try await h2.coordinator.presentPlacement(placementKey: "onboarding").get()
        let ns2 = ScreenStorageNamespace(baseDirectory: tempDir2, apiKey: apiKey, environment: .production)
        try FileManager.default.createDirectory(at: ns2.assignmentsFileURL, withIntermediateDirectories: true)
        let didCommit2 = await handle2.commitFirstVisibleFrame()
        XCTAssertFalse(didCommit2)
        XCTAssertTrue(exposures2.value.isEmpty)
        let rolledBackCount = await PlacementFrequencyStore(namespace: ns2).committedTimestamps(campaignId: "c-cap").count
        XCTAssertEqual(rolledBackCount, 0)
    }

    func testPinnedPackLoadIgnoresNewerStagedManifestForSameSlug() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entryV1, gzV1) = makeFixtureEntry(revisionId: "rev-gen1", buildId: "bld-gen1", screenRowId: "row-1", jsonText: #"{"v":1}"#)
        let (entryV2, gzV2) = makeFixtureEntry(revisionId: "rev-gen2", buildId: "bld-gen2", screenRowId: "row-1", jsonText: #"{"v":2}"#)
        let manifestV1 = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entryV1],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [makeCampaign(id: "camp-gen1", variants: [makeVariant(id: "v1", entry: entryV1)])])]
        )
        let manifestV2 = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 2,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entryV2],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [makeCampaign(id: "camp-gen2", variants: [makeVariant(id: "v2", entry: entryV2)])])]
        )

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let signingKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: signingKey.publicKey)
        let serveV2 = MutableBox<Bool>(false)
        let bodyV1 = try encodeManifestBody(manifestV1)
        let bodyV2 = try encodeManifestBody(manifestV2)
        let mPath = manifestPath
        let key = apiKey
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path == mPath {
                let body = serveV2.value ? bodyV2 : bodyV1
                let t = Int64(self.baseNow + (serveV2.value ? 10 : 0))
                let headers = ScreensTestCrypto.signCatalog(
                    privateKey: signingKey,
                    apiKey: key,
                    target: mPath,
                    body: body,
                    signedAt: t,
                    expiresAt: t + 600
                )
                return (200, headers, [body], 0)
            }
            if path.hasSuffix(entryV1.artifacts["en-US"]!.r2Key) {
                return (200, ["Content-Type": "application/gzip"], [gzV1], 0)
            }
            if path.hasSuffix(entryV2.artifacts["en-US"]!.r2Key) {
                return (200, ["Content-Type": "application/gzip"], [gzV2], 0)
            }
            return (404, [:], [], 0)
        }

        let cfg = AppActorScreensConfigurationSnapshot(
            baseURL: baseURL,
            apiKey: apiKey,
            headerMode: .apiKey,
            appUserId: "user-1",
            installId: "550e8400-e29b-41d4-a716-446655440000",
            sessionGeneration: 1,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [:]
        )
        let repository = ScreenRepository(
            configurationProvider: { cfg },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: signingKey.publicKey,
            keyring: [keyId: signingKey.publicKey],
            nowProvider: { self.baseNow }
        )
        let coordinator = PresentationCoordinator(
            repository: repository,
            configurationProvider: { cfg },
            storageBaseDirectory: tempDir,
            environment: .production,
            nowProvider: { self.baseNow }
        )

        // Load & cache gen 1 so it becomes the complete active manifest.
        _ = try await repository.loadManifest(environment: .production, verifyEntryPacks: true).get()
        // Fetch gen 2 with verifyEntryPacks=false -> gen 2 is staged because entryV2 is uncached.
        serveV2.value = true
        _ = try await repository.loadManifest(environment: .production, forceRefresh: true, verifyEntryPacks: false).get()

        // Coordinator evaluates active gen 1 and MUST load gen 1's pack (not staged gen 2's).
        let handle = try await coordinator.presentPlacement(placementKey: "onboarding").get()
        XCTAssertEqual(handle.campaignId, "camp-gen1")
        XCTAssertEqual(handle.revisionId, "rev-gen1")
        XCTAssertEqual(handle.buildId, "bld-gen1")
        XCTAssertEqual(handle.pack.manifestGeneration, 1)
        await handle.cancel()
    }

    func testLifecycleParityPostCommitCancelUncappedPast30sAndPreloadPreservesEligibility() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entry, gz) = makeFixtureEntry()
        // Uncapped campaign (frequencyCap == nil).
        let camp = makeCampaign(id: "c-uncapped", variants: [makeVariant(id: "v1", entry: entry)], frequencyCap: nil)
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [camp])]
        )
        let h = try makeHarness(
            manifest: manifest,
            gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz],
            tempDir: tempDir
        )
        defer { MockURLProtocol.unregister(sessionID: h.sessionID) }

        // Preload before any presentPlacement must leave lastFallbackEligibility untouched (nil).
        _ = try await h.coordinator.preloadPlacement(placementKey: "onboarding").get()
        let eligAfterPreload = await h.coordinator.lastFallbackEligibility
        XCTAssertNil(eligAfterPreload)

        // Uncapped presentation commits cleanly even after >30s simulated monotonic elapsed time.
        let handle = try await h.coordinator.presentPlacement(placementKey: "onboarding").get()
        h.monotonicBox.value += 45.0
        let didCommit = await handle.commitFirstVisibleFrame()
        XCTAssertTrue(didCommit)

        // Post-commit cancel() is a no-op: lock stays held until dismiss().
        await handle.cancel()
        let stillActive = await h.coordinator.hasActivePresentation
        XCTAssertTrue(stillActive)
        let blockedPresent = await h.coordinator.presentPlacement(placementKey: "onboarding")
        if case .failure(let err) = blockedPresent {
            XCTAssertEqual(err, .alreadyPresented)
        } else {
            XCTFail("Expected alreadyPresented while lock held after post-commit cancel()")
        }

        await handle.dismiss()
        let activeAfterDismiss = await h.coordinator.hasActivePresentation
        XCTAssertFalse(activeAfterDismiss)
    }

    func testRuleEngineStrictUTF16StringsAndFullCatalogIdentityCheck() {
        let (entry, _) = makeFixtureEntry(revisionId: "rev-1", buildId: "bld-1", screenRowId: "row-1")
        let entries = ["paywall": entry]

        // "é" (U+00E9) != "e\u{0301}" (U+0065 U+0301) under UTF-16 code-unit equality.
        let campNFC = makeCampaign(
            id: "c-utf16",
            variants: [makeVariant(id: "v1", entry: entry)],
            targetingRules: ScreenTargetingRules(attributes: ["label": .string("\u{00E9}")])
        )
        let mismatch = PlacementRuleEngine.evaluate(
            campaigns: [campNFC],
            entries: entries,
            blockedRevisionIds: [],
            context: PlacementEvaluationContext(now: baseNow, attributes: ["label": .string("e\u{0301}")])
        )
        XCTAssertNil(mismatch.matched)
        XCTAssertEqual(mismatch.evaluatedCampaigns.first?.reason, .attributeMismatch)

        let exact = PlacementRuleEngine.evaluate(
            campaigns: [campNFC],
            entries: entries,
            blockedRevisionIds: [],
            context: PlacementEvaluationContext(now: baseNow, attributes: ["label": .string("\u{00E9}")])
        )
        XCTAssertEqual(exact.matched?.id, "c-utf16")

        // Mismatched screenRowId or buildId fails catalog eligibility even if revisionId matches.
        let wrongRow = PublicScreenManifestVariant(
            id: "v-row",
            name: "Wrong Row",
            screenId: "paywall",
            screenRowId: "row-other",
            revisionId: "rev-1",
            buildId: "bld-1",
            weightBp: 10_000,
            position: 0
        )
        let wrongBuild = PublicScreenManifestVariant(
            id: "v-bld",
            name: "Wrong Build",
            screenId: "paywall",
            screenRowId: "row-1",
            revisionId: "rev-1",
            buildId: "bld-other",
            weightBp: 10_000,
            position: 0
        )
        let resRow = PlacementRuleEngine.evaluate(
            campaigns: [makeCampaign(id: "c-row", variants: [wrongRow])],
            entries: entries,
            blockedRevisionIds: [],
            context: PlacementEvaluationContext(now: baseNow)
        )
        XCTAssertEqual(resRow.evaluatedCampaigns.first?.reason, .notActiveInCatalog)
        let resBuild = PlacementRuleEngine.evaluate(
            campaigns: [makeCampaign(id: "c-bld", variants: [wrongBuild])],
            entries: entries,
            blockedRevisionIds: [],
            context: PlacementEvaluationContext(now: baseNow)
        )
        XCTAssertEqual(resBuild.evaluatedCampaigns.first?.reason, .notActiveInCatalog)
    }

    // MARK: - Final Polish Regressions

    func testPresentPlacementUsesSingleSharedColdStartDeadline() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (entry, gz) = makeFixtureEntry(revisionId: "rev-slow")
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [makeCampaign(id: "c-slow", variants: [makeVariant(id: "v1", entry: entry)])])]
        )
        let manifestBody = try encodeManifestBody(manifest)
        let signingKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: signingKey.publicKey)
        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let mPath = manifestPath
        let key = apiKey
        let packKey = entry.artifacts["en-US"]!.r2Key
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path == mPath {
                let t = Int64(self.baseNow)
                let headers = ScreensTestCrypto.signCatalog(
                    privateKey: signingKey,
                    apiKey: key,
                    target: mPath,
                    body: manifestBody,
                    signedAt: t,
                    expiresAt: t + 600
                )
                return (200, headers, [manifestBody], 180)
            }
            if path.hasSuffix(packKey) {
                return (200, ["Content-Type": "application/gzip"], [gz], 180)
            }
            return (404, [:], [], 0)
        }

        let cfg = AppActorScreensConfigurationSnapshot(
            baseURL: baseURL,
            apiKey: apiKey,
            headerMode: .apiKey,
            appUserId: "user-1",
            installId: "550e8400-e29b-41d4-a716-446655440000",
            sessionGeneration: 1,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [:]
        )
        let repo = ScreenRepository(
            configurationProvider: { cfg },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: signingKey.publicKey,
            keyring: [keyId: signingKey.publicKey],
            nowProvider: { self.baseNow }
        )
        let coordinator = PresentationCoordinator(
            repository: repo,
            configurationProvider: { cfg },
            storageBaseDirectory: tempDir,
            environment: .production,
            nowProvider: { self.baseNow }
        )

        let started = ContinuousClock.now
        let result = await coordinator.presentPlacement(placementKey: "onboarding", deadline: 0.25)
        let elapsed = started.duration(to: ContinuousClock.now).components
        let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18

        if case .failure(let err) = result {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected shared deadline timeout, got \(result)")
        }
        XCTAssertLessThan(elapsedSeconds, 0.42, "Expected shared 0.25s deadline instead of stacked 2x deadline (elapsed=\(elapsedSeconds)s)")
    }

    func testSharedNamespaceLockAndFrequencyCapAcrossCoordinators() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        let isolatedDir = ScreensTestCrypto.makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            try? FileManager.default.removeItem(at: isolatedDir)
        }

        let (entry, gz) = makeFixtureEntry(revisionId: "rev-shared")
        let camp = makeCampaign(
            id: "c-shared-cap",
            variants: [makeVariant(id: "v1", entry: entry)],
            frequencyCap: ScreenFrequencyCap(maxImpressions: 1, windowSeconds: 3600)
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [camp])]
        )
        let h1 = try makeHarness(manifest: manifest, gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz], tempDir: tempDir)
        let hIsolated = try makeHarness(manifest: manifest, gzipByKey: [entry.artifacts["en-US"]!.r2Key: gz], tempDir: isolatedDir)
        defer {
            MockURLProtocol.unregister(sessionID: h1.sessionID)
            MockURLProtocol.unregister(sessionID: hIsolated.sessionID)
        }

        let coordinator2 = PresentationCoordinator(
            repository: h1.repository,
            configurationProvider: { h1.configBox.value },
            storageBaseDirectory: tempDir,
            environment: .production,
            nowProvider: { self.baseNow },
            monotonicNowProvider: { h1.monotonicBox.value }
        )

        // Coordinator 1 acquires shared namespace lock -> coordinator 2 gets alreadyPresented.
        let handle1 = try await h1.coordinator.presentPlacement(placementKey: "onboarding").get()
        let blocked = await coordinator2.presentPlacement(placementKey: "onboarding")
        if case .failure(let err) = blocked {
            XCTAssertEqual(err, .alreadyPresented)
        } else {
            XCTFail("Expected shared namespace lock to reject concurrent presentation on coordinator2")
        }

        // Isolated temp dir namespace does NOT collide.
        let isolatedHandle = try await hIsolated.coordinator.presentPlacement(placementKey: "onboarding").get()
        await isolatedHandle.cancel()

        // Coordinator 1 commits (consuming cap=1) and dismisses -> coordinator 2 sees exhausted frequency cap atomically.
        let committed = await handle1.commitFirstVisibleFrame()
        XCTAssertTrue(committed)
        await handle1.dismiss()

        let capped = await coordinator2.presentPlacement(placementKey: "onboarding")
        if case .failure(let err) = capped {
            XCTAssertEqual(err, .skipped(reason: "no_matching_campaign"))
        } else {
            XCTFail("Expected shared frequency store to enforce cap=1 across coordinator2, got \(capped)")
        }
        let cappedEligibility = await coordinator2.lastFallbackEligibility
        XCTAssertEqual(cappedEligibility, .ineligible)
    }

    func testScreensResetWipesTelemetryAssignmentsAndFrequencyForMatchingApiKey() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetKey = "pk_test_reset_target_\(UUID().uuidString)"
        let targetSha = ScreensTestCrypto.sha256(Data(targetKey.utf8))
        let otherKey = "pk_test_reset_other_\(UUID().uuidString)"
        let targetNamespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: targetKey, environment: .production)
        let otherNamespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: otherKey, environment: .production)

        let targetQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: targetKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        let otherQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: otherKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        let exposure = ScreenShownExposure(
            placementId: "onboarding",
            campaignId: "c1",
            variantId: "v1",
            splitVersion: 1,
            presentationId: "pres-old-user",
            screenId: "s1",
            revisionId: "r1",
            buildId: "b1",
            environment: .production,
            occurredAt: baseNow,
            appUserId: "old_user"
        )
        let enqueuedTarget = await targetQueue.enqueue(exposure)
        let enqueuedOther = await otherQueue.enqueue(exposure)
        XCTAssertTrue(enqueuedTarget)
        XCTAssertTrue(enqueuedOther)

        let assignStore = PlacementAssignmentStore(namespace: targetNamespace)
        try await assignStore.commitAssignment(campaignId: "c1", splitVersion: 1, variantId: "v1")

        let (entry, _) = makeFixtureEntry(revisionId: "rev-reset")
        let camp = makeCampaign(
            id: "c1",
            variants: [makeVariant(id: "v1", entry: entry)],
            frequencyCap: ScreenFrequencyCap(maxImpressions: 2, windowSeconds: 3600)
        )
        let freqStore = PlacementFrequencyStore(namespace: targetNamespace)
        let resOpt = await freqStore.reserve(campaign: camp, now: baseNow, monotonicNow: 10)
        let res = try XCTUnwrap(resOpt)
        _ = try await freqStore.commit(reservationId: res.reservationId, now: baseNow, monotonicNow: 10)

        await targetQueue.handleReset(apiKeySha256: targetSha)
        await assignStore.handleReset(apiKeySha256: targetSha)
        await freqStore.handleReset(apiKeySha256: targetSha)
        await otherQueue.handleReset(apiKeySha256: targetSha)

        // Live state cleared.
        let targetCount = await targetQueue.queuedEventCount()
        XCTAssertEqual(targetCount, 0)
        let stickyAfter = await assignStore.stickyVariantId(campaignId: "c1", splitVersion: 1)
        XCTAssertNil(stickyAfter)
        let timestampsAfter = await freqStore.committedTimestamps(campaignId: "c1")
        XCTAssertTrue(timestampsAfter.isEmpty)

        // Reconfiguring a fresh telemetry queue with the same API key never reloads old appUserId events.
        let reloadedQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: targetKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        let reloadedCount = await reloadedQueue.queuedEventCount()
        XCTAssertEqual(reloadedCount, 0)

        // Other API key remains untouched.
        let otherCount = await otherQueue.queuedEventCount()
        XCTAssertEqual(otherCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherNamespace.telemetryQueueFileURL.path))
    }
}
