import CryptoKit
import Foundation
import XCTest
@testable import AppActor

final class ExperimentTestKeychain: AppActorCacheKeychainStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey? = SymmetricKey(size: .bits256)

    func readKey() -> AppActorCacheKeyReadResult {
        lock.lock()
        defer { lock.unlock() }
        guard let key else { return .notFound }
        return .found(key)
    }

    func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult {
        lock.lock()
        defer { lock.unlock() }
        if self.key != nil { return .duplicateItem }
        self.key = key
        return .success
    }

    func deleteKey() {
        lock.lock()
        defer { lock.unlock() }
        key = nil
    }
}

private final class StickyTokenURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var requests: [URLRequest] = []
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()

        do {
            guard let handler else { throw URLError(.badServerResponse) }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func reset() {
        lock.lock()
        requests = []
        handler = nil
        lock.unlock()
    }
}

private final class StickyInMemoryStorage: AppActorPaymentStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func string(forKey key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func set(_ value: String?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value {
            values[key] = value
        } else {
            values.removeValue(forKey: key)
        }
    }

    func remove(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: key)
    }
}

final class ExperimentStickyTokenTests: XCTestCase {

    private var tempCacheDir: URL!
    private var crypto: AppActorCacheCryptoEngine!

    override func setUp() {
        super.setUp()
        StickyTokenURLProtocol.reset()
        tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appactor-sticky-tests-\(UUID().uuidString)", isDirectory: true)
        crypto = AppActorCacheCryptoEngine(keychain: ExperimentTestKeychain())
    }

    override func tearDown() {
        StickyTokenURLProtocol.reset()
        if let tempCacheDir {
            try? FileManager.default.removeItem(at: tempCacheDir)
        }
        super.tearDown()
    }

    private func makeIsolatedETagManager(responseVerificationEnabled: Bool = false) -> AppActorETagManager {
        AppActorETagManager(
            diskStore: AppActorCacheDiskStore(directory: tempCacheDir, crypto: crypto),
            responseVerificationEnabled: responseVerificationEnabled
        )
    }

    private func makeLiveClient(apiKey: String = "pk_test_sticky_key") -> AppActorPaymentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StickyTokenURLProtocol.self]
        let session = URLSession(configuration: config)
        return AppActorPaymentClient(
            baseURL: URL(string: "https://api.appactor.test")!,
            apiKey: apiKey,
            session: session,
            maxRetries: 1,
            verifySignatures: false,
            requireSignatures: false
        )
    }

    private func evaluateResponseDTO(
        key: String = "paywall_ab",
        variantKey: String = "treatment",
        exposureMode: String? = "explicit",
        shouldReportExposure: Bool? = true,
        stickyToken: String? = nil
    ) -> AppActorExperimentsEvaluateResponseDTO {
        AppActorExperimentsEvaluateResponseDTO(
            assignments: [
                key: AppActorExperimentEvaluationEntryDTO(
                    inExperiment: true,
                    reason: nil,
                    experiment: .init(
                        id: "11111111-1111-1111-1111-111111111111",
                        key: key,
                        exposureMode: exposureMode,
                        shouldReportExposure: shouldReportExposure
                    ),
                    variant: .init(
                        id: "22222222-2222-2222-2222-222222222222",
                        key: variantKey,
                        valueType: "string",
                        payload: .string("v2")
                    ),
                    assignedAt: "2026-12-11T17:00:00Z"
                )
            ],
            stickyToken: stickyToken
        )
    }

    // MARK: - Sanitizer Tests

    func testSanitizeAcceptsValidAsciiUpTo4096AndRejectsInvalid() {
        let validToken = "v1.eyJ2IjoxfQ.abcdef0123456789_-"
        XCTAssertEqual(AppActorExperimentStickyToken.sanitize("  \(validToken)\n"), validToken)

        let exact4096 = String(repeating: "a", count: 4_096)
        XCTAssertEqual(AppActorExperimentStickyToken.sanitize(exact4096), exact4096)

        let over4096 = String(repeating: "a", count: 4_097)
        XCTAssertNil(AppActorExperimentStickyToken.sanitize(over4096))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize(""))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize("   \n\t  "))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize("v1.abc.def\r\nX-Injected: 1"))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize("v1.abc.caf\u{00E9}"))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize("v1.abc.\u{1F600}"))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize("v1.abc\u{0000}def"))
        XCTAssertNil(AppActorExperimentStickyToken.sanitize("v1.abc\u{007F}def"))
    }

    // MARK: - HTTP Client Tests (Headers, Case-Insensitivity, JSON Fallback, CDN Rule)

    func testClientPropagatesStickyHeaderOnEvaluateExposuresLoginAndNotOnOfferingsOrRemoteConfig() async throws {
        let evaluateSticky = "v1.evalPayload.evalSig"
        let exposureSticky = "v1.expPayload.expSig"
        let loginSticky = "v1.loginPayload.loginSig"

        StickyTokenURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/v1/experiments/evaluate":
                let body = Data(#"{"data":{"assignments":{}},"requestId":"req_eval"}"#.utf8)
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    // Deliberately lowercase to verify case-insensitive header parsing.
                    headerFields: [
                        "Content-Type": "application/json",
                        "x-appactor-experiment-sticky": evaluateSticky,
                        "X-AppActor-Experiment-Sticky-Action": " ClEaR "
                    ]
                )!
                return (res, body)

            case "/v1/experiments/exposures":
                let body = Data(#"{"data":{"accepted":true},"requestId":"req_exp"}"#.utf8)
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "X-APPACTOR-EXPERIMENT-STICKY": exposureSticky,
                        "X-AppActor-Experiment-Sticky-Action": "keep"
                    ]
                )!
                return (res, body)

            case "/v1/payment/login":
                let body = Data("""
                {
                  "requestId": "req_login",
                  "appUserId": "user_identified",
                  "customer": {
                    "entitlements": {},
                    "subscriptions": {},
                    "nonSubscriptions": {}
                  }
                }
                """.utf8)
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "x-appactor-experiment-sticky": loginSticky,
                        "X-AppActor-Experiment-Sticky-Action": "clear"
                    ]
                )!
                return (res, body)

            case let route where route.hasSuffix("/offerings"):
                let body = Data(#"{"data":{"currentOffering":null,"offerings":[],"productEntitlements":{}},"requestId":"req_off"}"#.utf8)
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (res, body)

            case "/v1/remote-config":
                let body = Data(#"{"data":[],"requestId":"req_rc"}"#.utf8)
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (res, body)

            default:
                throw URLError(.unsupportedURL)
            }
        }

        let client = makeLiveClient()

        let evalResult = try await client.evaluateExperiments(
            appUserId: "appactor-anon-1",
            appVersion: "1.0.0",
            country: "TR",
            stickyToken: "v1.initial.sig"
        )
        guard case .success(_, _, _, let receivedEvalSticky, let action) = evalResult else {
            return XCTFail("Expected evaluate success")
        }
        XCTAssertEqual(receivedEvalSticky, evaluateSticky)
        XCTAssertEqual(action, .clear)

        let expResult = try await client.postExperimentExposure(
            appUserId: "appactor-anon-1",
            request: AppActorExperimentExposureRequestDTO(
                experimentId: "11111111-1111-1111-1111-111111111111",
                variantId: "22222222-2222-2222-2222-222222222222"
            ),
            stickyToken: evaluateSticky
        )
        XCTAssertTrue(expResult.accepted)
        XCTAssertEqual(expResult.stickyToken, exposureSticky)
        XCTAssertEqual(expResult.stickyAction, .keep)

        let loginResult = try await client.login(
            AppActorLoginRequest(currentAppUserId: "appactor-anon-1", newAppUserId: "user_identified"),
            stickyToken: exposureSticky
        )
        XCTAssertEqual(loginResult.experimentStickyToken, loginSticky)
        XCTAssertEqual(loginResult.stickyAction, .clear)

        _ = try await client.getOfferings(eTag: nil)
        _ = try await client.getRemoteConfigs(appUserId: "user_identified", appVersion: "1.0.0", country: "TR", eTag: nil)

        let requests = StickyTokenURLProtocol.lock.withLock { StickyTokenURLProtocol.requests }
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"), "v1.initial.sig")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"), evaluateSticky)
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"), exposureSticky)
        // CDN RULE: offerings and remote-config MUST NEVER carry sticky header.
        XCTAssertNil(requests[3].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"))
        XCTAssertNil(requests[4].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"))
    }

    func testClientFallsBackToJsonStickyTokenWhenEvaluateHeaderAbsentAndDropsInvalidValues() async throws {
        let jsonSticky = "v1.jsonFallback.sig123"
        let oversized = String(repeating: "x", count: 4_097)

        StickyTokenURLProtocol.handler = { request in
            let body: Data
            let headers: [String: String]
            if request.url?.query?.contains("user_fallback") == true {
                body = Data(#"{"data":{"assignments":{},"stickyToken":"v1.jsonFallback.sig123"},"requestId":"req_fb"}"#.utf8)
                headers = ["Content-Type": "application/json"]
            } else {
                // Invalid non-ASCII header AND oversized JSON fallback -> both must be dropped (nil).
                body = Data("{\"data\":{\"assignments\":{},\"stickyToken\":\"\(oversized)\"},\"requestId\":\"req_bad\"}".utf8)
                headers = [
                    "Content-Type": "application/json",
                    "X-AppActor-Experiment-Sticky": "v1.bad.caf\u{00E9}"
                ]
            }
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (res, body)
        }

        let client = makeLiveClient()

        // Invalid outgoing sticky tokens (>4096 or non-ASCII) must NOT be sent as HTTP headers.
        let fbResult = try await client.evaluateExperiments(
            appUserId: "user_fallback",
            appVersion: nil,
            country: nil,
            stickyToken: "v1.nonascii.caf\u{00E9}"
        )
        guard case .success(_, _, _, let fbSticky, _) = fbResult else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(fbSticky, jsonSticky)

        let badResult = try await client.evaluateExperiments(
            appUserId: "user_bad",
            appVersion: nil,
            country: nil,
            stickyToken: oversized
        )
        guard case .success(_, _, _, let badSticky, _) = badResult else {
            return XCTFail("Expected success")
        }
        XCTAssertNil(badSticky)

        let requests = StickyTokenURLProtocol.lock.withLock { StickyTokenURLProtocol.requests }
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"))
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky"))
    }

    // MARK: - Manager Persistence, Scoping, Corruption Fail-Open, and Generation Race Tests

    func testStickyTokenPersistsAcrossInstancesAndIsScopedByApiKeyAndAppUserId() async throws {
        let etagManager = makeIsolatedETagManager()
        let client1 = MockPaymentClient()
        let token1 = "v1.userA.app1.sig"
        client1.evaluateExperimentsWithStickyHandler = { [weak self] _, _, _, _ in
            guard let self else { throw AppActorError.notConfigured }
            return .success(
                self.evaluateResponseDTO(),
                requestId: "req_1",
                signatureVerified: true,
                stickyToken: token1
            )
        }

        let manager1 = AppActorExperimentManager(
            client: client1,
            etagManager: etagManager,
            apiKey: "pk_app_one"
        )
        let batch = try await manager1.evaluateAll(appUserId: "user_A", appVersion: "1.0", country: "US")
        XCTAssertEqual(client1.evaluateExperimentsStickyTokens, [nil])

        // Exposure sent from same manager carries persisted sticky token.
        let assignment = try XCTUnwrap(batch["paywall_ab"])
        _ = try await manager1.reportExposureIfNeeded(assignment: assignment, appUserId: "user_A")
        XCTAssertEqual(client1.postExperimentExposureStickyTokens, [token1])

        // Cold restart with SAME (apiKey, appUserId) loads encrypted disk token.
        let clientSame = MockPaymentClient()
        let managerSame = AppActorExperimentManager(
            client: clientSame,
            etagManager: etagManager,
            apiKey: "pk_app_one"
        )
        _ = try await managerSame.evaluateAll(appUserId: "user_A", appVersion: "1.0", country: "US", forceRefresh: true)
        XCTAssertEqual(clientSame.evaluateExperimentsStickyTokens, [token1])

        // Different appUserId under same apiKey MUST NOT receive user_A's token.
        _ = try await managerSame.evaluateAll(appUserId: "user_B", appVersion: "1.0", country: "US", forceRefresh: true)
        XCTAssertEqual(clientSame.evaluateExperimentsStickyTokens, [token1, nil])

        // Different apiKey with SAME appUserId MUST NOT receive pk_app_one's token.
        let clientOtherApp = MockPaymentClient()
        let managerOtherApp = AppActorExperimentManager(
            client: clientOtherApp,
            etagManager: etagManager,
            apiKey: "pk_app_two"
        )
        _ = try await managerOtherApp.evaluateAll(appUserId: "user_A", appVersion: "1.0", country: "US", forceRefresh: true)
        XCTAssertEqual(clientOtherApp.evaluateExperimentsStickyTokens, [nil])
    }

    func testCorruptOrOversizedStoredStickyTokenIsDeletedFailOpen() async throws {
        let etagManager = makeIsolatedETagManager()
        let apiKey = "pk_corrupt_test"
        let resource = AppActorCacheResource.experimentSticky(
            apiKeyHash: AppActorCacheResource.apiKeyHash(apiKey),
            appUserId: "user_corrupt"
        )

        // Seed >4096 chars token directly into disk cache.
        await etagManager.storeFresh(String(repeating: "z", count: 4_097), for: resource, eTag: nil, verified: true)

        let client = MockPaymentClient()
        let manager = AppActorExperimentManager(client: client, etagManager: etagManager, apiKey: apiKey)

        let loaded = await manager.stickyToken(for: "user_corrupt")
        XCTAssertNil(loaded)

        // Disk entry must have been fail-open deleted.
        let rawAfter = await etagManager.cached(String.self, for: resource)
        XCTAssertNil(rawAfter)

        // Seed non-ASCII token directly into disk cache.
        await etagManager.storeFresh("v1.bad.caf\u{00E9}", for: resource, eTag: nil, verified: true)
        let loadedNonAscii = await manager.stickyToken(for: "user_corrupt")
        XCTAssertNil(loadedNonAscii)
        let rawAfterNonAscii = await etagManager.cached(String.self, for: resource)
        XCTAssertNil(rawAfterNonAscii)
    }

    func testExposureTokenSurvivesEvaluateAndOfflineRetryInPostBody() async throws {
        let client = makeLiveClient()
        let storage = StickyInMemoryStorage()
        let cache = makeIsolatedETagManager()
        let manager = AppActorExperimentManager(client: client, etagManager: cache, storage: storage)
        StickyTokenURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.path == "/v1/experiments/evaluate" {
                return (response, Data("""
                {"data":{"assignments":{"test":{
                    "inExperiment":true,"assignedAt":"today","exposureToken":"overflow-proof",
                    "experiment":{"id":"e","key":"test","exposureMode":"explicit","shouldReportExposure":true},
                    "variant":{"id":"v","key":"control","payload":true,"valueType":"boolean"}
                }}}}
                """.utf8))
            }
            XCTAssertEqual(url.path, "/v1/experiments/exposures")
            XCTAssertEqual(request.httpMethod, "POST")
            let stream = try XCTUnwrap(request.httpBodyStream ?? request.httpBody.map(InputStream.init(data:)))
            stream.open()
            defer { stream.close() }
            let body = try JSONSerialization.jsonObject(with: stream) as? [String: String]
            XCTAssertEqual(body, ["experimentId": "e", "variantId": "v", "exposureToken": "overflow-proof"])
            if StickyTokenURLProtocol.lock.withLock({ StickyTokenURLProtocol.requests.count }) == 2 {
                throw URLError(.notConnectedToInternet)
            }
            return (response, Data(#"{"accepted":true}"#.utf8))
        }
        let batch = try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        let assignment = try XCTUnwrap(batch["test"])
        XCTAssertEqual(assignment.exposureToken, "overflow-proof")
        let reported = try await manager.reportExposureIfNeeded(assignment: assignment, appUserId: "u")
        XCTAssertFalse(reported)
        let restarted = AppActorExperimentManager(client: client, etagManager: cache, storage: storage)
        await restarted.drainExposures(appUserId: "u")
        XCTAssertEqual(StickyTokenURLProtocol.lock.withLock { StickyTokenURLProtocol.requests.count }, 3)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.pendingExperimentExposures))
        let legacy = AppActorExperimentExposureRequestDTO(experimentId: "e", variantId: "v")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any]
        XCTAssertNil(json?["exposureToken"])
    }

    func testVerifiedEvaluateClearRemovesPersistedTokenButStaleAndUnverifiedClearsDoNot() async throws {
        let client = MockPaymentClient()
        let cache = makeIsolatedETagManager()
        let manager = AppActorExperimentManager(client: client, etagManager: cache)
        await manager.adoptStickyToken("original", for: "u")
        client.evaluateExperimentsHandler = { _, _, _ in
            await manager.adoptStickyToken("newer", for: "u")
            return .success(.init(assignments: [:]), requestId: nil, signatureVerified: true, stickyAction: .clear)
        }
        try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil)
        for verified in [false, true] {
            client.evaluateExperimentsHandler = { _, _, _ in
                .success(.init(assignments: [:]), requestId: nil, signatureVerified: verified, stickyAction: .clear)
            }
            let before = await manager.stickyToken(for: "u")
            XCTAssertEqual(before, "newer")
            try await manager.evaluateAll(appUserId: "u", appVersion: nil, country: nil, forceRefresh: true)
        }
        let memory = await manager.stickyToken(for: "u")
        let disk = await AppActorExperimentManager(client: client, etagManager: cache).stickyToken(for: "u")
        XCTAssertNil(memory)
        XCTAssertNil(disk)
    }

    @MainActor
    func testLoginClearWithoutResignedTokenClearsTargetOnDisk() async throws {
        let sdk = AppActor.shared
        await sdk.reset()
        let client = MockPaymentClient()
        let cache = makeIsolatedETagManager()
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_clear")
        sdk.configureForTesting(config: config, client: client, storage: StickyInMemoryStorage(), etagManager: cache)
        await sdk.experimentManager?.adoptStickyToken("existing", for: "target")
        client.loginWithStickyHandler = { request, _ in
            .init(appUserId: request.newAppUserId, customerInfo: .init(appUserId: request.newAppUserId),
                  customerETag: nil, requestId: nil, signatureVerified: true, stickyAction: .clear)
        }
        try await sdk.logIn(newAppUserId: "target")
        let memory = await sdk.experimentManager?.stickyToken(for: "target")
        let restarted = AppActorExperimentManager(client: client, etagManager: cache, apiKey: config.apiKey)
        let disk = await restarted.stickyToken(for: "target")
        XCTAssertNil(memory)
        XCTAssertNil(disk)
        await sdk.reset()
    }

    func testGenerationGuardPreventsStaleInFlightStickyOverwriteAfterClear() async throws {
        let etagManager = makeIsolatedETagManager()
        let client = MockPaymentClient()
        client.evaluateExperimentsWithStickyHandler = { [weak self] _, _, _, _ in
            guard let self else { throw AppActorError.notConfigured }
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
            } catch {
                // Simulate transport still returning response after cancellation.
            }
            return .success(
                self.evaluateResponseDTO(),
                requestId: "req_stale",
                signatureVerified: true,
                stickyToken: "v1.stale.sig"
            )
        }

        let manager = AppActorExperimentManager(client: client, etagManager: etagManager, apiKey: "pk_race")
        let task = Task {
            try await manager.evaluateAll(appUserId: "user_race", appVersion: "1.0", country: "US")
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        await manager.clearCache(appUserId: "user_race", clearStickyToken: true)

        do {
            _ = try await task.value
            XCTFail("Expected in-flight evaluate to cancel after clearCache")
        } catch is CancellationError {
            // Expected
        }

        let tokenAfterClear = await manager.stickyToken(for: "user_race")
        XCTAssertNil(tokenAfterClear, "Stale in-flight response must not write sticky token after clear")
    }

    func testSameUserClearCachePreservesStickyTokenWhileIdentityClearDeletesIt() async throws {
        let etagManager = makeIsolatedETagManager()
        let client = MockPaymentClient()
        client.evaluateExperimentsWithStickyHandler = { [weak self] _, _, _, _ in
            guard let self else { throw AppActorError.notConfigured }
            return .success(
                self.evaluateResponseDTO(),
                requestId: "req_1",
                signatureVerified: true,
                stickyToken: "v1.kept.sig"
            )
        }

        let manager = AppActorExperimentManager(client: client, etagManager: etagManager, apiKey: "pk_ent")
        _ = try await manager.evaluateAll(appUserId: "user_1", appVersion: "1.0", country: "US")

        // Entitlement change invalidates cached assignments without wiping sticky token.
        await manager.clearCache(appUserId: "user_1")
        let kept = await manager.stickyToken(for: "user_1")
        XCTAssertEqual(kept, "v1.kept.sig")

        // Identity transition explicitly clears sticky token.
        await manager.clearCache(appUserId: "user_1", clearStickyToken: true)
        let cleared = await manager.stickyToken(for: "user_1")
        XCTAssertNil(cleared)
    }

    // MARK: - Full AppActor Lifecycle Tests (logIn Anon→Identified, Identified→Identified, logOut, reset)

    @MainActor
    func testLogInAnonymousHandoffsResignedStickyTokenAndClearsOldAnonymousToken() async throws {
        let appactor = AppActor.shared
        await appactor.reset()

        let etagManager = makeIsolatedETagManager()
        let storage = StickyInMemoryStorage()
        let mockClient = MockPaymentClient()
        let anonSticky = "v1.anonToken.sig1"
        let resignedSticky = "v1.targetToken.sig2"

        mockClient.evaluateExperimentsWithStickyHandler = { [weak self] appUserId, _, _, _ in
            guard let self else { throw AppActorError.notConfigured }
            let returned = appUserId.hasPrefix("appactor-anon-") ? anonSticky : nil
            return .success(
                self.evaluateResponseDTO(exposureMode: nil, shouldReportExposure: nil),
                requestId: "req_eval",
                signatureVerified: true,
                stickyToken: returned
            )
        }
        mockClient.loginWithStickyHandler = { request, incomingSticky in
            XCTAssertEqual(incomingSticky, anonSticky)
            return AppActorLoginResult(
                appUserId: request.newAppUserId,
                customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId),
                customerETag: "etag_login",
                requestId: "req_login",
                signatureVerified: true,
                experimentStickyToken: resignedSticky
            )
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_lifecycle_test",
            baseURL: URL(string: "https://api.appactor.test")!,
            headerMode: .bearer,
            appUserId: nil
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager
        )

        let anonId = try XCTUnwrap(appactor.appUserId)
        XCTAssertTrue(appactor.isAnonymous)

        // 1. Evaluate as anonymous -> persists anonSticky.
        _ = try await appactor.experiment("paywall_ab")
        XCTAssertEqual(mockClient.evaluateExperimentsStickyTokens, [nil])

        // 2. logIn(newAppUserId:) from anonymous -> sends anonSticky, adopts resignedSticky under target, clears anon token.
        _ = try await appactor.logIn(newAppUserId: "user_target")
        XCTAssertEqual(mockClient.loginStickyTokens, [anonSticky])

        let oldAnonTokenAfterLogin = await appactor.experimentManager?.stickyToken(for: anonId)
        XCTAssertNil(oldAnonTokenAfterLogin, "Old anonymous sticky token must be cleared after login")

        // 3. Subsequent evaluate as identified target sends resignedSticky.
        _ = try await appactor.experiment("paywall_ab")
        XCTAssertEqual(mockClient.evaluateExperimentsStickyTokens, [nil, resignedSticky])

        // 4. Identified -> Identified logIn MUST NEVER send or carry over previous user's sticky token.
        mockClient.loginWithStickyHandler = { request, incomingSticky in
            XCTAssertNil(incomingSticky, "Identified->identified login must never send previous user's sticky token")
            return AppActorLoginResult(
                appUserId: request.newAppUserId,
                customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId),
                customerETag: "etag_login_2",
                requestId: "req_login_2",
                signatureVerified: true,
                // Even if server/proxy unexpectedly returned a header, identified->identified must not adopt it.
                experimentStickyToken: "v1.shouldNotAdopt.sig"
            )
        }
        _ = try await appactor.logIn(newAppUserId: "user_second_account")
        XCTAssertEqual(mockClient.loginStickyTokens, [anonSticky, nil])

        let firstUserTokenAfterSwitch = await appactor.experimentManager?.stickyToken(for: "user_target")
        XCTAssertNil(firstUserTokenAfterSwitch)
        let secondUserTokenAfterSwitch = await appactor.experimentManager?.stickyToken(for: "user_second_account")
        XCTAssertNil(secondUserTokenAfterSwitch)

        // 5. Evaluate as user_second_account receives its own sticky token, then logOut() clears it.
        let secondUserSticky = "v1.secondUser.sig3"
        mockClient.evaluateExperimentsWithStickyHandler = { [weak self] _, _, _, _ in
            guard let self else { throw AppActorError.notConfigured }
            return .success(
                self.evaluateResponseDTO(exposureMode: nil, shouldReportExposure: nil),
                requestId: "req_eval_2",
                signatureVerified: true,
                stickyToken: secondUserSticky
            )
        }
        _ = try await appactor.experiment("paywall_ab")
        XCTAssertEqual(mockClient.evaluateExperimentsStickyTokens, [nil, resignedSticky, nil])

        let storedBeforeLogout = await appactor.experimentManager?.stickyToken(for: "user_second_account")
        XCTAssertEqual(storedBeforeLogout, secondUserSticky)

        try await appactor.logOut()
        let storedAfterLogout = await appactor.experimentManager?.stickyToken(for: "user_second_account")
        XCTAssertNil(storedAfterLogout, "logOut() must clear outgoing user's sticky token")

        // New anonymous user starts completely clean (nil sticky header).
        _ = try await appactor.experiment("paywall_ab")
        XCTAssertEqual(mockClient.evaluateExperimentsStickyTokens.last ?? "unexpected", nil)

        // 6. reset() wipes all sticky tokens from memory & disk.
        let postLogoutAnonId = try XCTUnwrap(appactor.appUserId)
        let storedBeforeReset = await appactor.experimentManager?.stickyToken(for: postLogoutAnonId)
        XCTAssertEqual(storedBeforeReset, secondUserSticky)

        await appactor.reset()
        let diskAfterReset = await etagManager.cached(
            String.self,
            for: .experimentSticky(
                apiKeyHash: AppActorCacheResource.apiKeyHash("pk_lifecycle_test"),
                appUserId: postLogoutAnonId
            )
        )
        XCTAssertNil(diskAfterReset, "reset() must wipe all persisted sticky tokens")
    }
}
