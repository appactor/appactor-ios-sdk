import Foundation

/// Lossless, strongly-typed recursive node supporting all 40 DSL components and unknown future fields.
public struct ScreenNode: Sendable, Equatable {
    public let type: String
    public let id: String?
    public let part: String?
    public let motion: ResolvedMotionConfig?
    public let shimmer: ResolvedShimmerConfig?
    public let sequence: CompiledSequence?
    public let children: [ScreenNode]?
    public let child: BoxedScreenNode?
    public let properties: [String: JSONValue]

    public var childNode: ScreenNode? { child?.value }

    public var marquee: ResolvedMarqueeConfig? {
        guard type == "Marquee" else { return nil }
        return ResolvedMarqueeConfig(from: properties)
    }

    public var carousel: ResolvedCarouselConfig? {
        guard type == "Carousel" else { return nil }
        return ResolvedCarouselConfig(id: id, properties: properties)
    }

    public init(
        type: String,
        id: String? = nil,
        part: String? = nil,
        motion: ResolvedMotionConfig? = nil,
        shimmer: ResolvedShimmerConfig? = nil,
        sequence: CompiledSequence? = nil,
        children: [ScreenNode]? = nil,
        child: ScreenNode? = nil,
        properties: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.id = id
        self.part = part
        self.motion = motion
        self.shimmer = shimmer
        self.sequence = sequence
        self.children = children
        self.child = child.map(BoxedScreenNode.init)
        self.properties = properties
    }

    /// Recursively collects all `type` tags present in this node subtree (including nested `Match` branches).
    public func collectNodeTypes(into set: inout Set<String>) {
        set.insert(type)
        if let child = child?.value {
            child.collectNodeTypes(into: &set)
        }
        if let children {
            for entry in children {
                entry.collectNodeTypes(into: &set)
            }
        }
        if let sequence {
            for entry in sequence.children {
                entry.collectNodeTypes(into: &set)
            }
        }
        for (_, value) in properties {
            Self.collectTypes(in: value, into: &set)
        }
    }

    private static func collectTypes(in value: JSONValue, into set: inout Set<String>) {
        switch value {
        case .object(let dict):
            if let type = dict["type"]?.stringValue {
                set.insert(type)
            }
            for entry in dict.values {
                collectTypes(in: entry, into: &set)
            }
        case .array(let items):
            for entry in items {
                collectTypes(in: entry, into: &set)
            }
        default:
            break
        }
    }
}

/// Indirect value wrapper enabling recursive `ScreenNode` value types.
public final class BoxedScreenNode: Sendable, Equatable {
    public let value: ScreenNode

    public init(_ value: ScreenNode) {
        self.value = value
    }

    public static func == (lhs: BoxedScreenNode, rhs: BoxedScreenNode) -> Bool {
        lhs.value == rhs.value
    }
}

extension ScreenNode: Codable {
    private static let reservedKeys: Set<String> = [
        "type", "id", "part", "motion", "shimmer", "shimmerMs", "children", "child"
    ]

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode([String: JSONValue].self)

        guard let type = raw["type"]?.stringValue, !type.isEmpty else {
            throw DecodingError.dataCorruptedError(
                in: single,
                debugDescription: "ScreenNode missing required string field 'type'"
            )
        }

        self.type = type
        self.id = raw["id"]?.stringValue
        self.part = raw["part"]?.stringValue

        let jsonDecoder = JSONDecoder()
        if let motionValue = raw["motion"], motionValue != .null {
            let data = try JSONEncoder().encode(motionValue)
            self.motion = try jsonDecoder.decode(ResolvedMotionConfig.self, from: data)
        } else {
            self.motion = nil
        }

        if let shimmerValue = raw["shimmer"], shimmerValue != .null {
            switch shimmerValue {
            case .bool(let enabled):
                if enabled {
                    let duration = raw["shimmerMs"]?.intValue ?? ResolvedShimmerConfig.defaultDurationMs
                    self.shimmer = ResolvedShimmerConfig(enabled: true, shimmerMs: duration)
                } else {
                    self.shimmer = nil
                }
            case .object(let obj):
                let enabled = obj["enabled"]?.boolValue ?? obj["shimmer"]?.boolValue ?? true
                let duration = obj["shimmerMs"]?.intValue
                    ?? raw["shimmerMs"]?.intValue
                    ?? ResolvedShimmerConfig.defaultDurationMs
                self.shimmer = ResolvedShimmerConfig(enabled: enabled, shimmerMs: duration)
            default:
                self.shimmer = nil
            }
        } else {
            self.shimmer = nil
        }

        if type == "Sequence" {
            let data = try JSONEncoder().encode(raw)
            self.sequence = try jsonDecoder.decode(CompiledSequence.self, from: data)
        } else {
            self.sequence = nil
        }

        if let childrenValue = raw["children"], childrenValue != .null {
            if case .array(let items) = childrenValue {
                let data = try JSONEncoder().encode(items)
                self.children = try jsonDecoder.decode([ScreenNode].self, from: data)
            } else {
                self.children = nil
            }
        } else {
            self.children = nil
        }

        if let childValue = raw["child"], childValue != .null {
            let data = try JSONEncoder().encode(childValue)
            self.child = BoxedScreenNode(try jsonDecoder.decode(ScreenNode.self, from: data))
        } else {
            self.child = nil
        }

        var extra: [String: JSONValue] = [:]
        extra.reserveCapacity(raw.count)
        for (key, value) in raw where !Self.reservedKeys.contains(key) {
            extra[key] = value
        }
        self.properties = extra
    }

    public func encode(to encoder: Encoder) throws {
        var dict = properties
        dict["type"] = .string(type)
        if let id { dict["id"] = .string(id) }
        if let part { dict["part"] = .string(part) }
        if let motion {
            let data = try JSONEncoder().encode(motion)
            dict["motion"] = try JSONDecoder().decode(JSONValue.self, from: data)
        }
        if let shimmer {
            dict["shimmer"] = .bool(shimmer.enabled)
            if shimmer.enabled {
                dict["shimmerMs"] = .int(Int64(shimmer.shimmerMs))
            }
        }
        if let children {
            let data = try JSONEncoder().encode(children)
            dict["children"] = try JSONDecoder().decode(JSONValue.self, from: data)
        }
        if let child {
            let data = try JSONEncoder().encode(child.value)
            dict["child"] = try JSONDecoder().decode(JSONValue.self, from: data)
        }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

/// Typed `ScreenHeader` section wrapper preserving unknown properties.
public struct ScreenHeaderSection: Sendable, Equatable {
    public let type: String
    public let visible: Bool?
    public let title: JSONValue?
    public let leading: ScreenNode?
    public let trailing: ScreenNode?
    public let properties: [String: JSONValue]

    public init(
        type: String = "ScreenHeader",
        visible: Bool? = nil,
        title: JSONValue? = nil,
        leading: ScreenNode? = nil,
        trailing: ScreenNode? = nil,
        properties: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.visible = visible
        self.title = title
        self.leading = leading
        self.trailing = trailing
        self.properties = properties
    }
}

extension ScreenHeaderSection: Codable {
    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode([String: JSONValue].self)
        self.type = raw["type"]?.stringValue ?? "ScreenHeader"
        self.visible = raw["visible"]?.boolValue
        self.title = raw["title"]

        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()
        if let leadingVal = raw["leading"], case .object(let dict) = leadingVal, dict["type"]?.stringValue != nil {
            self.leading = try jsonDecoder.decode(ScreenNode.self, from: jsonEncoder.encode(leadingVal))
        } else {
            self.leading = nil
        }
        if let trailingVal = raw["trailing"], case .object(let dict) = trailingVal, dict["type"]?.stringValue != nil {
            self.trailing = try jsonDecoder.decode(ScreenNode.self, from: jsonEncoder.encode(trailingVal))
        } else {
            self.trailing = nil
        }
        var extra = raw
        extra.removeValue(forKey: "type")
        extra.removeValue(forKey: "visible")
        extra.removeValue(forKey: "title")
        if self.leading != nil { extra.removeValue(forKey: "leading") }
        if self.trailing != nil { extra.removeValue(forKey: "trailing") }
        self.properties = extra
    }

    public func encode(to encoder: Encoder) throws {
        var dict = properties
        dict["type"] = .string(type)
        if let visible { dict["visible"] = .bool(visible) }
        if let title { dict["title"] = title }
        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()
        if let leading {
            dict["leading"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(leading))
        }
        if let trailing {
            dict["trailing"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(trailing))
        }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

/// Typed `ScreenBody` section wrapper preserving unknown properties.
public struct ScreenBodySection: Sendable, Equatable {
    public let type: String
    public let scrollable: Bool?
    public let child: ScreenNode?
    public let properties: [String: JSONValue]

    public init(
        type: String = "ScreenBody",
        scrollable: Bool? = nil,
        child: ScreenNode? = nil,
        properties: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.scrollable = scrollable
        self.child = child
        self.properties = properties
    }
}

extension ScreenBodySection: Codable {
    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode([String: JSONValue].self)
        self.type = raw["type"]?.stringValue ?? "ScreenBody"
        self.scrollable = raw["scrollable"]?.boolValue
        if let childVal = raw["child"], childVal != .null {
            self.child = try JSONDecoder().decode(ScreenNode.self, from: JSONEncoder().encode(childVal))
        } else {
            self.child = nil
        }
        var extra = raw
        extra.removeValue(forKey: "type")
        extra.removeValue(forKey: "scrollable")
        extra.removeValue(forKey: "child")
        self.properties = extra
    }

    public func encode(to encoder: Encoder) throws {
        var dict = properties
        dict["type"] = .string(type)
        if let scrollable { dict["scrollable"] = .bool(scrollable) }
        if let child {
            dict["child"] = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(child))
        }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

/// Typed `ScreenFooter` section wrapper preserving unknown properties.
public struct ScreenFooterSection: Sendable, Equatable {
    public let type: String
    public let child: ScreenNode?
    public let properties: [String: JSONValue]

    public init(
        type: String = "ScreenFooter",
        child: ScreenNode? = nil,
        properties: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.child = child
        self.properties = properties
    }
}

extension ScreenFooterSection: Codable {
    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode([String: JSONValue].self)
        self.type = raw["type"]?.stringValue ?? "ScreenFooter"
        if let childVal = raw["child"], childVal != .null {
            self.child = try JSONDecoder().decode(ScreenNode.self, from: JSONEncoder().encode(childVal))
        } else {
            self.child = nil
        }
        var extra = raw
        extra.removeValue(forKey: "type")
        extra.removeValue(forKey: "child")
        self.properties = extra
    }

    public func encode(to encoder: Encoder) throws {
        var dict = properties
        dict["type"] = .string(type)
        if let child {
            dict["child"] = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(child))
        }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

/// Typed `<AutoNavigate>` descriptor on a resolved Screen.
public struct ResolvedAutoNavigate: Codable, Sendable, Equatable {
    public let after: Double?
    public let action: [String: JSONValue]
    public let raw: [String: JSONValue]

    public init(after: Double? = nil, action: [String: JSONValue] = [:], raw: [String: JSONValue] = [:]) {
        self.after = after
        self.action = action
        self.raw = raw
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let dict = try single.decode([String: JSONValue].self)
        self.raw = dict
        self.after = dict["after"]?.doubleValue
        self.action = dict["action"]?.objectValue ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}

/// Typed `onAppear` descriptor on a resolved Screen.
public struct ResolvedScreenOnAppear: Codable, Sendable, Equatable {
    public let action: [String: JSONValue]
    public let delayMs: Double

    public init(action: [String: JSONValue], delayMs: Double = 0) {
        self.action = action
        self.delayMs = (delayMs.isFinite && delayMs >= 0) ? delayMs : 0
    }

    private enum CodingKeys: String, CodingKey {
        case action
        case delayMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.action = try container.decodeIfPresent([String: JSONValue].self, forKey: .action) ?? [:]
        if let rawDelay = try container.decodeIfPresent(Double.self, forKey: .delayMs),
           rawDelay.isFinite,
           rawDelay >= 0 {
            self.delayMs = rawDelay
        } else {
            self.delayMs = 0
        }
    }
}

/// Lossless resolved Screen model within a `ResolvedFlow`.
public struct ResolvedScreen: Sendable, Equatable {
    public let type: String
    public let id: String
    public let presentation: ScreenPresentation?
    public let defaultPackage: String?
    public let statusBarStyle: String?
    public let gates: [JSONValue]
    public let header: ScreenHeaderSection?
    public let body: ScreenBodySection?
    public let footer: ScreenFooterSection?
    public let autoNavigate: ResolvedAutoNavigate?
    public let onAppear: ResolvedScreenOnAppear?
    public let additionalFields: [String: JSONValue]

    public init(
        type: String = "Screen",
        id: String,
        presentation: ScreenPresentation? = nil,
        defaultPackage: String? = nil,
        statusBarStyle: String? = nil,
        gates: [JSONValue] = [],
        header: ScreenHeaderSection? = nil,
        body: ScreenBodySection? = nil,
        footer: ScreenFooterSection? = nil,
        autoNavigate: ResolvedAutoNavigate? = nil,
        onAppear: ResolvedScreenOnAppear? = nil,
        additionalFields: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.id = id
        self.presentation = presentation
        self.defaultPackage = defaultPackage
        self.statusBarStyle = statusBarStyle
        self.gates = gates
        self.header = header
        self.body = body
        self.footer = footer
        self.autoNavigate = autoNavigate
        self.onAppear = onAppear
        self.additionalFields = additionalFields
    }

    public func collectNodeTypes(into set: inout Set<String>) {
        set.insert(type)
        if let header {
            set.insert(header.type)
            header.leading?.collectNodeTypes(into: &set)
            header.trailing?.collectNodeTypes(into: &set)
        }
        if let body {
            set.insert(body.type)
            body.child?.collectNodeTypes(into: &set)
        }
        if let footer {
            set.insert(footer.type)
            footer.child?.collectNodeTypes(into: &set)
        }
    }
}

extension ResolvedScreen: Codable {
    private static let knownKeys: Set<String> = [
        "type", "id", "presentation", "defaultPackage", "statusBarStyle",
        "gates", "header", "body", "footer", "autoNavigate", "onAppear"
    ]

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode([String: JSONValue].self)

        guard let id = raw["id"]?.stringValue, !id.isEmpty else {
            throw DecodingError.dataCorruptedError(
                in: single,
                debugDescription: "ResolvedScreen missing required string field 'id'"
            )
        }

        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()

        self.type = raw["type"]?.stringValue ?? "Screen"
        self.id = id
        self.presentation = raw["presentation"]?.stringValue.map(ScreenPresentation.init(rawValue:))
        self.defaultPackage = raw["defaultPackage"]?.stringValue
        self.statusBarStyle = raw["statusBarStyle"]?.stringValue
        if case .array(let gateItems) = raw["gates"] {
            self.gates = gateItems
        } else {
            self.gates = []
        }

        if let headerVal = raw["header"], headerVal != .null {
            self.header = try jsonDecoder.decode(ScreenHeaderSection.self, from: jsonEncoder.encode(headerVal))
        } else {
            self.header = nil
        }
        if let bodyVal = raw["body"], bodyVal != .null {
            self.body = try jsonDecoder.decode(ScreenBodySection.self, from: jsonEncoder.encode(bodyVal))
        } else {
            self.body = nil
        }
        if let footerVal = raw["footer"], footerVal != .null {
            self.footer = try jsonDecoder.decode(ScreenFooterSection.self, from: jsonEncoder.encode(footerVal))
        } else {
            self.footer = nil
        }
        if let autoNavVal = raw["autoNavigate"], autoNavVal != .null {
            self.autoNavigate = try jsonDecoder.decode(ResolvedAutoNavigate.self, from: jsonEncoder.encode(autoNavVal))
        } else {
            self.autoNavigate = nil
        }
        if let onAppearVal = raw["onAppear"], onAppearVal != .null {
            self.onAppear = try jsonDecoder.decode(ResolvedScreenOnAppear.self, from: jsonEncoder.encode(onAppearVal))
        } else {
            self.onAppear = nil
        }

        var extra: [String: JSONValue] = [:]
        for (key, value) in raw where !Self.knownKeys.contains(key) {
            extra[key] = value
        }
        self.additionalFields = extra
    }

    public func encode(to encoder: Encoder) throws {
        var dict = additionalFields
        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()
        dict["type"] = .string(type)
        dict["id"] = .string(id)
        if let presentation { dict["presentation"] = .string(presentation.rawValue) }
        if let defaultPackage { dict["defaultPackage"] = .string(defaultPackage) }
        if let statusBarStyle { dict["statusBarStyle"] = .string(statusBarStyle) }
        dict["gates"] = .array(gates)
        if let header {
            dict["header"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(header))
        }
        if let body {
            dict["body"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(body))
        }
        if let footer {
            dict["footer"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(footer))
        }
        if let autoNavigate {
            dict["autoNavigate"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(autoNavigate))
        }
        if let onAppear {
            dict["onAppear"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(onAppear))
        }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

/// Lossless, strongly-typed envelope for a compiled `Flow` document.
/// Tolerates unknown future optional fields without losing them on round-trip.
public struct ResolvedFlow: Sendable, Equatable {
    public let type: String
    public let schemaVersion: String
    public let compilerDigest: String
    public let minSdkVersion: String
    public let capabilities: [String]
    public let id: String
    public let language: String
    public let direction: TextDirection
    public let storeWords: StoreWords?
    public let entry: String
    public let state: [StateVarDeclaration]
    public let decorations: [JSONValue]
    public let screens: [ResolvedScreen]
    public let additionalFields: [String: JSONValue]

    public init(
        type: String = "Flow",
        schemaVersion: String,
        compilerDigest: String,
        minSdkVersion: String,
        capabilities: [String],
        id: String,
        language: String,
        direction: TextDirection,
        storeWords: StoreWords? = nil,
        entry: String,
        state: [StateVarDeclaration] = [],
        decorations: [JSONValue] = [],
        screens: [ResolvedScreen],
        additionalFields: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.schemaVersion = schemaVersion
        self.compilerDigest = compilerDigest
        self.minSdkVersion = minSdkVersion
        self.capabilities = capabilities
        self.id = id
        self.language = language
        self.direction = direction
        self.storeWords = storeWords
        self.entry = entry
        self.state = state
        self.decorations = decorations
        self.screens = screens
        self.additionalFields = additionalFields
    }

    public func screen(withId screenId: String) -> ResolvedScreen? {
        screens.first { $0.id == screenId }
    }

    public func allNodeTypes() -> Set<String> {
        var result: Set<String> = []
        for screen in screens {
            screen.collectNodeTypes(into: &result)
        }
        return result
    }
}

extension ResolvedFlow: Codable {
    private static let knownKeys: Set<String> = [
        "type", "schemaVersion", "compilerDigest", "minSdkVersion", "capabilities",
        "id", "language", "direction", "storeWords", "entry", "state", "decorations", "screens"
    ]

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode([String: JSONValue].self)

        func requiredString(_ key: String) throws -> String {
            guard let value = raw[key]?.stringValue, !value.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "ResolvedFlow missing required string field '\(key)'"
                )
            }
            return value
        }

        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()

        self.type = raw["type"]?.stringValue ?? "Flow"
        self.schemaVersion = try requiredString("schemaVersion")
        self.compilerDigest = try requiredString("compilerDigest")
        self.minSdkVersion = try requiredString("minSdkVersion")
        self.capabilities = raw["capabilities"]?.stringArrayValue ?? []
        self.id = try requiredString("id")
        self.language = try requiredString("language")

        let dirRaw = raw["direction"]?.stringValue ?? "ltr"
        guard let direction = TextDirection(rawValue: dirRaw) else {
            throw DecodingError.dataCorruptedError(
                in: single,
                debugDescription: "Invalid ResolvedFlow direction '\(dirRaw)'"
            )
        }
        self.direction = direction

        if let wordsVal = raw["storeWords"], wordsVal != .null {
            self.storeWords = try jsonDecoder.decode(StoreWords.self, from: jsonEncoder.encode(wordsVal))
        } else {
            self.storeWords = nil
        }

        self.entry = try requiredString("entry")

        if let stateVal = raw["state"], stateVal != .null {
            self.state = try jsonDecoder.decode([StateVarDeclaration].self, from: jsonEncoder.encode(stateVal))
        } else {
            self.state = []
        }

        if case .array(let decoItems) = raw["decorations"] {
            self.decorations = decoItems
        } else {
            self.decorations = []
        }

        if let screensVal = raw["screens"], screensVal != .null {
            self.screens = try jsonDecoder.decode([ResolvedScreen].self, from: jsonEncoder.encode(screensVal))
        } else {
            self.screens = []
        }

        var extra: [String: JSONValue] = [:]
        for (key, value) in raw where !Self.knownKeys.contains(key) {
            extra[key] = value
        }
        self.additionalFields = extra
    }

    public func encode(to encoder: Encoder) throws {
        var dict = additionalFields
        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()
        dict["type"] = .string(type)
        dict["schemaVersion"] = .string(schemaVersion)
        dict["compilerDigest"] = .string(compilerDigest)
        dict["minSdkVersion"] = .string(minSdkVersion)
        dict["capabilities"] = .array(capabilities.map(JSONValue.string))
        dict["id"] = .string(id)
        dict["language"] = .string(language)
        dict["direction"] = .string(direction.rawValue)
        if let storeWords {
            dict["storeWords"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(storeWords))
        }
        dict["entry"] = .string(entry)
        dict["state"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(state))
        dict["decorations"] = .array(decorations)
        dict["screens"] = try jsonDecoder.decode(JSONValue.self, from: jsonEncoder.encode(screens))

        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}
