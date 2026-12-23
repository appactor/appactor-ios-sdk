import Foundation
import AppActor

struct SetIntegrationConsentRequest: AppActorPluginRequest {
    static let method = "set_integration_consent"

    let purpose: AppActorIntegrationConsentPurpose
    let decision: AppActorIntegrationConsentDecision

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setIntegrationConsent(purpose, decision: decision)
        return .successVoid
    }
}

struct SetIntegrationIdentifierRequest: AppActorPluginRequest {
    static let method = "set_integration_identifier"

    let identifier: AppActorIntegrationIdentifier
    let value: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setIntegrationIdentifier(identifier, value: value)
        return .successVoid
    }
}

struct SetIntegrationIdentifiersRequest: AppActorPluginRequest {
    static let method = "set_integration_identifiers"

    let identifiers: [AppActorIntegrationIdentifier: String]

    private enum CodingKeys: String, CodingKey {
        case identifiers
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawMap = try container.decode([String: String].self, forKey: .identifiers)
        var parsed: [AppActorIntegrationIdentifier: String] = [:]
        parsed.reserveCapacity(rawMap.count)
        for (rawKey, value) in rawMap {
            guard let identifier = AppActorIntegrationIdentifier(rawValue: rawKey) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .identifiers,
                    in: container,
                    debugDescription: "Invalid or restricted integration identifier key: '\(rawKey)'"
                )
            }
            parsed[identifier] = value
        }
        self.identifiers = parsed
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setIntegrationIdentifiers(identifiers)
        return .successVoid
    }
}

struct ClearIntegrationIdentifierRequest: AppActorPluginRequest {
    static let method = "clear_integration_identifier"

    let identifier: AppActorIntegrationIdentifier

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.clearIntegrationIdentifier(identifier)
        return .successVoid
    }
}

struct CollectDeviceIdentifiersRequest: AppActorPluginRequest {
    static let method = "collect_device_identifiers"

    let idfa: String?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.collectDeviceIdentifiers(idfa: idfa)
        return .successVoid
    }
}
