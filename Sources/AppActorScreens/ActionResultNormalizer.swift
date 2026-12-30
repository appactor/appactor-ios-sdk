import Foundation

/// Permissions a screen can request from the host app.
public enum PermissionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case notifications
    case tracking
    case camera
    case photos
    case location
}

/// Distinct OS permission request outcomes.
/// `denied` (explicitly refused) and `cancelled` (prompt dismissed/interrupted) remain separate.
public enum PermissionResultStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case granted
    case denied
    case cancelled
    case restricted
    case unavailable
}

/// Canonical status values for dispatched screen actions.
public enum ActionResultStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case completed
    case denied
    case cancelled
    case failed
    case ignored
    case restricted
    case unavailable
}

public struct NormalizedPermissionResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let kind: String
    public let permission: PermissionKind?
    public let status: PermissionResultStatus

    public init(permission: PermissionKind?, status: PermissionResultStatus) {
        self.ok = status == .granted
        self.kind = "permission"
        self.permission = permission
        self.status = status
    }
}

public struct ActionDispatchResult: Sendable, Equatable {
    public let handled: Bool
    public let status: ActionResultStatus
    public let actionType: String?
    public let ok: Bool?
    public let permissionResult: NormalizedPermissionResult?
    public let result: JSONValue?
    public let errorDescription: String?

    public init(
        handled: Bool,
        status: ActionResultStatus,
        actionType: String?,
        ok: Bool? = nil,
        permissionResult: NormalizedPermissionResult? = nil,
        result: JSONValue? = nil,
        errorDescription: String? = nil
    ) {
        self.handled = handled
        self.status = status
        self.actionType = actionType
        self.ok = ok
        self.permissionResult = permissionResult
        self.result = result
        self.errorDescription = errorDescription
    }
}

/// URL safety validators for external HTTPS links and custom deep links.
public enum ActionURLValidator {
    private static let forbiddenDeepLinkSchemes: Set<String> = [
        "http",
        "ftp",
        "ws",
        "wss",
        "ssh",
        "intent",
        "javascript",
        "data",
        "file",
        "vbscript",
        "blob",
        "about"
    ]

    private static let customSchemeRegex = try! NSRegularExpression(
        pattern: #"^[a-z][a-z0-9+.-]*://"#,
        options: [.caseInsensitive]
    )

    private static let httpsAuthorityRegex = try! NSRegularExpression(
        pattern: #"^https://[^/?#\s]"#,
        options: [.caseInsensitive]
    )

    /// Returns `true` strictly for absolute `https://` URLs with no outer whitespace or control chars.
    public static func isHttpsUrl(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        guard value == ConditionEvaluator.trimJSSpaces(value) else { return false }
        guard !containsControlOrWhitespace(value) else { return false }

        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard httpsAuthorityRegex.firstMatch(in: value, range: range) != nil else { return false }
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return false
        }
        return URL(string: value) != nil
    }

    /// Returns `true` for valid `https://` URLs or safe custom app-scheme deep links (`myapp://open`).
    /// Rejects `http://`, `javascript:`, `data:`, `file:`, and other forbidden schemes.
    public static func isDeepLinkUrl(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        guard value == ConditionEvaluator.trimJSSpaces(value) else { return false }
        guard !containsControlOrWhitespace(value) else { return false }

        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              URL(string: value) != nil else {
            return false
        }

        if forbiddenDeepLinkSchemes.contains(scheme) {
            return false
        }

        if scheme == "https" {
            return isHttpsUrl(value)
        }

        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard customSchemeRegex.firstMatch(in: value, range: range) != nil else { return false }

        let prefixCount = scheme.count + 3 // "<scheme>://"
        guard value.count > prefixCount else { return false }
        let afterScheme = value[value.index(value.startIndex, offsetBy: prefixCount)...]
        let authorityAndPath = afterScheme.split(omittingEmptySubsequences: false) { $0 == "?" || $0 == "#" }.first ?? ""
        return authorityAndPath.contains { $0 != "/" }
    }

    private static func containsControlOrWhitespace(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F || v == 0x5C || v == 0xFEFF || scalar.properties.isWhitespace {
                return true
            }
        }
        return false
    }
}

/// Raw outcome accepted by `ActionResultNormalizer`.
public enum RawActionOutcome: Sendable, Equatable {
    case none
    case status(String)
    case permission(status: String, permission: String?)
    case payload(status: String?, value: JSONValue?)
}

/// Normalizes and safely dispatches screen action results.
public enum ActionResultNormalizer {
    /// Maps action type names to their canonical handler keys.
    public static let actionHandlers: [String: String] = [
        "purchase": "onPurchase",
        "select": "onSelect",
        "restore": "onRestore",
        "close": "onClose",
        "openUrl": "onOpenUrl",
        "navigate": "onNavigate",
        "back": "onBack",
        "openSheet": "onOpenSheet",
        "dismissSheet": "onDismissSheet",
        "customAction": "onCustomAction",
        "deepLink": "onDeepLink",
        "haptic": "onHaptic",
        "requestPermission": "onRequestPermission",
        "requestReview": "onRequestReview",
        "redeemOfferCode": "onRedeemOfferCode",
        "manageSubscriptions": "onManageSubscriptions"
    ]

    public static let supportedActionTypes: Set<String> = Set(actionHandlers.keys)

    /// Normalize a raw host-adapter permission outcome, keeping `denied` and `cancelled` distinct.
    public static func normalizePermissionResult(
        rawStatus: String?,
        rawPermission: String? = nil,
        fallbackPermission: String? = nil
    ) -> NormalizedPermissionResult {
        let status = rawStatus.flatMap(PermissionResultStatus.init(rawValue:)) ?? .unavailable
        let candidate = rawPermission ?? fallbackPermission
        let permission = candidate.flatMap(PermissionKind.init(rawValue:))
        return NormalizedPermissionResult(permission: permission, status: status)
    }

    /// Normalize a raw action outcome into an `ActionDispatchResult`.
    public static func finalizeOutcome(
        actionType: String,
        actionPermission: String? = nil,
        outcome: RawActionOutcome
    ) -> ActionDispatchResult {
        if actionType == "requestPermission" {
            let normalized: NormalizedPermissionResult
            switch outcome {
            case .status(let raw):
                normalized = normalizePermissionResult(rawStatus: raw, fallbackPermission: actionPermission)
            case .permission(let status, let permission):
                normalized = normalizePermissionResult(
                    rawStatus: status,
                    rawPermission: permission,
                    fallbackPermission: actionPermission
                )
            case .payload(let rawStatus, _):
                normalized = normalizePermissionResult(rawStatus: rawStatus, fallbackPermission: actionPermission)
            case .none:
                normalized = normalizePermissionResult(rawStatus: nil, fallbackPermission: actionPermission)
            }
            let status: ActionResultStatus
            if normalized.status == .granted {
                status = .completed
            } else {
                status = ActionResultStatus(rawValue: normalized.status.rawValue) ?? .unavailable
            }
            return ActionDispatchResult(
                handled: true,
                status: status,
                actionType: actionType,
                ok: normalized.ok,
                permissionResult: normalized
            )
        }

        switch outcome {
        case .none:
            return ActionDispatchResult(handled: true, status: .completed, actionType: actionType)
        case .status(let raw):
            let status = parseDispatchStatus(raw) ?? .completed
            return ActionDispatchResult(handled: true, status: status, actionType: actionType)
        case .permission(let rawStatus, _):
            let status = parseDispatchStatus(rawStatus) ?? .completed
            return ActionDispatchResult(handled: true, status: status, actionType: actionType)
        case .payload(let rawStatus, let value):
            let status = rawStatus.flatMap(parseDispatchStatus) ?? .completed
            return ActionDispatchResult(handled: true, status: status, actionType: actionType, result: value)
        }
    }

    /// Safely dispatch a resolved action dictionary to optional host handlers, enforcing URL safety first.
    public static func dispatchAction(
        _ action: [String: JSONValue]?,
        handlers: [String: ([String: JSONValue]) throws -> RawActionOutcome] = [:]
    ) -> ActionDispatchResult {
        guard let action,
              let actionType = action["type"]?.stringValue,
              let handlerName = actionHandlers[actionType] else {
            return ActionDispatchResult(
                handled: false,
                status: .ignored,
                actionType: action?["type"]?.stringValue
            )
        }

        if actionType == "openUrl", !ActionURLValidator.isHttpsUrl(action["url"]?.stringValue) {
            return ActionDispatchResult(handled: false, status: .failed, actionType: actionType)
        }
        if actionType == "deepLink", !ActionURLValidator.isDeepLinkUrl(action["url"]?.stringValue) {
            return ActionDispatchResult(handled: false, status: .failed, actionType: actionType)
        }

        guard let handler = handlers[handlerName] else {
            return ActionDispatchResult(handled: false, status: .unavailable, actionType: actionType)
        }

        do {
            let outcome = try handler(action)
            return finalizeOutcome(
                actionType: actionType,
                actionPermission: action["permission"]?.stringValue,
                outcome: outcome
            )
        } catch {
            return ActionDispatchResult(
                handled: true,
                status: .failed,
                actionType: actionType,
                errorDescription: String(describing: error)
            )
        }
    }

    private static func parseDispatchStatus(_ raw: String) -> ActionResultStatus? {
        guard raw != "restricted" else { return nil }
        return ActionResultStatus(rawValue: raw)
    }
}
