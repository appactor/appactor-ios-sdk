import Foundation

/// Rejection or match reason for an evaluated placement campaign.
public enum CampaignEvaluationReason: String, Codable, Sendable, Equatable {
    case matched
    case inactiveStatus = "inactive_status"
    case beforeStart = "before_start"
    case afterEnd = "after_end"
    case countryMismatch = "country_mismatch"
    case platformMismatch = "platform_mismatch"
    case versionBelowMin = "version_below_min"
    case versionAboveMax = "version_above_max"
    case missingEntitlement = "missing_entitlement"
    case attributeMismatch = "attribute_mismatch"
    case frequencyCapReached = "frequency_cap_reached"
    case lowerPriorityThanMatch = "lower_priority_than_match"
    case missingTarget = "missing_target"
    case blockedRevision = "blocked_revision"
    case notActiveInCatalog = "not_active_in_catalog"
}

public enum PlacementDecisionReason: String, Codable, Sendable, Equatable {
    case matched
    case noCampaigns = "no_campaigns"
    case noMatchingCampaign = "no_matching_campaign"
}

public struct EvaluatedCampaign: Sendable, Equatable {
    public let campaignId: String
    public let name: String
    public let priority: Int
    public let matched: Bool
    public let reason: CampaignEvaluationReason

    public init(campaignId: String, name: String, priority: Int, matched: Bool, reason: CampaignEvaluationReason) {
        self.campaignId = campaignId
        self.name = name
        self.priority = priority
        self.matched = matched
        self.reason = reason
    }
}

public struct PlacementEvaluationContext: Sendable, Equatable {
    public let now: TimeInterval
    public let country: String?
    public let appVersion: String?
    public let platform: String
    public let entitlements: Set<String>
    public let attributes: [String: JSONValue]
    public let campaignImpressions: [String: Int]

    public init(
        now: TimeInterval,
        country: String? = nil,
        appVersion: String? = nil,
        platform: String = "ios",
        entitlements: Set<String> = [],
        attributes: [String: JSONValue] = [:],
        campaignImpressions: [String: Int] = [:]
    ) {
        self.now = now
        self.country = country
        self.appVersion = appVersion
        self.platform = platform
        self.entitlements = entitlements
        self.attributes = attributes
        self.campaignImpressions = campaignImpressions
    }
}

public struct PlacementEvaluationResult: Sendable, Equatable {
    public let matched: PublicScreenManifestCampaign?
    public let decisionReason: PlacementDecisionReason
    public let evaluatedCampaigns: [EvaluatedCampaign]

    public init(
        matched: PublicScreenManifestCampaign?,
        decisionReason: PlacementDecisionReason,
        evaluatedCampaigns: [EvaluatedCampaign]
    ) {
        self.matched = matched
        self.decisionReason = decisionReason
        self.evaluatedCampaigns = evaluatedCampaigns
    }
}

/// Pure, zero-I/O placement campaign rule evaluator.
public enum PlacementRuleEngine {
    private static let leadingVersionRegex = try! NSRegularExpression(pattern: #"^v?(\d+(?:\.\d+)*)"#, options: [.caseInsensitive])

    /// Evaluates placement campaigns sorted by `(priority ASC, id ASC)` in UTF-16/ASCII code-unit order.
    public static func evaluate(
        campaigns: [PublicScreenManifestCampaign],
        entries: [String: ScreenCatalogEntry],
        blockedRevisionIds: Set<String>,
        context: PlacementEvaluationContext
    ) -> PlacementEvaluationResult {
        guard !campaigns.isEmpty else {
            return PlacementEvaluationResult(matched: nil, decisionReason: .noCampaigns, evaluatedCampaigns: [])
        }

        let sorted = campaigns.sorted { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.id.utf16.lexicographicallyPrecedes(rhs.id.utf16)
        }

        let blockedLower = Set(blockedRevisionIds.map { $0.lowercased() })
        let normalizedCountry = normalizeCountry(context.country)
        let normalizedPlatform = normalizePlatform(context.platform)
        let appVersionSegments = context.appVersion.flatMap { parseLeadingVersionSegments($0) }

        var matched: PublicScreenManifestCampaign?
        var evaluated: [EvaluatedCampaign] = []
        evaluated.reserveCapacity(sorted.count)

        for campaign in sorted {
            if matched != nil {
                evaluated.append(
                    EvaluatedCampaign(
                        campaignId: campaign.id,
                        name: campaign.name,
                        priority: campaign.priority,
                        matched: false,
                        reason: .lowerPriorityThanMatch
                    )
                )
                continue
            }

            if let rejection = evaluateEligibility(
                campaign: campaign,
                entries: entries,
                blockedLower: blockedLower,
                normalizedCountry: normalizedCountry,
                normalizedPlatform: normalizedPlatform,
                appVersionSegments: appVersionSegments,
                context: context
            ) {
                evaluated.append(
                    EvaluatedCampaign(
                        campaignId: campaign.id,
                        name: campaign.name,
                        priority: campaign.priority,
                        matched: false,
                        reason: rejection
                    )
                )
            } else {
                matched = campaign
                evaluated.append(
                    EvaluatedCampaign(
                        campaignId: campaign.id,
                        name: campaign.name,
                        priority: campaign.priority,
                        matched: true,
                        reason: .matched
                    )
                )
            }
        }

        return PlacementEvaluationResult(
            matched: matched,
            decisionReason: matched == nil ? .noMatchingCampaign : .matched,
            evaluatedCampaigns: evaluated
        )
    }

    /// Compares leading numeric version segments (`^v?(\d+(?:\.\d+)*)`), ignoring pre-release suffixes
    /// and padding missing trailing segments with `0`. Returns `nil` when either input is invalid.
    public static func compareVersions(_ lhs: String, _ rhs: String) -> Int? {
        guard let a = parseLeadingVersionSegments(lhs),
              let b = parseLeadingVersionSegments(rhs) else {
            return nil
        }
        return compareSegments(a, b)
    }

    /// Extracts leading numeric version segments (with an optional leading `v`).
    static func parseLeadingVersionSegments(_ raw: String) -> [Int]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = leadingVersionRegex.firstMatch(in: trimmed, options: [], range: range),
              match.numberOfRanges >= 2,
              let groupRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        var segments: [Int] = []
        for part in trimmed[groupRange].split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, let value = Int(part) else { return nil }
            segments.append(value)
        }
        return segments.isEmpty ? nil : segments
    }

    private static func compareSegments(_ a: [Int], _ b: [Int]) -> Int {
        let length = max(a.count, b.count)
        for index in 0..<length {
            let lhs = index < a.count ? a[index] : 0
            let rhs = index < b.count ? b[index] : 0
            if lhs > rhs { return 1 }
            if lhs < rhs { return -1 }
        }
        return 0
    }

    private static func evaluateEligibility(
        campaign: PublicScreenManifestCampaign,
        entries: [String: ScreenCatalogEntry],
        blockedLower: Set<String>,
        normalizedCountry: String?,
        normalizedPlatform: String?,
        appVersionSegments: [Int]?,
        context: PlacementEvaluationContext
    ) -> CampaignEvaluationReason? {
        // Ignore older experiment-scoped campaigns during evaluation.
        guard campaign.targetExperimentId == nil else { return .missingTarget }
        guard !campaign.variants.isEmpty else { return .missingTarget }

        let weightedVariants = campaign.variants.filter { $0.weightBp > 0 }
        guard !weightedVariants.isEmpty else { return .missingTarget }

        var hasMissingOrMismatch = false
        for variant in weightedVariants {
            if blockedLower.contains(variant.revisionId.lowercased()) {
                return .blockedRevision
            }
            guard let entry = entries[variant.screenId] else {
                hasMissingOrMismatch = true
                continue
            }
            if blockedLower.contains(entry.revisionId.lowercased()) {
                return .blockedRevision
            }
            if entry.screenRowId != variant.screenRowId
                || entry.buildId != variant.buildId
                || entry.revisionId != variant.revisionId {
                hasMissingOrMismatch = true
            }
        }
        if hasMissingOrMismatch {
            return .notActiveInCatalog
        }

        // Half-open window: startsAt <= now < endsAt. Unparseable bounds fail closed.
        if let startsAtRaw = campaign.startsAt {
            guard let startsAt = OfflinePackV2Verifier.parseISO8601(startsAtRaw),
                  context.now >= startsAt.timeIntervalSince1970 else {
                return .beforeStart
            }
        }
        if let endsAtRaw = campaign.endsAt {
            guard let endsAt = OfflinePackV2Verifier.parseISO8601(endsAtRaw),
                  context.now < endsAt.timeIntervalSince1970 else {
                return .afterEnd
            }
        }

        let rules = campaign.targetingRules

        if let countries = rules.countries, !countries.isEmpty {
            guard let normalizedCountry,
                  countries.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == normalizedCountry }) else {
                return .countryMismatch
            }
        }

        if let platforms = rules.platforms, !platforms.isEmpty {
            guard let normalizedPlatform,
                  platforms.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedPlatform }) else {
                return .platformMismatch
            }
        }

        if let minRaw = rules.appVersionMin {
            guard let appVersionSegments,
                  let minSegments = parseLeadingVersionSegments(minRaw),
                  compareSegments(appVersionSegments, minSegments) >= 0 else {
                return .versionBelowMin
            }
        }

        if let maxRaw = rules.appVersionMax {
            guard let appVersionSegments,
                  let maxSegments = parseLeadingVersionSegments(maxRaw),
                  compareSegments(appVersionSegments, maxSegments) <= 0 else {
                return .versionAboveMax
            }
        }

        if let requiredEntitlements = rules.entitlements, !requiredEntitlements.isEmpty {
            for required in requiredEntitlements where !context.entitlements.contains(required) {
                return .missingEntitlement
            }
        }

        if let requiredAttributes = rules.attributes, !requiredAttributes.isEmpty {
            for (key, expected) in requiredAttributes {
                guard let actual = context.attributes[key],
                      strictAttributeEquals(actual, expected) else {
                    return .attributeMismatch
                }
            }
        }

        if let cap = campaign.frequencyCap {
            if cap.maxImpressions <= 0 || cap.windowSeconds <= 0 {
                return .frequencyCapReached
            }
            let impressions = context.campaignImpressions[campaign.id] ?? 0
            if impressions >= cap.maxImpressions {
                return .frequencyCapReached
            }
        }

        return nil
    }

    /// Strict typed equality without coercing `Bool` <-> `Int`/`Double` or `String` <-> `Bool`/`Number`.
    static func strictAttributeEquals(_ lhs: JSONValue, _ rhs: JSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)):
            return a.utf16.elementsEqual(b.utf16)
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            return a.isFinite && b.isFinite && a == b
        case (.int(let a), .double(let b)):
            return b.isFinite && Int64(exactly: b) == a
        case (.double(let a), .int(let b)):
            return a.isFinite && Int64(exactly: a) == b
        default:
            return false
        }
    }

    private static func normalizeCountry(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.uppercased()
    }

    private static func normalizePlatform(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }
}
