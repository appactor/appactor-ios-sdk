import Foundation
import os
import AppActor
@_spi(AppActorScreens) import AppActorUI

/// Routes `ui_bridge` JSON methods onto `AppActorUI` and manages active handles,
/// bounded dismissal history, capability checks, and correlated host callbacks.
final class UIPluginRouter: Sendable {

    static let maxDismissedIds = 64

    let pendingActions = UIPluginPendingCalls<ScreenCustomActionResult>()
    let pendingURLOpens = UIPluginPendingCalls<Bool>()

    private let activePresentationId = OSAllocatedUnfairLock<String?>(initialState: nil)

    @MainActor
    private var activeHandles: [String: ScreenPluginPresentationHandle] = [:]
    @MainActor
    private var dismissedOrder: [String] = []
    @MainActor
    private var dismissedSet: Set<String> = []
    @MainActor
    private var registeredActionNames: Set<String> = []

    init() {}

    @MainActor
    func route(method: String, jsonData: Data, emitter: AppActorUIPlugin) async -> String {
        let result = await dispatch(method: method, jsonData: jsonData, emitter: emitter)
        return result.jsonString
    }

    @MainActor
    private func dispatch(method: String, jsonData: Data, emitter: AppActorUIPlugin) async -> UIPluginResult {
        guard UIPluginContract.methods.contains(method) else {
            return .error(UIPluginError(
                code: UIPluginErrorCode.unknownMethod,
                message: "Unknown method: '\(method)'",
                detail: "Available: \(UIPluginContract.methods.joined(separator: ", "))"
            ))
        }

        guard let topLevel = try? JSONSerialization.jsonObject(with: jsonData),
              topLevel is [String: Any] else {
            return .error(UIPluginError(
                code: UIPluginErrorCode.decodingFailed,
                message: "Failed to decode params for '\(method)'",
                detail: "Expected a JSON object"
            ))
        }

        do {
            let envelope = try UIPluginCoder.decoder.decode(UIBridgeCapabilitiesEnvelope.self, from: jsonData)
            if let required = envelope.requiredCapabilities {
                let missing = missingCapabilities(from: required)
                if !missing.isEmpty {
                    return .error(UIPluginError(
                        code: UIPluginErrorCode.unsupportedCapability,
                        message: "Unsupported capability",
                        detail: missing.joined(separator: ", ")
                    ))
                }
            }
        } catch {
            return decodeFailure(for: method, error: error)
        }

        switch method {
        case "get_ui_bridge_info":
            return .encoding(UIBridgeInfoResponse(
                contractVersion: UIPluginContract.contractVersion,
                sdkVersion: AppActor.sdkVersion,
                platform: UIPluginContract.platform,
                capabilities: UIPluginContract.capabilities
            ))

        case "check_ui_capabilities":
            return handleCheckCapabilities(jsonData: jsonData)

        case "configure_ui":
            return handleConfigureUI(jsonData: jsonData)

        case "preload_placement":
            return await handlePreloadPlacement(jsonData: jsonData)

        case "present_placement":
            return await handlePresentPlacement(jsonData: jsonData, emitter: emitter)

        case "present_preview":
            return await handlePresentPreview(jsonData: jsonData, emitter: emitter)

        case "dismiss_screen":
            return await handleDismissScreen(jsonData: jsonData)

        case "register_screen_action":
            return handleRegisterScreenAction(jsonData: jsonData, emitter: emitter)

        case "unregister_screen_action":
            return handleUnregisterScreenAction(jsonData: jsonData)

        case "complete_screen_action":
            return handleCompleteScreenAction(jsonData: jsonData)

        case "set_permission_handler_enabled":
            return handleSetPermissionHandlerEnabled(jsonData: jsonData, emitter: emitter)

        case "complete_permission_request":
            return handleCompletePermissionRequest(jsonData: jsonData)

        case "set_url_opener_enabled":
            return handleSetURLOpenerEnabled(jsonData: jsonData, emitter: emitter)

        case "complete_url_open":
            return handleCompleteURLOpen(jsonData: jsonData)

        case "recover_presentation":
            return handleRecoverPresentation(jsonData: jsonData)

        default:
            return .error(UIPluginError(
                code: UIPluginErrorCode.unknownMethod,
                message: "Unknown method: '\(method)'"
            ))
        }
    }

    // MARK: - Handlers

    private func handleCheckCapabilities(jsonData: Data) -> UIPluginResult {
        guard let request = decode(CheckCapabilitiesRequest.self, from: jsonData) else {
            return decodeFailure(for: "check_ui_capabilities", detail: "Expected {\"required\": [String]}")
        }
        let missing = missingCapabilities(from: request.required)
        return .encoding(CheckCapabilitiesResponse(supported: missing.isEmpty, missing: missing))
    }

    @MainActor
    private func handleConfigureUI(jsonData: Data) -> UIPluginResult {
        let request: ConfigureUIRequest
        do {
            request = try UIPluginCoder.decoder.decode(ConfigureUIRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "configure_ui", error: error)
        }

        let environment: ScreenEnvironment
        if let rawEnv = request.environment {
            guard let parsed = ScreenEnvironment(rawValue: rawEnv) else {
                return decodeFailure(for: "configure_ui", detail: "Invalid environment: '\(rawEnv)'")
            }
            environment = parsed
        } else {
            environment = .production
        }

        var fallbacks: [String: Data] = [:]
        if let encodedFallbacks = request.fallbackScreens {
            for (placementKey, base64) in encodedFallbacks {
                guard !placementKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return decodeFailure(
                        for: "configure_ui",
                        detail: "fallback_screens key must not be empty"
                    )
                }
                guard let decoded = UIPluginCoder.decodeStrictBase64(base64) else {
                    return decodeFailure(
                        for: "configure_ui",
                        detail: "Invalid base64 fallback screen for '\(placementKey)'"
                    )
                }
                fallbacks[placementKey] = decoded
            }
        }

        AppActorUI.shared.configure(
            environment: environment,
            appId: request.appId,
            fallbackScreens: fallbacks
        )
        return .successTrue
    }

    @MainActor
    private func handlePreloadPlacement(jsonData: Data) async -> UIPluginResult {
        let request: PreloadPlacementRequest
        do {
            request = try UIPluginCoder.decoder.decode(PreloadPlacementRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "preload_placement", error: error)
        }
        guard !request.placementKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "preload_placement", detail: "placement_key must not be empty")
        }
        guard let deadline = validatedDeadline(timeoutMs: request.timeoutMs) else {
            return decodeFailure(for: "preload_placement", detail: "timeout_ms must be an integer between 1 and 3600000")
        }

        let attributes = request.attributes.map(UIPluginAttributeCoding.decode) ?? [:]
        let result = await AppActorUI.shared.preloadPlacement(
            request.placementKey,
            attributes: attributes,
            deadline: request.timeoutMs == nil ? nil : deadline
        )
        switch result {
        case .success:
            return .successTrue
        case .failure(let error):
            return .error(UIPluginError(screenError: error))
        }
    }

    @MainActor
    private func handlePresentPlacement(jsonData: Data, emitter: AppActorUIPlugin) async -> UIPluginResult {
        let request: PresentPlacementRequest
        do {
            request = try UIPluginCoder.decoder.decode(PresentPlacementRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "present_placement", error: error)
        }
        guard !request.placementKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "present_placement", detail: "placement_key must not be empty")
        }
        guard let deadline = validatedDeadline(timeoutMs: request.timeoutMs) else {
            return decodeFailure(for: "present_placement", detail: "timeout_ms must be an integer between 1 and 3600000")
        }

        #if os(iOS) && canImport(UIKit)
        let attributes = request.attributes.map(UIPluginAttributeCoding.decode) ?? [:]
        let holder = PresentationIdBox()
        let result = await AppActorUI.shared.presentForPlugin(
            placementKey: request.placementKey,
            from: nil,
            attributes: attributes,
            deadline: request.timeoutMs == nil ? nil : deadline,
            animated: request.animated ?? true,
            dismissOnPurchase: false,
            onEvent: { [weak self, weak emitter] event in
                guard let self, let emitter else { return }
                if let presentationId = holder.value {
                    self.handleScreenEvent(presentationId: presentationId, event: event, emitter: emitter)
                } else {
                    holder.pendingEvents.append(event)
                }
            }
        )
        switch result {
        case .success(let handle):
            holder.value = handle.id
            if handle.isDismissed {
                markDismissed(presentationId: handle.id)
            } else {
                recordActiveHandle(handle)
            }
            let buffered = holder.pendingEvents
            holder.pendingEvents.removeAll()
            for event in buffered {
                handleScreenEvent(presentationId: handle.id, event: event, emitter: emitter)
            }
            return .encoding(PresentationIdResponse(presentationId: handle.id))
        case .failure(let error):
            holder.pendingEvents.removeAll()
            return .error(UIPluginError(screenError: error))
        }
        #else
        _ = emitter
        return .error(UIPluginError(code: UIPluginErrorCode.screenNoPresenter, message: "No presenter available"))
        #endif
    }

    @MainActor
    private func handlePresentPreview(jsonData: Data, emitter: AppActorUIPlugin) async -> UIPluginResult {
        let request: PresentPreviewRequest
        do {
            request = try UIPluginCoder.decoder.decode(PresentPreviewRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "present_preview", error: error)
        }
        guard !request.tokenOrUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "present_preview", detail: "token_or_url must not be empty")
        }
        guard let deadline = validatedDeadline(timeoutMs: request.timeoutMs) else {
            return decodeFailure(for: "present_preview", detail: "timeout_ms must be an integer between 1 and 3600000")
        }

        #if os(iOS) && canImport(UIKit)
        let holder = PresentationIdBox()
        let result = await AppActorUI.shared.presentPreviewForPlugin(
            tokenOrURL: request.tokenOrUrl,
            from: nil,
            deadline: request.timeoutMs == nil ? nil : deadline,
            animated: request.animated ?? true,
            dismissOnPurchase: false,
            onEvent: { [weak self, weak emitter] event in
                guard let self, let emitter else { return }
                if let presentationId = holder.value {
                    self.handleScreenEvent(presentationId: presentationId, event: event, emitter: emitter)
                } else {
                    holder.pendingEvents.append(event)
                }
            }
        )
        switch result {
        case .success(let handle):
            holder.value = handle.id
            if handle.isDismissed {
                markDismissed(presentationId: handle.id)
            } else {
                recordActiveHandle(handle)
            }
            let buffered = holder.pendingEvents
            holder.pendingEvents.removeAll()
            for event in buffered {
                handleScreenEvent(presentationId: handle.id, event: event, emitter: emitter)
            }
            return .encoding(PresentationIdResponse(presentationId: handle.id))
        case .failure(let error):
            holder.pendingEvents.removeAll()
            return .error(UIPluginError(screenError: error))
        }
        #else
        _ = emitter
        return .error(UIPluginError(code: UIPluginErrorCode.screenNoPresenter, message: "No presenter available"))
        #endif
    }

    @MainActor
    private func handleDismissScreen(jsonData: Data) async -> UIPluginResult {
        let request: DismissScreenRequest
        do {
            request = try UIPluginCoder.decoder.decode(DismissScreenRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "dismiss_screen", error: error)
        }

        let targetId: String?
        if let requestedId = request.presentationId {
            guard !requestedId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return decodeFailure(for: "dismiss_screen", detail: "presentation_id must not be empty")
            }
            targetId = activeHandles[requestedId] != nil ? requestedId : nil
        } else {
            targetId = activeHandles.count == 1 ? activeHandles.keys.first : nil
        }

        guard let targetId, let handle = activeHandles[targetId] else {
            return .encoding(DismissScreenResponse(dismissed: false))
        }

        let wasAlreadyDismissed = handle.isDismissed
        markDismissed(presentationId: targetId)
        if !wasAlreadyDismissed {
            await handle.dismiss()
        }
        return .encoding(DismissScreenResponse(dismissed: !wasAlreadyDismissed))
    }

    @MainActor
    private func handleRegisterScreenAction(jsonData: Data, emitter: AppActorUIPlugin) -> UIPluginResult {
        guard let request = decode(ScreenActionNameRequest.self, from: jsonData) else {
            return decodeFailure(for: "register_screen_action", detail: "Expected {\"name\": String}")
        }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return decodeFailure(for: "register_screen_action", detail: "name must not be empty")
        }

        registeredActionNames.insert(name)
        AppActorUI.shared.registerScreenAction(name: name) { [weak self, weak emitter] context in
            guard let self, let emitter, emitter.hasDelegate else {
                return .unavailable
            }
            let callId = UUID().uuidString
            let actionId = UUID().uuidString
            let presentationId = self.activePresentationId.withLock { $0 } ?? context.screenId
            let params: [String: UIPluginJSONValue]
            let payloadJSON: String?
            if context.params.count == 1, case .string(let raw) = context.params["payload"] {
                payloadJSON = raw
                if let data = raw.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   case .object(let objectValue)? = UIPluginJSONValue.fromJSONObject(parsed) {
                    params = objectValue
                } else {
                    params = [:]
                }
            } else if context.params.isEmpty {
                params = [:]
                payloadJSON = nil
            } else {
                params = UIPluginAttributeCoding.jsonObject(from: context.params)
                payloadJSON = params.isEmpty ? nil : UIPluginCoder.encodeJSONString(params)
            }
            let event = ScreenActionRequestedEvent(
                callId: callId,
                actionId: actionId,
                name: context.name,
                screenId: context.screenId,
                params: params,
                payload: payloadJSON
            )
            guard let eventJSON = UIPluginCoder.encodeJSONString(event) else {
                return .unavailable
            }
            return await self.pendingActions.awaitResult(
                callId: callId,
                actionId: actionId,
                presentationId: presentationId,
                group: name,
                defaultValue: .unavailable
            ) {
                emitter.emitEvent(name: "screen_action_requested", jsonString: eventJSON)
            }
        }
        return .successTrue
    }

    @MainActor
    private func handleUnregisterScreenAction(jsonData: Data) -> UIPluginResult {
        guard let request = decode(ScreenActionNameRequest.self, from: jsonData) else {
            return decodeFailure(for: "unregister_screen_action", detail: "Expected {\"name\": String}")
        }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return decodeFailure(for: "unregister_screen_action", detail: "name must not be empty")
        }

        registeredActionNames.remove(name)
        AppActorUI.shared.unregisterScreenAction(name: name)
        pendingActions.cancel(group: name, defaultValue: .unavailable)
        return .successTrue
    }

    private func handleCompleteScreenAction(jsonData: Data) -> UIPluginResult {
        let request: CompleteScreenActionRequest
        do {
            request = try UIPluginCoder.decoder.decode(CompleteScreenActionRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "complete_screen_action", error: error)
        }
        guard !request.callId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "complete_screen_action", detail: "call_id must not be empty")
        }
        if let actionId = request.actionId,
           actionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return decodeFailure(for: "complete_screen_action", detail: "action_id must not be empty")
        }
        let result = request.status.toActionResult(value: request.value, message: request.message)
        let accepted = pendingActions.complete(
            callId: request.callId,
            actionId: request.actionId,
            result: result
        )
        return .encoding(AcceptedResponse(accepted: accepted))
    }

    @MainActor
    private func handleSetPermissionHandlerEnabled(jsonData: Data, emitter: AppActorUIPlugin) -> UIPluginResult {
        guard decode(ToggleEnabledRequest.self, from: jsonData) != nil else {
            return decodeFailure(for: "set_permission_handler_enabled", detail: "Expected {\"enabled\": Bool}")
        }
        _ = emitter
        return .successTrue
    }

    private func handleCompletePermissionRequest(jsonData: Data) -> UIPluginResult {
        let request: CompletePermissionRequest
        do {
            request = try UIPluginCoder.decoder.decode(CompletePermissionRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "complete_permission_request", error: error)
        }
        guard !request.callId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "complete_permission_request", detail: "call_id must not be empty")
        }
        return .encoding(AcceptedResponse(accepted: false))
    }

    @MainActor
    private func handleSetURLOpenerEnabled(jsonData: Data, emitter: AppActorUIPlugin) -> UIPluginResult {
        guard let request = decode(ToggleEnabledRequest.self, from: jsonData) else {
            return decodeFailure(for: "set_url_opener_enabled", detail: "Expected {\"enabled\": Bool}")
        }
        if request.enabled {
            AppActorUI.shared.registerExternalURLHandler { [weak self, weak emitter] url, isDeepLink in
                guard let self, let emitter, emitter.hasDelegate else {
                    return false
                }
                let callId = UUID().uuidString
                let presentationId = self.activePresentationId.withLock { $0 }
                let event = ScreenURLOpenRequestedEvent(
                    callId: callId,
                    url: url.absoluteString,
                    isDeepLink: isDeepLink,
                    screenId: nil
                )
                guard let eventJSON = UIPluginCoder.encodeJSONString(event) else {
                    return false
                }
                return await self.pendingURLOpens.awaitResult(
                    callId: callId,
                    presentationId: presentationId,
                    defaultValue: false
                ) {
                    emitter.emitEvent(name: "screen_url_open_requested", jsonString: eventJSON)
                }
            }
        } else {
            AppActorUI.shared.registerExternalURLHandler(nil)
            pendingURLOpens.cancelAll(defaultValue: false)
        }
        return .successTrue
    }

    private func handleCompleteURLOpen(jsonData: Data) -> UIPluginResult {
        let request: CompleteURLOpenRequest
        do {
            request = try UIPluginCoder.decoder.decode(CompleteURLOpenRequest.self, from: jsonData)
        } catch {
            return decodeFailure(for: "complete_url_open", error: error)
        }
        guard !request.callId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "complete_url_open", detail: "call_id must not be empty")
        }
        let accepted = pendingURLOpens.complete(callId: request.callId, result: request.opened)
        return .encoding(AcceptedResponse(accepted: accepted))
    }

    @MainActor
    private func handleRecoverPresentation(jsonData: Data) -> UIPluginResult {
        guard let request = decode(RecoverPresentationRequest.self, from: jsonData) else {
            return decodeFailure(for: "recover_presentation", detail: "Expected {\"presentation_id\": String}")
        }
        let id = request.presentationId
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return decodeFailure(for: "recover_presentation", detail: "presentation_id must not be empty")
        }
        if let handle = activeHandles[id] {
            if !handle.isDismissed {
                return .encoding(RecoverPresentationResponse(presentationId: id, state: .active))
            }
            markDismissed(presentationId: id)
            return .encoding(RecoverPresentationResponse(presentationId: id, state: .dismissed))
        }
        if dismissedSet.contains(id) {
            return .encoding(RecoverPresentationResponse(presentationId: id, state: .dismissed))
        }
        return .encoding(RecoverPresentationResponse(presentationId: id, state: .processLost))
    }

    // MARK: - Lifecycle & Helpers

    @MainActor
    func recordActiveHandle(_ handle: ScreenPluginPresentationHandle) {
        let id = handle.id
        activeHandles[id] = handle
        activePresentationId.withLock { $0 = id }
    }

    @MainActor
    func handleScreenEvent(presentationId: String, event: ScreenEvent, emitter: AppActorUIPlugin) {
        if case .dismissed = event {
            markDismissed(presentationId: presentationId)
        }
        let payload = ScreenEventPayload(presentationId: presentationId, event: event)
        guard let jsonString = UIPluginCoder.encodeJSONString(payload) else { return }
        emitter.emitEvent(name: "screen_event", jsonString: jsonString)
    }

    @MainActor
    func markDismissed(presentationId: String) {
        activeHandles.removeValue(forKey: presentationId)
        let nextActiveId = activeHandles.keys.first
        activePresentationId.withLock { current in
            if current == presentationId {
                current = nextActiveId
            }
        }
        recordDismissedId(presentationId)
        pendingActions.cancel(presentationId: presentationId, defaultValue: .unavailable)
        pendingURLOpens.cancel(presentationId: presentationId, defaultValue: false)
    }

    @MainActor
    func recordDismissedId(_ id: String) {
        if dismissedSet.contains(id) {
            dismissedOrder.removeAll { $0 == id }
            dismissedOrder.append(id)
            return
        }
        dismissedSet.insert(id)
        dismissedOrder.append(id)
        while dismissedOrder.count > Self.maxDismissedIds {
            let evicted = dismissedOrder.removeFirst()
            dismissedSet.remove(evicted)
        }
    }

    func cancelAllPendingCalls() {
        pendingActions.cancelAll(defaultValue: .unavailable)
        pendingURLOpens.cancelAll(defaultValue: false)
    }

    @MainActor
    func resetForTesting() {
        for name in registeredActionNames {
            AppActorUI.shared.unregisterScreenAction(name: name)
        }
        registeredActionNames.removeAll()
        AppActorUI.shared.registerExternalURLHandler(nil)
        activeHandles.removeAll()
        activePresentationId.withLock { $0 = nil }
        dismissedOrder.removeAll()
        dismissedSet.removeAll()
        cancelAllPendingCalls()
    }

    private func missingCapabilities(from required: [String]) -> [String] {
        var seen = Set<String>()
        return required.filter { capability in
            guard !UIPluginContract.capabilitySet.contains(capability) else { return false }
            return seen.insert(capability).inserted
        }
    }

    private func validatedDeadline(timeoutMs: Int64?) -> TimeInterval? {
        guard let timeoutMs else { return 0 }
        guard UIPluginContract.timeoutMsRange.contains(timeoutMs) else { return nil }
        return TimeInterval(timeoutMs) / 1000.0
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? UIPluginCoder.decoder.decode(type, from: data)
    }

    private func decodeFailure(for method: String, error: Error) -> UIPluginResult {
        decodeFailure(for: method, detail: error.localizedDescription)
    }

    private func decodeFailure(for method: String, detail: String) -> UIPluginResult {
        .error(UIPluginError(
            code: UIPluginErrorCode.decodingFailed,
            message: "Failed to decode params for '\(method)'",
            detail: detail
        ))
    }
}

@MainActor
private final class PresentationIdBox {
    var value: String?
    var pendingEvents: [ScreenEvent] = []
}
