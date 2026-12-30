import Foundation

// MARK: - Public JSONValue Typed Accessors

extension JSONValue {
    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value):
            return Int(exactly: value)
        case .double(let value):
            return Int(exactly: value)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value):
            return Double(value)
        case .double(let value):
            return value.isFinite ? value : nil
        default:
            return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// Parses an adaptive color object (`{ light, dark }`) or bare hex string (`#RRGGBB` / `#RRGGBBAA`).
    public var adaptiveHexPairValue: AdaptiveHexPair? {
        switch self {
        case .string(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return AdaptiveHexPair(light: trimmed, dark: trimmed)
        case .object(let dict):
            let light = dict["light"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let dark = dict["dark"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let light, !light.isEmpty, let dark, !dark.isEmpty {
                return AdaptiveHexPair(light: light, dark: dark)
            }
            if let light, !light.isEmpty {
                return AdaptiveHexPair(light: light, dark: light)
            }
            if let dark, !dark.isEmpty {
                return AdaptiveHexPair(light: dark, dark: dark)
            }
            return nil
        default:
            return nil
        }
    }

    /// Decodes a JSON object representing a `ScreenNode` (e.g., `<Match>` branch `child`).
    public func decodeScreenNode() -> ScreenNode? {
        guard case .object(let dict) = self,
              let type = dict["type"]?.stringValue,
              !type.isEmpty,
              let data = try? JSONEncoder().encode(self) else {
            return nil
        }
        return try? JSONDecoder().decode(ScreenNode.self, from: data)
    }
}

// MARK: - Public ScreenNode Typed Read Helpers

extension ScreenNode {
    /// Explicit stable `nodeId` assigned to this node, if present and non-empty.
    public var nodeId: String? {
        guard let raw = properties["nodeId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    /// Numeric `partIndex` property (used by compiled `<Sequence>` children), if present.
    public var partIndex: Int? {
        properties["partIndex"]?.intValue
    }

    /// Screen-scoped stable identity: `nodeId ?? id ?? "<screenId>:<path>"`.
    public func stableIdentity(screenId: String, path: String) -> String {
        if let nodeId {
            return nodeId
        }
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id
        }
        return "\(screenId):\(path)"
    }

    /// Whether this node asks to fill its parent's horizontal axis (`fillsWidth` or legacy `fillWidth`).
    public var fillsWidth: Bool {
        properties["fillsWidth"]?.boolValue ?? properties["fillWidth"]?.boolValue ?? false
    }

    /// Whether this node asks to fill its parent's vertical axis (`fillsHeight` or legacy `fillHeight`).
    public var fillsHeight: Bool {
        properties["fillsHeight"]?.boolValue ?? properties["fillHeight"]?.boolValue ?? false
    }

    public func string(_ key: String) -> String? {
        properties[key]?.stringValue
    }

    public func double(_ key: String) -> Double? {
        properties[key]?.doubleValue
    }

    public func int(_ key: String) -> Int? {
        properties[key]?.intValue
    }

    public func bool(_ key: String) -> Bool? {
        properties[key]?.boolValue
    }

    public func object(_ key: String) -> [String: JSONValue]? {
        properties[key]?.objectValue
    }

    public func array(_ key: String) -> [JSONValue]? {
        properties[key]?.arrayValue
    }

    public func adaptiveColor(_ key: String) -> AdaptiveHexPair? {
        properties[key]?.adaptiveHexPairValue
    }
}
