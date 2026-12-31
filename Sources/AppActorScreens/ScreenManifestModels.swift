import Foundation

/// Recursive JSON value preserving integer vs floating-point distinction for canonical signing.
public enum JSONValue: Sendable, Equatable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var stringArrayValue: [String]? {
        guard case .array(let items) = self else { return nil }
        var strings: [String] = []
        strings.reserveCapacity(items.count)
        for item in items {
            guard case .string(let value) = item else { return nil }
            strings.append(value)
        }
        return strings
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// Typed targeting rules for placement campaigns, retaining any unknown fields in `raw`.
public struct ScreenTargetingRules: Codable, Sendable, Equatable {
    public let countries: [String]?
    public let appVersionMin: String?
    public let appVersionMax: String?
    public let platforms: [String]?
    public let entitlements: [String]?
    public let attributes: [String: JSONValue]?
    public let raw: [String: JSONValue]

    public init(
        countries: [String]? = nil,
        appVersionMin: String? = nil,
        appVersionMax: String? = nil,
        platforms: [String]? = nil,
        entitlements: [String]? = nil,
        attributes: [String: JSONValue]? = nil,
        raw: [String: JSONValue] = [:]
    ) {
        self.countries = countries
        self.appVersionMin = appVersionMin
        self.appVersionMax = appVersionMax
        self.platforms = platforms
        self.entitlements = entitlements
        self.attributes = attributes
        var merged = raw
        if let countries, merged["countries"] == nil {
            merged["countries"] = .array(countries.map(JSONValue.string))
        }
        if let appVersionMin, merged["appVersionMin"] == nil {
            merged["appVersionMin"] = .string(appVersionMin)
        }
        if let appVersionMax, merged["appVersionMax"] == nil {
            merged["appVersionMax"] = .string(appVersionMax)
        }
        if let platforms, merged["platforms"] == nil {
            merged["platforms"] = .array(platforms.map(JSONValue.string))
        }
        if let entitlements, merged["entitlements"] == nil {
            merged["entitlements"] = .array(entitlements.map(JSONValue.string))
        }
        if let attributes, merged["attributes"] == nil {
            merged["attributes"] = .object(attributes)
        }
        self.raw = merged
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let dict = try container.decode([String: JSONValue].self)
        self.raw = dict
        self.countries = dict["countries"]?.stringArrayValue
        self.appVersionMin = dict["appVersionMin"]?.stringValue
        self.appVersionMax = dict["appVersionMax"]?.stringValue
        self.platforms = dict["platforms"]?.stringArrayValue
        self.entitlements = dict["entitlements"]?.stringArrayValue
        self.attributes = dict["attributes"]?.objectValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}

public struct ScreenFrequencyCap: Codable, Sendable, Equatable {
    public let maxImpressions: Int
    public let windowSeconds: Int

    public init(maxImpressions: Int, windowSeconds: Int) {
        self.maxImpressions = maxImpressions
        self.windowSeconds = windowSeconds
    }
}

public struct ScreenBuildArtifact: Codable, Sendable, Equatable {
    public let language: String
    public let r2Key: String
    public let jsonSha256: String
    public let gzipSha256: String
    public let jsonBytes: Int
    public let gzipBytes: Int
    public let verifiedAt: String

    public init(
        language: String,
        r2Key: String,
        jsonSha256: String,
        gzipSha256: String,
        jsonBytes: Int,
        gzipBytes: Int,
        verifiedAt: String
    ) {
        self.language = language
        self.r2Key = r2Key
        self.jsonSha256 = jsonSha256
        self.gzipSha256 = gzipSha256
        self.jsonBytes = jsonBytes
        self.gzipBytes = gzipBytes
        self.verifiedAt = verifiedAt
    }
}

public struct ScreenCatalogEntry: Codable, Sendable, Equatable {
    public let screenRowId: String
    public let buildId: String
    public let revisionId: String
    public let revisionNumber: Int
    public let schemaVersion: String
    public let compilerVersion: String
    public let compilerDigest: String
    public let minSdkVersion: String
    public let capabilities: [String]
    public let sourceLanguage: String
    public let languages: [String]
    public let cdnNamespace: String
    public let artifacts: [String: ScreenBuildArtifact]
    public let assetIds: [String]
    public let screenRefs: [String]
    public let publishContentHash: String

    public init(
        screenRowId: String,
        buildId: String,
        revisionId: String,
        revisionNumber: Int,
        schemaVersion: String,
        compilerVersion: String,
        compilerDigest: String,
        minSdkVersion: String,
        capabilities: [String],
        sourceLanguage: String,
        languages: [String],
        cdnNamespace: String,
        artifacts: [String: ScreenBuildArtifact],
        assetIds: [String],
        screenRefs: [String],
        publishContentHash: String
    ) {
        self.screenRowId = screenRowId
        self.buildId = buildId
        self.revisionId = revisionId
        self.revisionNumber = revisionNumber
        self.schemaVersion = schemaVersion
        self.compilerVersion = compilerVersion
        self.compilerDigest = compilerDigest
        self.minSdkVersion = minSdkVersion
        self.capabilities = capabilities
        self.sourceLanguage = sourceLanguage
        self.languages = languages
        self.cdnNamespace = cdnNamespace
        self.artifacts = artifacts
        self.assetIds = assetIds
        self.screenRefs = screenRefs
        self.publishContentHash = publishContentHash
    }
}

public struct PublicScreenManifestVariant: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let screenId: String
    public let screenRowId: String
    public let revisionId: String
    public let buildId: String
    public let weightBp: Int
    public let position: Int

    public init(
        id: String,
        name: String,
        screenId: String,
        screenRowId: String,
        revisionId: String,
        buildId: String,
        weightBp: Int,
        position: Int
    ) {
        self.id = id
        self.name = name
        self.screenId = screenId
        self.screenRowId = screenRowId
        self.revisionId = revisionId
        self.buildId = buildId
        self.weightBp = weightBp
        self.position = position
    }
}

public struct PublicScreenManifestCampaign: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let priority: Int
    public let targetScreenId: String?
    /// Ignored when decoding older responses. Campaigns with a non-nil `targetExperimentId` are skipped.
    public let targetExperimentId: String?
    public let salt: String
    public let splitVersion: Int
    public let variants: [PublicScreenManifestVariant]
    public let startsAt: String?
    public let endsAt: String?
    public let targetingRules: ScreenTargetingRules
    public let frequencyCap: ScreenFrequencyCap?

    /// Returns `true` only for screen-only placement campaigns with at least one variant.
    public var isEligibleScreenCampaign: Bool {
        targetExperimentId == nil && !variants.isEmpty
    }

    public init(
        id: String,
        name: String,
        priority: Int,
        targetScreenId: String?,
        targetExperimentId: String? = nil,
        salt: String,
        splitVersion: Int,
        variants: [PublicScreenManifestVariant],
        startsAt: String? = nil,
        endsAt: String? = nil,
        targetingRules: ScreenTargetingRules = ScreenTargetingRules(),
        frequencyCap: ScreenFrequencyCap? = nil
    ) {
        self.id = id
        self.name = name
        self.priority = priority
        self.targetScreenId = targetScreenId
        self.targetExperimentId = targetExperimentId
        self.salt = salt
        self.splitVersion = splitVersion
        self.variants = variants
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.targetingRules = targetingRules
        self.frequencyCap = frequencyCap
    }
}

public struct PublicScreenManifestPlacement: Codable, Sendable, Equatable {
    public let id: String
    public let key: String
    public let campaigns: [PublicScreenManifestCampaign]

    /// Campaigns eligible for screen-only evaluation (non-screen campaigns and empty variant lists excluded).
    public var eligibleScreenCampaigns: [PublicScreenManifestCampaign] {
        campaigns.filter(\.isEligibleScreenCampaign)
    }

    public init(id: String, key: String, campaigns: [PublicScreenManifestCampaign]) {
        self.id = id
        self.key = key
        self.campaigns = campaigns
    }
}

public struct PublicScreenManifest: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let environment: ScreenEnvironment
    public let generation: Int
    public let packBaseUrl: String?
    public let blockedRevisionIds: [String]
    public let entries: [String: ScreenCatalogEntry]
    /// Ignored when decoding older responses; never used for screen delivery.
    public let experimentRevisions: [String: ScreenCatalogEntry]?
    public let placements: [PublicScreenManifestPlacement]

    public func isRevisionBlocked(_ revisionId: String) -> Bool {
        let target = revisionId.lowercased()
        return blockedRevisionIds.contains { $0.lowercased() == target }
    }

    public func eligibleCampaigns(forPlacementKey key: String) -> [PublicScreenManifestCampaign] {
        placements.first(where: { $0.key == key })?.eligibleScreenCampaigns ?? []
    }

    public init(
        schemaVersion: Int,
        environment: ScreenEnvironment,
        generation: Int,
        packBaseUrl: String?,
        blockedRevisionIds: [String],
        entries: [String: ScreenCatalogEntry],
        experimentRevisions: [String: ScreenCatalogEntry]? = nil,
        placements: [PublicScreenManifestPlacement]
    ) {
        self.schemaVersion = schemaVersion
        self.environment = environment
        self.generation = generation
        self.packBaseUrl = packBaseUrl
        self.blockedRevisionIds = blockedRevisionIds
        self.entries = entries
        self.experimentRevisions = experimentRevisions
        self.placements = placements
    }
}

/// Verified manifest snapshot paired with signed validator metadata.
/// Content change detection uses `etag` / `bodySha256`, never `generation` alone.
public struct ManifestSnapshot: Sendable, Equatable {
    public let manifest: PublicScreenManifest
    public let etag: String
    public let bodySha256: String
    public let signedAt: TimeInterval
    public let expiresAt: TimeInterval
    public let keyId: String?
    public let contentChanged: Bool
    var isStaleIfError = false

    public init(
        manifest: PublicScreenManifest,
        etag: String,
        bodySha256: String,
        signedAt: TimeInterval,
        expiresAt: TimeInterval,
        keyId: String?,
        contentChanged: Bool
    ) {
        self.manifest = manifest
        self.etag = etag
        self.bodySha256 = bodySha256
        self.signedAt = signedAt
        self.expiresAt = expiresAt
        self.keyId = keyId
        self.contentChanged = contentChanged
    }
}

/// Wire payload returned by `GET /v1/screens/preview`.
public struct ScreenPreviewResolveResult: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let preview: Bool
    public let telemetryDisabled: Bool
    public let experimentAssignmentDisabled: Bool
    public let appId: String
    public let environment: ScreenEnvironment
    public let screenKey: String
    public let language: String
    public let expiresAt: String
    public let packBaseUrl: String?
    public let entry: ScreenCatalogEntry

    public init(
        schemaVersion: Int,
        preview: Bool,
        telemetryDisabled: Bool,
        experimentAssignmentDisabled: Bool,
        appId: String,
        environment: ScreenEnvironment,
        screenKey: String,
        language: String,
        expiresAt: String,
        packBaseUrl: String?,
        entry: ScreenCatalogEntry
    ) {
        self.schemaVersion = schemaVersion
        self.preview = preview
        self.telemetryDisabled = telemetryDisabled
        self.experimentAssignmentDisabled = experimentAssignmentDisabled
        self.appId = appId
        self.environment = environment
        self.screenKey = screenKey
        self.language = language
        self.expiresAt = expiresAt
        self.packBaseUrl = packBaseUrl
        self.entry = entry
    }
}

struct APIResponseEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    let data: T
    let requestId: String?
}

struct PersistedManifestRecord: Codable, Sendable {
    let apiKeySha256: String
    let environment: ScreenEnvironment
    let rawBody: Data
    let etag: String
    let bodySha256: String
    let signedAt: TimeInterval
    let expiresAt: TimeInterval
    let keyId: String?
    let fetchedAt: TimeInterval
}
