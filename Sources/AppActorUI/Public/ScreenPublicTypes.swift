import Foundation
import AppActor
import AppActorScreens

/// Deployment environment for live `AppActorUI` placements.
/// Use `presentPreview(tokenOrURL:)` for isolated preview links.
public enum ScreenEnvironment: String, Sendable, Equatable, CaseIterable {
    /// Live production placement delivery.
    case production
    /// Sandbox placement delivery for testing.
    case sandbox
}

/// Errors returned by `AppActorUI` placement loading, preview resolution, and presentation APIs.
public enum ScreenError: Error, Sendable, Equatable {
    /// `AppActor` has not been configured yet.
    case notConfigured
    /// Resolving the placement or preview exceeded the deadline.
    case timeout
    /// No eligible screen was presented for the given reason (such as targeting or frequency caps).
    case skipped(reason: String)
    /// Another screen or modal controller is already active.
    case alreadyPresented
    /// No visible UIKit presenter was available.
    case noPresenter
    /// Screen loading, verification, or decoding failed with the given message.
    case failed(String)
}

/// Distinct purchase outcomes surfaced by `AppActorUI` after store checkout completes or exits.
public enum ScreenPurchaseOutcome: Sendable, Equatable {
    /// Store checkout succeeded and server confirmation completed.
    case success(packageKey: String?, transactionId: String?)
    /// Store checkout succeeded locally and receipt verification is queued for retry.
    case queued(packageKey: String?, transactionId: String?)
    /// Store checkout is awaiting external approval (such as Ask to Buy).
    case pending(packageKey: String?)
    /// The customer cancelled checkout.
    case cancelled(packageKey: String?)
    /// Checkout failed with the given error message.
    case failed(packageKey: String?, message: String)

    /// Short string label identifying the outcome case.
    public var label: String {
        switch self {
        case .success: return "success"
        case .queued: return "queued"
        case .pending: return "pending"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        }
    }

    /// `true` only when the purchase is confirmed (`.success`).
    public var isConfirmedSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var packageKeySuffix: String {
        switch self {
        case .success(let key, _), .queued(let key, _), .pending(let key), .cancelled(let key), .failed(let key, _):
            return key.map { " (\($0))" } ?? ""
        }
    }
}

/// Distinct restore outcomes surfaced by `AppActorUI`.
public enum ScreenRestoreOutcome: Sendable, Equatable {
    /// Restore completed with the reported number of active entitlements.
    case success(activeEntitlementCount: Int)
    /// The customer cancelled the restore flow.
    case cancelled
    /// Restore failed with the given error message.
    case failed(message: String)
}

/// Typed lifecycle, commerce, and action events delivered on the main actor via `onEvent`.
public enum ScreenEvent: Sendable, Equatable {
    /// The screen became visible in a window.
    case presented
    /// The screen finished dismissing or was cancelled before appearing.
    case dismissed
    /// A screen-initiated purchase reached a terminal outcome.
    case purchase(ScreenPurchaseOutcome)
    /// A screen-initiated restore reached a terminal outcome.
    case restore(ScreenRestoreOutcome)
    /// A screen control triggered a custom action with no registered `registerScreenAction` handler.
    /// This notification never triggers post-action navigation.
    case customAction(name: String, payload: String?)
    /// A registered custom action returned `.completed`.
    case customActionCompleted(name: String, value: String?)
    /// A registered custom action failed or timed out.
    case customActionFailed(name: String, message: String?)
    /// A screen requested opening an external flow by identifier.
    case flowRequested(flowId: String)
    /// A screen requested presenting the App Store offer-code redemption sheet.
    case offerCodeRedemptionRequested
    /// A screen requested opening subscription management.
    case manageSubscriptionsRequested
}

/// Metadata passed to a registered screen custom action handler.
public struct ScreenActionContext: Sendable, Equatable {
    /// Registered custom action name.
    public let name: String
    /// Identifier of the screen that triggered the action.
    public let screenId: String
    /// Action parameters excluding routing metadata.
    public let params: [String: AppActorAttributeValue]

    /// The raw payload string declared on the control, before any JSON decoding.
    public var payload: String? {
        guard case .string(let raw) = params["payload"] else { return nil }
        return raw
    }

    /// Creates a custom action context.
    public init(
        name: String,
        screenId: String,
        params: [String: AppActorAttributeValue] = [:]
    ) {
        self.name = name
        self.screenId = screenId
        self.params = params
    }
}

/// Result returned by a registered screen custom action handler.
/// Only `completed` emits `customActionCompleted` and allows navigation to the declared target.
/// Failures and timeouts emit `customActionFailed`. All other results leave the screen
/// in place without emitting a `ScreenEvent`.
public enum ScreenCustomActionResult: Sendable, Equatable {
    /// Action completed successfully, optionally returning a string value.
    case completed(value: String? = nil)
    /// Action was cancelled before completing.
    case cancelled
    /// Action failed with an optional error message.
    case failed(message: String? = nil)
    /// Action was intentionally ignored without error.
    case ignored
    /// Action was denied by policy or user choice.
    case denied
    /// Action is restricted by device or account policy.
    case restricted
    /// Action is unavailable in the current environment.
    case unavailable
}

/// Sendable async handler invoked for named custom screen actions.
public typealias ScreenCustomActionHandler = @Sendable (ScreenActionContext) async -> ScreenCustomActionResult
/// Main-actor async handler for external URLs and OAuth handoffs; return `true` when handled.
public typealias ScreenExternalURLHandler = @MainActor (_ url: URL, _ isDeepLink: Bool) async -> Bool

// MARK: - Internal Mapping Helpers

extension ScreenEnvironment {
    var screensEnvironment: AppActorScreens.ScreenEnvironment {
        switch self {
        case .production: return .production
        case .sandbox: return .sandbox
        }
    }
}

extension AppActorScreens.ScreenError {
    var uiError: ScreenError {
        switch self {
        case .notConfigured: return .notConfigured
        case .timeout: return .timeout
        case .skipped(let reason): return .skipped(reason: reason)
        case .alreadyPresented: return .alreadyPresented
        case .noPresenter: return .noPresenter
        case .failed(let message): return .failed(message)
        }
    }
}

extension ScreenCustomActionResult {
    var actionStatus: ActionResultStatus {
        switch self {
        case .completed: return .completed
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .ignored: return .ignored
        case .denied: return .denied
        case .restricted: return .restricted
        case .unavailable: return .unavailable
        }
    }

    var jsonValue: JSONValue? {
        if case .completed(let value) = self {
            return value.map(JSONValue.string)
        }
        return nil
    }

    var errorMessage: String? {
        if case .failed(let message) = self {
            return message
        }
        return nil
    }
}

extension AppActorAttributeValue {
    var jsonValue: JSONValue {
        switch self {
        case .string(let value):
            return .string(value)
        case .number(let value):
            return .double(value)
        case .bool(let value):
            return .bool(value)
        case .date(let value):
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return .string(formatter.string(from: value))
        case .array(let values):
            return .array(values.map(\.jsonValue))
        }
    }
}

extension JSONValue {
    var attributeValue: AppActorAttributeValue? {
        switch self {
        case .string(let value):
            return .string(value)
        case .int(let value):
            return .number(Double(value))
        case .double(let value):
            return value.isFinite ? .number(value) : nil
        case .bool(let value):
            return .bool(value)
        case .array(let values):
            return .array(values.compactMap(\.attributeValue))
        case .object, .null:
            return nil
        }
    }
}

extension Dictionary where Key == String, Value == AppActorAttributeValue {
    var jsonDictionary: [String: JSONValue] {
        mapValues(\.jsonValue)
    }
}

extension Dictionary where Key == String, Value == JSONValue {
    var attributeDictionary: [String: AppActorAttributeValue] {
        compactMapValues(\.attributeValue)
    }
}
