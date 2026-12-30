import CryptoKit
import XCTest
@_spi(AppActorScreens) import AppActor
@testable import AppActorScreens

final class OfflinePackV2VerifierTests: XCTestCase {
    private static let appId = "00000000-0000-7000-8000-000000000001"

    static func makeSignedEnvelope(
        privateKey: Curve25519.Signing.PrivateKey,
        appId: String = appId,
        environment: ScreenEnvironment = .production,
        revisionId: String = "00000000-0000-7000-8000-000000000030",
        json: Data = Data(#"{"screen":"offline"}"#.utf8),
        domainOverride: String = "appactor-offline-pack-v2",
        keyIdOverride: String? = nil,
        extraPayloadField: (String, JSONValue)? = nil,
        now: TimeInterval = 1_750_000_000,
        refreshOffsetSeconds: TimeInterval = 3600,
        expiresOffsetSeconds: TimeInterval = 7200
    ) -> Data {
        let gzip = ScreensTestCrypto.gzip(json)
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var payload: [String: JSONValue] = [
            "appId": .string(appId),
            "environment": .string(environment.rawValue),
            "screenRowId": .string("00000000-0000-7000-8000-000000000010"),
            "screenKey": .string("paywall"),
            "buildId": .string("00000000-0000-7000-8000-000000000020"),
            "revisionId": .string(revisionId),
            "revisionNumber": .int(2),
            "schemaVersion": .string("1"),
            "compilerVersion": .string("1.3.1"),
            "compilerDigest": .string(String(repeating: "c", count: 64)),
            "minSdkVersion": .string("0.0.1"),
            "capabilities": .array([.string("motion@1")]),
            "sourceLanguage": .string("en-US"),
            "languages": .array([.string("en-US")]),
            "issuedAt": .string(fmt.string(from: Date(timeIntervalSince1970: now))),
            "refreshAfter": .string(fmt.string(from: Date(timeIntervalSince1970: now + refreshOffsetSeconds))),
            "expiresAt": .string(fmt.string(from: Date(timeIntervalSince1970: now + expiresOffsetSeconds))),
            "expiredBehavior": .string("fallback_disabled"),
            "packs": .object([
                "en-US": .object([
                    "encoding": .string("gzip+base64"),
                    "jsonSha256": .string(ScreensTestCrypto.sha256(json)),
                    "gzipSha256": .string(ScreensTestCrypto.sha256(gzip)),
                    "jsonBytes": .int(Int64(json.count)),
                    "gzipBytes": .int(Int64(gzip.count)),
                    "dataBase64": .string(gzip.base64EncodedString())
                ])
            ])
        ]
        if let extraPayloadField {
            payload[extraPayloadField.0] = extraPayloadField.1
        }

        let canonicalPayload = try! CanonicalJSON.encode(.object(payload))
        let payloadHash = ScreensTestCrypto.sha256(Data(canonicalPayload.utf8))
        let signingMessage = "\(domainOverride)\n\(payloadHash)"
        let signature = try! privateKey.signature(for: Data(signingMessage.utf8)).base64EncodedString()
        let keyId = keyIdOverride ?? ResponseSignatureVerifier.keyId(for: privateKey.publicKey)

        let envelope: JSONValue = .object([
            "formatVersion": .int(2),
            "signatureDomain": .string(domainOverride),
            "payload": .object(payload),
            "signature": .object([
                "version": .int(2),
                "domain": .string(domainOverride),
                "algorithm": .string("ed25519"),
                "keyId": .string(keyId),
                "value": .string(signature)
            ])
        ])
        return try! JSONEncoder().encode(envelope)
    }

    func testValidOfflinePackAndRefreshFlag() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let now: TimeInterval = 1_750_000_000
        let json = Data(#"{"screen":"offline_ok","url":"https://a.test/b"}"#.utf8)
        let data = Self.makeSignedEnvelope(privateKey: privateKey, json: json, now: now)

        let fresh = OfflinePackV2Verifier.verify(
            data: data,
            expectedAppId: Self.appId,
            expectedEnvironment: .production,
            preferredLocales: ["tr-TR"],
            keyring: [keyId: privateKey.publicKey],
            now: now + 100
        )
        let verified = try fresh.get()
        XCTAssertFalse(verified.needsRefresh)
        XCTAssertEqual(verified.resolvedLocale, ResolvedLocale(language: "en-US", direction: .ltr))
        XCTAssertEqual(verified.jsonData, json)

        let stale = try OfflinePackV2Verifier.verify(
            data: data,
            expectedAppId: Self.appId,
            expectedEnvironment: .production,
            preferredLocales: ["en-US"],
            keyring: [keyId: privateKey.publicKey],
            now: now + 3600
        ).get()
        XCTAssertTrue(stale.needsRefresh)
    }

    func testRejectsAllInvalidConditions() {
        let privateKey = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let now: TimeInterval = 1_750_000_000
        let valid = Self.makeSignedEnvelope(privateKey: privateKey, now: now)

        // > 100 KiB
        let oversized = Data(repeating: 0x20, count: 102_401)
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: oversized, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now),
            .failure(.tooLarge)
        )

        // Wrong appId & environment
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: valid, expectedAppId: "00000000-0000-7000-8000-000000000099", expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now),
            .failure(.scopeMismatch)
        )
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: valid, expectedAppId: Self.appId, expectedEnvironment: .sandbox, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now),
            .failure(.scopeMismatch)
        )

        // Exact expiry (now == expiresAt)
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: valid, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now + 7200),
            .failure(.expired)
        )

        // Blocked revision
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: valid, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], blockedRevisionIds: ["00000000-0000-7000-8000-000000000030"], keyring: [keyId: privateKey.publicKey], now: now),
            .failure(.revisionBlocked)
        )

        // Tampered payload
        let tampered = Data(String(data: valid, encoding: .utf8)!.replacingOccurrences(of: "\"paywall\"", with: "\"tamperd\"").utf8)
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: tampered, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now),
            .failure(.invalidSignature)
        )

        // Unknown keyId
        let unknownKeyId = ResponseSignatureVerifier.keyId(for: otherKey.publicKey)
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: valid, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [unknownKeyId: otherKey.publicKey], now: now),
            .failure(.unknownKey(keyId))
        )

        // Wrong domain
        let badDomain = Self.makeSignedEnvelope(privateKey: privateKey, domainOverride: "wrong-domain", now: now)
        XCTAssertEqual(
            OfflinePackV2Verifier.verify(data: badDomain, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now),
            .failure(.invalidDomain)
        )

        // Extra unexpected field (strict schema check)
        let extra = Self.makeSignedEnvelope(privateKey: privateKey, extraPayloadField: ("evil", .bool(true)), now: now)
        if case .failure(.invalidEnvelope) = OfflinePackV2Verifier.verify(data: extra, expectedAppId: Self.appId, expectedEnvironment: .production, preferredLocales: ["en-US"], keyring: [keyId: privateKey.publicKey], now: now) {
            // Expected
        } else {
            XCTFail("Expected invalidEnvelope for extra unexpected field")
        }
    }
}
