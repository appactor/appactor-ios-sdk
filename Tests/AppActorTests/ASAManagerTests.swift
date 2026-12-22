import XCTest
@testable import AppActor

// MARK: - Helpers

private func makeDefaultOptions(debugMode: Bool = false) -> AppActorASAOptions {
    AppActorASAOptions(debugMode: debugMode)
}

private func make400Error() -> AppActorError {
    .serverError(httpStatus: 400, code: "BAD_REQUEST", message: "bad", details: nil, requestId: nil)
}

private func make500Error() -> AppActorError {
    .serverError(httpStatus: 500, code: "INTERNAL", message: "server error", details: nil, requestId: nil)
}

private func make503Error(retryAfterSeconds: Double? = nil) -> AppActorError {
    .serverError(
        httpStatus: 503,
        code: "SERVICE_UNAVAILABLE",
        message: "busy",
        details: nil,
        requestId: nil,
        retryAfterSeconds: retryAfterSeconds
    )
}

private func make429Error() -> AppActorError {
    .serverError(httpStatus: 429, code: "RATE_LIMITED", message: "slow down", details: nil, requestId: nil, retryAfterSeconds: 1.0)
}

private func makeAttributionResponse(
    status: String = "ok",
    attributionStatus: String,
    campaignId: Int? = nil
) -> AppActorASAAttributionResponseDTO {
    AppActorASAAttributionResponseDTO(
        status: status,
        attribution: AppActorASAAttributionResultDTO(
            attributionStatus: attributionStatus,
            appleOrgId: attributionStatus == "attributed" ? 1 : nil,
            campaignId: campaignId,
            campaignName: attributionStatus == "attributed" ? "Campaign" : nil,
            adGroupId: nil,
            adGroupName: nil,
            keywordId: nil,
            keywordName: nil,
            creativeSetId: nil,
            conversionType: nil,
            claimType: nil,
            region: nil,
            supplyPlacement: nil
        )
    )
}

private final class RecordingKeychainState: @unchecked Sendable {
    private let lock = NSLock()
    var firstInstallOnDeviceValue: Bool
    var firstInstallOnAccountValue: Bool
    private(set) var markCompletedCount = 0

    init(firstInstallOnDevice: Bool = true, firstInstallOnAccount: Bool = true) {
        self.firstInstallOnDeviceValue = firstInstallOnDevice
        self.firstInstallOnAccountValue = firstInstallOnAccount
    }

    var bridge: AppActorASAManager.KeychainBridge {
        AppActorASAManager.KeychainBridge(
            firstInstallOnDevice: { self.lock.withLock { self.firstInstallOnDeviceValue } },
            firstInstallOnAccount: { self.lock.withLock { self.firstInstallOnAccountValue } },
            markAttributionCompleted: {
                self.lock.withLock {
                    self.markCompletedCount += 1
                    self.firstInstallOnDeviceValue = false
                    self.firstInstallOnAccountValue = false
                }
            }
        )
    }
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _delaysSeconds: [TimeInterval] = []
    var delaysSeconds: [TimeInterval] { lock.withLock { _delaysSeconds } }

    var handler: @Sendable (UInt64) async throws -> Void {
        { nanoseconds in
            try Task.checkCancellation()
            self.lock.withLock {
                self._delaysSeconds.append(TimeInterval(nanoseconds) / 1_000_000_000.0)
            }
        }
    }
}

// MARK: - Attribution Tests

final class ASAAttributionTests: XCTestCase {

    private var client: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!
    private var tokenProvider: MockASATokenProvider!
    private var keychainState: RecordingKeychainState!
    private var sleepRecorder: SleepRecorder!

    override func setUp() {
        super.setUp()
        client = MockPaymentClient()
        storage = InMemoryPaymentStorage()
        tokenProvider = MockASATokenProvider()
        keychainState = RecordingKeychainState()
        sleepRecorder = SleepRecorder()
    }

    private func makeManager(
        debugMode: Bool = false,
        useRealSleep: Bool = false
    ) -> AppActorASAManager {
        storage.set("user_123", forKey: AppActorPaymentStorageKey.appUserId)
        let realSleep: @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
        return AppActorASAManager(
            client: client,
            storage: storage,
            tokenProvider: tokenProvider,
            options: makeDefaultOptions(debugMode: debugMode),
            sdkVersion: "1.0.0-test",
            keychain: keychainState.bridge,
            sleep: useRealSleep ? realSleep : sleepRecorder.handler
        )
    }

    // MARK: - Simplified Status Contract (attributed / organic / unresolved)

    func testAttributionSuccessAttributed() async throws {
        let manager = makeManager()
        let result = await manager.performAttributionIfNeeded()

        XCTAssertNotNil(result)
        XCTAssertEqual(result?.attributionStatus, .attributed)
        XCTAssertEqual(result?.campaignId, 100)
        XCTAssertEqual(client.attributionCalls.count, 1)
        XCTAssertTrue(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertFalse(keychainState.firstInstallOnDeviceValue)
        XCTAssertFalse(keychainState.firstInstallOnAccountValue)

        let request = try XCTUnwrap(client.attributionCalls.first)
        let encoded = try JSONEncoder().encode(request)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(jsonObject["asaAttributionResponse"], "Client must not send asaAttributionResponse")
        XCTAssertEqual(jsonObject["firstInstallOnDevice"] as? Bool, true)
        XCTAssertEqual(jsonObject["firstInstallOnAccount"] as? Bool, true)
        XCTAssertNotNil(jsonObject["installDate"] as? String)
    }

    func testAttributionSuccessOrganicMarksCompleted() async {
        client.attributionHandler = { _ in
            makeAttributionResponse(attributionStatus: "organic")
        }
        let manager = makeManager()
        let result = await manager.performAttributionIfNeeded()

        XCTAssertEqual(result?.attributionStatus, .organic)
        XCTAssertTrue(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertEqual(client.attributionCalls.count, 1)
    }

    func testAttributionSuccessUnresolvedDecodesAsUnresolvedAndMarksCompleted() async {
        client.attributionHandler = { _ in
            makeAttributionResponse(attributionStatus: "unresolved")
        }
        let manager = makeManager()
        let result = await manager.performAttributionIfNeeded()

        XCTAssertEqual(result?.attributionStatus, .unresolved, "unresolved must decode as .unresolved, not .error")
        XCTAssertTrue(storage.asaAttributionCompleted, "Backend retry worker handles Apple retries on unresolved")
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertEqual(client.attributionCalls.count, 1)
    }

    func testAttributionSendsKeychainFirstInstallFlagsAndInstallDate() async throws {
        keychainState = RecordingKeychainState(firstInstallOnDevice: false, firstInstallOnAccount: true)
        storage.set("2026-12-01T12:00:00Z", forKey: AppActorPaymentStorageKey.asaInstallDate)
        let manager = makeManager()

        _ = await manager.performAttributionIfNeeded()

        let request = try XCTUnwrap(client.attributionCalls.first)
        XCTAssertEqual(request.firstInstallOnDevice, false)
        XCTAssertEqual(request.firstInstallOnAccount, true)
        XCTAssertEqual(request.installDate, "2026-12-01T12:00:00Z")
        XCTAssertEqual(request.userId, "user_123")
        XCTAssertEqual(request.attributionToken, "mock-attribution-token-1234567890")
    }

    func testDebugAttributionLogsDoNotLeakUserIdOrTokenPrefix() async {
        let capturedLogs = LockedLogCollector()
        AppActorLogger.testSink = { level, message in
            capturedLogs.append(level: level, message: message)
        }
        defer { AppActorLogger.testSink = nil }

        let previousLevel = AppActorLogger.level
        AppActorLogger.level = .debug
        defer { AppActorLogger.level = previousLevel }

        let manager = makeManager(debugMode: true)
        _ = await manager.performAttributionIfNeeded()

        let logText = capturedLogs.snapshot().map(\.message).joined(separator: "\n")
        XCTAssertFalse(logText.contains("user_123"))
        XCTAssertFalse(logText.contains("mock-attribution-token"))
        XCTAssertFalse(logText.contains("mock-attribution-tok"))
    }

    // MARK: - Already Completed

    func testAttributionSkipsWhenAlreadyCompleted() async {
        storage.set("user_123", forKey: AppActorPaymentStorageKey.appUserId)
        storage.setAsaAttributionCompleted(true)

        let manager = AppActorASAManager(
            client: client,
            storage: storage,
            tokenProvider: tokenProvider,
            options: makeDefaultOptions(),
            sdkVersion: "1.0.0",
            keychain: keychainState.bridge,
            sleep: sleepRecorder.handler
        )

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertEqual(client.attributionCalls.count, 0, "Should not call server when already completed")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    // MARK: - Organic (No Token / Simulator)

    func testAttributionOrganicWhenUnavailable() async {
        tokenProvider.tokenResult = .unavailable
        let manager = makeManager()

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertTrue(storage.asaAttributionCompleted, "Should mark completed for organic installs")
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertEqual(client.attributionCalls.count, 0)
    }

    func testLiveTokenProviderReturnsUnavailableImmediatelyOnSimulatorAndNonIOS() async {
        #if targetEnvironment(simulator) || !os(iOS)
        let provider = AppActorASALiveTokenProvider()
        let start = Date()
        let result = await provider.attributionToken()
        let elapsed = Date().timeIntervalSince(start)

        switch result {
        case .unavailable:
            break
        case .token, .error:
            XCTFail("Expected .unavailable on Simulator / non-iOS platforms")
        }
        XCTAssertLessThan(elapsed, 0.5, "Simulator / non-iOS check should return immediately without retries")
        #endif
    }

    // MARK: - Permanent 4xx Error

    func testAttributionPermanent4xxMarksCompleted() async {
        client.attributionHandler = { _ in throw make400Error() }
        let manager = makeManager()

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertTrue(storage.asaAttributionCompleted, "Permanent 4xx should mark completed")
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertEqual(client.attributionCalls.count, 1, "Should not retry on permanent error")
    }

    // MARK: - Transient 503 + Retry-After & 5xx Retries

    func testAttribution503HonorsRetryAfterThenSucceeds() async {
        var callCount = 0
        client.attributionHandler = { _ in
            callCount += 1
            if callCount == 1 {
                throw make503Error(retryAfterSeconds: 25)
            }
            return makeAttributionResponse(attributionStatus: "attributed", campaignId: 42)
        }

        let manager = makeManager()
        let result = await manager.performAttributionIfNeeded()

        XCTAssertEqual(result?.attributionStatus, .attributed)
        XCTAssertEqual(result?.campaignId, 42)
        XCTAssertEqual(callCount, 2)
        XCTAssertTrue(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertEqual(sleepRecorder.delaysSeconds.count, 1)
        XCTAssertEqual(sleepRecorder.delaysSeconds.first ?? 0, 25.0, accuracy: 0.01)
    }

    func testAttributionRetries5xxThenSucceeds() async {
        var callCount = 0
        client.attributionHandler = { _ in
            callCount += 1
            if callCount < 3 {
                throw make500Error()
            }
            return makeAttributionResponse(attributionStatus: "attributed", campaignId: 77)
        }

        let manager = makeManager()
        let result = await manager.performAttributionIfNeeded()

        XCTAssertNotNil(result, "Should succeed after transient failures")
        XCTAssertEqual(callCount, 3, "Should retry twice then succeed")
        XCTAssertTrue(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 1)
        XCTAssertEqual(sleepRecorder.delaysSeconds.count, 2)
    }

    // MARK: - All Retries Exhausted

    func testAttributionDoesNotMarkCompletedOnExhaustion() async {
        client.attributionHandler = { _ in throw make500Error() }
        let manager = makeManager()

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertFalse(storage.asaAttributionCompleted, "Should NOT mark completed when retries exhausted")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
        XCTAssertEqual(client.attributionCalls.count, 3, "Should attempt maxAttributionAttempts times")
    }

    // MARK: - 429 is Transient (not permanent 4xx)

    func testAttribution429IsTransientNotPermanent() async {
        client.attributionHandler = { _ in throw make429Error() }
        let manager = makeManager()

        _ = await manager.performAttributionIfNeeded()
        XCTAssertFalse(storage.asaAttributionCompleted, "429 should NOT mark completed (it's transient)")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
        XCTAssertEqual(client.attributionCalls.count, 3, "429 should be retried")
    }

    // MARK: - Token Error Defers

    func testAttributionDefersOnTokenError() async {
        tokenProvider.tokenResult = .error(NSError(domain: "AdServices", code: -1, userInfo: [NSLocalizedDescriptionKey: "Transient"]))
        let manager = makeManager()

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertFalse(storage.asaAttributionCompleted, "Token error should NOT mark completed — retry on next launch")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
        XCTAssertEqual(client.attributionCalls.count, 0, "Should not call server when token fetch fails")
    }

    // MARK: - Cancellation Handling

    func testAttributionCancellationDuringBackoffStopsWithoutCompleting() async {
        let firstCallDone = expectation(description: "first attempt threw 500")
        client.attributionHandler = { _ in
            firstCallDone.fulfill()
            throw make500Error()
        }
        let manager = makeManager(useRealSleep: true)

        let task = Task {
            await manager.performAttributionIfNeeded()
        }

        await fulfillment(of: [firstCallDone], timeout: 1.0)
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(client.attributionCalls.count, 1, "Cancellation during backoff must stop further attempts")
        XCTAssertFalse(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    func testAttributionCancellationFromClientStopsWithoutRetrying() async {
        client.attributionHandler = { _ in throw URLError(.cancelled) }
        let manager = makeManager()

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertEqual(client.attributionCalls.count, 1)
        XCTAssertFalse(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    func testAttributionCancellationFromTokenProviderStopsCleanly() async {
        tokenProvider.tokenResult = .error(CancellationError())
        let manager = makeManager()

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result)
        XCTAssertEqual(client.attributionCalls.count, 0)
        XCTAssertFalse(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    // MARK: - Concurrent Attribution Re-Entrancy

    func testConcurrentAttributionSkipsSecondCall() async {
        client.attributionHandler = { _ in
            try await Task.sleep(nanoseconds: 200_000_000)
            return makeAttributionResponse(attributionStatus: "attributed")
        }

        let manager = makeManager()

        async let attr1 = manager.performAttributionIfNeeded()
        async let attr2 = manager.performAttributionIfNeeded()
        let results = await (attr1, attr2)

        let nonNilCount = [results.0, results.1].compactMap { $0 }.count
        XCTAssertEqual(nonNilCount, 1, "Re-entrancy guard should prevent second concurrent attribution")
        XCTAssertEqual(client.attributionCalls.count, 1, "Server should only be called once")
    }

    // MARK: - Response Status Validation

    func testAttributionNonOkResponseRetriesThenFails() async {
        client.attributionHandler = { _ in
            makeAttributionResponse(status: "error", attributionStatus: "unknown")
        }

        let manager = makeManager()
        let result = await manager.performAttributionIfNeeded()

        XCTAssertNil(result, "Non-ok status should not succeed")
        XCTAssertEqual(client.attributionCalls.count, 3, "Should retry maxAttributionAttempts times")
        XCTAssertFalse(storage.asaAttributionCompleted, "Should NOT mark completed when all retries fail")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    // MARK: - Missing Confirmed Identity

    func testAttributionDefersWhenConfirmedIdentityMissing() async {
        let manager = AppActorASAManager(
            client: client,
            storage: storage,
            tokenProvider: tokenProvider,
            options: makeDefaultOptions(),
            sdkVersion: "1.0.0",
            keychain: keychainState.bridge,
            sleep: sleepRecorder.handler
        )

        let result = await manager.performAttributionIfNeeded()
        XCTAssertNil(result, "Should defer until a local identity exists")
        XCTAssertNil(storage.currentAppUserId)
        XCTAssertEqual(client.attributionCalls.count, 0)
        XCTAssertFalse(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    // MARK: - Full Backend Wire Contract Decoding

    func testAttributionResultDTODecodesFullBackendWireContract() throws {
        let attributedJSON = """
        {
            "status": "ok",
            "attribution": {
                "attributionStatus": "attributed",
                "resolutionSource": "server_resolved",
                "appleOrgId": 42,
                "campaignId": 1001,
                "campaignName": "Brand Search",
                "adGroupId": 2002,
                "adGroupName": "Exact Match",
                "keywordId": 3003,
                "keywordName": "appactor",
                "creativeSetId": 4004,
                "adId": 5005,
                "conversionType": "download",
                "claimType": "click",
                "region": "US",
                "supplyPlacement": "SEARCH_RESULTS",
                "clickDate": "2026-12-09T10:15:30Z",
                "impressionDate": "2026-12-09T10:15:00Z"
            }
        }
        """

        let decodedAttributed = try JSONDecoder().decode(
            AppActorASAAttributionResponseDTO.self,
            from: Data(attributedJSON.utf8)
        )
        XCTAssertEqual(decodedAttributed.status, "ok")
        let result = AppActorASAAttributionResult(dto: decodedAttributed.attribution)
        XCTAssertEqual(result.attributionStatus, .attributed)
        XCTAssertEqual(result.resolutionSource, "server_resolved")
        XCTAssertEqual(result.appleOrgId, 42)
        XCTAssertEqual(result.campaignId, 1001)
        XCTAssertEqual(result.campaignName, "Brand Search")
        XCTAssertEqual(result.adGroupId, 2002)
        XCTAssertEqual(result.adGroupName, "Exact Match")
        XCTAssertEqual(result.keywordId, 3003)
        XCTAssertEqual(result.keywordName, "appactor")
        XCTAssertEqual(result.creativeSetId, 4004)
        XCTAssertEqual(result.adId, 5005)
        XCTAssertEqual(result.conversionType, "download")
        XCTAssertEqual(result.claimType, "click")
        XCTAssertEqual(result.region, "US")
        XCTAssertEqual(result.supplyPlacement, "SEARCH_RESULTS")
        XCTAssertEqual(result.clickDate, "2026-12-09T10:15:30Z")
        XCTAssertEqual(result.impressionDate, "2026-12-09T10:15:00Z")

        let statuses: [(String, AppActorASAAttributionStatus, String?)] = [
            ("organic", .organic, "server_resolved"),
            ("unresolved", .unresolved, "unresolved_no_usable_fallback"),
            ("error", .error, nil)
        ]
        for (rawStatus, expectedStatus, resolutionSource) in statuses {
            let sourceJSON = resolutionSource.map { "\"resolutionSource\": \"\($0)\"," } ?? ""
            let payload = """
            {
                "status": "ok",
                "attribution": {
                    \(sourceJSON)
                    "attributionStatus": "\(rawStatus)"
                }
            }
            """
            let dto = try JSONDecoder().decode(
                AppActorASAAttributionResponseDTO.self,
                from: Data(payload.utf8)
            )
            let mapped = AppActorASAAttributionResult(dto: dto.attribution)
            XCTAssertEqual(mapped.attributionStatus, expectedStatus)
            XCTAssertEqual(mapped.resolutionSource, resolutionSource)
        }
    }

    // MARK: - Cancellation & Invalidation Races

    func testLiveTokenProviderCancelledBeforeUnavailableReturnsCancellationError() async {
        let provider = AppActorASALiveTokenProvider()
        let readyToFetch = AsyncSignal()
        let enteredTask = expectation(description: "Child task suspended before token fetch")

        let task = Task { () -> AppActorASATokenResult in
            enteredTask.fulfill()
            await readyToFetch.wait()
            return await provider.attributionToken()
        }

        await fulfillment(of: [enteredTask], timeout: 2.0)
        task.cancel()
        await readyToFetch.signal()

        let result = await task.value
        guard case .error(let err) = result else {
            return XCTFail("Cancelled token fetch must return .error(CancellationError()), not .unavailable")
        }
        XCTAssertTrue(err is CancellationError)
    }

    func testAttributionCancelledWhileTokenUnavailableDoesNotPersistCompletionOrInstallDate() async {
        final class CancellingUnavailableTokenProvider: AppActorASATokenProviderProtocol, @unchecked Sendable {
            var onFetchStarted: (@Sendable () -> Void)?
            func attributionToken() async -> AppActorASATokenResult {
                onFetchStarted?()
                try? await Task.sleep(nanoseconds: 50_000_000)
                return .unavailable
            }
        }

        let cancellingProvider = CancellingUnavailableTokenProvider()
        storage.set("user_123", forKey: AppActorPaymentStorageKey.appUserId)
        let manager = AppActorASAManager(
            client: client,
            storage: storage,
            tokenProvider: cancellingProvider,
            options: makeDefaultOptions(),
            sdkVersion: "1.0.0-test",
            keychain: keychainState.bridge,
            sleep: sleepRecorder.handler
        )

        var task: Task<AppActorASAAttributionResult?, Never>!
        let started = expectation(description: "Token fetch entered")
        cancellingProvider.onFetchStarted = { started.fulfill() }

        task = Task {
            await manager.performAttributionIfNeeded()
        }
        await fulfillment(of: [started], timeout: 2.0)
        task.cancel()
        let result = await task.value

        XCTAssertNil(result)
        XCTAssertFalse(storage.asaAttributionCompleted, "Cancelled fetch returning .unavailable must not persist completion")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.asaInstallDate))
    }

    func testAttributionInvalidatedDuringBackoffExitsWithoutPostingNextAttempt() async {
        client.attributionHandler = { _ in throw make500Error() }
        final class ManagerBox: @unchecked Sendable {
            private let lock = NSLock()
            private var manager: AppActorASAManager?
            func set(_ manager: AppActorASAManager) { lock.withLock { self.manager = manager } }
            func get() -> AppActorASAManager? { lock.withLock { manager } }
        }
        let managerHolder = ManagerBox()
        let enteredBackoff = expectation(description: "Entered backoff sleep")

        storage.set("user_123", forKey: AppActorPaymentStorageKey.appUserId)
        let manager = AppActorASAManager(
            client: client,
            storage: storage,
            tokenProvider: tokenProvider,
            options: makeDefaultOptions(),
            sdkVersion: "1.0.0-test",
            keychain: keychainState.bridge,
            sleep: { _ in
                enteredBackoff.fulfill()
                await managerHolder.get()?.invalidate()
            }
        )
        managerHolder.set(manager)

        let result = await manager.performAttributionIfNeeded()
        await fulfillment(of: [enteredBackoff], timeout: 2.0)

        XCTAssertNil(result)
        XCTAssertEqual(client.attributionCalls.count, 1, "Invalidation during backoff must stop before attempt 2")
        XCTAssertFalse(storage.asaAttributionCompleted)
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    func testAttributionInvalidatedDuringPostSuccessDoesNotPersistCompletion() async {
        let postSuspended = expectation(description: "POST suspended in flight")
        let allowPostReturn = AsyncSignal()

        client.attributionHandler = { _ in
            postSuspended.fulfill()
            await allowPostReturn.wait()
            return makeAttributionResponse(attributionStatus: "attributed", campaignId: 777)
        }

        let manager = makeManager()
        let task = Task {
            await manager.performAttributionIfNeeded()
        }

        await fulfillment(of: [postSuspended], timeout: 2.0)
        await manager.invalidate()
        await allowPostReturn.signal()

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertFalse(storage.asaAttributionCompleted, "Invalidated manager must not persist completion after 200 ok")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }

    func testAttributionInvalidatedDuringPostPermanent400DoesNotPersistCompletion() async {
        let postSuspended = expectation(description: "POST suspended before 400")
        let allowPostReturn = AsyncSignal()

        client.attributionHandler = { _ in
            postSuspended.fulfill()
            await allowPostReturn.wait()
            throw make400Error()
        }

        let manager = makeManager()
        let task = Task {
            await manager.performAttributionIfNeeded()
        }

        await fulfillment(of: [postSuspended], timeout: 2.0)
        await manager.invalidate()
        await allowPostReturn.signal()

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertFalse(storage.asaAttributionCompleted, "Invalidated manager must not persist completion after 400")
        XCTAssertEqual(keychainState.markCompletedCount, 0)
    }
}

// MARK: - Diagnostics Tests

final class ASADiagnosticsTests: XCTestCase {

    func testDiagnosticsSnapshot() async {
        let storage = InMemoryPaymentStorage()
        storage.set("user_1", forKey: AppActorPaymentStorageKey.appUserId)
        storage.setAsaAttributionCompleted(true)

        let manager = AppActorASAManager(
            client: MockPaymentClient(),
            storage: storage,
            tokenProvider: MockASATokenProvider(),
            options: AppActorASAOptions(debugMode: true),
            sdkVersion: "1.0.0"
        )

        let diag = await manager.diagnostics()

        XCTAssertTrue(diag.attributionCompleted)
        XCTAssertEqual(diag.pendingPurchaseEventCount, 0)
        XCTAssertTrue(diag.debugMode)
    }

    func testDiagnosticsEmptyState() async {
        let manager = AppActorASAManager(
            client: MockPaymentClient(),
            storage: InMemoryPaymentStorage(),
            tokenProvider: MockASATokenProvider(),
            options: AppActorASAOptions(debugMode: false),
            sdkVersion: "1.0.0"
        )

        let diag = await manager.diagnostics()

        XCTAssertFalse(diag.attributionCompleted)
        XCTAssertEqual(diag.pendingPurchaseEventCount, 0)
        XCTAssertFalse(diag.debugMode)
    }

    func testKeychainFirstInstallAccessorsReturnBooleans() {
        _ = AppActor.shared.asaFirstInstallOnDevice
        _ = AppActor.shared.asaFirstInstallOnAccount
    }
}
