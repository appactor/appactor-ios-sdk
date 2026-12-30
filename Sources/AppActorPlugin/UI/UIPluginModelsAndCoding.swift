import Foundation
import AppActor
import AppActorUI

enum UIPluginContract {
    static let contractVersion = 1
    static let platform = "ios"

    static let capabilities: [String] = [
        "modal_presentation",
        "preview_presentation",
        "preload_placement",
        "custom_actions",
        "permission_requests",
        "external_url_handler",
        "offline_fallbacks",
        "screen_events",
    ]

    static let capabilitySet: Set<String> = Set(capabilities)

    static let methods: [String] = [
        "get_ui_bridge_info",
        "check_ui_capabilities",
        "configure_ui",
        "preload_placement",
        "present_placement",
        "present_preview",
        "dismiss_screen",
        "register_screen_action",
        "unregister_screen_action",
        "complete_screen_action",
        "set_permission_handler_enabled",
        "complete_permission_request",
        "set_url_opener_enabled",
        "complete_url_open",
        "recover_presentation",
    ]

    static let events: [String] = [
        "screen_event",
        "screen_action_requested",
        "screen_permission_requested",
        "screen_url_open_requested",
    ]

    static let minTimeoutMs: Int64 = 1
    static let maxTimeoutMs: Int64 = 3_600_000
    static let timeoutMsRange: ClosedRange<Int64> = minTimeoutMs...maxTimeoutMs

    static let errorCodes: [String: Int] = [
        "encoding_failed": UIPluginErrorCode.encodingFailed,
        "decoding_failed": UIPluginErrorCode.decodingFailed,
        "unknown_method": UIPluginErrorCode.unknownMethod,
        "missing_context": UIPluginErrorCode.missingContext,
        "missing_activity": UIPluginErrorCode.missingActivity,
        "screen_not_configured": UIPluginErrorCode.screenNotConfigured,
        "screen_timeout": UIPluginErrorCode.screenTimeout,
        "screen_skipped": UIPluginErrorCode.screenSkipped,
        "screen_already_presented": UIPluginErrorCode.screenAlreadyPresented,
        "screen_no_presenter": UIPluginErrorCode.screenNoPresenter,
        "screen_failed": UIPluginErrorCode.screenFailed,
        "unsupported_capability": UIPluginErrorCode.unsupportedCapability,
        "process_lost": UIPluginErrorCode.processLost,
    ]
}

enum UIPluginErrorCode {
    static let encodingFailed = 1001
    static let decodingFailed = 1002
    static let unknownMethod = 1003
    static let missingContext = 1004
    static let missingActivity = 1005
    static let screenNotConfigured = 3001
    static let screenTimeout = 3002
    static let screenSkipped = 3003
    static let screenAlreadyPresented = 3004
    static let screenNoPresenter = 3005
    static let screenFailed = 3006
    static let unsupportedCapability = 3007
    static let processLost = 3008
}

struct UIPluginError: Encodable, Sendable, Equatable {
    let code: Int
    let message: String
    let detail: String

    init(code: Int, message: String, detail: String = "") {
        self.code = code
        self.message = message
        self.detail = detail
    }

    init(screenError: ScreenError) {
        switch screenError {
        case .notConfigured:
            self.init(code: UIPluginErrorCode.screenNotConfigured, message: "Screen delivery is not configured")
        case .timeout:
            self.init(code: UIPluginErrorCode.screenTimeout, message: "Screen operation timed out")
        case .skipped(let reason):
            self.init(code: UIPluginErrorCode.screenSkipped, message: "Screen was skipped", detail: reason)
        case .alreadyPresented:
            self.init(code: UIPluginErrorCode.screenAlreadyPresented, message: "A screen is already presented")
        case .noPresenter:
            self.init(code: UIPluginErrorCode.screenNoPresenter, message: "No presenter available")
        case .failed(let message):
            self.init(code: UIPluginErrorCode.screenFailed, message: "Screen operation failed", detail: message)
        }
    }
}

enum UIPluginResult: Sendable {
    case success(Data)
    case error(UIPluginError)

    static let successTrue = UIPluginResult.success(Data("true".utf8))

    static func encoding<T: Encodable>(_ value: T) -> UIPluginResult {
        do {
            let data = try UIPluginCoder.encoder.encode(value)
            return .success(data)
        } catch {
            return .error(UIPluginError(
                code: UIPluginErrorCode.encodingFailed,
                message: "Failed to encode response",
                detail: error.localizedDescription
            ))
        }
    }

    var jsonString: String {
        switch self {
        case .success(let payload):
            let payloadStr = String(data: payload, encoding: .utf8) ?? "{}"
            return "{\"success\":" + payloadStr + "}"
        case .error(let error):
            struct ErrorEnvelope: Encodable {
                let error: UIPluginError
            }
            guard let data = try? UIPluginCoder.encoder.encode(ErrorEnvelope(error: error)),
                  let str = String(data: data, encoding: .utf8) else {
                let escaped = error.message.replacingOccurrences(of: "\"", with: "\\\"")
                return "{\"error\":{\"code\":\(error.code),\"message\":\"\(escaped)\",\"detail\":\"\"}}"
            }
            return str
        }
    }
}

enum UIPluginCoder {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func isoString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parseISO8601Date(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let withoutFractional = ISO8601DateFormatter()
        withoutFractional.formatOptions = [.withInternetDateTime]
        return withoutFractional.date(from: raw)
    }

    static func encodeJSONString<T: Encodable>(_ value: T) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Strict canonical base64 decoder that rejects empty strings, whitespace, excess padding, and non-canonical input.
    static func decodeStrictBase64(_ raw: String) -> Data? {
        guard !raw.isEmpty,
              raw.trimmingCharacters(in: .whitespacesAndNewlines) == raw,
              let data = Data(base64Encoded: raw),
              !data.isEmpty,
              data.base64EncodedString() == raw else {
            return nil
        }
        return data
    }
}

// MARK: - Attribute & Event Coding

enum UIPluginAttributeCoding {
    static func decode(_ values: [String: UIPluginAttributeInput]) -> [String: AppActorAttributeValue] {
        values.mapValues { $0.attributeValue }
    }

    static func jsonObject(from attributes: [String: AppActorAttributeValue]) -> [String: UIPluginJSONValue] {
        var result: [String: UIPluginJSONValue] = [:]
        for (key, value) in attributes {
            if let converted = UIPluginJSONValue(attributeValue: value) {
                result[key] = converted
            }
        }
        return result
    }
}

enum UIPluginAttributeInput: Decodable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case date(Date)
    case array([UIPluginAttributeInput])

    private struct DynamicKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            return nil
        }
    }

    private enum ElementKind {
        case string
        case number
        case bool
    }

    init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: DynamicKey.self) {
            let keyNames = Set(keyed.allKeys.map(\.stringValue))
            let typeKeyName: String
            if keyNames == ["valueType", "value"] {
                typeKeyName = "valueType"
            } else if keyNames == ["value_type", "value"] {
                typeKeyName = "value_type"
            } else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Unsupported attribute object keys"
                    )
                )
            }
            guard let typeKey = DynamicKey(stringValue: typeKeyName),
                  let valueKey = DynamicKey(stringValue: "value") else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Invalid attribute object keys"
                    )
                )
            }
            let typeName = try keyed.decode(String.self, forKey: typeKey)
            guard typeName == "date" else {
                throw DecodingError.dataCorruptedError(
                    forKey: typeKey,
                    in: keyed,
                    debugDescription: "Unsupported attribute value type: \(typeName)"
                )
            }
            let rawDate = try keyed.decode(String.self, forKey: valueKey)
            guard let date = UIPluginCoder.parseISO8601Date(rawDate) else {
                throw DecodingError.dataCorruptedError(
                    forKey: valueKey,
                    in: keyed,
                    debugDescription: "Invalid ISO-8601 date attribute value"
                )
            }
            self = .date(date)
            return
        }

        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
            return
        }
        if let number = try? container.decode(Double.self) {
            guard number.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite number in attributes"
                )
            }
            self = .number(number)
            return
        }
        if let string = try? container.decode(String.self) {
            self = .string(string)
            return
        }
        if let array = try? container.decode([UIPluginAttributeInput].self) {
            var expectedKind: ElementKind?
            for item in array {
                let kind: ElementKind
                switch item {
                case .string:
                    kind = .string
                case .number:
                    kind = .number
                case .bool:
                    kind = .bool
                case .date:
                    throw DecodingError.dataCorruptedError(
                        in: container,
                        debugDescription: "Attribute arrays must not contain dates"
                    )
                case .array:
                    throw DecodingError.dataCorruptedError(
                        in: container,
                        debugDescription: "Attribute arrays must not be nested"
                    )
                }
                if let expectedKind, expectedKind != kind {
                    throw DecodingError.dataCorruptedError(
                        in: container,
                        debugDescription: "Attribute arrays must be homogeneous"
                    )
                }
                expectedKind = kind
            }
            self = .array(array)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported attribute value"
        )
    }

    var attributeValue: AppActorAttributeValue {
        switch self {
        case .string(let value):
            return .string(value)
        case .number(let value):
            return .number(value)
        case .bool(let value):
            return .bool(value)
        case .date(let value):
            return .date(value)
        case .array(let values):
            return .array(values.map(\.attributeValue))
        }
    }
}

enum UIPluginJSONValue: Encodable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([UIPluginJSONValue])
    case object([String: UIPluginJSONValue])
    case null

    init?(attributeValue: AppActorAttributeValue) {
        switch attributeValue {
        case .string(let value):
            self = .string(value)
        case .number(let value):
            guard value.isFinite else { return nil }
            self = .number(value)
        case .bool(let value):
            self = .bool(value)
        case .date(let value):
            self = .string(UIPluginCoder.isoString(from: value))
        case .array(let values):
            self = .array(values.compactMap(UIPluginJSONValue.init(attributeValue:)))
        }
    }

    static func fromJSONObject(_ value: Any) -> UIPluginJSONValue? {
        if value is NSNull {
            return .null
        }
        if let string = value as? String {
            return .string(string)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let doubleValue = number.doubleValue
            return doubleValue.isFinite ? .number(doubleValue) : nil
        }
        if let array = value as? [Any] {
            var converted: [UIPluginJSONValue] = []
            converted.reserveCapacity(array.count)
            for item in array {
                guard let element = fromJSONObject(item) else { return nil }
                converted.append(element)
            }
            return .array(converted)
        }
        if let dict = value as? [String: Any] {
            var converted: [String: UIPluginJSONValue] = [:]
            for (key, item) in dict {
                guard let element = fromJSONObject(item) else { return nil }
                converted[key] = element
            }
            return .object(converted)
        }
        return nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .array(let values):
            try container.encode(values)
        case .object(let dict):
            try container.encode(dict)
        case .null:
            try container.encodeNil()
        }
    }
}

// MARK: - Requests & Responses

struct UIBridgeCapabilitiesEnvelope: Decodable {
    let requiredCapabilities: [String]?

    enum CodingKeys: String, CodingKey {
        case requiredCapabilities = "required_capabilities"
    }
}

struct UIBridgeInfoResponse: Encodable {
    let contractVersion: Int
    let sdkVersion: String
    let platform: String
    let capabilities: [String]

    enum CodingKeys: String, CodingKey {
        case contractVersion = "contract_version"
        case sdkVersion = "sdk_version"
        case platform
        case capabilities
    }
}

struct CheckCapabilitiesRequest: Decodable {
    let required: [String]
}

struct CheckCapabilitiesResponse: Encodable {
    let supported: Bool
    let missing: [String]
}

struct ConfigureUIRequest: Decodable {
    let environment: String?
    let appId: String?
    let fallbackScreens: [String: String]?

    enum CodingKeys: String, CodingKey {
        case environment
        case appId = "app_id"
        case fallbackScreens = "fallback_screens"
    }
}

struct PreloadPlacementRequest: Decodable {
    let placementKey: String
    let attributes: [String: UIPluginAttributeInput]?
    let timeoutMs: Int64?

    enum CodingKeys: String, CodingKey {
        case placementKey = "placement_key"
        case attributes
        case timeoutMs = "timeout_ms"
    }
}

struct PresentPlacementRequest: Decodable {
    let placementKey: String
    let attributes: [String: UIPluginAttributeInput]?
    let timeoutMs: Int64?
    let animated: Bool?

    enum CodingKeys: String, CodingKey {
        case placementKey = "placement_key"
        case attributes
        case timeoutMs = "timeout_ms"
        case animated
    }
}

struct PresentPreviewRequest: Decodable {
    let tokenOrUrl: String
    let timeoutMs: Int64?
    let animated: Bool?

    enum CodingKeys: String, CodingKey {
        case tokenOrUrl = "token_or_url"
        case timeoutMs = "timeout_ms"
        case animated
    }
}

struct PresentationIdResponse: Encodable {
    let presentationId: String

    enum CodingKeys: String, CodingKey {
        case presentationId = "presentation_id"
    }
}

struct DismissScreenRequest: Decodable {
    let presentationId: String?

    enum CodingKeys: String, CodingKey {
        case presentationId = "presentation_id"
    }
}

struct DismissScreenResponse: Encodable {
    let dismissed: Bool
}

struct ScreenActionNameRequest: Decodable {
    let name: String
}

enum CompleteActionStatus: String, Decodable {
    case completed
    case cancelled
    case failed
    case ignored
    case denied
    case restricted
    case unavailable

    func toActionResult(value: String?, message: String?) -> ScreenCustomActionResult {
        switch self {
        case .completed: return .completed(value: value)
        case .cancelled: return .cancelled
        case .failed: return .failed(message: message)
        case .ignored: return .ignored
        case .denied: return .denied
        case .restricted: return .restricted
        case .unavailable: return .unavailable
        }
    }
}

struct CompleteScreenActionRequest: Decodable {
    let callId: String
    let actionId: String?
    let status: CompleteActionStatus
    let value: String?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case actionId = "action_id"
        case status
        case value
        case message
    }
}

struct ToggleEnabledRequest: Decodable {
    let enabled: Bool
}

enum CompletePermissionStatus: String, Decodable {
    case granted
    case denied
    case cancelled
    case restricted
    case unavailable
}

struct CompletePermissionRequest: Decodable {
    let callId: String
    let status: CompletePermissionStatus

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case status
    }
}

struct CompleteURLOpenRequest: Decodable {
    let callId: String
    let opened: Bool

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case opened
    }
}

struct AcceptedResponse: Encodable {
    let accepted: Bool
}

struct RecoverPresentationRequest: Decodable {
    let presentationId: String

    enum CodingKeys: String, CodingKey {
        case presentationId = "presentation_id"
    }
}

enum PresentationRecoveryState: String, Encodable {
    case active
    case dismissed
    case processLost = "process_lost"
}

struct RecoverPresentationResponse: Encodable {
    let presentationId: String
    let state: PresentationRecoveryState

    enum CodingKeys: String, CodingKey {
        case presentationId = "presentation_id"
        case state
    }
}

// MARK: - Event Payloads

struct ScreenEventPayload: Encodable {
    let presentationId: String
    let type: String
    let outcome: String?
    let packageKey: String?
    let productId: String?
    let transactionId: String?
    let activeEntitlementCount: Int?
    let activeEntitlementKeys: [String]?
    let code: String?
    let name: String?
    let payload: String?
    let value: String?
    let message: String?
    let flowId: String?

    enum CodingKeys: String, CodingKey {
        case presentationId = "presentation_id"
        case type
        case outcome
        case packageKey = "package_key"
        case productId = "product_id"
        case transactionId = "transaction_id"
        case activeEntitlementCount = "active_entitlement_count"
        case activeEntitlementKeys = "active_entitlement_keys"
        case code
        case name
        case payload
        case value
        case message
        case flowId = "flow_id"
    }

    init(presentationId: String, event: ScreenEvent) {
        self.presentationId = presentationId
        self.productId = nil
        self.activeEntitlementKeys = nil
        self.code = nil
        switch event {
        case .presented:
            self.type = "presented"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.message = nil
            self.flowId = nil
        case .dismissed:
            self.type = "dismissed"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.message = nil
            self.flowId = nil
        case .purchase(let purchaseOutcome):
            self.type = "purchase"
            self.activeEntitlementCount = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.flowId = nil
            switch purchaseOutcome {
            case .success(let packageKey, let transactionId):
                self.outcome = "success"
                self.packageKey = packageKey
                self.transactionId = transactionId
                self.message = nil
            case .queued(let packageKey, let transactionId):
                self.outcome = "queued"
                self.packageKey = packageKey
                self.transactionId = transactionId
                self.message = nil
            case .pending(let packageKey):
                self.outcome = "pending"
                self.packageKey = packageKey
                self.transactionId = nil
                self.message = nil
            case .cancelled(let packageKey):
                self.outcome = "cancelled"
                self.packageKey = packageKey
                self.transactionId = nil
                self.message = nil
            case .failed(let packageKey, let message):
                self.outcome = "failed"
                self.packageKey = packageKey
                self.transactionId = nil
                self.message = message
            }
        case .restore(let restoreOutcome):
            self.type = "restore"
            self.packageKey = nil
            self.transactionId = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.flowId = nil
            switch restoreOutcome {
            case .success(let count):
                self.outcome = "success"
                self.activeEntitlementCount = count
                self.message = nil
            case .cancelled:
                self.outcome = "cancelled"
                self.activeEntitlementCount = nil
                self.message = nil
            case .failed(let message):
                self.outcome = "failed"
                self.activeEntitlementCount = nil
                self.message = message
            }
        case .customAction(let name, let payload):
            self.type = "custom_action"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = name
            self.payload = payload
            self.value = nil
            self.message = nil
            self.flowId = nil
        case .customActionCompleted(let name, let value):
            self.type = "custom_action_completed"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = name
            self.payload = nil
            self.value = value
            self.message = nil
            self.flowId = nil
        case .customActionFailed(let name, let message):
            self.type = "custom_action_failed"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = name
            self.payload = nil
            self.value = nil
            self.message = message
            self.flowId = nil
        case .flowRequested(let flowId):
            self.type = "flow_requested"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.message = nil
            self.flowId = flowId
        case .offerCodeRedemptionRequested:
            self.type = "offer_code_redemption_requested"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.message = nil
            self.flowId = nil
        case .manageSubscriptionsRequested:
            self.type = "manage_subscriptions_requested"
            self.outcome = nil
            self.packageKey = nil
            self.transactionId = nil
            self.activeEntitlementCount = nil
            self.name = nil
            self.payload = nil
            self.value = nil
            self.message = nil
            self.flowId = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(presentationId, forKey: .presentationId)
        try container.encode(type, forKey: .type)
        switch type {
        case "purchase":
            try encodeOptional(outcome, forKey: .outcome, in: &container)
            try encodeOptional(packageKey, forKey: .packageKey, in: &container)
            try encodeOptional(productId, forKey: .productId, in: &container)
            try encodeOptional(transactionId, forKey: .transactionId, in: &container)
            try encodeOptional(activeEntitlementKeys, forKey: .activeEntitlementKeys, in: &container)
            try encodeOptional(code, forKey: .code, in: &container)
            try encodeOptional(message, forKey: .message, in: &container)
        case "restore":
            try encodeOptional(outcome, forKey: .outcome, in: &container)
            try encodeOptional(activeEntitlementCount, forKey: .activeEntitlementCount, in: &container)
            try encodeOptional(activeEntitlementKeys, forKey: .activeEntitlementKeys, in: &container)
            try encodeOptional(message, forKey: .message, in: &container)
        default:
            try container.encodeIfPresent(outcome, forKey: .outcome)
            try container.encodeIfPresent(packageKey, forKey: .packageKey)
            try container.encodeIfPresent(transactionId, forKey: .transactionId)
            try container.encodeIfPresent(activeEntitlementCount, forKey: .activeEntitlementCount)
            try container.encodeIfPresent(name, forKey: .name)
            try container.encodeIfPresent(payload, forKey: .payload)
            try container.encodeIfPresent(value, forKey: .value)
            try container.encodeIfPresent(message, forKey: .message)
            try container.encodeIfPresent(flowId, forKey: .flowId)
        }
    }

    private func encodeOptional<T: Encodable>(
        _ value: T?,
        forKey key: CodingKeys,
        in container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        if let value {
            try container.encode(value, forKey: key)
        } else {
            try container.encodeNil(forKey: key)
        }
    }
}

struct ScreenActionRequestedEvent: Encodable {
    let callId: String
    let actionId: String
    let name: String
    let screenId: String
    let params: [String: UIPluginJSONValue]
    let payload: String?

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case actionId = "action_id"
        case name
        case screenId = "screen_id"
        case params
        case payload
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callId, forKey: .callId)
        try container.encode(actionId, forKey: .actionId)
        try container.encode(name, forKey: .name)
        try container.encode(screenId, forKey: .screenId)
        try container.encode(params, forKey: .params)
        if let payload {
            try container.encode(payload, forKey: .payload)
        } else {
            try container.encodeNil(forKey: .payload)
        }
    }
}

struct ScreenPermissionRequestedEvent: Encodable {
    let callId: String
    let permission: String
    let screenId: String?

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case permission
        case screenId = "screen_id"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callId, forKey: .callId)
        try container.encode(permission, forKey: .permission)
        if let screenId {
            try container.encode(screenId, forKey: .screenId)
        } else {
            try container.encodeNil(forKey: .screenId)
        }
    }
}

struct ScreenURLOpenRequestedEvent: Encodable {
    let callId: String
    let url: String
    let isDeepLink: Bool
    let screenId: String?

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case url
        case isDeepLink = "is_deep_link"
        case screenId = "screen_id"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callId, forKey: .callId)
        try container.encode(url, forKey: .url)
        try container.encode(isDeepLink, forKey: .isDeepLink)
        if let screenId {
            try container.encode(screenId, forKey: .screenId)
        } else {
            try container.encodeNil(forKey: .screenId)
        }
    }
}
