import Foundation

/// A JSON-compatible customer attribute value.
///
/// Strings, numbers, booleans, dates, and flat arrays are supported. Dates are
/// sent with a lightweight type envelope so the API stores them as date values.
public enum AppActorAttributeValue: Sendable, Equatable, Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case date(Date)
    case array([AppActorAttributeValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let envelope = try? container.decode(AppActorAttributeTypedEnvelope.self),
           envelope.valueType == "date" {
            guard let date = Self.isoFormatter.date(from: envelope.value) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid AppActor date attribute value"
                )
            }
            self = .date(date)
            return
        }
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
            return
        }
        if let number = try? container.decode(Double.self) {
            self = .number(number)
            return
        }
        if let string = try? container.decode(String.self) {
            self = .string(string)
            return
        }
        if let array = try? container.decode([AppActorAttributeValue].self) {
            self = .array(array)
            return
        }

        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported AppActorAttributeValue JSON value"
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .date(let value):
            try container.encode(AppActorAttributeTypedEnvelope(
                value: Self.isoFormatter.string(from: value),
                valueType: "date"
            ))
        case .array(let values):
            try container.encode(values)
        }
    }

    private static var isoFormatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

private struct AppActorAttributeTypedEnvelope: Codable {
    let value: String
    let valueType: String
}

extension AppActorAttributeValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

extension AppActorAttributeValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

extension AppActorAttributeValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) {
        self = .number(Double(value))
    }
}

extension AppActorAttributeValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) {
        self = .number(value)
    }
}

extension AppActorAttributeValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: AppActorAttributeValue...) {
        self = .array(elements)
    }
}

enum AppActorAttributeKey {
    static let email = "$email"
    static let displayName = "$displayName"
    static let phoneNumber = "$phoneNumber"
    static let bundleId = "$bundleId"
    static let manufacturer = "$manufacturer"
    static let osBuild = "$osBuild"
    static let osApiLevel = "$osApiLevel"
    static let locale = "$locale"
    static let timezone = "$timezone"
    static let platform = "$platform"
    static let platformFlavor = "$platformFlavor"
    static let platformVersion = "$platformVersion"
    static let deviceModel = "$deviceModel"
    static let osVersion = "$osVersion"
    static let sdkVersion = "$sdkVersion"
    static let appVersion = "$appVersion"
    static let appBuild = "$appBuild"
    static let storefrontCountry = "$storefrontCountry"
    static let ipCountry = "$ipCountry"
    static let localeCountry = "$localeCountry"

    static let reservedKeys: Set<String> = [
        email,
        displayName,
        phoneNumber,
        bundleId,
        manufacturer,
        osBuild,
        osApiLevel,
        locale,
        timezone,
        platform,
        platformFlavor,
        platformVersion,
        deviceModel,
        osVersion,
        sdkVersion,
        appVersion,
        appBuild,
        storefrontCountry,
        ipCountry,
        localeCountry,
    ]

    private static let allowedCustomCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.:-")
    private static let legacyProfileCurrentAliases: Set<String> = [
        "appVersion",
        "appBuild",
        "sdkVersion",
        "platform",
        "platformFlavor",
        "platformVersion",
        "osVersion",
        "deviceModel",
        "bundleId",
        "locale",
        "timezone",
        "storefrontCountry",
        "ipCountry",
        "localeCountry",
        "attConsentStatus",
        "deviceLocale",
        "userCountry",
        "userCountrySource",
    ]
    private static let adIdentifierAliases: Set<String> = [
        "idfa",
        "iosifa",
        "ifa",
        "idfv",
        "gpsadid",
        "gaid",
        "aaid",
        "aifa",
        "googleaid",
        "advertisingid",
        "androidadid",
        "fireadid",
        "amid",
        "amazonadid",
    ]

    static func isAdIdentifierAlias(_ key: String) -> Bool {
        let collapsed = key.lowercased().filter { $0 != "_" && $0 != "." && $0 != ":" && $0 != "-" }
        return adIdentifierAliases.contains(collapsed)
    }

    static func isRemovedLegacyQueueKey(_ key: String) -> Bool {
        if key.hasPrefix("$") {
            return !reservedKeys.contains(key)
        }
        if key.lowercased().hasPrefix("integration.") {
            return true
        }
        if key == "attConsentStatus" {
            return true
        }
        return isAdIdentifierAlias(key)
    }

    static func validateCustom(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == key, !key.isEmpty else {
            throw AppActorError.validationError("Attribute key must not be empty or padded with whitespace")
        }
        guard key.count <= 64 else {
            throw AppActorError.validationError("Attribute key must be at most 64 characters")
        }
        guard key.rangeOfCharacter(from: allowedCustomCharacters.inverted) == nil else {
            throw AppActorError.validationError("Attribute keys may only contain letters, numbers, underscore, dot, colon, or dash.")
        }
        guard !key.hasPrefix("$") else {
            throw AppActorError.validationError("Custom attribute key '\(key)' must not start with '$'. Use the reserved helper API instead.")
        }
        guard !key.lowercased().hasPrefix("appactor.") else {
            throw AppActorError.validationError("Custom attribute key '\(key)' must not start with 'appactor.'")
        }
        guard !key.lowercased().hasPrefix("integration.") else {
            throw AppActorError.validationError("Custom attribute key '\(key)' must not start with 'integration.'")
        }
        guard !legacyProfileCurrentAliases.contains(key) else {
            throw AppActorError.validationError("Custom attribute key '\(key)' is reserved and cannot be used as a custom attribute.")
        }
        guard !isAdIdentifierAlias(key) else {
            throw AppActorError.validationError("Custom attribute key '\(key)' is reserved and cannot be used as a custom attribute.")
        }
    }

    static func validateReservedOrCustom(_ key: String) throws {
        if key.hasPrefix("$") {
            try validateReserved(key)
            return
        }
        try validateCustom(key)
    }

    static func validateReserved(_ key: String) throws {
        guard reservedKeys.contains(key) else {
            throw AppActorError.validationError("Unknown reserved attribute key '\(key)'")
        }
    }

    static func validateValue(_ value: AppActorAttributeValue, key: String) throws {
        switch value {
        case .string(let string):
            guard string.utf8.count <= 1024 else {
                throw AppActorError.validationError("Attribute '\(key)' string value must be at most 1024 bytes")
            }
        case .number(let number):
            guard number.isFinite else {
                throw AppActorError.validationError("Attribute '\(key)' number value must be finite")
            }
        case .bool, .date:
            return
        case .array(let values):
            guard values.count <= 20 else {
                throw AppActorError.validationError("Attribute '\(key)' array value must contain at most 20 items")
            }
            var itemKind: String?
            for item in values {
                let currentKind: String
                switch item {
                case .string:
                    currentKind = "string"
                case .number:
                    currentKind = "number"
                case .bool:
                    currentKind = "boolean"
                case .date:
                    throw AppActorError.validationError("Attribute '\(key)' array value must not contain dates")
                case .array:
                    throw AppActorError.validationError("Attribute '\(key)' array value must not contain nested arrays")
                }
                if let itemKind, itemKind != currentKind {
                    throw AppActorError.validationError("Attribute '\(key)' array value must contain values of one primitive type")
                }
                itemKind = currentKind
                try validateValue(item, key: key)
            }
        }
    }

    static func validateEmail(_ email: String) throws {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == email, !email.isEmpty else {
            throw AppActorError.validationError("Email must not be empty or padded with whitespace")
        }
        guard email.utf8.count <= 320 else {
            throw AppActorError.validationError("Email must be at most 320 bytes")
        }
        let pattern = #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#
        guard email.range(of: pattern, options: .regularExpression) != nil else {
            throw AppActorError.validationError("Email must be a valid email address")
        }
    }

    static func validatePhoneNumber(_ phoneNumber: String) throws {
        let trimmed = phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == phoneNumber, !phoneNumber.isEmpty else {
            throw AppActorError.validationError("Phone number must not be empty or padded with whitespace")
        }
        guard phoneNumber.utf8.count <= 64 else {
            throw AppActorError.validationError("Phone number must be at most 64 bytes")
        }
        let digitCount = phoneNumber.filter(\.isNumber).count
        guard digitCount >= 3 else {
            throw AppActorError.validationError("Phone number must contain at least 3 digits")
        }
        let pattern = #"^[+0-9().\-\s]+$"#
        guard phoneNumber.range(of: pattern, options: .regularExpression) != nil else {
            throw AppActorError.validationError("Phone number contains unsupported characters")
        }
    }
}
