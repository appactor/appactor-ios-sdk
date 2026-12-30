import Foundation
import AppActorScreens
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

/// Internal correlation context for custom actions (`presentationId`, `callId`).
struct ScreenCustomActionContext: Sendable, Equatable {
    let presentationId: String
    let callId: String
    let actionName: String
    let screenId: String
    let params: [String: JSONValue]

    init(
        presentationId: String,
        callId: String,
        actionName: String,
        screenId: String,
        params: [String: JSONValue] = [:]
    ) {
        self.presentationId = presentationId
        self.callId = callId
        self.actionName = actionName
        self.screenId = screenId
        self.params = params
    }
}

/// Internal correlated result returned/recorded for a screen custom action, keyed by `(presentationId, callId)`.
struct ScreenCorrelatedActionResult: Sendable, Equatable {
    let presentationId: String
    let callId: String
    let actionName: String
    let status: ActionResultStatus
    let value: JSONValue?
    let errorDescription: String?

    init(
        presentationId: String,
        callId: String,
        actionName: String,
        status: ActionResultStatus = .completed,
        value: JSONValue? = nil,
        errorDescription: String? = nil
    ) {
        self.presentationId = presentationId
        self.callId = callId
        self.actionName = actionName
        self.status = status
        self.value = value
        self.errorDescription = errorDescription
    }

    init(
        context: ScreenCustomActionContext,
        status: ActionResultStatus = .completed,
        value: JSONValue? = nil,
        errorDescription: String? = nil
    ) {
        self.init(
            presentationId: context.presentationId,
            callId: context.callId,
            actionName: context.actionName,
            status: status,
            value: value,
            errorDescription: errorDescription
        )
    }
}

/// Registry separating ordinary custom actions (capped at 15s) from external URL / OAuth flows.
@MainActor
final class ScreenActionRegistry {
    nonisolated static let defaultActionTimeout: Duration = .seconds(15)

    /// Timeout applied strictly to ordinary custom actions (`customAction` / `action`).
    /// Never applied to external browser / OAuth handoffs.
    var actionTimeout: Duration

    /// Injectable sleep closure for fast deterministic timeout tests.
    var sleepHandler: @Sendable (Duration) async throws -> Void

    private var customActions: [String: ScreenCustomActionHandler] = [:]
    private var externalURLHandler: ScreenExternalURLHandler?

    init(
        actionTimeout: Duration = ScreenActionRegistry.defaultActionTimeout,
        sleepHandler: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.actionTimeout = actionTimeout
        self.sleepHandler = sleepHandler
    }

    func registerScreenAction(name: String, handler: @escaping ScreenCustomActionHandler) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        customActions[trimmed] = handler
    }

    func unregisterScreenAction(name: String) {
        customActions.removeValue(forKey: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func customActionHandler(named name: String) -> ScreenCustomActionHandler? {
        customActions[name]
    }

    func registerExternalURLHandler(_ handler: ScreenExternalURLHandler?) {
        externalURLHandler = handler
    }

    func unregisterExternalURLHandler() {
        externalURLHandler = nil
    }

    /// Opens an already-validated external URL via the host adapter (e.g. OAuth/ASWebAuthenticationSession)
    /// or `UIApplication.shared.open` on iOS. Not constrained by the 15s custom action timeout.
    func openExternalURL(_ url: URL, isDeepLink: Bool) async -> Bool {
        if let externalURLHandler {
            return await externalURLHandler(url, isDeepLink)
        }
        #if os(iOS) && canImport(UIKit)
        return await UIApplication.shared.open(url, options: [:])
        #else
        _ = url
        return false
        #endif
    }
}

/// Platform-guarded haptic feedback helper for screen tap actions.
@MainActor
enum ScreenHaptics {
    static func trigger(_ style: String?) {
        #if os(iOS) && canImport(UIKit)
        switch style?.lowercased() ?? "selection" {
        case "light":
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case "medium":
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case "heavy":
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        case "success":
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case "warning":
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "error":
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        default:
            UISelectionFeedbackGenerator().selectionChanged()
        }
        #else
        _ = style
        #endif
    }
}
