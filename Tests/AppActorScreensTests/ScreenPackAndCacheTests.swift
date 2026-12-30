import XCTest
@testable import AppActorScreens

final class ScreenPackAndCacheTests: XCTestCase {
    func testPackBaseURLAndR2KeyValidation() {
        let validKey = "packs/v1/\(String(repeating: "a", count: 32))/\(String(repeating: "b", count: 64)).json.gz"
        XCTAssertTrue(ScreenCompatibilityValidator.isValidR2Key(validKey))
        XCTAssertFalse(ScreenCompatibilityValidator.isValidR2Key("packs/v1/../../../etc/passwd"))
        XCTAssertFalse(ScreenCompatibilityValidator.isValidR2Key("/" + validKey))
        XCTAssertFalse(ScreenCompatibilityValidator.isValidR2Key(validKey + "?x=1"))

        XCTAssertNotNil(ScreenCompatibilityValidator.validatePackBaseURL("https://cdn.appactor.test", allowInsecureLocalhost: false))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("http://cdn.appactor.test", allowInsecureLocalhost: false))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("http://127.0.0.1:8080", allowInsecureLocalhost: false))
        XCTAssertNotNil(ScreenCompatibilityValidator.validatePackBaseURL("http://127.0.0.1:8080", allowInsecureLocalhost: true))
        XCTAssertNotNil(ScreenCompatibilityValidator.validatePackBaseURL("http://localhost:8080", allowInsecureLocalhost: true))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("https://user:pass@cdn.appactor.test", allowInsecureLocalhost: false))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("https://cdn.appactor.test?token=1", allowInsecureLocalhost: false))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("https://cdn.appactor.test#frag", allowInsecureLocalhost: false))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("https://cdn.appactor.test?", allowInsecureLocalhost: false))
        XCTAssertNil(ScreenCompatibilityValidator.validatePackBaseURL("https://cdn.appactor.test#", allowInsecureLocalhost: false))
    }

    func testSemverAndCapabilityChecks() {
        XCTAssertTrue(ScreenCompatibilityValidator.isMinSdkVersionSatisfied(minSdkVersion: "0.0.1", currentSdkVersion: "0.1.0"))
        XCTAssertTrue(ScreenCompatibilityValidator.isMinSdkVersionSatisfied(minSdkVersion: "0.1.0", currentSdkVersion: "0.1.0"))
        XCTAssertFalse(ScreenCompatibilityValidator.isMinSdkVersionSatisfied(minSdkVersion: "0.2.0", currentSdkVersion: "0.1.0"))
        XCTAssertFalse(ScreenCompatibilityValidator.isMinSdkVersionSatisfied(minSdkVersion: "1.0", currentSdkVersion: "0.1.0"))

        XCTAssertTrue(ScreenCompatibilityValidator.areCapabilitiesSupported(["motion@1"], supported: ["motion@1"]))
        XCTAssertFalse(ScreenCompatibilityValidator.areCapabilitiesSupported(["motion@1", "future@2"], supported: ["motion@1"]))
    }

    func testRawGzipAndTransparentlyDecompressedDownloadsVerified() async throws {
        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let json = Data(#"{"screen":"paywall","title":"Pro"}"#.utf8)
        let (artifact, gzipData) = ScreensTestCrypto.makeArtifact(language: "en-US", json: json)
        let downloader = ScreenPackDownloader(
            sessionConfiguration: session.configuration,
            allowInsecureLocalhost: false,
            currentSdkVersion: "0.1.0",
            supportedCapabilities: ["motion@1"]
        )

        // 1. Raw gzip bytes (0x1f 0x8b)
        MockURLProtocol.register(sessionID: sessionID) { _ in
            (200, ["Content-Type": "application/json"], [gzipData], 0)
        }
        let fromGzip = try await downloader.fetchAndVerify(artifact: artifact, packBaseUrl: "https://cdn.appactor.test")
        XCTAssertEqual(fromGzip, json)

        // 2. Transparently decompressed JSON bytes
        MockURLProtocol.register(sessionID: sessionID) { _ in
            (200, ["Content-Type": "application/json"], [json], 0)
        }
        let fromPlain = try await downloader.fetchAndVerify(artifact: artifact, packBaseUrl: "https://cdn.appactor.test")
        XCTAssertEqual(fromPlain, json)
    }

    func testRejectsGzipBombBadHashesAndUnknownCapabilityWithoutCorruptingCAS() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let validJSON = Data(#"{"ok":true}"#.utf8)
        let (validArtifact, _) = ScreensTestCrypto.makeArtifact(language: "en-US", json: validJSON)
        let cache = ScreenPackDiskCache(directory: tempDir.appendingPathComponent("screens-cas"))
        try await cache.store(jsonData: validJSON, jsonSha256: validArtifact.jsonSha256)

        let downloader = ScreenPackDownloader(
            sessionConfiguration: session.configuration,
            allowInsecureLocalhost: false,
            currentSdkVersion: "0.1.0",
            supportedCapabilities: ["motion@1"]
        )

        // Oversized gzip bomb (> 512 KiB decompressed)
        let bombPlain = Data(repeating: 0x41, count: (512 * 1024) + 64)
        let bombGzip = ScreensTestCrypto.gzip(bombPlain)
        XCTAssertLessThan(bombGzip.count, 10_000) // tiny compressed bomb
        let bombArtifact = ScreenBuildArtifact(
            language: "en-US",
            r2Key: "packs/v1/\(String(repeating: "a", count: 32))/\(ScreensTestCrypto.sha256(bombGzip)).json.gz",
            jsonSha256: ScreensTestCrypto.sha256(bombPlain),
            gzipSha256: ScreensTestCrypto.sha256(bombGzip),
            jsonBytes: bombPlain.count,
            gzipBytes: bombGzip.count,
            verifiedAt: "2026-12-27T12:00:00.000Z"
        )
        XCTAssertThrowsError(try downloader.verifyDownloadedWireBytes(bombGzip, artifact: bombArtifact))

        // Hard streaming wire abort > 512 KiB
        let bigChunk = Data(repeating: 0x42, count: 300 * 1024)
        MockURLProtocol.register(sessionID: sessionID) { _ in
            (200, ["Content-Type": "application/json"], [bigChunk, bigChunk], 0)
        }
        do {
            _ = try await downloader.fetchAndVerify(artifact: validArtifact, packBaseUrl: "https://cdn.appactor.test")
            XCTFail("Expected wire limit failure")
        } catch {
            // Expected
        }

        // Wrong jsonSha256 & wrong gzipSha256
        let badPlain = Data(#"{"ok":false}"#.utf8)
        XCTAssertThrowsError(try downloader.verifyDownloadedWireBytes(badPlain, artifact: validArtifact))
        let badGzip = ScreensTestCrypto.gzip(badPlain)
        XCTAssertThrowsError(try downloader.verifyDownloadedWireBytes(badGzip, artifact: validArtifact))

        // Unknown capability rejected
        let badCapEntry = ScreensTestCrypto.makeEntry(capabilities: ["shader@1"], artifacts: ["en-US": validArtifact])
        XCTAssertThrowsError(try downloader.validateEntryCompatibility(badCapEntry))

        // Prior valid CAS entry remains intact
        let loaded = await cache.load(jsonSha256: validArtifact.jsonSha256)
        XCTAssertEqual(loaded, validJSON)
    }

    func testCASLRUEvictionByCountBytesAndCorruptDiskFile() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let casDir = tempDir.appendingPathComponent("screens-cas")
        let cache = ScreenPackDiskCache(directory: casDir, maxBytes: 25, maxPacks: 2)

        let p1 = Data("1111111111".utf8) // 10 bytes
        let p2 = Data("2222222222".utf8) // 10 bytes
        let p3 = Data("3333333333".utf8) // 10 bytes
        let h1 = ScreensTestCrypto.sha256(p1)
        let h2 = ScreensTestCrypto.sha256(p2)
        let h3 = ScreensTestCrypto.sha256(p3)

        try await cache.store(jsonData: p1, jsonSha256: h1)
        try await cache.store(jsonData: p2, jsonSha256: h2)
        // Touch p1 so p2 becomes least-recently used
        let hit1 = await cache.load(jsonSha256: h1)
        XCTAssertEqual(hit1, p1)

        try await cache.store(jsonData: p3, jsonSha256: h3)
        let count = await cache.currentEntryCount()
        let bytes = await cache.currentTotalBytes()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(bytes, 20)
        let afterH1 = await cache.load(jsonSha256: h1)
        let afterH2 = await cache.load(jsonSha256: h2)
        let afterH3 = await cache.load(jsonSha256: h3)
        XCTAssertEqual(afterH1, p1)
        XCTAssertNil(afterH2)
        XCTAssertEqual(afterH3, p3)

        // Corrupt p3 on disk -> evicted on read
        try Data("corrupted!".utf8).write(to: casDir.appendingPathComponent("\(h3).json"))
        let corruptRead = await cache.load(jsonSha256: h3)
        XCTAssertNil(corruptRead)
        let existsAfterEvict = await cache.contains(jsonSha256: h3)
        XCTAssertFalse(existsAfterEvict)

        // Directory is excluded from backups
        let values = try casDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }
}
