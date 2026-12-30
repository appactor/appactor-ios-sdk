import Foundation

/// Presentation style for a resolved Screen. Tolerates unknown future values.
public enum ScreenPresentation: Sendable, Equatable, Hashable {
    case fullscreen
    case bottomSheet
    case modal
    case other(String)

    public var rawValue: String {
        switch self {
        case .fullscreen: return "fullscreen"
        case .bottomSheet: return "bottomSheet"
        case .modal: return "modal"
        case .other(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "fullscreen": self = .fullscreen
        case "bottomSheet": self = .bottomSheet
        case "modal": self = .modal
        default: self = .other(rawValue)
        }
    }
}

extension ScreenPresentation: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Adaptive light/dark canonical hex pair (`#RRGGBBAA`).
public struct AdaptiveHexPair: Codable, Sendable, Equatable {
    public let light: String
    public let dark: String

    public init(light: String, dark: String) {
        self.light = light
        self.dark = dark
    }
}

/// Pluralized unit strings for localized store wording (`day`, `week`, `month`, `year`).
public struct StoreWordUnit: Codable, Sendable, Equatable {
    public let forms: [String: String]

    public var bare: String? { forms["bare"] }
    public var zero: String? { forms["zero"] }
    public var one: String? { forms["one"] }
    public var two: String? { forms["two"] }
    public var few: String? { forms["few"] }
    public var many: String? { forms["many"] }
    public var other: String? { forms["other"] }

    public init(forms: [String: String]) {
        self.forms = forms
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.forms = try container.decode([String: String].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(forms)
    }
}

/// Localized store formatting words embedded in a resolved Flow, retaining unknown keys losslessly.
public struct StoreWords: Codable, Sendable, Equatable {
    public let date: [String]?
    public let digits: String?
    public let free: String?
    public let percent: String?
    public let plural: String?
    public let pricePerPeriod: String?
    public let day: StoreWordUnit?
    public let week: StoreWordUnit?
    public let month: StoreWordUnit?
    public let year: StoreWordUnit?
    public let raw: [String: JSONValue]

    public init(
        date: [String]? = nil,
        digits: String? = nil,
        free: String? = nil,
        percent: String? = nil,
        plural: String? = nil,
        pricePerPeriod: String? = nil,
        day: StoreWordUnit? = nil,
        week: StoreWordUnit? = nil,
        month: StoreWordUnit? = nil,
        year: StoreWordUnit? = nil,
        raw: [String: JSONValue] = [:]
    ) {
        self.date = date
        self.digits = digits
        self.free = free
        self.percent = percent
        self.plural = plural
        self.pricePerPeriod = pricePerPeriod
        self.day = day
        self.week = week
        self.month = month
        self.year = year
        self.raw = raw
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let dict = try container.decode([String: JSONValue].self)
        self.raw = dict
        self.date = dict["date"]?.stringArrayValue
        self.digits = dict["digits"]?.stringValue
        self.free = dict["free"]?.stringValue
        self.percent = dict["percent"]?.stringValue
        self.plural = dict["plural"]?.stringValue
        self.pricePerPeriod = dict["pricePerPeriod"]?.stringValue
        self.day = Self.decodeUnit(dict["day"])
        self.week = Self.decodeUnit(dict["week"])
        self.month = Self.decodeUnit(dict["month"])
        self.year = Self.decodeUnit(dict["year"])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }

    private static func decodeUnit(_ value: JSONValue?) -> StoreWordUnit? {
        guard case .object(let object) = value else { return nil }
        var forms: [String: String] = [:]
        forms.reserveCapacity(object.count)
        for (key, entry) in object {
            if case .string(let text) = entry {
                forms[key] = text
            }
        }
        return StoreWordUnit(forms: forms)
    }
}

/// Scalar type for `<State><Var>`.
public enum StateVarType: String, Codable, Sendable, Equatable {
    case boolean
    case number
    case string
}

/// Typed runtime value held by `FlowStateStore` for a `<State><Var>`.
public enum StateVarValue: Sendable, Equatable {
    case bool(Bool)
    case number(Double)
    case string(String)

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var jsonValue: JSONValue {
        switch self {
        case .bool(let value):
            return .bool(value)
        case .number(let value):
            if let exactInt = Int64(exactly: value) {
                return .int(exactInt)
            }
            return .double(value)
        case .string(let value):
            return .string(value)
        }
    }

    public func matches(_ type: StateVarType) -> Bool {
        switch (type, self) {
        case (.boolean, .bool): return true
        case (.number, .number(let value)): return value.isFinite
        case (.string, .string): return true
        default: return false
        }
    }

    func normalized() -> StateVarValue {
        if case .number(let value) = self, value == 0 {
            return .number(0)
        }
        return self
    }
}

extension StateVarValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .number(Double(int) == 0 ? 0 : Double(int))
        } else if let double = try? container.decode(Double.self) {
            guard double.isFinite else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "State var number must be finite")
            }
            self = .number(double == 0 ? 0 : double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported State var default value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            if let exactInt = Int64(exactly: value) {
                try container.encode(exactInt)
            } else {
                try container.encode(value == 0 ? 0 : value)
            }
        case .string(let value):
            try container.encode(value)
        }
    }
}

/// Resolved `<Var>` declaration from `<State>`.
public struct StateVarDeclaration: Codable, Sendable, Equatable {
    public let name: String
    public let type: StateVarType
    public let defaultValue: StateVarValue

    private enum CodingKeys: String, CodingKey {
        case name
        case type
        case defaultValue = "default"
    }

    public init(name: String, type: StateVarType, defaultValue: StateVarValue) {
        self.name = name
        self.type = type
        self.defaultValue = defaultValue.normalized()
    }
}

