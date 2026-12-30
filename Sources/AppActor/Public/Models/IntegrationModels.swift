import Foundation

// MARK: - Public Integration Types

/// Purpose categories governing consent for integration identifiers.
public enum AppActorIntegrationConsentPurpose: String, Sendable, CaseIterable, Codable {
    case attribution = "attribution"
    case advertising = "advertising"
    case analyticsIdentity = "analytics_identity"
}

/// Developer-settable consent decisions.
///
/// The backend also tracks an initial read-only `unknown` state, which is never
/// accepted as a developer write.
public enum AppActorIntegrationConsentDecision: String, Sendable, Codable {
    case granted = "granted"
    case denied = "denied"
}

/// Environment partitioning for integration context sessions and identifiers.
public enum AppActorIntegrationEnvironment: String, Sendable, Codable {
    case production = "production"
    case sandbox = "sandbox"
}

/// Developer-settable integration identifier keys.
///
/// Excludes device-collector-only keys (`idfa`, `idfv`, `gps_adid`) and
/// server-only keys (`meta_external_id`).
public enum AppActorIntegrationIdentifier: String, Sendable, CaseIterable, Codable {
    // Install-scoped
    case appsFlyerId = "appsflyer_id"
    case adjustAdid = "adjust_adid"
    case appMetricaDeviceId = "appmetrica_device_id"
    case singularDeviceId = "singular_device_id"
    case ga4AppInstanceId = "ga4_app_instance_id"
    case amplitudeDeviceId = "amplitude_device_id"

    // User-scoped
    case appMetricaProfileId = "appmetrica_profile_id"
    case branchDeveloperIdentity = "branch_developer_identity"
    case metaFbc = "meta_fbc"
    case metaFbp = "meta_fbp"
    case ga4ClientId = "ga4_client_id"
    case oneSignalExternalId = "onesignal_external_id"
    case brazeExternalId = "braze_external_id"
    case postHogDistinctId = "posthog_distinct_id"
    case mixpanelDistinctId = "mixpanel_distinct_id"
    case amplitudeUserId = "amplitude_user_id"
}

// MARK: - Internal Registry & Validation

enum AppActorIntegrationScopeKind: String, Sendable, Codable {
    case install
    case user
}

struct AppActorIntegrationIdentifierSpec: Sendable {
    let key: String
    let scopeKind: AppActorIntegrationScopeKind
    let purpose: AppActorIntegrationConsentPurpose
    let maxLength: Int
    let maxUtf8Bytes: Int?
    let bannedValuesLowercase: Set<String>
}

enum AppActorIntegrationValidation {
    static let policyVersion = "id-p1"
    static let maxClientSeq: Int64 = 9_007_199_254_740_991 // Number.MAX_SAFE_INTEGER
    static let maxBatchSize = 50
    static let zeroUUID = "00000000-0000-0000-0000-000000000000"

    static let postHogBannedPlaceholderIds: Set<String> = [
        "null", "undefined", "none", "0", "anonymous", "guest",
        "distinct_id", "id", "email", "true", "false",
        "[object object]", "nan"
    ]

    static let mixpanelBannedPlaceholderIds: Set<String> = [
        zeroUUID, "anon", "anonymous", "nil", "none", "null", "<nil>",
        "n/a", "na", "undefined", "unknown", "0", "-1",
        "true", "false", "[]", "{}"
    ]

    static let amplitudeBannedPlaceholderIds: Set<String> = [
        zeroUUID, "null", "undefined", "none", "n/a",
        "anonymous", "0", "-1"
    ]

    static func spec(for identifier: AppActorIntegrationIdentifier) -> AppActorIntegrationIdentifierSpec {
        switch identifier {
        case .appsFlyerId:
            return .init(key: identifier.rawValue, scopeKind: .install, purpose: .attribution, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .adjustAdid:
            return .init(key: identifier.rawValue, scopeKind: .install, purpose: .attribution, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .appMetricaDeviceId:
            return .init(key: identifier.rawValue, scopeKind: .install, purpose: .attribution, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .singularDeviceId:
            return .init(key: identifier.rawValue, scopeKind: .install, purpose: .attribution, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .ga4AppInstanceId:
            return .init(key: identifier.rawValue, scopeKind: .install, purpose: .analyticsIdentity, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .amplitudeDeviceId:
            return .init(key: identifier.rawValue, scopeKind: .install, purpose: .analyticsIdentity, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: amplitudeBannedPlaceholderIds)
        case .appMetricaProfileId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .attribution, maxLength: 256, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .branchDeveloperIdentity:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .attribution, maxLength: 256, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .metaFbc:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .advertising, maxLength: 512, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .metaFbp:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .advertising, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .ga4ClientId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .analyticsIdentity, maxLength: 128, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .oneSignalExternalId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .analyticsIdentity, maxLength: 256, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .brazeExternalId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .analyticsIdentity, maxLength: 256, maxUtf8Bytes: nil, bannedValuesLowercase: [])
        case .postHogDistinctId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .analyticsIdentity, maxLength: 200, maxUtf8Bytes: 200, bannedValuesLowercase: postHogBannedPlaceholderIds)
        case .mixpanelDistinctId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .analyticsIdentity, maxLength: 256, maxUtf8Bytes: nil, bannedValuesLowercase: mixpanelBannedPlaceholderIds)
        case .amplitudeUserId:
            return .init(key: identifier.rawValue, scopeKind: .user, purpose: .analyticsIdentity, maxLength: 256, maxUtf8Bytes: nil, bannedValuesLowercase: amplitudeBannedPlaceholderIds)
        }
    }

    static let idfaSpec = AppActorIntegrationIdentifierSpec(
        key: "idfa", scopeKind: .install, purpose: .advertising, maxLength: 36, maxUtf8Bytes: nil, bannedValuesLowercase: []
    )

    static let idfvSpec = AppActorIntegrationIdentifierSpec(
        key: "idfv", scopeKind: .install, purpose: .attribution, maxLength: 36, maxUtf8Bytes: nil, bannedValuesLowercase: []
    )

    /// Validates a developer-settable identifier value against allowed length and character constraints.
    static func validateValue(_ raw: String, for identifier: AppActorIntegrationIdentifier) throws -> String {
        let spec = spec(for: identifier)
        return try validateValue(raw, spec: spec)
    }

    static func validateValue(_ raw: String, spec: AppActorIntegrationIdentifierSpec) throws -> String {
        guard !raw.isEmpty else {
            throw AppActorError.validationError("Integration identifier '\(spec.key)' must not be empty.")
        }
        guard raw.utf16.count <= spec.maxLength else {
            throw AppActorError.validationError("Integration identifier '\(spec.key)' exceeds max length of \(spec.maxLength).")
        }
        if let maxUtf8Bytes = spec.maxUtf8Bytes, raw.utf8.count > maxUtf8Bytes {
            throw AppActorError.validationError("Integration identifier '\(spec.key)' exceeds max UTF-8 byte length of \(maxUtf8Bytes).")
        }
        guard !containsControlFormatOrWhitespace(raw) else {
            throw AppActorError.validationError("Integration identifier '\(spec.key)' must not contain whitespace or control/format characters.")
        }
        let lower = raw.lowercased()
        if spec.bannedValuesLowercase.contains(lower) {
            throw AppActorError.validationError("Integration identifier '\(spec.key)' uses a banned placeholder value.")
        }
        return raw
    }

    /// Validates a device identifier (`idfa` / `idfv`) as a lowercase 36-char non-zero UUID.
    static func validatedDeviceUUID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let normalized = raw.lowercased()
        guard normalized.utf8.count == 36,
              normalized != zeroUUID,
              isLowercaseUUID(normalized) else {
            return nil
        }
        return normalized
    }

    /// Validates an optional purchase-path `integrationInstallId` without throwing.
    /// Requires 1–128 printable ASCII characters (`0x21...0x7E`).
    static func normalizeOptionalInstallId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let bytes = raw.utf8
        guard (1...128).contains(bytes.count) else { return nil }
        for byte in bytes {
            guard byte >= 0x21 && byte <= 0x7E else { return nil }
        }
        return raw
    }

    static func generateInstallId() -> String {
        "inst_\(UUID().uuidString.lowercased())"
    }

    static func generateOperationId() -> String {
        "op_\(UUID().uuidString.lowercased())"
    }

    static func isControlFormatOrWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        let props = scalar.properties
        switch props.generalCategory {
        case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator:
            return true
        default:
            return props.isWhitespace || scalar.value == 0xFEFF
        }
    }

    private static func containsControlFormatOrWhitespace(_ value: String) -> Bool {
        value.unicodeScalars.contains(where: isControlFormatOrWhitespace)
    }

    private static func isLowercaseUUID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
                let isLowerHex = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f")
                guard isDigit || isLowerHex else { return false }
            }
        }
        return true
    }
}
