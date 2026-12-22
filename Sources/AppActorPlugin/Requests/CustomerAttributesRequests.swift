import Foundation
import AppActor

private struct AppActorPluginDynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

private func decodeRequiredNullableString(
    from decoder: Decoder,
    method: String,
    keys: [String]
) throws -> String? {
    let container = try decoder.container(keyedBy: AppActorPluginDynamicCodingKey.self)
    for key in keys {
        let codingKey = AppActorPluginDynamicCodingKey(key)
        if container.contains(codingKey) {
            return try container.decodeIfPresent(String.self, forKey: codingKey)
        }
    }
    let firstKey = AppActorPluginDynamicCodingKey(keys.first ?? "value")
    throw DecodingError.keyNotFound(
        firstKey,
        DecodingError.Context(
            codingPath: decoder.codingPath,
            debugDescription: "\(method) requires one of: \(keys.joined(separator: ", ")); pass null to clear."
        )
    )
}

struct SetAttributesRequest: AppActorPluginRequest {
    static let method = "set_attributes"

    let attributes: [String: AppActorAttributeValue]

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setAttributes(attributes)
        return .successVoid
    }
}

struct SetAttributeRequest: AppActorPluginRequest {
    static let method = "set_attribute"

    let key: String
    let value: AppActorAttributeValue

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setAttribute(key, value: value)
        return .successVoid
    }
}

struct UnsetAttributeRequest: AppActorPluginRequest {
    static let method = "unset_attribute"

    let key: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.unsetAttribute(key)
        return .successVoid
    }
}

struct SetEmailRequest: AppActorPluginRequest {
    static let method = "set_email"

    let email: String?

    init(from decoder: Decoder) throws {
        email = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", "email"]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setEmail(email)
        return .successVoid
    }
}

struct SetDisplayNameRequest: AppActorPluginRequest {
    static let method = "set_display_name"

    let displayName: String?

    private enum CodingKeys: String, CodingKey {
        case displayName
        case displayNameSnake = "display_name"
    }

    init(from decoder: Decoder) throws {
        displayName = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", CodingKeys.displayName.rawValue, CodingKeys.displayNameSnake.rawValue]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setDisplayName(displayName)
        return .successVoid
    }
}

struct SetPhoneNumberRequest: AppActorPluginRequest {
    static let method = "set_phone_number"

    let phoneNumber: String?

    private enum CodingKeys: String, CodingKey {
        case phoneNumber
        case phoneNumberSnake = "phone_number"
    }

    init(from decoder: Decoder) throws {
        phoneNumber = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", CodingKeys.phoneNumber.rawValue, CodingKeys.phoneNumberSnake.rawValue]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setPhoneNumber(phoneNumber)
        return .successVoid
    }
}
