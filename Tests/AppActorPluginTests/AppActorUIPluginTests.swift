import Foundation
import XCTest
@testable import AppActorPlugin
@testable import AppActorUI
import AppActor

private final class EventRecorder: NSObject, AppActorUIPluginDelegate, @unchecked Sendable {
    struct RecordedEvent: Sendable {
        let name: String
        let json: String
    }

    private let lock = NSLock()
    private var storage: [RecordedEvent] = []
    private var waiters: [(String, CheckedContinuation<RecordedEvent, Never>)] = []

    func appActorUIPlugin(
        _ plugin: AppActorUIPlugin,
        didReceiveEvent eventName: String,
        withJson jsonString: String
    ) {
        let event = RecordedEvent(name: eventName, json: jsonString)
        let matching = lock.withLock { () -> [CheckedContinuation<RecordedEvent, Never>] in
            var remaining: [(String, CheckedContinuation<RecordedEvent, Never>)] = []
            var matched: [CheckedContinuation<RecordedEvent, Never>] = []
            for waiter in waiters {
                if waiter.0 == eventName {
                    matched.append(waiter.1)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
            if matched.isEmpty {
                storage.append(event)
            }
            return matched
        }
        for continuation in matching {
            continuation.resume(returning: event)
        }
    }

    func nextEvent(named eventName: String) async -> RecordedEvent {
        await withCheckedContinuation { continuation in
            let existing = lock.withLock { () -> RecordedEvent? in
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

    func drain() -> [RecordedEvent] {
        lock.withLock {
            let current = storage
            storage.removeAll()
            return current
        }
    }
}

@MainActor
final class AppActorUIPluginTests: XCTestCase {

    private var recorder: EventRecorder!

    override func setUp() async throws {
        try await super.setUp()
        recorder = EventRecorder()
        AppActorUIPlugin.shared.delegate = recorder
        AppActorUIPlugin.shared.internalRouter.resetForTesting()
    }

    override func tearDown() async throws {
        AppActorUIPlugin.shared.internalRouter.resetForTesting()
        AppActorUIPlugin.shared.delegate = nil
        recorder = nil
        try await super.tearDown()
    }

    private func decodeObject(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func bridgeContractURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("contract/bridge.json")
    }

    func testContractJSONParityWithBridge() async throws {
        let data = try Data(contentsOf: bridgeContractURL())
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let contractVersion = try XCTUnwrap(root["contract_version"] as? Int)
        let uiBridge = try XCTUnwrap(root["ui_bridge"] as? [String: Any])
        let methods = try XCTUnwrap(uiBridge["methods"] as? [String])
        let capabilities = try XCTUnwrap(uiBridge["capabilities"] as? [String])
        let events = try XCTUnwrap(uiBridge["events"] as? [String])
        let errorCodes = try XCTUnwrap(uiBridge["error_codes"] as? [String: Int])
        let semantics = try XCTUnwrap(uiBridge["semantics"] as? [String: Any])

        XCTAssertEqual(contractVersion, UIPluginContract.contractVersion)
        XCTAssertEqual(methods, UIPluginContract.methods)
        XCTAssertEqual(capabilities, UIPluginContract.capabilities)
        XCTAssertEqual(events, UIPluginContract.events)
        XCTAssertEqual(errorCodes, UIPluginContract.errorCodes)
        XCTAssertEqual(semantics["check_ui_capabilities_returns_supported_flag"] as? Bool, true)
        XCTAssertEqual(semantics["required_capabilities_error_code"] as? Int, 3007)
        XCTAssertEqual(semantics["action_id_optional_on_complete"] as? Bool, true)
        XCTAssertEqual(semantics["timeout_ms_range"] as? [Int], [1, 3_600_000])
        XCTAssertEqual(semantics["animated_hint"] as? String, "honored_on_ios_optional_on_android")
        XCTAssertEqual(semantics["restore_cancelled_platforms"] as? [String], ["ios"])

        let rawInfo = await AppActorUIPlugin.shared.execute(method: "get_ui_bridge_info", withJson: "{}")
        let info = try XCTUnwrap(try decodeObject(rawInfo)["success"] as? [String: Any])
        XCTAssertEqual(info["contract_version"] as? Int, contractVersion)
        XCTAssertEqual(info["sdk_version"] as? String, AppActor.sdkVersion)
        XCTAssertEqual(info["platform"] as? String, "ios")
        XCTAssertEqual(info["capabilities"] as? [String], capabilities)
    }

    func testCapabilitiesCheckAndRequiredCapabilitiesError() async throws {
        let supportedRaw = await AppActorUIPlugin.shared.execute(
            method: "check_ui_capabilities",
            withJson: #"{"required":["modal_presentation","screen_events"]}"#
        )
        let supported = try XCTUnwrap(try decodeObject(supportedRaw)["success"] as? [String: Any])
        XCTAssertEqual(supported["supported"] as? Bool, true)
        XCTAssertEqual(supported["missing"] as? [String], [])

        let missingRaw = await AppActorUIPlugin.shared.execute(
            method: "check_ui_capabilities",
            withJson: #"{"required":["modal_presentation","missing_cap_a","missing_cap_b"]}"#
        )
        let missing = try XCTUnwrap(try decodeObject(missingRaw)["success"] as? [String: Any])
        XCTAssertEqual(missing["supported"] as? Bool, false)
        XCTAssertEqual(missing["missing"] as? [String], ["missing_cap_a", "missing_cap_b"])

        let gatedRaw = await AppActorUIPlugin.shared.execute(
            method: "get_ui_bridge_info",
            withJson: #"{"required_capabilities":["modal_presentation","unsupported_widget"]}"#
        )
        let err = try XCTUnwrap(try decodeObject(gatedRaw)["error"] as? [String: Any])
        XCTAssertEqual(err["code"] as? Int, 3007)
        XCTAssertTrue((err["detail"] as? String)?.contains("unsupported_widget") == true)
    }

    func testUnknownMethodAndConfigureValidation() async throws {
        let unknownRaw = await AppActorUIPlugin.shared.execute(method: "nonexistent_ui_method", withJson: "{}")
        let unknownErr = try XCTUnwrap(try decodeObject(unknownRaw)["error"] as? [String: Any])
        XCTAssertEqual(unknownErr["code"] as? Int, 1003)

        let badBase64Raw = await AppActorUIPlugin.shared.execute(
            method: "configure_ui",
            withJson: #"{"environment":"sandbox","fallback_screens":{"paywall_main":"!!!not-base64!!!"}}"#
        )
        let badBase64Err = try XCTUnwrap(try decodeObject(badBase64Raw)["error"] as? [String: Any])
        XCTAssertEqual(badBase64Err["code"] as? Int, 1002)

        let badEnvRaw = await AppActorUIPlugin.shared.execute(
            method: "configure_ui",
            withJson: #"{"environment":"staging"}"#
        )
        let badEnvErr = try XCTUnwrap(try decodeObject(badEnvRaw)["error"] as? [String: Any])
        XCTAssertEqual(badEnvErr["code"] as? Int, 1002)

        let validBase64 = Data("pack-bytes".utf8).base64EncodedString()
        let okRaw = await AppActorUIPlugin.shared.execute(
            method: "configure_ui",
            withJson: "{\"environment\":\"sandbox\",\"app_id\":\"app_test\",\"fallback_screens\":{\"paywall_main\":\"\(validBase64)\"}}"
        )
        XCTAssertEqual(try decodeObject(okRaw)["success"] as? Bool, true)
    }

    func testCustomActionSingleCompletionDuplicateAndLateReplyIsolation() async throws {
        let registerRaw = await AppActorUIPlugin.shared.execute(
            method: "register_screen_action",
            withJson: #"{"name":"host.sync"}"#
        )
        XCTAssertEqual(try decodeObject(registerRaw)["success"] as? Bool, true)

        let handler = try XCTUnwrap(AppActorUI.shared.actionRegistry.customActionHandler(named: "host.sync"))
        let context = ScreenActionContext(
            name: "host.sync",
            screenId: "scr_1",
            params: ["user_tier": .string("pro"), "count": .number(2), "beta": .bool(true)]
        )

        // First call: mismatched action_id rejected without consuming slot; valid reply wins; duplicate rejected.
        let firstTask = Task { await handler(context) }
        let firstEvent = await recorder.nextEvent(named: "screen_action_requested")
        let firstPayload = try decodeObject(firstEvent.json)
        let firstCallId = try XCTUnwrap(firstPayload["call_id"] as? String)
        let firstActionId = try XCTUnwrap(firstPayload["action_id"] as? String)
        XCTAssertEqual(firstPayload["name"] as? String, "host.sync")
        XCTAssertEqual(firstPayload["screen_id"] as? String, "scr_1")
        let params = try XCTUnwrap(firstPayload["params"] as? [String: Any])
        XCTAssertEqual(params["user_tier"] as? String, "pro")
        XCTAssertEqual(params["count"] as? Double, 2)
        XCTAssertEqual(params["beta"] as? Bool, true)
        XCTAssertNotNil(firstPayload["payload"] as? String)

        let mismatchedRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(firstCallId)\",\"action_id\":\"wrong\",\"status\":\"completed\",\"value\":\"nope\"}"
        )
        XCTAssertEqual((try decodeObject(mismatchedRaw)["success"] as? [String: Any])?["accepted"] as? Bool, false)

        let firstCompleteRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(firstCallId)\",\"action_id\":\"\(firstActionId)\",\"status\":\"completed\",\"value\":\"ok\"}"
        )
        XCTAssertEqual((try decodeObject(firstCompleteRaw)["success"] as? [String: Any])?["accepted"] as? Bool, true)
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult, .completed(value: "ok"))

        let dupRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(firstCallId)\",\"action_id\":\"\(firstActionId)\",\"status\":\"completed\",\"value\":\"dup\"}"
        )
        XCTAssertEqual((try decodeObject(dupRaw)["success"] as? [String: Any])?["accepted"] as? Bool, false)

        // Cancelled call removes slot; late reply returns accepted: false and never touches the subsequent call.
        let cancelledTask = Task { await handler(context) }
        let cancelledEvent = await recorder.nextEvent(named: "screen_action_requested")
        let cancelledPayload = try decodeObject(cancelledEvent.json)
        let cancelledCallId = try XCTUnwrap(cancelledPayload["call_id"] as? String)
        let cancelledActionId = try XCTUnwrap(cancelledPayload["action_id"] as? String)
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        XCTAssertEqual(cancelledResult, .unavailable)
        XCTAssertEqual(AppActorUIPlugin.shared.internalRouter.pendingActions.pendingCount, 0)

        let nextTask = Task { await handler(context) }
        let nextEvent = await recorder.nextEvent(named: "screen_action_requested")
        let nextPayload = try decodeObject(nextEvent.json)
        let nextCallId = try XCTUnwrap(nextPayload["call_id"] as? String)
        let nextActionId = try XCTUnwrap(nextPayload["action_id"] as? String)

        let lateRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(cancelledCallId)\",\"action_id\":\"\(cancelledActionId)\",\"status\":\"completed\",\"value\":\"stale\"}"
        )
        XCTAssertEqual((try decodeObject(lateRaw)["success"] as? [String: Any])?["accepted"] as? Bool, false)

        let nextCompleteRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(nextCallId)\",\"action_id\":\"\(nextActionId)\",\"status\":\"failed\",\"message\":\"boom\"}"
        )
        XCTAssertEqual((try decodeObject(nextCompleteRaw)["success"] as? [String: Any])?["accepted"] as? Bool, true)
        let nextResult = await nextTask.value
        XCTAssertEqual(nextResult, .failed(message: "boom"))
    }

    func testPermissionCompatNoOpsAndURLOpenerSingleCompletionAndDisableCancellation() async throws {
        let permEnableRaw = await AppActorUIPlugin.shared.execute(
            method: "set_permission_handler_enabled",
            withJson: #"{"enabled":true}"#
        )
        XCTAssertEqual(try decodeObject(permEnableRaw)["success"] as? Bool, true)
        let permCompleteRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_permission_request",
            withJson: #"{"call_id":"call_compat","status":"granted"}"#
        )
        XCTAssertEqual((try decodeObject(permCompleteRaw)["success"] as? [String: Any])?["accepted"] as? Bool, false)
        let permInvalidRaw = await AppActorUIPlugin.shared.execute(
            method: "complete_permission_request",
            withJson: #"{"call_id":"call_compat","status":"bogus"}"#
        )
        XCTAssertEqual((try decodeObject(permInvalidRaw)["error"] as? [String: Any])?["code"] as? Int, 1002)
        let permDisableRaw = await AppActorUIPlugin.shared.execute(
            method: "set_permission_handler_enabled",
            withJson: #"{"enabled":false}"#
        )
        XCTAssertEqual(try decodeObject(permDisableRaw)["success"] as? Bool, true)

        _ = await AppActorUIPlugin.shared.execute(
            method: "set_url_opener_enabled",
            withJson: #"{"enabled":true}"#
        )
        let deepLink = try XCTUnwrap(URL(string: "myapp://upgrade"))
        let urlTask = Task { await AppActorUI.shared.actionRegistry.openExternalURL(deepLink, isDeepLink: true) }
        let urlEvent = await recorder.nextEvent(named: "screen_url_open_requested")
        let urlPayload = try decodeObject(urlEvent.json)
        let urlCallId = try XCTUnwrap(urlPayload["call_id"] as? String)
        XCTAssertEqual(urlPayload["url"] as? String, "myapp://upgrade")
        XCTAssertEqual(urlPayload["is_deep_link"] as? Bool, true)
        XCTAssertTrue(urlPayload["screen_id"] is NSNull)

        let urlAccept = await AppActorUIPlugin.shared.execute(
            method: "complete_url_open",
            withJson: "{\"call_id\":\"\(urlCallId)\",\"opened\":true}"
        )
        XCTAssertEqual((try decodeObject(urlAccept)["success"] as? [String: Any])?["accepted"] as? Bool, true)
        let urlDup = await AppActorUIPlugin.shared.execute(
            method: "complete_url_open",
            withJson: "{\"call_id\":\"\(urlCallId)\",\"opened\":false}"
        )
        XCTAssertEqual((try decodeObject(urlDup)["success"] as? [String: Any])?["accepted"] as? Bool, false)
        let urlOpened = await urlTask.value
        XCTAssertTrue(urlOpened)

        let cancelledURLTask = Task {
            await AppActorUI.shared.actionRegistry.openExternalURL(URL(string: "https://example.com")!, isDeepLink: false)
        }
        let webEvent = await recorder.nextEvent(named: "screen_url_open_requested")
        XCTAssertEqual(try decodeObject(webEvent.json)["is_deep_link"] as? Bool, false)
        _ = await AppActorUIPlugin.shared.execute(
            method: "set_url_opener_enabled",
            withJson: #"{"enabled":false}"#
        )
        let disabledURLOpened = await cancelledURLTask.value
        XCTAssertFalse(disabledURLOpened)
    }

    func testRecoverPresentationBoundedDismissedTracking() async throws {
        let router = AppActorUIPlugin.shared.internalRouter
        router.markDismissed(presentationId: "pres_0")
        let dismissedRaw = await AppActorUIPlugin.shared.execute(
            method: "recover_presentation",
            withJson: #"{"presentation_id":"pres_0"}"#
        )
        let dismissedObj = try XCTUnwrap(try decodeObject(dismissedRaw)["success"] as? [String: Any])
        XCTAssertEqual(dismissedObj["presentation_id"] as? String, "pres_0")
        XCTAssertEqual(dismissedObj["state"] as? String, "dismissed")

        let lostRaw = await AppActorUIPlugin.shared.execute(
            method: "recover_presentation",
            withJson: #"{"presentation_id":"pres_unknown"}"#
        )
        let lostObj = try XCTUnwrap(try decodeObject(lostRaw)["success"] as? [String: Any])
        XCTAssertEqual(lostObj["presentation_id"] as? String, "pres_unknown")
        XCTAssertEqual(lostObj["state"] as? String, "process_lost")

        for idx in 1...UIPluginRouter.maxDismissedIds {
            router.markDismissed(presentationId: "pres_\(idx)")
        }
        let evictedRaw = await AppActorUIPlugin.shared.execute(
            method: "recover_presentation",
            withJson: #"{"presentation_id":"pres_0"}"#
        )
        let evictedObj = try XCTUnwrap(try decodeObject(evictedRaw)["success"] as? [String: Any])
        XCTAssertEqual(evictedObj["presentation_id"] as? String, "pres_0")
        XCTAssertEqual(evictedObj["state"] as? String, "process_lost")
        let newestRaw = await AppActorUIPlugin.shared.execute(
            method: "recover_presentation",
            withJson: "{\"presentation_id\":\"pres_\(UIPluginRouter.maxDismissedIds)\"}"
        )
        let newestObj = try XCTUnwrap(try decodeObject(newestRaw)["success"] as? [String: Any])
        XCTAssertEqual(newestObj["presentation_id"] as? String, "pres_\(UIPluginRouter.maxDismissedIds)")
        XCTAssertEqual(newestObj["state"] as? String, "dismissed")
    }

    func testScreenEventEncodingMatchesContract() throws {
        let events: [ScreenEvent] = [
            .presented,
            .dismissed,
            .purchase(.success(packageKey: "annual", transactionId: "tx_1")),
            .purchase(.queued(packageKey: "annual", transactionId: "tx_2")),
            .purchase(.pending(packageKey: "monthly")),
            .purchase(.cancelled(packageKey: "monthly")),
            .purchase(.failed(packageKey: "annual", message: "declined")),
            .restore(.success(activeEntitlementCount: 2)),
            .restore(.cancelled),
            .restore(.failed(message: "offline")),
            .customActionCompleted(name: "sync", value: "done"),
            .customActionFailed(name: "sync", message: "timeout"),
            .flowRequested(flowId: "flow_2"),
            .offerCodeRedemptionRequested,
            .manageSubscriptionsRequested,
            .customAction(name: "login_tapped", payload: "home"),
            .customAction(name: "skip", payload: nil),
        ]

        let encoded = try events.map { event -> [String: Any] in
            let payload = ScreenEventPayload(presentationId: "pres_1", event: event)
            let json = try XCTUnwrap(UIPluginCoder.encodeJSONString(payload))
            return try decodeObject(json)
        }

        XCTAssertEqual(encoded[0]["type"] as? String, "presented")
        XCTAssertEqual(encoded[1]["type"] as? String, "dismissed")
        XCTAssertEqual(encoded[2]["outcome"] as? String, "success")
        XCTAssertEqual(encoded[2]["package_key"] as? String, "annual")
        XCTAssertEqual(encoded[2]["transaction_id"] as? String, "tx_1")
        XCTAssertEqual(encoded[3]["outcome"] as? String, "queued")
        XCTAssertEqual(encoded[4]["outcome"] as? String, "pending")
        XCTAssertEqual(encoded[5]["outcome"] as? String, "cancelled")
        XCTAssertEqual(encoded[6]["outcome"] as? String, "failed")
        XCTAssertEqual(encoded[6]["message"] as? String, "declined")
        XCTAssertEqual(encoded[7]["type"] as? String, "restore")
        XCTAssertEqual(encoded[7]["active_entitlement_count"] as? Int, 2)
        XCTAssertEqual(encoded[8]["outcome"] as? String, "cancelled")
        XCTAssertEqual(encoded[9]["message"] as? String, "offline")
        XCTAssertEqual(encoded[10]["type"] as? String, "custom_action_completed")
        XCTAssertEqual(encoded[10]["value"] as? String, "done")
        XCTAssertEqual(encoded[11]["type"] as? String, "custom_action_failed")
        XCTAssertEqual(encoded[11]["message"] as? String, "timeout")
        XCTAssertEqual(encoded[12]["type"] as? String, "flow_requested")
        XCTAssertEqual(encoded[12]["flow_id"] as? String, "flow_2")
        XCTAssertEqual(encoded[13]["type"] as? String, "offer_code_redemption_requested")
        XCTAssertEqual(encoded[14]["type"] as? String, "manage_subscriptions_requested")
        XCTAssertEqual(encoded[15]["type"] as? String, "custom_action")
        XCTAssertEqual(encoded[15]["name"] as? String, "login_tapped")
        XCTAssertEqual(encoded[15]["payload"] as? String, "home")
        XCTAssertEqual(encoded[16]["type"] as? String, "custom_action")
        XCTAssertEqual(encoded[16]["name"] as? String, "skip")
        XCTAssertNil(encoded[16]["payload"])

        let expectedPurchaseKeys: Set<String> = [
            "presentation_id", "type", "outcome", "package_key", "product_id",
            "transaction_id", "active_entitlement_keys", "code", "message",
        ]
        for idx in 2...6 {
            XCTAssertEqual(Set(encoded[idx].keys), expectedPurchaseKeys)
            XCTAssertTrue(encoded[idx]["product_id"] is NSNull)
            XCTAssertTrue(encoded[idx]["active_entitlement_keys"] is NSNull)
            XCTAssertTrue(encoded[idx]["code"] is NSNull)
        }
        XCTAssertTrue(encoded[4]["transaction_id"] is NSNull)
        XCTAssertTrue(encoded[4]["message"] is NSNull)

        let expectedRestoreKeys: Set<String> = [
            "presentation_id", "type", "outcome", "active_entitlement_count",
            "active_entitlement_keys", "message",
        ]
        for idx in 7...9 {
            XCTAssertEqual(Set(encoded[idx].keys), expectedRestoreKeys)
            XCTAssertTrue(encoded[idx]["active_entitlement_keys"] is NSNull)
        }
        XCTAssertTrue(encoded[8]["active_entitlement_count"] is NSNull)
        XCTAssertTrue(encoded[8]["message"] is NSNull)
    }

    func testTimeoutBoundsValidation() async throws {
        let invalidTimeouts = ["1e19", "0", "-1", "1500.5", "3600001", "true", "\"5000\""]
        for rawTimeout in invalidTimeouts {
            let raw = await AppActorUIPlugin.shared.execute(
                method: "preload_placement",
                withJson: "{\"placement_key\":\"paywall\",\"timeout_ms\":\(rawTimeout)}"
            )
            let err = try XCTUnwrap(try decodeObject(raw)["error"] as? [String: Any], "timeout=\(rawTimeout)")
            XCTAssertEqual(err["code"] as? Int, 1002, "timeout=\(rawTimeout)")
        }

        let validRaw = await AppActorUIPlugin.shared.execute(
            method: "preload_placement",
            withJson: #"{"placement_key":"paywall","timeout_ms":5000}"#
        )
        let validObj = try decodeObject(validRaw)
        if let err = validObj["error"] as? [String: Any] {
            XCTAssertNotEqual(err["code"] as? Int, 1002)
        }
    }

    func testCustomActionPayloadUnwrappingAndEmptyParams() async throws {
        _ = await AppActorUIPlugin.shared.execute(
            method: "register_screen_action",
            withJson: #"{"name":"host.echo"}"#
        )
        let handler = try XCTUnwrap(AppActorUI.shared.actionRegistry.customActionHandler(named: "host.echo"))

        let plainTask = Task {
            await handler(ScreenActionContext(name: "host.echo", screenId: "s1", params: ["payload": .string("plain")]))
        }
        let plainEvent = try decodeObject(await recorder.nextEvent(named: "screen_action_requested").json)
        XCTAssertEqual(plainEvent["payload"] as? String, "plain")
        XCTAssertEqual((plainEvent["params"] as? [String: Any])?.isEmpty, true)
        _ = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(plainEvent["call_id"] as! String)\",\"status\":\"completed\"}"
        )
        _ = await plainTask.value

        let jsonRawPayload = #"{"tier":"pro","count":3,"enabled":true,"extra":null}"#
        let objTask = Task {
            await handler(ScreenActionContext(name: "host.echo", screenId: "s1", params: ["payload": .string(jsonRawPayload)]))
        }
        let objEvent = try decodeObject(await recorder.nextEvent(named: "screen_action_requested").json)
        XCTAssertEqual(objEvent["payload"] as? String, jsonRawPayload)
        let parsedParams = try XCTUnwrap(objEvent["params"] as? [String: Any])
        XCTAssertEqual(parsedParams["tier"] as? String, "pro")
        XCTAssertEqual(parsedParams["count"] as? Double, 3)
        XCTAssertEqual(parsedParams["enabled"] as? Bool, true)
        XCTAssertTrue(parsedParams["extra"] is NSNull)
        _ = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(objEvent["call_id"] as! String)\",\"status\":\"completed\"}"
        )
        _ = await objTask.value

        let emptyTask = Task {
            await handler(ScreenActionContext(name: "host.echo", screenId: "s1", params: [:]))
        }
        let emptyEvent = try decodeObject(await recorder.nextEvent(named: "screen_action_requested").json)
        XCTAssertEqual((emptyEvent["params"] as? [String: Any])?.isEmpty, true)
        XCTAssertTrue(emptyEvent["payload"] is NSNull)
        _ = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(emptyEvent["call_id"] as! String)\",\"status\":\"completed\"}"
        )
        _ = await emptyTask.value
    }

    func testHttpsDeepLinkFlagPreserved() async throws {
        _ = await AppActorUIPlugin.shared.execute(
            method: "set_url_opener_enabled",
            withJson: #"{"enabled":true}"#
        )
        let httpsDeepLink = try XCTUnwrap(URL(string: "https://app.example.com/offer"))
        let urlTask = Task {
            await AppActorUI.shared.actionRegistry.openExternalURL(httpsDeepLink, isDeepLink: true)
        }
        let payload = try decodeObject(await recorder.nextEvent(named: "screen_url_open_requested").json)
        XCTAssertEqual(payload["is_deep_link"] as? Bool, true)
        XCTAssertTrue(payload["screen_id"] is NSNull)
        _ = await AppActorUIPlugin.shared.execute(
            method: "complete_url_open",
            withJson: "{\"call_id\":\"\(payload["call_id"] as! String)\",\"opened\":true}"
        )
        let opened = await urlTask.value
        XCTAssertTrue(opened)
    }

    func testAttributeDateObjectsAndHomogeneousArrays() async throws {
        let validCases = [
            #"{"placement_key":"pw","attributes":{"d1":{"valueType":"date","value":"2026-12-28T12:00:00.000Z"},"d2":{"value_type":"date","value":"2026-12-28T12:00:00Z"},"tags":["a","b"],"nums":[1,2.5],"flags":[true,false],"empty":[]}}"#,
        ]
        for json in validCases {
            let raw = await AppActorUIPlugin.shared.execute(method: "preload_placement", withJson: json)
            let obj = try decodeObject(raw)
            if let err = obj["error"] as? [String: Any] {
                XCTAssertNotEqual(err["code"] as? Int, 1002, json)
            }
        }

        let invalidCases = [
            #"{"placement_key":"pw","attributes":{"bad":{"valueType":"date","value":"not-a-date"}}}"#,
            #"{"placement_key":"pw","attributes":{"bad":{"valueType":"date","value":"2026-12-28T12:00:00.000Z","extra":1}}}"#,
            #"{"placement_key":"pw","attributes":{"bad":{"valueType":"other","value":"2026-12-28T12:00:00.000Z"}}}"#,
            #"{"placement_key":"pw","attributes":{"bad":[1,"two"]}}"#,
            #"{"placement_key":"pw","attributes":{"bad":[["nested"]]}}"#,
            #"{"placement_key":"pw","attributes":{"bad":[{"valueType":"date","value":"2026-12-28T12:00:00.000Z"}]}}"#,
        ]
        for json in invalidCases {
            let raw = await AppActorUIPlugin.shared.execute(method: "preload_placement", withJson: json)
            let err = try XCTUnwrap(try decodeObject(raw)["error"] as? [String: Any], json)
            XCTAssertEqual(err["code"] as? Int, 1002, json)
        }
    }

    func testStrictBase64BlankIDsAndExactCallIdMatching() async throws {
        let badPad = await AppActorUIPlugin.shared.execute(
            method: "configure_ui",
            withJson: #"{"fallback_screens":{"paywall":"YWJj===="}}"#
        )
        XCTAssertEqual((try decodeObject(badPad)["error"] as? [String: Any])?["code"] as? Int, 1002)

        let validB64 = Data("ok".utf8).base64EncodedString()
        let blankKey = await AppActorUIPlugin.shared.execute(
            method: "configure_ui",
            withJson: "{\"fallback_screens\":{\"   \":\"\(validB64)\"}}"
        )
        XCTAssertEqual((try decodeObject(blankKey)["error"] as? [String: Any])?["code"] as? Int, 1002)

        let blankChecks: [(String, String)] = [
            ("preload_placement", #"{"placement_key":"   "}"#),
            ("present_preview", #"{"token_or_url":"   "}"#),
            ("register_screen_action", #"{"name":"   "}"#),
            ("dismiss_screen", #"{"presentation_id":"   "}"#),
            ("recover_presentation", #"{"presentation_id":"   "}"#),
            ("complete_screen_action", #"{"call_id":"   ","status":"completed"}"#),
            ("complete_screen_action", #"{"call_id":"call_1","action_id":"   ","status":"completed"}"#),
            ("complete_permission_request", #"{"call_id":"   ","status":"granted"}"#),
            ("complete_url_open", #"{"call_id":"   ","opened":true}"#),
        ]
        for (method, payload) in blankChecks {
            let raw = await AppActorUIPlugin.shared.execute(method: method, withJson: payload)
            let err = try XCTUnwrap(try decodeObject(raw)["error"] as? [String: Any], method)
            XCTAssertEqual(err["code"] as? Int, 1002, method)
        }

        _ = await AppActorUIPlugin.shared.execute(method: "register_screen_action", withJson: #"{"name":"host.exact"}"#)
        let handler = try XCTUnwrap(AppActorUI.shared.actionRegistry.customActionHandler(named: "host.exact"))
        let task = Task { await handler(ScreenActionContext(name: "host.exact", screenId: "s1")) }
        let event = try decodeObject(await recorder.nextEvent(named: "screen_action_requested").json)
        let callId = try XCTUnwrap(event["call_id"] as? String)
        let actionId = try XCTUnwrap(event["action_id"] as? String)

        let paddedCall = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\" \(callId)\",\"action_id\":\"\(actionId)\",\"status\":\"completed\"}"
        )
        XCTAssertEqual((try decodeObject(paddedCall)["success"] as? [String: Any])?["accepted"] as? Bool, false)

        let exactCall = await AppActorUIPlugin.shared.execute(
            method: "complete_screen_action",
            withJson: "{\"call_id\":\"\(callId)\",\"action_id\":\"\(actionId)\",\"status\":\"completed\"}"
        )
        XCTAssertEqual((try decodeObject(exactCall)["success"] as? [String: Any])?["accepted"] as? Bool, true)
        _ = await task.value
    }

    func testDetachingDelegateCancelsPendingCalls() async throws {
        _ = await AppActorUIPlugin.shared.execute(method: "register_screen_action", withJson: #"{"name":"host.detach"}"#)
        _ = await AppActorUIPlugin.shared.execute(method: "set_url_opener_enabled", withJson: #"{"enabled":true}"#)

        let actionHandler = try XCTUnwrap(AppActorUI.shared.actionRegistry.customActionHandler(named: "host.detach"))
        let url = try XCTUnwrap(URL(string: "https://example.com/detach"))

        let actionTask = Task { await actionHandler(ScreenActionContext(name: "host.detach", screenId: "s1")) }
        let urlTask = Task { await AppActorUI.shared.actionRegistry.openExternalURL(url, isDeepLink: false) }

        _ = await recorder.nextEvent(named: "screen_action_requested")
        _ = await recorder.nextEvent(named: "screen_url_open_requested")

        AppActorUIPlugin.shared.delegate = nil

        let actionResult = await actionTask.value
        let urlResult = await urlTask.value
        XCTAssertEqual(actionResult, .unavailable)
        XCTAssertFalse(urlResult)
    }
}
