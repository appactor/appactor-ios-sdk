import Foundation

// MARK: - Public Experiment Models

/// Delivery target linked to an assigned experiment variant.
public enum AppActorExperimentTarget: Sendable, Codable, Equatable {
    case offering(offeringId: String)
    case screen(screenRevisionId: String)
    case remoteConfig(remoteConfigValueId: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case offeringId
        case screenRevisionId
        case remoteConfigValueId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "offering":
            self = .offering(offeringId: try container.decode(String.self, forKey: .offeringId))
        case "screen":
            self = .screen(screenRevisionId: try container.decode(String.self, forKey: .screenRevisionId))
        case "remote_config":
            self = .remoteConfig(remoteConfigValueId: try container.decode(String.self, forKey: .remoteConfigValueId))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown experiment target type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .offering(let offeringId):
            try container.encode("offering", forKey: .type)
            try container.encode(offeringId, forKey: .offeringId)
        case .screen(let screenRevisionId):
            try container.encode("screen", forKey: .type)
            try container.encode(screenRevisionId, forKey: .screenRevisionId)
        case .remoteConfig(let remoteConfigValueId):
            try container.encode("remote_config", forKey: .type)
            try container.encode(remoteConfigValueId, forKey: .remoteConfigValueId)
        }
    }

    init?(dto: AppActorExperimentEvaluationEntryDTO.TargetRef?) {
        guard let dto else { return nil }
        switch dto.type {
        case "offering":
            guard let offeringId = dto.offeringId, !offeringId.isEmpty else { return nil }
            self = .offering(offeringId: offeringId)
        case "screen":
            guard let screenRevisionId = dto.screenRevisionId, !screenRevisionId.isEmpty else { return nil }
            self = .screen(screenRevisionId: screenRevisionId)
        case "remote_config":
            guard let remoteConfigValueId = dto.remoteConfigValueId, !remoteConfigValueId.isEmpty else { return nil }
            self = .remoteConfig(remoteConfigValueId: remoteConfigValueId)
        default:
            return nil
        }
    }

    /// Associated offering ID when ``target`` is `.offering(offeringId:)`, otherwise `nil`.
    public var offeringId: String? {
        if case .offering(let offeringId) = self { return offeringId }
        return nil
    }
}

/// The result of an A/B test assignment.
///
/// Contains the experiment and variant details, including the typed payload
/// and optional target that can be used to drive offerings, screens, or feature flags.
///
/// Prefer ``AppActor/experiment(_:)``,
/// which wraps this in an ``AppActorExperiment`` that is never `nil`.
public struct AppActorExperimentAssignment: Sendable, Codable, Equatable {
    /// The unique identifier of the experiment.
    public let experimentId: String
    /// The developer-defined key for the experiment (e.g. `"onboarding_v2"`).
    public let experimentKey: String
    /// The unique identifier of the assigned variant.
    public let variantId: String
    /// The developer-defined key for the variant (e.g. `"new_flow"`).
    public let variantKey: String
    /// The variant's typed payload value.
    public let payload: AppActorConfigValue
    /// The declared value type of the payload.
    public let valueType: AppActorConfigValueType
    /// ISO 8601 timestamp of when the assignment was created.
    public let assignedAt: String
    /// Optional delivery target linked to this variant (`offering`, `screen`, `remoteConfig`).
    public let target: AppActorExperimentTarget?
    /// `true` when the assigned variant represents an experiment holdout group.
    public let isHoldout: Bool
    /// Server exposure tracking mode (e.g. `"explicit"` when SDK exposure reporting is expected).
    public let exposureMode: String?
    /// Whether the SDK should report an explicit exposure when this assignment is served.
    public let shouldReportExposure: Bool
    /// Opaque proof for reporting this assignment when it does not fit in the sticky header.
    public let exposureToken: String?

    public init(
        experimentId: String,
        experimentKey: String,
        variantId: String,
        variantKey: String,
        payload: AppActorConfigValue,
        valueType: AppActorConfigValueType,
        assignedAt: String,
        target: AppActorExperimentTarget? = nil,
        isHoldout: Bool = false,
        exposureMode: String? = nil,
        shouldReportExposure: Bool = false,
        exposureToken: String? = nil
    ) {
        self.experimentId = experimentId
        self.experimentKey = experimentKey
        self.variantId = variantId
        self.variantKey = variantKey
        self.payload = payload
        self.valueType = valueType
        self.assignedAt = assignedAt
        self.target = target
        self.isHoldout = isHoldout
        self.exposureMode = exposureMode
        self.shouldReportExposure = shouldReportExposure
        self.exposureToken = exposureToken
    }

    /// Whether reading or applying this assignment qualifies for explicit exposure reporting.
    var needsExplicitExposureReport: Bool {
        exposureMode == "explicit" && shouldReportExposure && !isHoldout
    }
}

/// A user's standing in one experiment — always returned, also when the user is not in it,
/// so callers never unwrap. Use ``AppActor/experiment(_:)``.
public struct AppActorExperiment: Sendable, Equatable {
    /// The developer-defined experiment key this was resolved for.
    public let experimentKey: String
    /// The raw assignment; `nil` when the user is not in the experiment (not targeted, not running, …).
    public let assignment: AppActorExperimentAssignment?

    public init(experimentKey: String, assignment: AppActorExperimentAssignment?) {
        self.experimentKey = experimentKey
        self.assignment = assignment
    }

    /// `true` when the user has a variant in this experiment.
    public var isEnrolled: Bool { assignment != nil }
    /// The assigned variant's key (e.g. `"control"`), or `nil` when not enrolled.
    public var variantKey: String? { assignment?.variantKey }
    /// The variant's payload; `.null` when not enrolled.
    public var payload: AppActorConfigValue { assignment?.payload ?? .null }
    /// The variant's delivery target (`offering`, `screen`, `remoteConfig`), or `nil` if unset.
    public var target: AppActorExperimentTarget? { assignment?.target }
    /// `true` when enrolled in a holdout variant.
    public var isHoldout: Bool { assignment?.isHoldout ?? false }

    /// `true` when the user is enrolled in the variant with this key.
    public func isVariant(_ variantKey: String) -> Bool { assignment?.variantKey == variantKey }

    /// The payload as a `Bool`, or `defaultValue` when not enrolled or not a boolean.
    public func boolValue(default defaultValue: Bool) -> Bool { payload.boolValue ?? defaultValue }
    /// The payload as a `String`, or `defaultValue` when not enrolled or not a string.
    public func stringValue(default defaultValue: String) -> String { payload.stringValue ?? defaultValue }
    /// The payload as an `Int`, or `defaultValue` when not enrolled or not a whole number.
    public func intValue(default defaultValue: Int) -> Int { payload.intValue ?? defaultValue }
    /// The payload as a `Double`, or `defaultValue` when not enrolled or not a number.
    public func doubleValue(default defaultValue: Double) -> Double { payload.doubleValue ?? defaultValue }
    /// A key of a JSON payload: `experiment["title"]?.stringValue`.
    public subscript(key: String) -> AppActorConfigValue? { payload[key] }
}
