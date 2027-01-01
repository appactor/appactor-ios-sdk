import CryptoKit
import XCTest
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) @testable import AppActorScreens

final class ScreenManifestAndRepositoryTests: XCTestCase {
    private let apiKey = "pk_test_screens_01"
    private let baseURL = URL(string: "https://api.appactor.test")!

    private var manifestPath: String {
        "/v1/public/catalog/\(ScreensTestCrypto.sha256(Data(apiKey.utf8)))/screens/production/manifest"
    }

    private func encodeManifestBody(_ manifest: PublicScreenManifest) throws -> Data {
        let manifestData = try JSONEncoder().encode(manifest)
        let jsonString = String(data: manifestData, encoding: .utf8)!
        return Data("{\"data\":\(jsonString),\"requestId\":\"req-1\"}".utf8)
    }

    func testManifestChangeDetectionUsesETagAndIgnoresLegacyExperimentCampaigns() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec = MutableBox<TimeInterval>(1_750_000_000)

        let packJSON = Data(#"{"screen":"home"}"#.utf8)
        let (artifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: packJSON)
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])

        let campaignScreen = PublicScreenManifestCampaign(
            id: "c1",
            name: "Screen Only",
            priority: 1,
            targetScreenId: entry.screenRowId,
            targetExperimentId: nil,
            salt: "s1",
            splitVersion: 1,
            variants: [
                PublicScreenManifestVariant(
                    id: "v1",
                    name: "A",
                    screenId: "paywall",
                    screenRowId: entry.screenRowId,
                    revisionId: entry.revisionId,
                    buildId: entry.buildId,
                    weightBp: 10000,
                    position: 0
                )
            ]
        )
        let campaignLegacyExp = PublicScreenManifestCampaign(
            id: "c2",
            name: "Legacy Exp",
            priority: 2,
            targetScreenId: nil,
            targetExperimentId: "exp-legacy",
            salt: "s2",
            splitVersion: 1,
            variants: []
        )

        let m1 = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 5,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            experimentRevisions: ["exp-rev-1": entry],
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [campaignScreen, campaignLegacyExp])]
        )
        let body1 = try encodeManifestBody(m1)

        // Same generation (5), different campaign name -> ETag/bodySha256 changes!
        let campaignEdited = PublicScreenManifestCampaign(
            id: "c1",
            name: "Screen Only Edited",
            priority: 1,
            targetScreenId: entry.screenRowId,
            targetExperimentId: nil,
            salt: "s1",
            splitVersion: 1,
            variants: campaignScreen.variants
        )
        let m2 = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 5,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            experimentRevisions: nil,
            placements: [PublicScreenManifestPlacement(id: "p1", key: "onboarding", campaigns: [campaignEdited, campaignLegacyExp])]
        )
        let body2 = try encodeManifestBody(m2)

        let callCount = AtomicCounter()
        MockURLProtocol.register(sessionID: sessionID) { req in
            let n = callCount.increment()
            let t = Int64(nowSec.value)
            if n == 1 {
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body1, signedAt: t, expiresAt: t + 600)
                return (200, h, [body1], 0)
            } else if n == 2 {
                // Same body -> 304
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body1, statusCode: 304, bodySha256Override: ScreensTestCrypto.sha256(body1), signedAt: t, expiresAt: t + 600)
                return (304, h, [], 0)
            } else if n == 3 {
                // Edited campaign, same generation=5
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body2, signedAt: t, expiresAt: t + 600)
                return (200, h, [body2], 0)
            } else {
                // Invalid signature on 4th fetch -> preserves previous m2!
                var h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body1, signedAt: t, expiresAt: t + 600)
                h["X-AppActor-Signature"] = Data(repeating: 0, count: 64).base64EncodedString()
                return (200, h, [body1], 0)
            }
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value }
        )

        let first = try await repo.loadManifest(environment: .production).get()
        XCTAssertTrue(first.contentChanged)
        XCTAssertEqual(first.manifest.generation, 5)
        XCTAssertEqual(first.manifest.eligibleCampaigns(forPlacementKey: "onboarding").map(\.id), ["c1"])

        let second = try await repo.loadManifest(environment: .production, forceRefresh: true).get()
        XCTAssertFalse(second.contentChanged)

        let third = try await repo.loadManifest(environment: .production, forceRefresh: true).get()
        XCTAssertTrue(third.contentChanged)
        XCTAssertEqual(third.manifest.generation, 5)
        XCTAssertEqual(third.manifest.placements.first?.campaigns.first?.name, "Screen Only Edited")

        // Failed 4th refresh preserves previous verified manifest
        let fourth = await repo.loadManifest(environment: .production, forceRefresh: true)
        if case .success = fourth { XCTFail("Expected signature verification failure") }
        let retained = await repo.currentManifest(environment: .production)
        XCTAssertEqual(retained?.bodySha256, third.bodySha256)

        // After signed expiry, disk manifest is NOT treated as fresh valid online manifest
        nowSec.value = 1_750_000_600 // now == expiresAt
        let freshRepo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value }
        )
        let expiredCheck = await freshRepo.currentManifest(environment: .production)
        XCTAssertNil(expiredCheck)
    }

    func testBlockedRevisionBlocksCachedPackAndTier2FallbackImmediately() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let packJSON = Data(#"{"screen":"blocked"}"#.utf8)
        let (artifact, gzipData) = ScreensTestCrypto.makeArtifact(language: "en-US", json: packJSON)
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])

        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [entry.revisionId.uppercased()],
            entries: [:],
            experimentRevisions: nil,
            placements: []
        )
        let body = try encodeManifestBody(manifest)
        let appId = "00000000-0000-7000-8000-000000000001"
        let offlineEnvelope = OfflinePackV2VerifierTests.makeSignedEnvelope(
            privateKey: privateKey,
            appId: appId,
            environment: .production,
            revisionId: entry.revisionId,
            json: packJSON,
            now: nowSec
        )

        MockURLProtocol.register(sessionID: sessionID) { req in
            if req.url?.path.contains("/manifest") == true {
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
                return (200, h, [body], 0)
            }
            return (200, ["Content-Type": "application/json"], [gzipData], 0)
        }

        // Seed pack into CAS beforehand
        let namespace = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let cas = ScreenPackDiskCache(directory: namespace.casDirectoryURL)
        try await cas.store(jsonData: packJSON, jsonSha256: artifact.jsonSha256)

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec }
        )
        _ = try await repo.loadManifest(environment: .production).get()

        let blockedPack = await repo.loadPack(for: entry, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production)
        XCTAssertEqual(blockedPack, .failure(.skipped(reason: "revision_blocked")))

        await repo.registerFallbackScreen(placementKey: "p1", data: offlineEnvelope)
        let blockedFallback = await repo.loadOfflineFallback(placementKey: "p1", appId: appId, environment: .production, preferredLocales: ["en-US"])
        XCTAssertEqual(blockedFallback, .failure(.skipped(reason: "revision_blocked")))
    }

    func testCoalescingColdStartDeadlineAndSessionGenerationGuard() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000
        let manifest = PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 1, packBaseUrl: nil, blockedRevisionIds: [], entries: [:], placements: [])
        let body = try encodeManifestBody(manifest)
        let hits = AtomicCounter()
        let sessionGen = MutableBox<UInt64>(1)

        MockURLProtocol.register(sessionID: sessionID) { _ in
            _ = hits.increment()
            let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
            return (200, h, [body], 150)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey, sessionGeneration: sessionGen.value) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec },
            coldStartDeadline: 2.0
        )

        // Coalesced concurrent manifest fetches hit network once
        async let r1 = repo.loadManifest(environment: .production)
        async let r2 = repo.loadManifest(environment: .production)
        let (res1, res2) = await (r1, r2)
        XCTAssertNotNil(try? res1.get())
        XCTAssertNotNil(try? res2.get())
        XCTAssertEqual(hits.value, 1)

        // Cold start single deadline timeout
        let timedOut = await repo.loadManifest(environment: .production, forceRefresh: true, deadline: 0.03)
        XCTAssertEqual(timedOut, .failure(.timeout))

        // Wait for the still-running coalesced 150ms request to finish before replacing the stub handler.
        try await Task.sleep(for: .milliseconds(350))

        // Session generation bump mid-flight drops stale response
        MockURLProtocol.register(sessionID: sessionID) { _ in
            sessionGen.value = 2
            let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
            return (200, h, [body], 40)
        }
        let stale = await repo.loadManifest(environment: .production, forceRefresh: true, deadline: 1.0)
        XCTAssertEqual(stale, .failure(.skipped(reason: "session_changed")))
    }

    func testQRPreviewUsesNonceSigningAndIsIsolatedInPreviewNamespace() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec = Int64(AppActorClock.calibratedTimestamp())

        let json = Data(#"{"screen":"preview_paywall"}"#.utf8)
        let (artifact, gzipData) = ScreensTestCrypto.makeArtifact(language: "tr", json: json)
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["tr": artifact])
        let previewResult = ScreenPreviewResolveResult(
            schemaVersion: 1,
            preview: true,
            telemetryDisabled: true,
            experimentAssignmentDisabled: true,
            appId: "00000000-0000-7000-8000-000000000001",
            environment: .sandbox,
            screenKey: "paywall",
            language: "tr",
            expiresAt: "2027-01-01T00:00:00.000Z",
            packBaseUrl: "https://cdn.appactor.test",
            entry: entry
        )
        let previewBody = Data("{\"data\":\(String(data: try JSONEncoder().encode(previewResult), encoding: .utf8)!),\"requestId\":\"prev-1\"}".utf8)

        MockURLProtocol.register(sessionID: sessionID) { req in
            if req.url?.path == "/v1/screens/preview" {
                XCTAssertEqual(req.value(forHTTPHeaderField: "X-API-Key"), self.apiKey)
                XCTAssertNotNil(req.value(forHTTPHeaderField: "X-AppActor-Nonce"))
                let h = ScreensTestCrypto.signNonceResponse(
                    privateKey: privateKey,
                    request: req,
                    apiKey: self.apiKey,
                    statusCode: 200,
                    body: previewBody,
                    timestamp: nowSec
                )
                return (200, h, [previewBody], 0)
            }
            return (200, ["Content-Type": "application/json"], [gzipData], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            // Keep the preview before its fixed 2027 expiry. Signature time still uses the real clock.
            nowProvider: { 1_798_761_600 - 60 }
        )
        let resolved = try await repo.resolvePreview(token: "spt1.payload.sig").get()
        XCTAssertEqual(resolved.environment, .preview)
        XCTAssertEqual(resolved.source, .preview)
        XCTAssertEqual(resolved.language, "tr")
        XCTAssertEqual(resolved.jsonData, json)

        let previewNS = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .preview)
        let prodNS = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let sandboxNS = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .sandbox)

        XCTAssertTrue(FileManager.default.fileExists(atPath: previewNS.casDirectoryURL.appendingPathComponent("\(artifact.jsonSha256).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prodNS.casDirectoryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandboxNS.casDirectoryURL.path))
    }

    func testGen11FailedPackKeepsGen10ActiveAndBlocksGen11RevisionsImmediately() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let stableJSON = Data(#"{"screen":"stable_v10"}"#.utf8)
        let (stableArtifact, stableGzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: stableJSON)
        let stableEntry = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000011",
            buildId: "00000000-0000-7000-8000-000000000021",
            revisionId: "00000000-0000-7000-8000-000000000031",
            artifacts: ["en-US": stableArtifact]
        )

        let rev10JSON = Data(#"{"screen":"revoked_v10"}"#.utf8)
        let (rev10Artifact, rev10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: rev10JSON)
        let rev10Entry = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000012",
            buildId: "00000000-0000-7000-8000-000000000022",
            revisionId: "00000000-0000-7000-8000-000000000032",
            artifacts: ["en-US": rev10Artifact]
        )

        let badJSON = Data(#"{"screen":"v11_bad"}"#.utf8)
        let (badArtifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: badJSON)
        let entry11 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000013",
            buildId: "00000000-0000-7000-8000-000000000023",
            revisionId: "00000000-0000-7000-8000-000000000033",
            artifacts: ["en-US": badArtifact]
        )

        let gen10 = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 10,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["stable": stableEntry, "rev10": rev10Entry],
            placements: []
        )
        let gen11 = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 11,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [rev10Entry.revisionId],
            entries: ["stable": stableEntry, "v11": entry11],
            placements: []
        )
        let body10 = try encodeManifestBody(gen10)
        let body11 = try encodeManifestBody(gen11)

        let stage = MutableBox<Int>(10)
        let packMode = MutableBox<String>("404")

        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let body = stage.value == 10 ? body10 : body11
                let h = ScreensTestCrypto.signCatalog(
                    privateKey: privateKey,
                    apiKey: self.apiKey,
                    target: self.manifestPath,
                    body: body,
                    signedAt: Int64(nowSec),
                    expiresAt: Int64(nowSec) + 600
                )
                return (200, h, [body], 0)
            }
            if path.hasSuffix(stableArtifact.r2Key) {
                return (200, ["Content-Type": "application/json"], [stableGzip], 0)
            }
            if path.hasSuffix(rev10Artifact.r2Key) {
                return (200, ["Content-Type": "application/json"], [rev10Gzip], 0)
            }
            if path.hasSuffix(badArtifact.r2Key) {
                if packMode.value == "bad_sha" {
                    return (200, ["Content-Type": "application/json"], [Data(#"{"tampered":true}"#.utf8)], 0)
                }
                return (404, ["Content-Type": "text/plain"], [Data("Not Found".utf8)], 0)
            }
            return (404, [:], [], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec }
        )

        // Gen 10 completes cleanly with verified packs in CAS.
        let m10 = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(m10.manifest.generation, 10)

        // Sub-case A: Gen 11 with 404 pack via verifyEntryPacks: true keeps gen 10 active and blocks rev10 immediately.
        stage.value = 11
        packMode.value = "404"
        let gen11ResA = await repo.loadManifest(environment: .production, forceRefresh: true, verifyEntryPacks: true, preferredLocales: ["en-US"])
        if case .success = gen11ResA { XCTFail("Expected gen 11 pack failure (404)") }

        let activeAfterA = await repo.currentManifest(environment: .production)
        XCTAssertEqual(activeAfterA?.manifest.generation, 10)
        let isRev10Blocked = await repo.isRevisionBlocked(rev10Entry.revisionId, environment: .production)
        XCTAssertTrue(isRev10Blocked)
        let blockedRev10Pack = await repo.loadPack(for: rev10Entry, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production)
        XCTAssertEqual(blockedRev10Pack, .failure(.skipped(reason: "revision_blocked")))
        let stablePack = try await repo.loadPack(for: stableEntry, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production).get()
        XCTAssertEqual(stablePack.jsonData, stableJSON)

        // Sub-case B: Gen 11 staged via default loadManifest() + loadPack() with bad SHA-256 also keeps gen 10 active.
        packMode.value = "bad_sha"
        let stagedM11 = try await repo.loadManifest(environment: .production, forceRefresh: true).get()
        XCTAssertEqual(stagedM11.manifest.generation, 11)
        let badPackRes = await repo.loadPack(
            for: entry11,
            packBaseUrl: "https://cdn.appactor.test",
            preferredLocales: ["en-US"],
            environment: .production,
            manifestGeneration: 11
        )
        if case .success = badPackRes { XCTFail("Expected gen 11 pack failure (bad SHA)") }

        // Cold restart still sees gen 10 as active fallback and keeps rev10 blocked.
        let coldRepo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec }
        )
        let coldActive = await coldRepo.currentManifest(environment: .production)
        XCTAssertEqual(coldActive?.manifest.generation, 10)
        let coldBlocked = await coldRepo.isRevisionBlocked(rev10Entry.revisionId, environment: .production)
        XCTAssertTrue(coldBlocked)
    }

    func testColdStartOfflineEnforcesPersistedBlockedRevisionsEvenAfterManifestExpiry() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec = MutableBox<TimeInterval>(1_750_000_000)

        let packJSON = Data(#"{"screen":"offline_blocked"}"#.utf8)
        let (artifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: packJSON)
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])
        let appId = "00000000-0000-7000-8000-000000000001"
        let offlineEnvelope = OfflinePackV2VerifierTests.makeSignedEnvelope(
            privateKey: privateKey,
            appId: appId,
            environment: .production,
            revisionId: entry.revisionId,
            json: packJSON,
            now: nowSec.value
        )

        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [entry.revisionId],
            entries: [:],
            placements: []
        )
        let body = try encodeManifestBody(manifest)

        MockURLProtocol.register(sessionID: sessionID) { _ in
            let t = Int64(nowSec.value)
            let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: t, expiresAt: t + 60)
            return (200, h, [body], 0)
        }

        let onlineRepo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value }
        )
        _ = try await onlineRepo.loadManifest(environment: .production).get()

        // Advance past manifest expiry and simulate cold restart offline.
        nowSec.value += 120
        MockURLProtocol.register(sessionID: sessionID) { _ in
            throw URLError(.notConnectedToInternet)
        }

        let coldRepo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value }
        )
        let expired = await coldRepo.currentManifest(environment: .production)
        XCTAssertNil(expired)
        await coldRepo.registerFallbackScreen(placementKey: "p1", data: offlineEnvelope)
        let fallbackResult = await coldRepo.loadOfflineFallback(
            placementKey: "p1",
            appId: appId,
            environment: .production,
            preferredLocales: ["en-US"]
        )
        XCTAssertEqual(fallbackResult, .failure(.skipped(reason: "revision_blocked")))
        let packResult = await coldRepo.loadPack(
            for: entry,
            packBaseUrl: "https://cdn.appactor.test",
            preferredLocales: ["en-US"],
            environment: .production
        )
        XCTAssertEqual(packResult, .failure(.skipped(reason: "revision_blocked")))
    }

    func testAwaitWithDeadlineReturnsImmediatelyOnHungRequest() async {
        let hungTask = Task<Int, Error> {
            try await Task.sleep(for: .seconds(30))
            return 42
        }
        defer { hungTask.cancel() }

        let start = ContinuousClock.now
        let deadline = start + .milliseconds(150)
        do {
            _ = try await ScreenRepository.awaitWithDeadline(task: hungTask, deadline: deadline)
            XCTFail("Expected ScreenError.timeout")
        } catch let error as ScreenError {
            XCTAssertEqual(error, .timeout)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .milliseconds(500))
    }

    func testRedirectsBlockedAndOversizedBodiesRejectedOnPackManifestAndPreview() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let targetHits = AtomicCounter()
        let leakedHeader = MutableBox<Bool>(false)

        MockURLProtocol.register(sessionID: sessionID) { req in
            if req.url?.host == "evil.example" {
                _ = targetHits.increment()
                if req.value(forHTTPHeaderField: "X-API-Key") != nil || req.value(forHTTPHeaderField: "X-AppActor-Nonce") != nil {
                    leakedHeader.value = true
                }
                return (200, ["Content-Type": "application/json"], [Data("{}".utf8)], 0)
            }
            return (302, ["Location": "https://evil.example/steal"], [], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey]
        )

        let packJSON = Data(#"{"screen":"redir"}"#.utf8)
        let (artifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: packJSON)
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])

        let manifestRes = await repo.loadManifest(environment: .production, forceRefresh: true)
        guard case .failure(.failed(let mErr)) = manifestRes else {
            return XCTFail("Expected manifest redirect error, got \(manifestRes)")
        }
        XCTAssertTrue(mErr.lowercased().contains("redirect"))

        let packRes = await repo.loadPack(for: entry, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production)
        guard case .failure(.failed(let pErr)) = packRes else {
            return XCTFail("Expected pack redirect error, got \(packRes)")
        }
        XCTAssertTrue(pErr.lowercased().contains("redirect"))

        let previewRes = await repo.resolvePreview(token: "spt1.redir.sig")
        guard case .failure(.failed(let prErr)) = previewRes else {
            return XCTFail("Expected preview redirect error, got \(previewRes)")
        }
        XCTAssertTrue(prErr.lowercased().contains("redirect"))

        XCTAssertEqual(targetHits.value, 0)
        XCTAssertFalse(leakedHeader.value)

        // Oversized manifest (> 2 MiB) and preview (> 256 KiB) abort early.
        let bigManifestChunk = Data(repeating: 0x41, count: (2 * 1024 * 1024) + 128)
        let bigPreviewChunk = Data(repeating: 0x42, count: (256 * 1024) + 128)
        MockURLProtocol.register(sessionID: sessionID) { req in
            if req.url?.path.contains("/manifest") == true {
                return (200, ["Content-Type": "application/json"], [bigManifestChunk], 0)
            }
            return (200, ["Content-Type": "application/json"], [bigPreviewChunk], 0)
        }

        let bigManifestRes = await repo.loadManifest(environment: .production, forceRefresh: true)
        guard case .failure(.failed(let bmErr)) = bigManifestRes else {
            return XCTFail("Expected oversized manifest failure, got \(bigManifestRes)")
        }
        XCTAssertTrue(bmErr.contains("exceeds"))

        let bigPreviewRes = await repo.resolvePreview(token: "spt1.big.sig")
        guard case .failure(.failed(let bpErr)) = bigPreviewRes else {
            return XCTFail("Expected oversized preview failure, got \(bigPreviewRes)")
        }
        XCTAssertTrue(bpErr.contains("exceeds"))
    }

    func testPreviewRejectsPastAndEqualExpiresAt() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec = MutableBox<TimeInterval>(1_798_761_600) // 2027-01-01T00:00:00Z
        let sigTimestamp = Int64(AppActorClock.calibratedTimestamp())

        let json = Data(#"{"screen":"preview_expiry"}"#.utf8)
        let (artifact, gzipData) = ScreensTestCrypto.makeArtifact(language: "en-US", json: json)
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])
        let previewResult = ScreenPreviewResolveResult(
            schemaVersion: 1,
            preview: true,
            telemetryDisabled: true,
            experimentAssignmentDisabled: true,
            appId: "00000000-0000-7000-8000-000000000001",
            environment: .sandbox,
            screenKey: "paywall",
            language: "en-US",
            expiresAt: "2027-01-01T00:00:00.000Z",
            packBaseUrl: "https://cdn.appactor.test",
            entry: entry
        )
        let previewBody = Data("{\"data\":\(String(data: try JSONEncoder().encode(previewResult), encoding: .utf8)!),\"requestId\":\"prev-exp\"}".utf8)

        MockURLProtocol.register(sessionID: sessionID) { req in
            if req.url?.path == "/v1/screens/preview" {
                let h = ScreensTestCrypto.signNonceResponse(
                    privateKey: privateKey,
                    request: req,
                    apiKey: self.apiKey,
                    statusCode: 200,
                    body: previewBody,
                    timestamp: sigTimestamp
                )
                return (200, h, [previewBody], 0)
            }
            return (200, ["Content-Type": "application/json"], [gzipData], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value }
        )

        // Exact boundary: now == expiresAt -> rejected (strict <)
        let equalRes = await repo.resolvePreview(token: "spt1.eq.sig")
        guard case .failure(.failed(let eqErr)) = equalRes else {
            return XCTFail("Expected preview rejection at now == expiresAt, got \(equalRes)")
        }
        XCTAssertTrue(eqErr.lowercased().contains("expired"))

        // Past: now > expiresAt -> rejected
        nowSec.value = 1_798_761_601
        let pastRes = await repo.resolvePreview(token: "spt1.past.sig")
        guard case .failure(.failed(let pastErr)) = pastRes else {
            return XCTFail("Expected preview rejection at now > expiresAt, got \(pastRes)")
        }
        XCTAssertTrue(pastErr.lowercased().contains("expired"))

        // Valid: now < expiresAt -> accepted
        nowSec.value = 1_798_761_599
        let validRes = try await repo.resolvePreview(token: "spt1.ok.sig").get()
        XCTAssertEqual(validRes.jsonData, json)
    }

    func testMultiEntryPartialFailureKeepsGen10AndRecoversGen10PackB() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let aJSON = Data(#"{"screen":"a_v10"}"#.utf8)
        let (aArtifact, aGzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: aJSON)
        let entryA = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000101",
            buildId: "00000000-0000-7000-8000-000000000201",
            revisionId: "00000000-0000-7000-8000-000000000301",
            artifacts: ["en-US": aArtifact]
        )

        let b10JSON = Data(#"{"screen":"b_v10"}"#.utf8)
        let (b10Artifact, b10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: b10JSON)
        let entryB10 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000102",
            buildId: "00000000-0000-7000-8000-000000000202",
            revisionId: "00000000-0000-7000-8000-000000000302",
            artifacts: ["en-US": b10Artifact]
        )

        let b11JSON = Data(#"{"screen":"b_v11_missing"}"#.utf8)
        let (b11Artifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: b11JSON)
        let entryB11 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000102",
            buildId: "00000000-0000-7000-8000-000000000212",
            revisionId: "00000000-0000-7000-8000-000000000312",
            artifacts: ["en-US": b11Artifact]
        )

        let body10 = try encodeManifestBody(PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 10,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["a": entryA, "b": entryB10],
            placements: []
        ))
        let body11 = try encodeManifestBody(PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 11,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["a": entryA, "b": entryB11],
            placements: []
        ))

        let stage = MutableBox<Int>(10)
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let body = stage.value == 10 ? body10 : body11
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
                return (200, h, [body], 0)
            }
            if path.hasSuffix(aArtifact.r2Key) { return (200, ["Content-Type": "application/json"], [aGzip], 0) }
            if path.hasSuffix(b10Artifact.r2Key) { return (200, ["Content-Type": "application/json"], [b10Gzip], 0) }
            return (404, ["Content-Type": "text/plain"], [Data("Not Found".utf8)], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec }
        )

        let m10 = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(m10.manifest.generation, 10)

        // Stage gen 11 (unchanged A, 404 B) without overwriting active gen 10.
        stage.value = 11
        let staged = try await repo.loadManifest(environment: .production, forceRefresh: true).get()
        XCTAssertEqual(staged.manifest.generation, 11)

        // Loading A must NOT promote gen 11 while B11 is missing.
        let loadedA = try await repo.loadPack(for: entryA, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production).get()
        XCTAssertEqual(loadedA.jsonData, aJSON)
        let activeAfterA = await repo.currentManifest(environment: .production)
        XCTAssertEqual(activeAfterA?.manifest.generation, 10)

        // Loading B11 fails on gen 11 and recovers gen 10's verified B10 pack.
        let recoveredB = try await repo.loadPack(for: entryB11, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production).get()
        XCTAssertEqual(recoveredB.jsonData, b10JSON)
        XCTAssertEqual(recoveredB.revisionId, entryB10.revisionId)
        XCTAssertEqual(recoveredB.manifestGeneration, 10)
        let activeAfterB = await repo.currentManifest(environment: .production)
        XCTAssertEqual(activeAfterB?.manifest.generation, 10)
    }

    func testExpiredActiveManifestNeverServedOnFallback() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec = MutableBox<TimeInterval>(1_750_000_000)

        let b10JSON = Data(#"{"screen":"b_v10_expiring"}"#.utf8)
        let (b10Artifact, b10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: b10JSON)
        let entryB10 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000112",
            buildId: "00000000-0000-7000-8000-000000000212",
            revisionId: "00000000-0000-7000-8000-000000000312",
            artifacts: ["en-US": b10Artifact]
        )
        let b11JSON = Data(#"{"screen":"b_v11_404"}"#.utf8)
        let (b11Artifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: b11JSON)
        let entryB11 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000112",
            buildId: "00000000-0000-7000-8000-000000000222",
            revisionId: "00000000-0000-7000-8000-000000000322",
            artifacts: ["en-US": b11Artifact]
        )

        let body10 = try encodeManifestBody(PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 10,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["b": entryB10],
            placements: []
        ))
        let body11 = try encodeManifestBody(PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 11,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["b": entryB11],
            placements: []
        ))

        let stage = MutableBox<Int>(10)
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let t = Int64(nowSec.value)
                let body = stage.value == 10 ? body10 : body11
                let ttl: Int64 = stage.value == 10 ? 100 : 600
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: t, expiresAt: t + ttl)
                return (200, h, [body], 0)
            }
            if path.hasSuffix(b10Artifact.r2Key) { return (200, ["Content-Type": "application/json"], [b10Gzip], 0) }
            return (404, ["Content-Type": "text/plain"], [Data("Not Found".utf8)], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value }
        )

        _ = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()

        // Stage gen 11 while gen 10 is still valid, then expire gen 10 before loading B11.
        stage.value = 11
        nowSec.value += 50
        _ = try await repo.loadManifest(environment: .production, forceRefresh: true).get()
        nowSec.value += 50 // now == gen10.expiresAt (gen11 still valid)

        let expiredFallback = await repo.loadPack(for: entryB11, packBaseUrl: "https://cdn.appactor.test", preferredLocales: ["en-US"], environment: .production)
        if case .success = expiredFallback {
            XCTFail("Expected failure instead of serving expired gen 10 pack")
        }

        // Direct fetch after gen 10 expired also fails cleanly on 404 gen 11 pack.
        let verifyRes = await repo.loadManifest(environment: .production, forceRefresh: true, verifyEntryPacks: true, preferredLocales: ["en-US"])
        if case .success = verifyRes {
            XCTFail("Expected failure on gen 11 404 pack")
        }
    }

    func testLocaleSpecificAndCorruptCASCompleteness() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let en10JSON = Data(#"{"screen":"v10_en"}"#.utf8)
        let tr10JSON = Data(#"{"screen":"v10_tr"}"#.utf8)
        let (en10Art, en10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: en10JSON)
        let (tr10Art, tr10Gzip) = ScreensTestCrypto.makeArtifact(language: "tr", json: tr10JSON)
        let entry10 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000120",
            buildId: "00000000-0000-7000-8000-000000000220",
            revisionId: "00000000-0000-7000-8000-000000000320",
            artifacts: ["en-US": en10Art, "tr": tr10Art]
        )

        let en11JSON = Data(#"{"screen":"v11_en"}"#.utf8)
        let tr11JSON = Data(#"{"screen":"v11_tr"}"#.utf8)
        let (en11Art, en11Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: en11JSON)
        let (tr11Art, tr11Gzip) = ScreensTestCrypto.makeArtifact(language: "tr", json: tr11JSON)
        let entry11 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000120",
            buildId: "00000000-0000-7000-8000-000000000221",
            revisionId: "00000000-0000-7000-8000-000000000321",
            artifacts: ["en-US": en11Art, "tr": tr11Art]
        )

        let body10 = try encodeManifestBody(PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 10,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["home": entry10],
            placements: []
        ))
        let body11 = try encodeManifestBody(PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 11,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["home": entry11],
            placements: []
        ))

        let stage = MutableBox<Int>(10)
        let tr11Hits = AtomicCounter()
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let body = stage.value == 10 ? body10 : body11
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
                return (200, h, [body], 0)
            }
            if path.hasSuffix(en10Art.r2Key) { return (200, ["Content-Type": "application/json"], [en10Gzip], 0) }
            if path.hasSuffix(tr10Art.r2Key) { return (200, ["Content-Type": "application/json"], [tr10Gzip], 0) }
            if path.hasSuffix(en11Art.r2Key) { return (200, ["Content-Type": "application/json"], [en11Gzip], 0) }
            if path.hasSuffix(tr11Art.r2Key) {
                _ = tr11Hits.increment()
                return (200, ["Content-Type": "application/json"], [tr11Gzip], 0)
            }
            return (404, [:], [], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec }
        )

        // Gen 10 verified for Turkish locale.
        _ = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["tr"]).get()

        // Seed only en-US pack of gen 11 into CAS; on a `tr` device, gen 11 MUST stay staged.
        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let cas = ScreenPackDiskCache(directory: ns.casDirectoryURL)
        try await cas.store(jsonData: en11JSON, jsonSha256: en11Art.jsonSha256)

        stage.value = 11
        _ = try await repo.loadManifest(environment: .production, forceRefresh: true, preferredLocales: ["tr"]).get()
        let activeOnlyEnCached = await repo.currentManifest(environment: .production)
        XCTAssertEqual(activeOnlyEnCached?.manifest.generation, 10)

        // Corrupt the `tr` CAS file for gen 11: MUST evict and re-download clean `tr` pack before promoting.
        try Data("CORRUPT".utf8).write(to: ns.casDirectoryURL.appendingPathComponent("\(tr11Art.jsonSha256).json"))
        let promoted = try await repo.loadManifest(environment: .production, forceRefresh: true, verifyEntryPacks: true, preferredLocales: ["tr"]).get()
        XCTAssertEqual(promoted.manifest.generation, 11)
        XCTAssertEqual(tr11Hits.value, 1)
        let activeAfterVerify = await repo.currentManifest(environment: .production)
        XCTAssertEqual(activeAfterVerify?.manifest.generation, 11)
        let verifiedTR = await cas.load(jsonSha256: tr11Art.jsonSha256)
        XCTAssertEqual(verifiedTR, tr11JSON)
    }

    func testRevocationMonotonicOrderingRejectsSlowAndStaleManifestResponses() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let revA = "00000000-0000-7000-8000-000000000901"
        let revB = "00000000-0000-7000-8000-000000000902"
        let revC = "00000000-0000-7000-8000-000000000903"

        let p10JSON = Data(#"{"screen":"p10"}"#.utf8)
        let (p10Art, p10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: p10JSON)
        let entry10 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000130", buildId: "00000000-0000-7000-8000-000000000230", revisionId: "00000000-0000-7000-8000-000000000330", artifacts: ["en-US": p10Art])

        let p11JSON = Data(#"{"screen":"p11_slow"}"#.utf8)
        let (p11Art, p11Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: p11JSON)
        let entry11 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000131", buildId: "00000000-0000-7000-8000-000000000231", revisionId: "00000000-0000-7000-8000-000000000331", artifacts: ["en-US": p11Art])

        let p12JSON = Data(#"{"screen":"p12_fast"}"#.utf8)
        let (p12Art, p12Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: p12JSON)
        let entry12 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000132", buildId: "00000000-0000-7000-8000-000000000232", revisionId: "00000000-0000-7000-8000-000000000332", artifacts: ["en-US": p12Art])

        let body10 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 10, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["p": entry10], placements: []))
        let body11 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 11, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [revA], entries: ["p": entry11], placements: []))
        let body12 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 12, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [revA, revB], entries: ["p": entry12], placements: []))
        let bodyStale = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 13, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [revC], entries: ["p": entry12], placements: []))

        let stage = MutableBox<Int>(10)
        let p11Started = DispatchSemaphore(value: 0)
        let releaseP11 = DispatchSemaphore(value: 0)

        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let s = stage.value
                let body: Data
                let signedAt: Int64
                if s == 10 {
                    body = body10; signedAt = Int64(nowSec)
                } else if s == 11 {
                    body = body11; signedAt = Int64(nowSec)
                } else if s == 12 {
                    body = body12; signedAt = Int64(nowSec) + 2
                } else {
                    body = bodyStale; signedAt = Int64(nowSec) + 1 // older than gen 12!
                }
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: signedAt, expiresAt: signedAt + 600)
                return (200, h, [body], 0)
            }
            if path.hasSuffix(p10Art.r2Key) { return (200, ["Content-Type": "application/json"], [p10Gzip], 0) }
            if path.hasSuffix(p11Art.r2Key) {
                p11Started.signal()
                _ = releaseP11.wait(timeout: .now() + 5)
                return (200, ["Content-Type": "application/json"], [p11Gzip], 0)
            }
            if path.hasSuffix(p12Art.r2Key) { return (200, ["Content-Type": "application/json"], [p12Gzip], 0) }
            return (404, [:], [], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec + 2 }
        )

        _ = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()

        // Start slow gen 11 fetch+verify.
        stage.value = 11
        let slowGen11 = Task {
            await repo.loadManifest(environment: .production, forceRefresh: true, deadline: 5.0, verifyEntryPacks: true, preferredLocales: ["en-US"])
        }
        XCTAssertEqual(p11Started.wait(timeout: .now() + 2), .success)

        // While gen 11 pack download is stalled, gen 12 arrives with revB blocked and completes.
        stage.value = 12
        let gen12 = try await repo.loadManifest(environment: .production, forceRefresh: true, deadline: 5.0, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(gen12.manifest.generation, 12)
        let revBBlockedBefore = await repo.isRevisionBlocked(revB, environment: .production)
        XCTAssertTrue(revBBlockedBefore)

        // Release slow gen 11 pack download: must NOT overwrite gen 12 snapshot or blocklist.
        releaseP11.signal()
        let gen11Outcome = await slowGen11.value
        XCTAssertEqual(gen11Outcome, .failure(.skipped(reason: "manifest_superseded")))

        let active = await repo.currentManifest(environment: .production)
        XCTAssertEqual(active?.manifest.generation, 12)
        let revABlocked = await repo.isRevisionBlocked(revA, environment: .production)
        let revBBlocked = await repo.isRevisionBlocked(revB, environment: .production)
        XCTAssertTrue(revABlocked)
        XCTAssertTrue(revBBlocked)

        // Older signedAt (< gen 12's signedAt) is discarded without modifying blocked-revisions.json.
        stage.value = 13
        let staleRes = await repo.loadManifest(environment: .production, forceRefresh: true, deadline: 2.0)
        XCTAssertEqual(staleRes, .failure(.skipped(reason: "manifest_superseded")))
        let revCBlocked = await repo.isRevisionBlocked(revC, environment: .production)
        XCTAssertFalse(revCBlocked)

        // Verify cold restart reads gen 12 + intact blocklist from disk.
        let coldRepo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec + 2 }
        )
        let coldActive = await coldRepo.currentManifest(environment: .production)
        let coldRevBBlocked = await coldRepo.isRevisionBlocked(revB, environment: .production)
        let coldRevCBlocked = await coldRepo.isRevisionBlocked(revC, environment: .production)
        XCTAssertEqual(coldActive?.manifest.generation, 12)
        XCTAssertTrue(coldRevBBlocked)
        XCTAssertFalse(coldRevCBlocked)
    }

    func testExpiredDiskManifestRevalidatesWithSigned304AfterRestart() async throws {
        let dir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (session, id) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: id) }
        let key = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: key.publicKey)
        let now = MutableBox<TimeInterval>(1_750_000_000)
        let body = try encodeManifestBody(.init(schemaVersion: 1, environment: .production, generation: 1,
                                                packBaseUrl: nil, blockedRevisionIds: [], entries: [:], placements: []))
        let hits = AtomicCounter()
        MockURLProtocol.register(sessionID: id) { request in
            let first = hits.increment() == 1
            let headers = ScreensTestCrypto.signCatalog(privateKey: key, apiKey: self.apiKey, target: self.manifestPath,
                                                        body: body, signedAt: Int64(now.value), expiresAt: Int64(now.value) + 600)
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), first ? nil : headers["ETag"])
            return first ? (200, headers, [body], 0) : (304, headers, [], 0)
        }
        func repository() -> ScreenRepository {
            ScreenRepository(configurationProvider: { ScreensTestCrypto.makeConfigSnapshot() },
                             session: session, storageBaseDirectory: dir, v1PublicKey: key.publicKey,
                             keyring: [keyId: key.publicKey], nowProvider: { now.value })
        }
        let original = try await repository().loadManifest(environment: .production).get()
        now.value = original.expiresAt
        let refreshed = try await repository().loadManifest(environment: .production).get()
        XCTAssertFalse(refreshed.contentChanged)
        XCTAssertEqual(refreshed.expiresAt, now.value + 600)
        let active = await repository().currentManifest(environment: .production)
        XCTAssertEqual(active, refreshed)
        XCTAssertEqual(hits.value, 2)
    }

    func testBackgroundRefreshSkipsIncompatibleEntriesButKeepsActiveManifestOnCDNFailure() async throws {
        let dir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (session, id) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: id) }
        let key = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: key.publicKey)
        let now: Int64 = 1_750_000_000
        let ready = ScreensTestCrypto.makeArtifact(language: "en-US", json: Data("{}".utf8))
        let missing = ScreensTestCrypto.makeArtifact(language: "en-US", json: Data("[]".utf8))
        let entries = [
            "ready": ScreensTestCrypto.makeEntry(artifacts: ["en-US": ready.artifact]),
            "future": ScreensTestCrypto.makeEntry(revisionId: "future", minSdkVersion: "99.0.0", artifacts: [:]),
            "unsupported": ScreensTestCrypto.makeEntry(revisionId: "cap", capabilities: ["future@9"], artifacts: [:])
        ]
        let readyBody = try encodeManifestBody(.init(schemaVersion: 1, environment: .production, generation: 2,
            packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: entries, placements: []))
        let nextEntry = ScreensTestCrypto.makeEntry(revisionId: "next", artifacts: ["en-US": missing.artifact])
        let nextBody = try encodeManifestBody(.init(schemaVersion: 1, environment: .production, generation: 3,
            packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["ready": nextEntry], placements: []))
        let manifestHits = AtomicCounter()
        let missingHits = AtomicCounter()
        MockURLProtocol.register(sessionID: id) { request in
            let path = request.url!.path
            if path == self.manifestPath {
                let body = manifestHits.increment() == 1 ? readyBody : nextBody
                let headers = ScreensTestCrypto.signCatalog(privateKey: key, apiKey: self.apiKey,
                    target: path, body: body, signedAt: now, expiresAt: now + 600)
                return (200, headers, [body], 0)
            }
            if path.hasSuffix(ready.artifact.r2Key) { return (200, [:], [ready.gzipData], 0) }
            _ = missingHits.increment()
            return (503, [:], [], 0)
        }
        let config = ScreensTestCrypto.makeConfigSnapshot()
        let repo = ScreenRepository(configurationProvider: { config }, session: session, storageBaseDirectory: dir,
                                    v1PublicKey: key.publicKey, keyring: [keyId: key.publicKey], nowProvider: { Double(now) })
        await repo.triggerBackgroundRefresh(environment: .production, capturedConfig: config, preferredLocales: ["en-US"]).value
        let active = await repo.currentManifest(environment: .production)
        XCTAssertEqual(active?.manifest.generation, 2)
        XCTAssertEqual(missingHits.value, 0)

        await repo.triggerBackgroundRefresh(environment: .production, capturedConfig: config, preferredLocales: ["en-US"]).value
        let retained = await repo.currentManifest(environment: .production)
        XCTAssertEqual(missingHits.value, 1)
        XCTAssertEqual(retained, active)
        let pack = try await repo.loadExactPack(for: entries["ready"]!, packBaseUrl: nil,
                                                environment: .production, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(pack.source, .cache)
    }

    func testNotModifiedVerifiesMissingPackAndBackgroundRefreshPromotesAutomatically() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec = MutableBox<TimeInterval>(1_750_000_000)

        let p10JSON = Data(#"{"screen":"p10"}"#.utf8)
        let (p10Art, p10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: p10JSON)
        let entry10 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000140", buildId: "00000000-0000-7000-8000-000000000240", revisionId: "00000000-0000-7000-8000-000000000340", artifacts: ["en-US": p10Art])

        let p11JSON = Data(#"{"screen":"p11_bg"}"#.utf8)
        let (p11Art, p11Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: p11JSON)
        let entry11 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000140", buildId: "00000000-0000-7000-8000-000000000241", revisionId: "00000000-0000-7000-8000-000000000341", artifacts: ["en-US": p11Art])

        let body10 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 10, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["p": entry10], placements: []))
        let body11 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 11, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["p": entry11], placements: []))

        let manifestMode = MutableBox<String>("200_10")
        let p10Hits = AtomicCounter()
        let p11Hits = AtomicCounter()
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let t = Int64(nowSec.value)
                if manifestMode.value == "200_10" {
                    let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body10, signedAt: t, expiresAt: t + 600)
                    return (200, h, [body10], 0)
                } else if manifestMode.value == "304_10" {
                    let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body10, statusCode: 304, bodySha256Override: ScreensTestCrypto.sha256(body10), signedAt: t, expiresAt: t + 600)
                    return (304, h, [], 0)
                } else {
                    let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body11, signedAt: t, expiresAt: t + 600)
                    return (200, h, [body11], 0)
                }
            }
            if path.hasSuffix(p10Art.r2Key) {
                _ = p10Hits.increment()
                return (200, ["Content-Type": "application/json"], [p10Gzip], 0)
            }
            if path.hasSuffix(p11Art.r2Key) {
                _ = p11Hits.increment()
                return (200, ["Content-Type": "application/json"], [p11Gzip], 0)
            }
            return (404, [:], [], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec.value },
            staleAfterSeconds: 10
        )

        // Load gen 10 and verify p10 into CAS.
        _ = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(p10Hits.value, 1)

        // Delete p10 from CAS, return 304: verifyEntryPacks: true MUST re-fetch & verify p10.
        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let cas = ScreenPackDiskCache(directory: ns.casDirectoryURL)
        await cas.remove(jsonSha256: p10Art.jsonSha256)
        manifestMode.value = "304_10"

        let after304 = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(after304.manifest.generation, 10)
        XCTAssertEqual(p10Hits.value, 2)
        let restoredP10 = await cas.load(jsonSha256: p10Art.jsonSha256)
        XCTAssertEqual(restoredP10, p10JSON)

        // Make gen 10 stale (still unexpired) and return gen 11 on refresh:
        // background refresh MUST fetch p11 and promote gen 11 automatically.
        nowSec.value += 20
        manifestMode.value = "200_11"
        let staleImmediate = try await repo.loadManifest(environment: .production, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(staleImmediate.manifest.generation, 10)

        var promotedGen: Int?
        for _ in 0..<50 {
            if let active = await repo.currentManifest(environment: .production), active.manifest.generation == 11 {
                promotedGen = active.manifest.generation
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(promotedGen, 11)
        XCTAssertEqual(p11Hits.value, 1)
        let verifiedP11 = await cas.load(jsonSha256: p11Art.jsonSha256)
        XCTAssertEqual(verifiedP11, p11JSON)
    }

    func testColdRestartWithGen12RejectsOlderStillValidGen11() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let rev12 = "00000000-0000-7000-8000-000000000912"
        let rev11 = "00000000-0000-7000-8000-000000000911"

        let body12 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 12, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [rev12], entries: [:], placements: []))
        let body11 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 11, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [rev11], entries: [:], placements: []))

        let stage = MutableBox<Int>(12)
        MockURLProtocol.register(sessionID: sessionID) { _ in
            let isGen12 = stage.value == 12
            let body = isGen12 ? body12 : body11
            let signedAt = isGen12 ? Int64(nowSec) + 2 : Int64(nowSec) + 1
            let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: signedAt, expiresAt: signedAt + 600)
            return (200, h, [body], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec + 2 }
        )
        let m12 = try await repo.loadManifest(environment: .production).get()
        XCTAssertEqual(m12.manifest.generation, 12)

        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let blockedBefore = try Data(contentsOf: ns.blockedRevisionsFileURL)

        // Cold restart: older still-valid signed gen 11 MUST be rejected without altering snapshot or blocked-revisions.json.
        stage.value = 11
        let coldRepo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec + 2 }
        )
        let rejected = await coldRepo.loadManifest(environment: .production, forceRefresh: true)
        XCTAssertEqual(rejected, .failure(.skipped(reason: "manifest_superseded")))

        let retained = await coldRepo.currentManifest(environment: .production)
        XCTAssertEqual(retained?.manifest.generation, 12)
        let blockedAfter = try Data(contentsOf: ns.blockedRevisionsFileURL)
        XCTAssertEqual(blockedAfter, blockedBefore)
        let rev11Blocked = await coldRepo.isRevisionBlocked(rev11, environment: .production)
        let rev12Blocked = await coldRepo.isRevisionBlocked(rev12, environment: .production)
        XCTAssertFalse(rev11Blocked)
        XCTAssertTrue(rev12Blocked)
    }

    func testLoadPackWithEmptyPreferredLocalesResolvesDeviceLocaleAndPromotes() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let expectedLocale = ScreenLocaleResolver.resolve(
            preferredLocales: Locale.preferredLanguages,
            availableLanguages: ScreenLocaleResolver.supportedLanguages
        )
        let altLang = expectedLocale.language == "en-US" ? "tr" : "en-US"

        let expectedJSON = Data("{\"lang\":\"\(expectedLocale.language)\"}".utf8)
        let altJSON = Data("{\"lang\":\"\(altLang)\"}".utf8)
        let (expectedArt, expectedGzip) = ScreensTestCrypto.makeArtifact(language: expectedLocale.language, json: expectedJSON)
        let (altArt, altGzip) = ScreensTestCrypto.makeArtifact(language: altLang, json: altJSON)

        let entry10 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000150",
            buildId: "00000000-0000-7000-8000-000000000250",
            revisionId: "00000000-0000-7000-8000-000000000350",
            artifacts: [expectedLocale.language: expectedArt, altLang: altArt]
        )
        let entry11 = ScreensTestCrypto.makeEntry(
            screenRowId: "00000000-0000-7000-8000-000000000150",
            buildId: "00000000-0000-7000-8000-000000000251",
            revisionId: "00000000-0000-7000-8000-000000000351",
            artifacts: [expectedLocale.language: expectedArt, altLang: altArt]
        )

        let body10 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 10, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["home": entry10], placements: []))
        let body11 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 11, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["home": entry11], placements: []))

        let stage = MutableBox<Int>(10)
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let body = stage.value == 10 ? body10 : body11
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
                return (200, h, [body], 0)
            }
            if path.hasSuffix(expectedArt.r2Key) { return (200, ["Content-Type": "application/json"], [expectedGzip], 0) }
            if path.hasSuffix(altArt.r2Key) { return (200, ["Content-Type": "application/json"], [altGzip], 0) }
            return (404, [:], [], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec }
        )
        _ = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: []).get()

        stage.value = 11
        _ = try await repo.loadManifest(environment: .production, forceRefresh: true, preferredLocales: []).get()

        let loaded = try await repo.loadPack(
            for: entry11,
            packBaseUrl: "https://cdn.appactor.test",
            preferredLocales: [],
            environment: .production
        ).get()
        XCTAssertEqual(loaded.language, expectedLocale.language)
        XCTAssertEqual(loaded.jsonData, expectedJSON)
        let active = await repo.currentManifest(environment: .production)
        XCTAssertEqual(active?.manifest.generation, 11)
    }

    func testProtectedLRUCachePreventsStagingEvictionOfActiveGen10PackB() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let nowSec: TimeInterval = 1_750_000_000

        let a10JSON = Data(#"{"screen":"a10"}"#.utf8)
        let b10JSON = Data(#"{"screen":"b10"}"#.utf8)
        let a11JSON = Data(#"{"screen":"a11"}"#.utf8)
        let b11JSON = Data(#"{"screen":"b11_404"}"#.utf8)
        let (a10Art, a10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: a10JSON)
        let (b10Art, b10Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: b10JSON)
        let (a11Art, a11Gzip) = ScreensTestCrypto.makeArtifact(language: "en-US", json: a11JSON)
        let (b11Art, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: b11JSON)

        let entryA10 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000161", buildId: "00000000-0000-7000-8000-000000000261", revisionId: "00000000-0000-7000-8000-000000000361", artifacts: ["en-US": a10Art])
        let entryB10 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000162", buildId: "00000000-0000-7000-8000-000000000262", revisionId: "00000000-0000-7000-8000-000000000362", artifacts: ["en-US": b10Art])
        let entryA11 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000161", buildId: "00000000-0000-7000-8000-000000000271", revisionId: "00000000-0000-7000-8000-000000000371", artifacts: ["en-US": a11Art])
        let entryB11 = ScreensTestCrypto.makeEntry(screenRowId: "00000000-0000-7000-8000-000000000162", buildId: "00000000-0000-7000-8000-000000000272", revisionId: "00000000-0000-7000-8000-000000000372", artifacts: ["en-US": b11Art])

        let body10 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 10, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["a": entryA10, "b": entryB10], placements: []))
        let body11 = try encodeManifestBody(PublicScreenManifest(schemaVersion: 1, environment: .production, generation: 11, packBaseUrl: "https://cdn.appactor.test", blockedRevisionIds: [], entries: ["a": entryA11, "b": entryB11], placements: []))

        let stage = MutableBox<Int>(10)
        MockURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.contains("/manifest") {
                let body = stage.value == 10 ? body10 : body11
                let h = ScreensTestCrypto.signCatalog(privateKey: privateKey, apiKey: self.apiKey, target: self.manifestPath, body: body, signedAt: Int64(nowSec), expiresAt: Int64(nowSec) + 600)
                return (200, h, [body], 0)
            }
            if path.hasSuffix(a10Art.r2Key) { return (200, ["Content-Type": "application/json"], [a10Gzip], 0) }
            if path.hasSuffix(b10Art.r2Key) { return (200, ["Content-Type": "application/json"], [b10Gzip], 0) }
            if path.hasSuffix(a11Art.r2Key) { return (200, ["Content-Type": "application/json"], [a11Gzip], 0) }
            return (404, ["Content-Type": "text/plain"], [Data("Not Found".utf8)], 0)
        }

        let repo = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: [keyId: privateKey.publicKey],
            nowProvider: { nowSec },
            maxCachePacks: 2
        )

        let m10 = try await repo.loadManifest(environment: .production, verifyEntryPacks: true, preferredLocales: ["en-US"]).get()
        XCTAssertEqual(m10.manifest.generation, 10)

        stage.value = 11
        let gen11Res = await repo.loadManifest(environment: .production, forceRefresh: true, verifyEntryPacks: true, preferredLocales: ["en-US"])
        if case .success = gen11Res { XCTFail("Expected gen 11 to fail cleanly without evicting active gen 10 packs") }

        // Both slots are protected. A verified on-demand pack must still be delivered in memory.
        let delivered = try await repo.loadExactPack(
            for: entryA11, packBaseUrl: "https://cdn.appactor.test", environment: .production,
            preferredLocales: ["en-US"]
        ).get()
        XCTAssertEqual(delivered.source, .network)
        XCTAssertEqual(delivered.jsonData, a11JSON)

        let active = await repo.currentManifest(environment: .production)
        XCTAssertEqual(active?.manifest.generation, 10)
        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let cas = ScreenPackDiskCache(directory: ns.casDirectoryURL)
        let b10Cached = await cas.load(jsonSha256: b10Art.jsonSha256)
        let a10Cached = await cas.load(jsonSha256: a10Art.jsonSha256)
        let a11Cached = await cas.contains(jsonSha256: a11Art.jsonSha256)
        XCTAssertEqual(a10Cached, a10JSON)
        XCTAssertEqual(b10Cached, b10JSON)
        XCTAssertFalse(a11Cached)
    }

    func testCachedManifestFromRetiredKeyIsRejectedWhileRevocationsRemainEnforced() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let keyA = Curve25519.Signing.PrivateKey()
        let keyIdA = ResponseSignatureVerifier.keyId(for: keyA.publicKey)
        let keyB = Curve25519.Signing.PrivateKey()
        let keyIdB = ResponseSignatureVerifier.keyId(for: keyB.publicKey)
        let nowSec: TimeInterval = 1_750_000_000
        let blockedRevId = "00000000-0000-7000-8000-000000000999"

        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 7,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [blockedRevId],
            entries: [:],
            placements: []
        )
        let body = try encodeManifestBody(manifest)

        MockURLProtocol.register(sessionID: sessionID) { _ in
            let headers = ScreensTestCrypto.signCatalog(
                privateKey: keyA,
                apiKey: self.apiKey,
                target: self.manifestPath,
                body: body,
                signedAt: Int64(nowSec),
                expiresAt: Int64(nowSec) + 600
            )
            return (200, headers, [body], 0)
        }

        let repoA = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: keyA.publicKey,
            keyring: [keyIdA: keyA.publicKey],
            nowProvider: { nowSec }
        )
        let cachedA = try await repoA.loadManifest(environment: .production).get()
        XCTAssertEqual(cachedA.keyId, keyIdA)
        XCTAssertEqual(cachedA.manifest.generation, 7)

        let sentIfNoneMatch = MutableBox<String?>(nil)
        MockURLProtocol.register(sessionID: sessionID) { req in
            sentIfNoneMatch.value = req.value(forHTTPHeaderField: "If-None-Match")
            throw URLError(.notConnectedToInternet)
        }

        let repoB = ScreenRepository(
            configurationProvider: { ScreensTestCrypto.makeConfigSnapshot(baseURL: self.baseURL, apiKey: self.apiKey) },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: keyB.publicKey,
            keyring: [keyIdB: keyB.publicKey],
            nowProvider: { nowSec }
        )
        let retiredCurrent = await repoB.currentManifest(environment: .production)
        XCTAssertNil(retiredCurrent)

        let retiredLoad = await repoB.loadManifest(environment: .production)
        if case .success = retiredLoad {
            XCTFail("Expected cached manifest signed by retired key A to be rejected")
        }
        XCTAssertNil(sentIfNoneMatch.value)

        let stillBlocked = await repoB.isRevisionBlocked(blockedRevId, environment: .production)
        XCTAssertTrue(stillBlocked)
    }
}
