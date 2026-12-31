import Foundation

/// Bounded, PII-free screen attribution context attached to purchase receipts.
///
/// Exact camelCase JSON keys are preserved with `JSONEncoder.useDefaultKeys` and
/// optional fields are omitted when `nil` via `encodeIfPresent`.
@_spi(AppActorScreens)
public struct AppActorScreenContext: Codable, Sendable, Equatable {
    public let placementId: String?
    public let campaignId: String?
    public let variantId: String?
    public let splitVersion: Int?
    public let presentationId: String?
    public let screenId: String?
    public let revisionId: String?
    public let buildId: String?
    public let environment: String?
    public let packageKey: String?
    public let stepId: String?

    public init(
        placementId: String? = nil,
        campaignId: String? = nil,
        variantId: String? = nil,
        splitVersion: Int? = nil,
        presentationId: String? = nil,
        screenId: String? = nil,
        revisionId: String? = nil,
        buildId: String? = nil,
        environment: String? = nil,
        packageKey: String? = nil,
        stepId: String? = nil
    ) {
        self.placementId = placementId
        self.campaignId = campaignId
        self.variantId = variantId
        self.splitVersion = splitVersion
        self.presentationId = presentationId
        self.screenId = screenId
        self.revisionId = revisionId
        self.buildId = buildId
        self.environment = environment
        self.packageKey = packageKey
        self.stepId = stepId
    }

    private enum CodingKeys: String, CodingKey {
        case placementId
        case campaignId
        case variantId
        case splitVersion
        case presentationId
        case screenId
        case revisionId
        case buildId
        case environment
        case packageKey
        case stepId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.placementId = try container.decodeIfPresent(String.self, forKey: .placementId)
        self.campaignId = try container.decodeIfPresent(String.self, forKey: .campaignId)
        self.variantId = try container.decodeIfPresent(String.self, forKey: .variantId)
        self.splitVersion = try container.decodeIfPresent(Int.self, forKey: .splitVersion)
        self.presentationId = try container.decodeIfPresent(String.self, forKey: .presentationId)
        self.screenId = try container.decodeIfPresent(String.self, forKey: .screenId)
        self.revisionId = try container.decodeIfPresent(String.self, forKey: .revisionId)
        self.buildId = try container.decodeIfPresent(String.self, forKey: .buildId)
        self.environment = try container.decodeIfPresent(String.self, forKey: .environment)
        self.packageKey = try container.decodeIfPresent(String.self, forKey: .packageKey)
        self.stepId = try container.decodeIfPresent(String.self, forKey: .stepId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(placementId, forKey: .placementId)
        try container.encodeIfPresent(campaignId, forKey: .campaignId)
        try container.encodeIfPresent(variantId, forKey: .variantId)
        try container.encodeIfPresent(splitVersion, forKey: .splitVersion)
        try container.encodeIfPresent(presentationId, forKey: .presentationId)
        try container.encodeIfPresent(screenId, forKey: .screenId)
        try container.encodeIfPresent(revisionId, forKey: .revisionId)
        try container.encodeIfPresent(buildId, forKey: .buildId)
        try container.encodeIfPresent(environment, forKey: .environment)
        try container.encodeIfPresent(packageKey, forKey: .packageKey)
        try container.encodeIfPresent(stepId, forKey: .stepId)
    }
}
