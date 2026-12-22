import CryptoKit
import Foundation
import XCTest
import os
@testable import AppActor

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

    private func experiments() -> AppActorExperimentManager {
        AppActorExperimentManager(client: client, etagManager: cache, storage: storage,
                                  dateProvider: { [time] in time.withLock { $0 } })
    }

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
        XCTAssertEqual(try verify(now: start + 86400), .success)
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
        XCTAssertEqual(try verify(now: start - 3600, date: serverDate), .success)
        XCTAssertEqual(AppActorClock.currentOffset(), 3600)
    }

    func testNegativeWindowAndColdRevisionLock() async throws {
        let first = experiments()
        await first.observeCatalog(.init(hasActive: false, revision: "a", negativeTtlSeconds: 100))
        try await first.evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        time.withLock { $0.addTimeInterval(99) }
        let second = experiments()
        try await second.evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        XCTAssertTrue(client.evaluateExperimentsCalls.isEmpty)
        await second.observeCatalog(.init(hasActive: true, revision: "a"))
        client.evaluateExperimentsHandler = { _, _, _ in
            .success(.init(assignments: ["flag": .init(inExperiment: true, reason: nil,
                experiment: .init(id: "id", key: "flag"),
                variant: .init(id: "id", key: "v", valueType: "boolean", payload: .bool(true)),
                assignedAt: "today")]), requestId: nil, signatureVerified: true)
        }
        try await second.evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        time.withLock { $0.addTimeInterval(86399) }
        let third = experiments()
        try await third.evaluateAll(appUserId: "u", appVersion: "1", country: "tr")
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 1)
        time.withLock { $0.addTimeInterval(1) }
        try await third.evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 2)
        await third.observeCatalog(.init(hasActive: true, revision: "b"))
        try await third.evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        try await third.evaluateAll(appUserId: "u", appVersion: "1", country: "TR", activeEntitlementKeys: ["b", "a"])
        try await third.evaluateAll(appUserId: "u", appVersion: "1", country: "TR", activeEntitlementKeys: ["a", "b"])
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 4)
        try await third.evaluateAll(appUserId: "other", appVersion: "1", country: "TR")
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 5)
    }

    func testCatalogObservationFencesLateEvaluation() async throws {
        let manager = experiments()
        await manager.observeCatalog(.init(hasActive: true, revision: "rev-a"))
        client.evaluateExperimentsHandler = { [weak manager] _, _, _ in
            await manager?.observeCatalog(.init(hasActive: false, revision: "rev-c"))
            return .success(.init(assignments: [:], hasActiveExperiments: true, revision: "rev-b"),
                            requestId: nil, signatureVerified: true)
        }
        do {
            try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
            XCTFail("Expected the newer observation to cancel evaluation")
        } catch is CancellationError {}
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 1)
        let cold = await experiments().seedFromDiskCache(appUserId: "u", appVersion: nil, country: nil)
        XCTAssertEqual(cold?.isEmpty, true)
    }

    func testEmptyEvaluationTTLAndInvalidation() async throws {
        let manager = experiments()
        client.evaluateExperimentsHandler = { _, _, _ in
            .success(.init(assignments: [:]), requestId: nil, signatureVerified: true)
        }
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        time.withLock { $0.addTimeInterval(899) }
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 1)
        time.withLock { $0.addTimeInterval(1) }
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        await manager.observeCatalog(.init(hasActive: true, revision: "r2"))
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        await manager.clearCache(appUserId: "u")
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 4)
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

    private func assignment(_ id: String) -> AppActorExperimentAssignment {
        .init(experimentId: id, experimentKey: id, variantId: "v", variantKey: "v",
              payload: .bool(true), valueType: .boolean, assignedAt: "today",
              exposureMode: "explicit", shouldReportExposure: true)
    }

    func testExposureFailureQueuePersistsAndDeduplicatesPerUser() async throws {
        let manager = experiments()
        client.postExperimentExposureHandler = { _, request in
            if request.experimentId == "no" { return false }
            if request.experimentId == "offline" { throw URLError(.notConnectedToInternet) }
            throw AppActorError.serverError(httpStatus: Int(request.experimentId)!, code: nil,
                                            message: nil, details: nil, requestId: nil)
        }
        for id in ["no", "no", "offline", "429", "503", "404"] {
            let reported = try await manager.reportExposureIfNeeded(assignment: assignment(id), appUserId: "u")
            XCTAssertFalse(reported, id)
        }
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.reportedExperimentExposures))
        let restarted = experiments()
        client.postExperimentExposureHandler = { _, _ in true }
        await restarted.drainExposures(appUserId: "other")
        XCTAssertEqual(client.postExperimentExposureCalls.count, 6)
        await restarted.drainExposures(appUserId: "u")
        XCTAssertEqual(client.postExperimentExposureCalls.dropFirst(6).map { $0.request.experimentId },
                       ["no", "offline", "429", "503"])
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.pendingExperimentExposures))
        let again = experiments()
        for id in ["no", "offline", "429", "503", "404"] {
            let duplicate = try await again.reportExposureIfNeeded(assignment: assignment(id), appUserId: "u")
            XCTAssertFalse(duplicate)
        }
        XCTAssertEqual(client.postExperimentExposureCalls.count, 10)
    }

    func testExposureQueueBoundExpiryAndReset() async throws {
        let manager = experiments()
        client.postExperimentExposureHandler = { _, _ in false }
        for i in 0..<51 {
            try await manager.reportExposureIfNeeded(assignment: assignment(String(i)), appUserId: "u")
        }
        await manager.drainExposures(appUserId: "u")
        XCTAssertEqual(client.postExperimentExposureCalls.count, 101)
        XCTAssertEqual(client.postExperimentExposureCalls[51].request.experimentId, "1")
        time.withLock { $0.addTimeInterval(7 * 86400) }
        await manager.drainExposures(appUserId: "u")
        XCTAssertEqual(client.postExperimentExposureCalls.count, 101)
        try await manager.reportExposureIfNeeded(assignment: assignment("new"), appUserId: "u")
        await manager.clearCache(appUserId: nil, clearStickyToken: true)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.pendingExperimentExposures))
    }
}

extension CatalogStartupTests {
    @MainActor
    func testRestoreTransferInvalidatesNegativeBatchAndKeepsStickyToken() async throws {
        let sdk = AppActor.shared
        let user = "restore-transfer"
        let fetcher = MockStoreKitSilentSyncFetcher(appTransactionHandler: {
            .init(bundleId: "com.test.app", environment: "sandbox", jwsRepresentation: "mock-jws")
        })
        client.postRestoreHandler = { request in
            .init(customerInfo: .init(appUserId: request.appUserId), restoredCount: 0, transferred: true,
                  recordedTransactionIds: [], requestId: nil, customerETag: nil, signatureVerified: true)
        }
        sdk.configureForTesting(config: .init(apiKey: "pk_test_transfer", baseURL: URL(string: "https://test.invalid")!, appUserId: user),
                                client: client, storage: storage, etagManager: cache,
                                paymentQueueStore: InMemoryPaymentQueueStore(), silentSyncFetcher: fetcher)
        let manager = try XCTUnwrap(sdk.experimentManager)
        await manager.adoptStickyToken("sticky", for: user)
        try await manager.evaluateAll(appUserId: user, appVersion: nil, country: nil)
        _ = try await sdk.restorePurchases()
        try await manager.evaluateAll(appUserId: user, appVersion: nil, country: nil)
        XCTAssertEqual(client.evaluateExperimentsStickyTokens, ["sticky", "sticky"])
        await sdk.reset()
    }

    @MainActor
    func testAutomaticCustomerAndExperimentSkipButExplicitAndRevocationFetch() async throws {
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
        await sdk.experimentManager?.observeCatalog(.init(hasActive: false, revision: "a"))
        await sdk.runStartupSequence()
        await sdk.runForegroundMaintenance()
        XCTAssertTrue(client.getCustomerCalls.isEmpty)
        XCTAssertTrue(client.evaluateExperimentsCalls.isEmpty)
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

    func testEvaluationNegativeOverrideAndContextChangeOnRelaunch() async throws {
        client.evaluateExperimentsHandler = { _, _, _ in
            var dto = AppActorExperimentsEvaluateResponseDTO(assignments: [:])
            dto.hasActiveExperiments = false
            dto.negativeTtlSeconds = 30
            return .success(dto, requestId: nil, signatureVerified: true)
        }
        let manager = experiments()
        try await manager.evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        time.withLock { $0.addTimeInterval(29) }
        try await experiments().evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 1)
        time.withLock { $0.addTimeInterval(1) }
        try await experiments().evaluateAll(appUserId: "u", appVersion: "1", country: "TR")
        try await experiments().evaluateAll(appUserId: "u", appVersion: "1", country: "TR", activeEntitlementKeys: ["vip"])
        try await experiments().evaluateAll(appUserId: "u", appVersion: "2", country: "TR", activeEntitlementKeys: ["vip"])
        try await experiments().evaluateAll(appUserId: "u", appVersion: "2", country: "US", activeEntitlementKeys: ["vip"])
        try await experiments().evaluateAll(appUserId: "u", appVersion: "2", country: "TR", activeEntitlementKeys: ["vip"])
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 6)
    }

    func testUnsigned404IsRetryable() async throws {
        let manager = experiments()
        client.postExperimentExposureHandler = { _, _ in
            throw AppActorError.serverError(httpStatus: 404, code: nil, message: nil, details: nil,
                                            requestId: nil, isSignatureVerified: false)
        }
        let reported = try await manager.reportExposureIfNeeded(assignment: assignment("id"), appUserId: "u")
        XCTAssertFalse(reported)
        client.postExperimentExposureHandler = { _, _ in true }
        await experiments().drainExposures(appUserId: "u")
        XCTAssertEqual(client.postExperimentExposureCalls.count, 2)
    }
}
