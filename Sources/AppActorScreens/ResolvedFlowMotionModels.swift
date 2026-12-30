import Foundation

/// Named easing curves defined by `motion@1`.
public enum MotionCurveName: String, Codable, Sendable, Equatable, CaseIterable {
    case linear
    case easeIn
    case easeOut
    case easeInOut
    case spring
}

/// Enter animation presets defined by `motion@1`. Tolerates unknown future presets.
public enum EnterMotionPreset: Sendable, Equatable, Hashable {
    case none
    case fade
    case rise
    case drop
    case scale
    case slideLeading
    case slideTrailing
    case other(String)

    public var rawValue: String {
        switch self {
        case .none: return "none"
        case .fade: return "fade"
        case .rise: return "rise"
        case .drop: return "drop"
        case .scale: return "scale"
        case .slideLeading: return "slideLeading"
        case .slideTrailing: return "slideTrailing"
        case .other(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "none": self = .none
        case "fade": self = .fade
        case "rise": self = .rise
        case "drop": self = .drop
        case "scale": self = .scale
        case "slideLeading": self = .slideLeading
        case "slideTrailing": self = .slideTrailing
        default: self = .other(rawValue)
        }
    }
}

extension EnterMotionPreset: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Ambient animation presets defined by `motion@1`. Tolerates unknown future presets.
public enum AmbientMotionPreset: Sendable, Equatable, Hashable {
    case none
    case float
    case pulse
    case breathe
    case spin
    case other(String)

    public var rawValue: String {
        switch self {
        case .none: return "none"
        case .float: return "float"
        case .pulse: return "pulse"
        case .breathe: return "breathe"
        case .spin: return "spin"
        case .other(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "none": self = .none
        case "float": self = .float
        case "pulse": self = .pulse
        case "breathe": self = .breathe
        case "spin": self = .spin
        default: self = .other(rawValue)
        }
    }
}

extension AmbientMotionPreset: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ResolvedEnterMotion: Codable, Sendable, Equatable {
    public let preset: EnterMotionPreset
    public let durationMs: Int
    public let delayMs: Int
    public let curve: MotionCurveName

    public init(
        preset: EnterMotionPreset,
        durationMs: Int = 320,
        delayMs: Int = 0,
        curve: MotionCurveName = .easeOut
    ) {
        self.preset = preset
        self.durationMs = durationMs
        self.delayMs = delayMs
        self.curve = curve
    }
}

public struct ResolvedAmbientMotion: Codable, Sendable, Equatable {
    public let preset: AmbientMotionPreset
    public let periodMs: Int

    public init(preset: AmbientMotionPreset, periodMs: Int = 2400) {
        self.preset = preset
        self.periodMs = periodMs
    }
}

public struct ResolvedMotionConfig: Codable, Sendable, Equatable {
    public let enter: ResolvedEnterMotion?
    public let ambient: ResolvedAmbientMotion?

    public init(enter: ResolvedEnterMotion? = nil, ambient: ResolvedAmbientMotion? = nil) {
        self.enter = enter
        self.ambient = ambient
    }
}

/// Shimmer effect configuration resolved from either flat `shimmer` + `shimmerMs` fields or a nested object.
public struct ResolvedShimmerConfig: Codable, Sendable, Equatable {
    public static let defaultDurationMs = 1800

    public let enabled: Bool
    public let shimmerMs: Int

    public init(enabled: Bool = true, shimmerMs: Int = defaultDurationMs) {
        self.enabled = enabled
        self.shimmerMs = shimmerMs
    }
}

public enum MarqueeDirection: String, Codable, Sendable, Equatable {
    case leading
    case trailing
}

public struct ResolvedMarqueeConfig: Sendable, Equatable {
    public let speed: Double
    public let direction: MarqueeDirection
    public let spacing: Double
    public let pauseOnTouch: Bool
    public let accessibilityLabel: String?
    public let testTag: String?

    public init(
        speed: Double = 40,
        direction: MarqueeDirection = .leading,
        spacing: Double = 12,
        pauseOnTouch: Bool = true,
        accessibilityLabel: String? = nil,
        testTag: String? = nil
    ) {
        self.speed = speed
        self.direction = direction
        self.spacing = spacing
        self.pauseOnTouch = pauseOnTouch
        self.accessibilityLabel = accessibilityLabel
        self.testTag = testTag
    }

    init(from properties: [String: JSONValue]) {
        self.speed = properties["speed"]?.doubleValue ?? 40
        if let rawDir = properties["direction"]?.stringValue,
           let parsed = MarqueeDirection(rawValue: rawDir) {
            self.direction = parsed
        } else {
            self.direction = .leading
        }
        self.spacing = properties["spacing"]?.doubleValue ?? 12
        self.pauseOnTouch = properties["pauseOnTouch"]?.boolValue ?? true
        self.accessibilityLabel = properties["accessibilityLabel"]?.stringValue
        self.testTag = properties["testTag"]?.stringValue
    }
}

public enum CarouselTransition: String, Codable, Sendable, Equatable {
    case slide
    case fade
}

public struct ResolvedCarouselIndicator: Codable, Sendable, Equatable {
    public let color: JSONValue?
    public let currentColor: JSONValue?
    public let dotSize: Double?
    public let height: Double?
    public let spacing: Double?

    public init(
        color: JSONValue? = nil,
        currentColor: JSONValue? = nil,
        dotSize: Double? = nil,
        height: Double? = nil,
        spacing: Double? = nil
    ) {
        self.color = color
        self.currentColor = currentColor
        self.dotSize = dotSize
        self.height = height
        self.spacing = spacing
    }
}

public struct ResolvedCarouselConfig: Sendable, Equatable {
    public let id: String?
    public let accessibilityLabel: String?
    public let indicator: ResolvedCarouselIndicator?
    public let autoPlayIntervalMs: Int?
    public let loop: Bool
    public let transition: CarouselTransition
    public let transitionMs: Int
    public let showIndicators: Bool
    public let swipeEnabled: Bool
    public let fillsHeight: Bool
    public let stateVar: String?
    public let testTag: String?

    public init(
        id: String? = nil,
        accessibilityLabel: String? = nil,
        indicator: ResolvedCarouselIndicator? = nil,
        autoPlayIntervalMs: Int? = nil,
        loop: Bool = false,
        transition: CarouselTransition = .slide,
        transitionMs: Int = 320,
        showIndicators: Bool = true,
        swipeEnabled: Bool = true,
        fillsHeight: Bool = false,
        stateVar: String? = nil,
        testTag: String? = nil
    ) {
        self.id = id
        self.accessibilityLabel = accessibilityLabel
        self.indicator = indicator
        self.autoPlayIntervalMs = autoPlayIntervalMs
        self.loop = loop
        self.transition = transition
        self.transitionMs = transitionMs
        self.showIndicators = showIndicators
        self.swipeEnabled = swipeEnabled
        self.fillsHeight = fillsHeight
        self.stateVar = stateVar
        self.testTag = testTag
    }

    init(id: String?, properties: [String: JSONValue]) {
        self.id = id
        self.accessibilityLabel = properties["accessibilityLabel"]?.stringValue
        if let rawIndicator = properties["indicator"]?.objectValue {
            self.indicator = ResolvedCarouselIndicator(
                color: rawIndicator["color"],
                currentColor: rawIndicator["currentColor"],
                dotSize: rawIndicator["dotSize"]?.doubleValue,
                height: rawIndicator["height"]?.doubleValue,
                spacing: rawIndicator["spacing"]?.doubleValue
            )
        } else {
            self.indicator = nil
        }
        self.autoPlayIntervalMs = properties["autoPlayIntervalMs"]?.intValue
        self.loop = properties["loop"]?.boolValue ?? false
        if let rawTransition = properties["transition"]?.stringValue,
           let parsed = CarouselTransition(rawValue: rawTransition) {
            self.transition = parsed
        } else {
            self.transition = .slide
        }
        self.transitionMs = properties["transitionMs"]?.intValue ?? 320
        self.showIndicators = properties["showIndicators"]?.boolValue ?? true
        self.swipeEnabled = properties["swipeEnabled"]?.boolValue ?? true
        self.fillsHeight = properties["fillsHeight"]?.boolValue ?? properties["fillHeight"]?.boolValue ?? false
        self.stateVar = properties["stateVar"]?.stringValue
        self.testTag = properties["testTag"]?.stringValue
    }
}

/// Value stored in compiled `<Sequence>` part initial states and track endpoints.
public enum SequenceMotionValue: Sendable, Equatable {
    case number(Double)
    case colorPair(AdaptiveHexPair)
    case null

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var colorPairValue: AdaptiveHexPair? {
        if case .colorPair(let pair) = self { return pair }
        return nil
    }
}

extension SequenceMotionValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let int = try? container.decode(Int64.self) {
            self = .number(Double(int))
        } else if let double = try? container.decode(Double.self) {
            self = .number(double)
        } else if let pair = try? container.decode(AdaptiveHexPair.self) {
            self = .colorPair(pair)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported Sequence motion value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value):
            if let exact = Int64(exactly: value) {
                try container.encode(exact)
            } else {
                try container.encode(value)
            }
        case .colorPair(let pair):
            try container.encode(pair)
        case .null:
            try container.encodeNil()
        }
    }
}

public struct CompiledSequencePart: Codable, Sendable, Equatable {
    public let index: Int
    public let name: String
    public let tag: String
    public let initial: [String: SequenceMotionValue]

    public init(index: Int, name: String, tag: String, initial: [String: SequenceMotionValue]) {
        self.index = index
        self.name = name
        self.tag = tag
        self.initial = initial
    }
}

public struct CompiledSequenceTrack: Codable, Sendable, Equatable {
    public let partIndex: Int
    public let property: String
    public let from: SequenceMotionValue
    public let to: SequenceMotionValue
    public let startMs: Double
    public let endMs: Double
    public let curve: MotionCurveName

    public init(
        partIndex: Int,
        property: String,
        from: SequenceMotionValue,
        to: SequenceMotionValue,
        startMs: Double,
        endMs: Double,
        curve: MotionCurveName
    ) {
        self.partIndex = partIndex
        self.property = property
        self.from = from
        self.to = to
        self.startMs = startMs
        self.endMs = endMs
        self.curve = curve
    }
}

public struct CompiledSequencePhase: Codable, Sendable, Equatable {
    public let index: Int
    public let name: String
    public let startMs: Double
    public let moveEndMs: Double
    public let endMs: Double
    public let durationMs: Double
    public let holdMs: Double
    public let curve: MotionCurveName
    public let tracks: [CompiledSequenceTrack]

    public init(
        index: Int,
        name: String,
        startMs: Double,
        moveEndMs: Double,
        endMs: Double,
        durationMs: Double,
        holdMs: Double,
        curve: MotionCurveName,
        tracks: [CompiledSequenceTrack]
    ) {
        self.index = index
        self.name = name
        self.startMs = startMs
        self.moveEndMs = moveEndMs
        self.endMs = endMs
        self.durationMs = durationMs
        self.holdMs = holdMs
        self.curve = curve
        self.tracks = tracks
    }
}

/// Compiled `<Sequence>` motion stage model.
public struct CompiledSequence: Codable, Sendable, Equatable {
    public let viewWidth: Double
    public let viewHeight: Double
    public let loop: Bool
    public let playWhenVisible: Bool
    public let stillPhase: String?
    public let stillSampleMs: Double?
    public let totalDurationMs: Double
    public let hasControlledMorph: Bool
    public let children: [ScreenNode]
    public let parts: [CompiledSequencePart]
    public let phases: [CompiledSequencePhase]

    private enum CodingKeys: String, CodingKey {
        case viewWidth, viewHeight, loop, playWhenVisible, stillPhase, stillSampleMs
        case totalDurationMs, hasControlledMorph, children, parts, phases
    }

    public init(
        viewWidth: Double = 0,
        viewHeight: Double = 0,
        loop: Bool = true,
        playWhenVisible: Bool = true,
        stillPhase: String? = nil,
        stillSampleMs: Double? = nil,
        totalDurationMs: Double = 0,
        hasControlledMorph: Bool = false,
        children: [ScreenNode] = [],
        parts: [CompiledSequencePart] = [],
        phases: [CompiledSequencePhase] = []
    ) {
        self.viewWidth = viewWidth
        self.viewHeight = viewHeight
        self.loop = loop
        self.playWhenVisible = playWhenVisible
        self.stillPhase = stillPhase
        self.stillSampleMs = stillSampleMs
        self.totalDurationMs = totalDurationMs
        self.hasControlledMorph = hasControlledMorph
        self.children = children
        self.parts = parts
        self.phases = phases
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.viewWidth = try container.decodeIfPresent(Double.self, forKey: .viewWidth) ?? 0
        self.viewHeight = try container.decodeIfPresent(Double.self, forKey: .viewHeight) ?? 0
        self.loop = try container.decodeIfPresent(Bool.self, forKey: .loop) ?? false
        self.playWhenVisible = try container.decodeIfPresent(Bool.self, forKey: .playWhenVisible) ?? true
        self.stillPhase = try container.decodeIfPresent(String.self, forKey: .stillPhase)
        self.stillSampleMs = try container.decodeIfPresent(Double.self, forKey: .stillSampleMs)
        self.totalDurationMs = try container.decodeIfPresent(Double.self, forKey: .totalDurationMs) ?? 0
        self.hasControlledMorph = try container.decodeIfPresent(Bool.self, forKey: .hasControlledMorph) ?? false
        self.children = try container.decodeIfPresent([ScreenNode].self, forKey: .children) ?? []
        self.parts = try container.decodeIfPresent([CompiledSequencePart].self, forKey: .parts) ?? []
        self.phases = try container.decodeIfPresent([CompiledSequencePhase].self, forKey: .phases) ?? []
    }
}

