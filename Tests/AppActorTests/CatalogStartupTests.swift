import CryptoKit
import Foundation
import XCTest
import os
@_spi(AppActorScreens) @testable import AppActor

final class CatalogStartupTests: XCTestCase {
    private struct Keychain: AppActorCacheKeychainStore {
        let key = SymmetricKey(size: .bits256)
        func readKey() -> AppActorCacheKeyReadResult { .found(key) }
        func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult { .duplicateItem }
        func deleteKey() {}
    }

    private let client = MockPaymentClient()
    private let storage = InMemoryPaymentStorage()
    private let time = OSAllocatedUnfairLock(initialState: Date())
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var disk = AppActorCacheDiskStore(directory: directory, crypto: AppActorCacheCryptoEngine(keychain: Keychain()))
    private lazy var cache = AppActorETagManager(diskStore: disk, responseVerificationEnabled: true)

    override func tearDown() {
        AppActorClock.reset()
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testCanonicalFormEncoding() {
        for country in ["", "001", "419", "TR ", "ıS", "ß", "AA\n"] {
            XCTAssertNil(PublicCatalog.query(appVersion: "dev", country: country))
        }
        XCTAssertEqual(PublicCatalog.query(appVersion: " v1.2 +~'/&?*ß ", country: "us"),
                       "app_version=v1.2+%2B%7E%27%2F%26%3F*%C3%9F&country=US")
        XCTAssertNil(PublicCatalog.query(appVersion: String(repeating: "1", count: 65), country: nil))
        XCTAssertNotNil(PublicCatalog.query(appVersion: String(repeating: "1", count: 64), country: nil))
        XCTAssertEqual(PublicCatalog.query(appVersion: "١", country: "tr"), "country=TR")
    }

    func testCatalogV1SignatureBindingAndWindow() throws {
        let key = Curve25519.Signing.PrivateKey()
        let body = Data(#"{"data": []}"#.utf8)
        let sha = PublicCatalog.hash(body)
        let hash = PublicCatalog.hash(Data("pk".utf8))
        let target = "/v1/public/catalog/\(hash)/remote-config?app_version=1%2B2&country=TR"
        let tag = "W/\"\(sha)\""
        let start = 1_735_689_600
        let serverDate = "Wed, 01 Jan 2025 00:00:00 GMT"
        func verify(_ status: Int = 200, bytes: Data? = nil, sent: String? = nil,
                    cached: String? = nil, path: String? = nil, now: Int = 1_735_689_600,
                    lifetime: Int = 86400, date: String? = nil, omit: String? = nil,
                    altered: Bool = false) throws -> ResponseSignatureVerifier.VerificationResult {
            let responseTag = altered ? "\"other\"" : tag
            let payload = ["catalog-v1", hash, target, responseTag, String(start), String(start + lifetime), sha].joined(separator: "\n")
            let signature = try key.signature(for: Data(payload.utf8))
            var headers = [
                "X-AppActor-Signature-Mode": "CatALog-v1", "X-AppActor-Signature": signature.base64EncodedString(),
                "X-AppActor-Signature-Timestamp": String(start), "X-AppActor-Signature-Expires": String(start + lifetime),
                "X-AppActor-Body-SHA256": sha, "ETag": responseTag
            ]
            headers["Date"] = date
            if let omit { headers.removeValue(forKey: omit) }
            let response = HTTPURLResponse(url: URL(string: "https://catalog.invalid" + target)!,
                                           statusCode: status, httpVersion: nil, headerFields: headers)!
            return ResponseSignatureVerifier.verifyWithClockCalibration(
                response: response, body: bytes ?? (status == 304 ? Data() : body),
                sentNonce: nil, apiKey: "pk", requestPath: path ?? target, sentETag: sent,
                cachedBodySha256: cached, v1Key: key.publicKey, deviceNow: { Double(now) })
        }

        AppActorClock.reset()
        XCTAssertEqual(try verify(), .success)
        XCTAssertEqual(try verify(now: start - 300), .success)
        XCTAssertEqual(try verify(now: start + 86399), .success)
        XCTAssertEqual(try verify(now: start + 86400), .timestampOutOfRange)
        XCTAssertEqual(try verify(now: start + 86401), .timestampOutOfRange)
        XCTAssertEqual(try verify(now: start - 301, date: "bad"), .timestampOutOfRange)
        XCTAssertNotEqual(try verify(lifetime: 0), .success)
        XCTAssertNotEqual(try verify(lifetime: 86401), .success)
        XCTAssertEqual(try verify(bytes: Data()), .signatureInvalid)
        XCTAssertEqual(try verify(altered: true), .signatureInvalid)
        XCTAssertEqual(try verify(path: target + "x"), .signatureInvalid)
        for field in ["ETag", "X-AppActor-Body-SHA256", "X-AppActor-Signature",
                      "X-AppActor-Signature-Timestamp", "X-AppActor-Signature-Expires"] {
            XCTAssertEqual(try verify(omit: field), .signatureMissing)
        }
        XCTAssertEqual(try verify(304, sent: "\"\(sha)\"", cached: sha), .success)
        XCTAssertEqual(try verify(304, sent: tag, cached: sha), .success)
        // The signature and request validator agree, but the tag does not identify the cached bytes.
        XCTAssertEqual(try verify(304, sent: "W/\"other\"", cached: sha, altered: true), .signatureInvalid)
        XCTAssertEqual(try verify(304, bytes: body, sent: tag, cached: sha), .signatureInvalid)
        XCTAssertEqual(try verify(304, sent: tag, cached: "bad"), .signatureInvalid)
        XCTAssertEqual(try verify(304, sent: "bad", cached: sha), .signatureInvalid)
        XCTAssertNotEqual(try verify(path: target + "x", now: start - 3600, date: serverDate), .success)
        XCTAssertFalse(AppActorClock.hasCalibrated())
        // Unauthenticated HTTP Date must never retry catalog verification or calibrate AppActorClock.
        XCTAssertEqual(try verify(now: start - 3600, date: serverDate), .timestampOutOfRange)
        XCTAssertFalse(AppActorClock.hasCalibrated())
        XCTAssertEqual(AppActorClock.currentOffset(), 0)
    }

    func testCatalogKeyIdPinningRotationAndClockMonotonicity() throws {
        let primary = Curve25519.Signing.PrivateKey()
        let secondary = Curve25519.Signing.PrivateKey()
        let primaryId = ResponseSignatureVerifier.keyId(for: primary.publicKey)
        let secondaryId = ResponseSignatureVerifier.keyId(for: secondary.publicKey)
        let rotationKeyring: [String: Curve25519.Signing.PublicKey] = [
            primaryId: primary.publicKey,
            secondaryId: secondary.publicKey,
        ]
        XCTAssertEqual(primaryId.count, 16)
        XCTAssertEqual(primaryId, primaryId.lowercased())

        // Cross-check SPKI keyId calculation against RFC 8410 Ed25519 prefix + raw key.
        var expectedSPKI = Data([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00])
        expectedSPKI.append(primary.publicKey.rawRepresentation)
        let expectedId = String(Data(SHA256.hash(data: expectedSPKI)).lowercaseHexString.prefix(16))
        XCTAssertEqual(primaryId, expectedId)

        let body = Data(#"{"data":[]}"#.utf8)
        let sha = PublicCatalog.hash(body)
        let pkHash = PublicCatalog.hash(Data("pk".utf8))
        let target = "/v1/public/catalog/\(pkHash)/offerings"
        let tag = "W/\"\(sha)\""
        let start = 1_750_000_000
        let end = start + 600
        let payload = Data(["catalog-v1", pkHash, target, tag, String(start), String(end), sha].joined(separator: "\n").utf8)

        func makeCatalogResponse(signedBy key: Curve25519.Signing.PrivateKey, keyIdHeader: String?, date: String? = nil) throws -> HTTPURLResponse {
            var headers: [String: String] = [
                "X-AppActor-Signature-Mode": "catalog-v1",
                "X-AppActor-Signature": try key.signature(for: payload).base64EncodedString(),
                "X-AppActor-Signature-Timestamp": String(start),
                "X-AppActor-Signature-Expires": String(end),
                "X-AppActor-Body-SHA256": sha,
                "ETag": tag,
            ]
            if let keyIdHeader { headers["X-AppActor-Key-Id"] = keyIdHeader }
            if let date { headers["Date"] = date }
            return HTTPURLResponse(
                url: URL(string: "https://catalog.invalid" + target)!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: headers
            )!
        }

        // Strict half-open expiry on direct verifyCatalog: now == end - 1 accepted, now == end rejected.
        let primaryResp = try makeCatalogResponse(signedBy: primary, keyIdHeader: primaryId)
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyCatalog(
                primaryResp, body: body, apiKey: "pk", target: target,
                sentETag: nil, digest: nil, key: primary.publicKey, keyring: rotationKeyring, now: Double(end - 1)
            ),
            .success
        )
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyCatalog(
                primaryResp, body: body, apiKey: "pk", target: target,
                sentETag: nil, digest: nil, key: primary.publicKey, keyring: rotationKeyring, now: Double(end)
            ),
            .timestampOutOfRange
        )

        // Unknown, empty, whitespace-only, whitespace-padded, and malformed keyIds fail closed even when signature matches fallback key.
        // Note: trailing `\n` is stripped by Foundation's HTTPURLResponse header storage before verifyCatalog sees it,
        // so newline-padded keyIds are asserted directly on verifyEd25519Signature below.
        for badKeyId in ["0000000000000000", "", "   ", " \(primaryId) ", "not-a-valid-id", primaryId.uppercased()] {
            let badResp = try makeCatalogResponse(signedBy: primary, keyIdHeader: badKeyId)
            XCTAssertEqual(
                ResponseSignatureVerifier.verifyCatalog(
                    badResp, body: body, apiKey: "pk", target: target,
                    sentETag: nil, digest: nil, key: primary.publicKey, keyring: rotationKeyring, now: Double(start)
                ),
                .signatureInvalid,
                "Expected fail-closed for X-AppActor-Key-Id='\(badKeyId)'"
            )
        }

        // Absent X-AppActor-Key-Id falls back to the default pinned key.
        let absentResp = try makeCatalogResponse(signedBy: primary, keyIdHeader: nil)
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyCatalog(
                absentResp, body: body, apiKey: "pk", target: target,
                sentETag: nil, digest: nil, key: primary.publicKey, keyring: rotationKeyring, now: Double(start)
            ),
            .success
        )

        // Rotation keyring picks the secondary key cleanly; retry in verifyWithClockCalibration keeps keyring + strict < end.
        let secondaryResp = try makeCatalogResponse(signedBy: secondary, keyIdHeader: secondaryId)
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyCatalog(
                secondaryResp, body: body, apiKey: "pk", target: target,
                sentETag: nil, digest: nil, key: primary.publicKey, keyring: rotationKeyring, now: Double(start)
            ),
            .success
        )
        let expiredFormatter = DateFormatter()
        expiredFormatter.locale = Locale(identifier: "en_US_POSIX")
        expiredFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        expiredFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let endDateHeader = expiredFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(end)))
        let endRetryResp = try makeCatalogResponse(signedBy: secondary, keyIdHeader: secondaryId, date: endDateHeader)
        AppActorClock.reset()
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyWithClockCalibration(
                response: endRetryResp, body: body, sentNonce: nil, apiKey: "pk", requestPath: target,
                v1Key: primary.publicKey, keyring: rotationKeyring,
                deviceNow: { Double(end + 10) }, uptimeProvider: { 50 }
            ),
            .timestampOutOfRange
        )
        XCTAssertFalse(AppActorClock.hasCalibrated())

        let pinnedKey = try XCTUnwrap(ResponseSignatureVerifier.v1PublicKey)
        let pinnedKeyId = ResponseSignatureVerifier.keyId(for: pinnedKey)
        XCTAssertEqual(ResponseSignatureVerifier.v1Keyring.count, 1)
        XCTAssertEqual(ResponseSignatureVerifier.v1Keyring[pinnedKeyId]?.rawRepresentation, pinnedKey.rawRepresentation)

        // Direct verifyEd25519Signature check (reusable by offline pack v2).
        let secondarySig = try secondary.signature(for: payload)
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyEd25519Signature(secondarySig, for: payload, keyId: secondaryId, keyring: rotationKeyring),
            .success
        )
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyEd25519Signature(secondarySig, for: payload, keyId: " \(secondaryId) ", keyring: rotationKeyring),
            .signatureInvalid
        )
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyEd25519Signature(secondarySig, for: payload, keyId: "\(secondaryId)\n", keyring: rotationKeyring),
            .signatureInvalid
        )
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyEd25519Signature(secondarySig, for: payload, keyId: primaryId, keyring: rotationKeyring),
            .signatureInvalid
        )
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyEd25519Signature(secondarySig, for: payload, keyId: nil, keyring: rotationKeyring, fallbackKey: primary.publicKey),
            .signatureInvalid
        )

        // Catalog at now == end with an earlier valid HTTP Date must stay .timestampOutOfRange
        // and must NOT calibrate AppActorClock backward (whether uncalibrated or calibrated).
        let earlierDateHeader = expiredFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(start + 10)))
        let earlierDateResp = try makeCatalogResponse(signedBy: secondary, keyIdHeader: secondaryId, date: earlierDateHeader)
        AppActorClock.reset()
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyWithClockCalibration(
                response: earlierDateResp, body: body, sentNonce: nil, apiKey: "pk", requestPath: target,
                v1Key: primary.publicKey, keyring: rotationKeyring,
                deviceNow: { Double(end) }, uptimeProvider: { 100 }
            ),
            .timestampOutOfRange
        )
        XCTAssertFalse(AppActorClock.hasCalibrated())

        XCTAssertTrue(AppActorClock.calibrate(serverTimestamp: Double(end), deviceNow: Double(end), uptime: 100))
        XCTAssertEqual(
            ResponseSignatureVerifier.verifyWithClockCalibration(
                response: earlierDateResp, body: body, sentNonce: nil, apiKey: "pk", requestPath: target,
                v1Key: primary.publicKey, keyring: rotationKeyring,
                deviceNow: { Double(start) }, uptimeProvider: { 100 }
            ),
            .timestampOutOfRange
        )
        XCTAssertEqual(AppActorClock.calibratedTimestamp(deviceNow: Double(start), uptime: 105), Double(end + 5))

        // Monotonic clock anchoring: wall-clock jumps after calibration must not shift calibrated time.
        AppActorClock.reset()
        XCTAssertTrue(AppActorClock.calibrate(serverTimestamp: 1_750_000_000, deviceNow: 1_750_000_000, uptime: 100))
        XCTAssertEqual(AppActorClock.calibratedTimestamp(deviceNow: 1_750_003_600, uptime: 110), 1_750_000_010)
        XCTAssertEqual(AppActorClock.calibratedTimestamp(deviceNow: 1_749_996_400, uptime: 110), 1_750_000_010)
        XCTAssertEqual(
            AppActorClock.calibratedNow(deviceNow: Date(timeIntervalSince1970: 1_750_003_600), uptime: 110)
                .timeIntervalSince1970,
            1_750_000_010
        )
        XCTAssertEqual(
            AppActorClock.calibratedNow(deviceNow: Date(timeIntervalSince1970: 1_749_996_400), uptime: 110)
                .timeIntervalSince1970,
            1_750_000_010
        )
    }

    func testVerifiedColdOfferingsAndRemoteConfig() async throws {
        let payload = AppActorOfferingsManager.CachedPayload(dto: .init(currentOffering: nil, offerings: []),
                                                             preferredLocales: Locale.preferredLanguages)
        await cache.storeFresh(payload, for: .offerings, eTag: "tag", verified: true, metadata: .init(bodySha256: "digest"))
        let manager = AppActorOfferingsManager(client: client, productFetcher: MockStoreKitProductFetcher(), etagManager: cache)
        await manager.prefetchForBootstrap()
        _ = try await manager.getOfferings()
        XCTAssertEqual(client.getOfferingsCallCount, 0)
        client.getOfferingsHandler = { tag in
            XCTAssertEqual(tag, "tag")
            return .notModified(eTag: tag, requestId: nil)
        }
        _ = try await manager.getOfferings(forceRefresh: true)
        XCTAssertEqual(client.getOfferingsCallCount, 1)
        let digest = await cache.metadata(for: .offerings)?.bodySha256
        XCTAssertEqual(digest, "digest")

        client.getRemoteConfigsHandler = { user, _, _, _ in
            .fresh([.init(key: "id", value: .string(user ?? "public"), valueType: "string")],
                   eTag: "user", requestId: nil, signatureVerified: true, requiresUserContext: true)
        }
        let remote = AppActorRemoteConfigManager(client: client, etagManager: cache)
        _ = try await remote.getRemoteConfigs(appUserId: "u", appVersion: "1", country: nil)
        let cold = AppActorRemoteConfigManager(client: client, etagManager: cache)
        let configs = try await cold.getRemoteConfigs(appUserId: "u", appVersion: "1", country: nil)
        XCTAssertEqual(configs["id"]?.stringValue, "u")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        _ = try await cold.getRemoteConfigs(appUserId: "u", appVersion: "1", country: nil, forceRefresh: true)
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 3)
        XCTAssertEqual(client.getRemoteConfigsCalls.last?.appUserId, "u")
    }

    func testStaleDiskReturnsBeforeBackgroundRevalidation() async throws {
        let remoteKey = AppActorCacheResource.remoteConfigsContext(appUserId: nil, appVersion: nil, country: nil)
        await cache.storeFresh([AppActorRemoteConfigItemDTO](), for: remoteKey, eTag: "r", verified: true,
                               metadata: .init(requiresUserContext: false))
        let payload = AppActorOfferingsManager.CachedPayload(dto: .init(currentOffering: nil, offerings: []),
                                                             preferredLocales: Locale.preferredLanguages)
        await cache.storeFresh(payload, for: .offerings, eTag: "o", verified: true)
        await cache.resetFreshness(for: .offerings)
        await cache.resetFreshness(for: remoteKey)
        let started = expectation(description: "conditional background requests")
        started.expectedFulfillmentCount = 2
        client.getOfferingsHandler = { tag in
            XCTAssertEqual(tag, "o")
            started.fulfill()
            try await Task.sleep(nanoseconds: 500_000_000)
            return .notModified(eTag: tag, requestId: nil)
        }
        client.getRemoteConfigsHandler = { user, _, _, tag in
            XCTAssertNil(user)
            XCTAssertEqual(tag, "r")
            started.fulfill()
            try await Task.sleep(nanoseconds: 500_000_000)
            return .notModified(eTag: tag, requestId: nil, requiresUserContext: false)
        }
        let manager = AppActorOfferingsManager(client: client, productFetcher: MockStoreKitProductFetcher(), etagManager: cache)
        let remote = AppActorRemoteConfigManager(client: client, etagManager: cache)
        let start = Date()
        _ = try await manager.getOfferings()
        _ = try await remote.getRemoteConfigs(appUserId: "u", appVersion: nil, country: nil)
        _ = try await manager.getOfferings()
        _ = try await remote.getRemoteConfigs(appUserId: "u", appVersion: nil, country: nil)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.4)
        await fulfillment(of: [started], timeout: 2)
        await manager.cancelInFlight()
        await remote.clearCache(appUserId: "u")
    }
}

extension CatalogStartupTests {
    func testCustomerPollingFallbacksAndValidatorMetadata() async throws {
        let user = "appactor-anon-123"
        let resource = AppActorCacheResource.customer(appUserId: user)
        let customer = AppActorCustomerInfo(appUserId: user)
        XCTAssertEqual(AppActorCustomerManager.fallbackPollTTL(customer, appUserId: user), 21600)
        XCTAssertEqual(AppActorCustomerManager.fallbackPollTTL(customer, appUserId: "u"), 300)
        let pro = AppActorCustomerInfo(entitlements: ["pro": .init(id: "pro", isActive: true)])
        XCTAssertEqual(AppActorCustomerManager.fallbackPollTTL(pro, appUserId: user), 300)
        for status in ["grace", "grace_period", "billing_retry"] {
            let sub = AppActorSubscriptionInfo(productIdentifier: "sub", isActive: false, status: status)
            XCTAssertEqual(AppActorCustomerManager.fallbackPollTTL(.init(subscriptions: ["s": sub]), appUserId: user), 300)
        }
        let manager = AppActorCustomerManager(client: client, etagManager: cache)
        let now = Date()
        let old = AppActorCacheEntry(data: try JSONEncoder().encode(customer), eTag: "etag",
                                     cachedAt: now.addingTimeInterval(-3600), responseVerified: true, verificationResult: .verified)
        await disk.save(old, for: resource)
        let fresh = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertTrue(fresh)
        client.getCustomerHandler = { _, tag in
            XCTAssertEqual(tag, "etag")
            return .notModified(eTag: tag, requestId: nil)
        }
        _ = try await manager.getCustomerInfo(appUserId: user)
        _ = try await manager.getCustomerInfo(appUserId: user)
        XCTAssertEqual(client.getCustomerCalls.count, 2)

        func poll(_ header: String?, body: String = "") -> ResponseMetadata {
            let response = HTTPURLResponse(url: URL(string: "https://test.invalid")!, statusCode: body.isEmpty ? 304 : 200,
                                           httpVersion: nil, headerFields: header.map { ["X-AppActor-Customer-Poll-Ttl": $0] })!
            return .customer(response, body: Data(body.utf8))
        }
        XCTAssertEqual(poll("0").pollTTL, 300)
        XCTAssertEqual(poll("90000").pollTTL, 86400)
        XCTAssertEqual(poll(nil, body: #"{"data":{"recommendedRefreshSeconds":500}}"#).pollTTL, 500)
        XCTAssertEqual(poll("700", body: #"{"recommendedRefreshSeconds":500}"#).pollTTL, 700)
        _ = await cache.handleNotModified(AppActorCustomerInfo.self, for: resource, metadata: poll("600"))
        let persisted = await disk.load(resource)
        XCTAssertEqual(persisted?.metadata?.pollTTL, 600)
        await disk.save(try XCTUnwrap(persisted).refreshed(cachedAt: now.addingTimeInterval(-601)), for: resource)
        let expired = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(expired)
    }

}

extension CatalogStartupTests {
    @MainActor
    func testAutomaticCustomerSkipButExplicitAndRevocationFetch() async throws {
        let sdk = AppActor.shared
        let id = "appactor-anon-automatic"
        let customer = AppActorCustomerManager(client: client, etagManager: cache, entitlementChecker: MockStoreKitEntitlementChecker())
        await customer.seedCache(info: .init(appUserId: id), eTag: "customer", appUserId: id, verified: true)
        let queue = AppActorAtomicJSONQueueStore(directory: directory.appendingPathComponent("receipts"))
        sdk.configureForTesting(config: .init(apiKey: "pk_test_auto", baseURL: URL(string: "https://test.invalid")!, appUserId: id),
                                client: client, storage: storage, etagManager: cache, customerManager: customer,
                                paymentQueueStore: queue, silentSyncFetcher: MockStoreKitSilentSyncFetcher())
        sdk.transactionWatcher = nil
        sdk.subscriptionStatusSyncCoordinator = nil
        await sdk.runStartupSequence()
        await sdk.runForegroundMaintenance()
        XCTAssertTrue(client.getCustomerCalls.isEmpty)
        _ = try await sdk.getCustomerInfo()
        XCTAssertEqual(client.getCustomerCalls.count, 1)
        await sdk.refreshCustomerInfoAfterRevocation()
        XCTAssertEqual(client.getCustomerCalls.count, 2)
        XCTAssertNil(client.getCustomerCalls.last?.eTag)
        await sdk.invalidateCustomerInfoCache(appUserId: id)
        await sdk.runForegroundMaintenance()
        XCTAssertEqual(client.getCustomerCalls.count, 3)
        await sdk.reset()
    }
}

extension CatalogStartupTests {
    func testPersistedUserModeWhenPrivateFetchFailed() async throws {
        client.getRemoteConfigsHandler = { user, _, _, _ in
            if user != nil { throw URLError(.notConnectedToInternet) }
            return .fresh([], eTag: "probe", requestId: nil, signatureVerified: true, requiresUserContext: true)
        }
        let first = AppActorRemoteConfigManager(client: client, etagManager: cache)
        _ = try? await first.getRemoteConfigs(appUserId: "u", appVersion: nil, country: nil)
        let restarted = AppActorRemoteConfigManager(client: client, etagManager: cache)
        _ = try? await restarted.getRemoteConfigs(appUserId: "u", appVersion: nil, country: nil)
        XCTAssertEqual(client.getRemoteConfigsCalls.map(\.appUserId), [nil, "u", "u"])
        let unsafe = await disk.load(.remoteConfigsContext(appUserId: nil, appVersion: nil, country: nil))
        XCTAssertNil(unsafe)
    }
}
