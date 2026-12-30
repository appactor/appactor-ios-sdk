import XCTest
@testable import AppActor
@testable import AppActorPlugin

private final class IdentityTokenEventRecorder: NSObject, AppActorPluginDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(name: String, json: String)] = []
    private var waiters: [(String, CheckedContinuation<(name: String, json: String), Never>)] = []
    var onEvent: ((String, String) -> Void)?

    func appActorPlugin(
        _ plugin: AppActorPlugin,
        didReceiveEvent eventName: String,
        withJson jsonString: String
    ) {
        let event = (name: eventName, json: jsonString)
        let matched = lock.withLock { () -> [CheckedContinuation<(name: String, json: String), Never>] in
            var matching: [CheckedContinuation<(name: String, json: String), Never>] = []
            var remaining: [(String, CheckedContinuation<(name: String, json: String), Never>)] = []
            for waiter in waiters {
                if waiter.0 == eventName {
                    matching.append(waiter.1)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
            if matching.isEmpty {
                storage.append(event)
            }
            return matching
        }
        onEvent?(eventName, jsonString)
        for continuation in matched {
            continuation.resume(returning: event)
        }
    }

    func nextEvent(named eventName: String) async -> (name: String, json: String) {
        await withCheckedContinuation { continuation in
            let existing = lock.withLock { () -> (name: String, json: String)? in
                if let index = storage.firstIndex(where: { $0.name == eventName }) {
                    return storage.remove(at: index)
                }
                waiters.append((eventName, continuation))
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
            }
        }
    }
}

private final class IdentityTokenTestStorage: AppActorPaymentStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func string(forKey key: String) -> String? {
        lock.withLock { values[key] }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock {
            if let value {
                values[key] = value
            } else {
                values.removeValue(forKey: key)
            }
        }
    }

    func remove(forKey key: String) {
        lock.withLock {
            _ = values.removeValue(forKey: key)
        }
    }
}

private struct IdentityTokenTestClient: AppActorPaymentClientProtocol {
    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult { fatalError("unused") }
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult { fatalError("unused") }
    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult { fatalError("unused") }
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult { fatalError("unused") }
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse { fatalError("unused") }
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult { fatalError("unused") }
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse { fatalError("unused") }
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult { fatalError("unused") }
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult { fatalError("unused") }
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO { fatalError("unused") }
}

@MainActor
final class PluginIdentityTokenTests: XCTestCase {

    private var recorder: IdentityTokenEventRecorder!

    override func setUp() async throws {
        try await super.setUp()
        recorder = IdentityTokenEventRecorder()
        AppActorPlugin.shared.delegate = recorder
        PluginIdentityTokenBridge.shared.setTimeoutForTesting(PluginIdentityTokenBridge.defaultTimeout)
        PluginIdentityTokenBridge.shared.setEnabled(false)
    }

    override func tearDown() async throws {
        AppActorPlugin.shared.stopEventListening()
        PluginIdentityTokenBridge.shared.setEnabled(false)
        PluginIdentityTokenBridge.shared.setTimeoutForTesting(PluginIdentityTokenBridge.defaultTimeout)
        AppActorPlugin.shared.delegate = nil
        recorder = nil
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    func testMethodsAreRegisteredAndRejectInvalidParams() async throws {
        let methods = Set(AppActorPlugin.shared.registeredMethods)
        XCTAssertTrue(methods.contains("set_identity_token_provider_enabled"))
        XCTAssertTrue(methods.contains("complete_identity_token_request"))
        XCTAssertTrue(methods.contains("log_in_with_identity_token"))

        let invalidEnableCases = [
            #"{}"#,
            #"{"enabled":"true"}"#,
            #"{"enabled":null}"#,
        ]
        for json in invalidEnableCases {
            let response = await AppActorPlugin.shared.execute(
                method: "set_identity_token_provider_enabled",
                withJson: json
            )
            let error = try XCTUnwrap(parseEnvelope(response)["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, 1002, "Expected 1002 for \(json)")
        }

        let invalidCompleteCases = [
            #"{}"#,
            #"{"call_id":""}"#,
            #"{"call_id":"   "}"#,
            #"{"call_id":123}"#,
            #"{"call_id":"abc","token":42}"#,
        ]
        for json in invalidCompleteCases {
            let response = await AppActorPlugin.shared.execute(
                method: "complete_identity_token_request",
                withJson: json
            )
            let error = try XCTUnwrap(parseEnvelope(response)["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, 1002, "Expected 1002 for \(json)")
        }
    }

    func testRoundTripEmitsEventTrimsTokenAndRejectsDuplicateCompletion() async throws {
        let enableJSON = await AppActorPlugin.shared.execute(
            method: "set_identity_token_provider_enabled",
            withJson: #"{"enabled":true}"#
        )
        XCTAssertEqual(try parseEnvelope(enableJSON)["success"] as? Bool, true)

        let provider = try XCTUnwrap(AppActor.shared.paymentContext.identityTokenProvider)

        // First round-trip: force_refresh = true, padded token trimmed on resolve.
        let tokenTask = Task { try await provider(true) }
        let event = await recorder.nextEvent(named: "identity_token_requested")
        let payload = try parseEnvelope(event.json)
        let callId = try XCTUnwrap(payload["call_id"] as? String)
        XCTAssertEqual(callId, callId.lowercased())
        XCTAssertNotNil(UUID(uuidString: callId))
        XCTAssertEqual(payload["force_refresh"] as? Bool, true)

        let completeJSON = await AppActorPlugin.shared.execute(
            method: "complete_identity_token_request",
            withJson: #"{"call_id":"\#(callId)","token":"  jwt.token.value  ","error":null}"#
        )
        let completeSuccess = try XCTUnwrap(parseEnvelope(completeJSON)["success"] as? [String: Any])
        XCTAssertEqual(completeSuccess["completed"] as? Bool, true)

        let resolved = try await tokenTask.value
        XCTAssertEqual(resolved, "jwt.token.value")

        // Duplicate completion returns completed: false.
        let dupJSON = await AppActorPlugin.shared.execute(
            method: "complete_identity_token_request",
            withJson: #"{"call_id":"\#(callId)","token":"other"}"#
        )
        let dupSuccess = try XCTUnwrap(parseEnvelope(dupJSON)["success"] as? [String: Any])
        XCTAssertEqual(dupSuccess["completed"] as? Bool, false)

        // Unknown call_id returns completed: false.
        let unknownJSON = await AppActorPlugin.shared.execute(
            method: "complete_identity_token_request",
            withJson: #"{"call_id":"00000000-0000-0000-0000-000000000000","token":"other"}"#
        )
        let unknownSuccess = try XCTUnwrap(parseEnvelope(unknownJSON)["success"] as? [String: Any])
        XCTAssertEqual(unknownSuccess["completed"] as? Bool, false)

        // Second round-trip: force_refresh = false, blank token resolves nil.
        let nilTokenTask = Task { try await provider(false) }
        let nilEvent = await recorder.nextEvent(named: "identity_token_requested")
        let nilPayload = try parseEnvelope(nilEvent.json)
        let nilCallId = try XCTUnwrap(nilPayload["call_id"] as? String)
        XCTAssertEqual(nilPayload["force_refresh"] as? Bool, false)

        let nilCompleteJSON = await AppActorPlugin.shared.execute(
            method: "complete_identity_token_request",
            withJson: #"{"call_id":"\#(nilCallId)","token":"   "}"#
        )
        let nilCompleteSuccess = try XCTUnwrap(parseEnvelope(nilCompleteJSON)["success"] as? [String: Any])
        XCTAssertEqual(nilCompleteSuccess["completed"] as? Bool, true)

        let nilResolved = try await nilTokenTask.value
        XCTAssertNil(nilResolved)
        XCTAssertEqual(PluginIdentityTokenBridge.shared.pendingCount, 0)
    }

    func testCompleteWithErrorDisableAndStopEventListeningCancelPendingCalls() async throws {
        _ = await AppActorPlugin.shared.execute(
            method: "set_identity_token_provider_enabled",
            withJson: #"{"enabled":true}"#
        )
        let provider = try XCTUnwrap(AppActor.shared.paymentContext.identityTokenProvider)

        // Error completion rejects cleanly.
        let errorTask = Task { try await provider(false) }
        let errorEvent = await recorder.nextEvent(named: "identity_token_requested")
        let errorCallId = try XCTUnwrap(parseEnvelope(errorEvent.json)["call_id"] as? String)
        let errorCompleteJSON = await AppActorPlugin.shared.execute(
            method: "complete_identity_token_request",
            withJson: #"{"call_id":"\#(errorCallId)","token":null,"error":"auth unavailable"}"#
        )
        let errorCompleteSuccess = try XCTUnwrap(parseEnvelope(errorCompleteJSON)["success"] as? [String: Any])
        XCTAssertEqual(errorCompleteSuccess["completed"] as? Bool, true)
        do {
            _ = try await errorTask.value
            XCTFail("Expected provider error")
        } catch let error as PluginIdentityTokenBridgeError {
            XCTAssertEqual(error, .providerError("auth unavailable"))
        }

        // Disabling cancels pending call and clears provider.
        let disableTask = Task { try await provider(false) }
        _ = await recorder.nextEvent(named: "identity_token_requested")
        let disableJSON = await AppActorPlugin.shared.execute(
            method: "set_identity_token_provider_enabled",
            withJson: #"{"enabled":false}"#
        )
        XCTAssertEqual(try parseEnvelope(disableJSON)["success"] as? Bool, true)
        XCTAssertNil(AppActor.shared.paymentContext.identityTokenProvider)
        do {
            _ = try await disableTask.value
            XCTFail("Expected cancellation on disable")
        } catch let error as PluginIdentityTokenBridgeError {
            XCTAssertEqual(error, .cancelled)
        }

        // stopEventListening() also cancels pending call and clears provider.
        _ = await AppActorPlugin.shared.execute(
            method: "set_identity_token_provider_enabled",
            withJson: #"{"enabled":true}"#
        )
        let reenabledProvider = try XCTUnwrap(AppActor.shared.paymentContext.identityTokenProvider)
        let stopTask = Task { try await reenabledProvider(true) }
        _ = await recorder.nextEvent(named: "identity_token_requested")
        AppActorPlugin.shared.stopEventListening()
        XCTAssertNil(AppActor.shared.paymentContext.identityTokenProvider)
        do {
            _ = try await stopTask.value
            XCTFail("Expected cancellation on stopEventListening")
        } catch let error as PluginIdentityTokenBridgeError {
            XCTAssertEqual(error, .cancelled)
        }

        // reset() also cancels pending call and clears provider.
        _ = await AppActorPlugin.shared.execute(
            method: "set_identity_token_provider_enabled",
            withJson: #"{"enabled":true}"#
        )
        let resetProvider = try XCTUnwrap(AppActor.shared.paymentContext.identityTokenProvider)
        let resetTask = Task { try await resetProvider(false) }
        _ = await recorder.nextEvent(named: "identity_token_requested")
        let resetJSON = await AppActorPlugin.shared.execute(method: "reset", withJson: #"{}"#)
        XCTAssertEqual(try parseEnvelope(resetJSON)["success"] as? Bool, true)
        XCTAssertNil(AppActor.shared.paymentContext.identityTokenProvider)
        do {
            _ = try await resetTask.value
            XCTFail("Expected cancellation on reset")
        } catch let error as PluginIdentityTokenBridgeError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertEqual(PluginIdentityTokenBridge.shared.pendingCount, 0)
    }

    func testTimeoutMissingDelegateAndTaskCancellation() async throws {
        PluginIdentityTokenBridge.shared.setTimeoutForTesting(.milliseconds(50))
        _ = await AppActorPlugin.shared.execute(
            method: "set_identity_token_provider_enabled",
            withJson: #"{"enabled":true}"#
        )
        let provider = try XCTUnwrap(AppActor.shared.paymentContext.identityTokenProvider)

        // Timeout throws instead of returning nil, and late completion returns false.
        let timeoutTask = Task { try await provider(false) }
        let timedOutEvent = await recorder.nextEvent(named: "identity_token_requested")
        let timedOutCallId = try XCTUnwrap(parseEnvelope(timedOutEvent.json)["call_id"] as? String)
        do {
            _ = try await timeoutTask.value
            XCTFail("Expected timeout error")
        } catch let error as PluginIdentityTokenBridgeError {
            XCTAssertEqual(error, .timedOut)
        }
        let lateJSON = await AppActorPlugin.shared.execute(
            method: "complete_identity_token_request",
            withJson: #"{"call_id":"\#(timedOutCallId)","token":"late.jwt"}"#
        )
        let lateSuccess = try XCTUnwrap(parseEnvelope(lateJSON)["success"] as? [String: Any])
        XCTAssertEqual(lateSuccess["completed"] as? Bool, false)

        // Task cancellation removes the pending entry cleanly.
        PluginIdentityTokenBridge.shared.setTimeoutForTesting(.seconds(15))
        let cancelledTask = Task { try await provider(false) }
        _ = await recorder.nextEvent(named: "identity_token_requested")
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(PluginIdentityTokenBridge.shared.pendingCount, 0)

        // Missing delegate fails immediately without waiting for timeout.
        AppActorPlugin.shared.delegate = nil
        let start = ContinuousClock.now
        do {
            _ = try await provider(false)
            XCTFail("Expected noListener error")
        } catch let error as PluginIdentityTokenBridgeError {
            XCTAssertEqual(error, .noListener)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }

    func testLogInWithIdentityTokenReturnsExpectedErrorEnvelopes() async throws {
        // Not configured -> 2001.
        let unconfiguredJSON = await AppActorPlugin.shared.execute(
            method: "log_in_with_identity_token",
            withJson: #"{}"#
        )
        let unconfiguredError = try XCTUnwrap(parseEnvelope(unconfiguredJSON)["error"] as? [String: Any])
        XCTAssertEqual(unconfiguredError["code"] as? Int, 2001)

        // Configured without provider -> 2003 validation error.
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_plugin_jwt")
        AppActor.shared.configureForTesting(
            config: config,
            client: IdentityTokenTestClient(),
            storage: IdentityTokenTestStorage()
        )
        let noProviderJSON = await AppActorPlugin.shared.execute(
            method: "log_in_with_identity_token",
            withJson: #"{}"#
        )
        let noProviderError = try XCTUnwrap(parseEnvelope(noProviderJSON)["error"] as? [String: Any])
        XCTAssertEqual(noProviderError["code"] as? Int, 2003)
    }

    private func parseEnvelope(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
