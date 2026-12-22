import Foundation

// MARK: - AppActorOffering

/// A named group of packages presented to the user.
///
/// Used in both local mode (configured via DSL) and payment mode (server-driven).
/// In local mode, `lookupKey` is `nil` and `isCurrent` is determined by the container.
/// In payment mode, all fields are populated from the server response.
public struct AppActorOffering: Sendable, Identifiable, Hashable, Codable {

    /// Server-assigned offering identifier.
    public let id: String

    /// Display name. Non-optional — local mode always has it; payment mode falls back to id in adapter.
    public let displayName: String

    /// Whether this is the current (default) offering.
    public let isCurrent: Bool

    /// Lookup key for programmatic access. `nil` in local mode. Prefer ``offeringKey``.
    public let lookupKey: String?

    /// The developer-defined key of this offering — the "lookup key" in the dashboard,
    /// e.g. `"onboarding"`. Falls back to ``id`` for local-mode offerings, which have no key.
    public var offeringKey: String { lookupKey ?? id }

    /// Optional metadata from the server.
    public let metadata: [String: String]?

    /// Packages in this offering, sorted by position.
    public let packages: [AppActorPackage]

    // MARK: - Quick-Access Helpers

    /// The first package with type `.monthly`, if any.
    public var monthly: AppActorPackage? { packages.first { $0.packageType == .monthly } }

    /// The first package with type `.annual`, if any.
    public var annual: AppActorPackage? { packages.first { $0.packageType == .annual } }

    /// The first package with type `.weekly`, if any.
    public var weekly: AppActorPackage? { packages.first { $0.packageType == .weekly } }

    /// The first package with type `.sixMonth`, if any.
    public var sixMonth: AppActorPackage? { packages.first { $0.packageType == .sixMonth } }

    /// The first package with type `.threeMonth`, if any.
    public var threeMonth: AppActorPackage? { packages.first { $0.packageType == .threeMonth } }

    /// The first package with type `.twoMonth`, if any.
    public var twoMonth: AppActorPackage? { packages.first { $0.packageType == .twoMonth } }

    /// The first package with type `.lifetime`, if any.
    public var lifetime: AppActorPackage? { packages.first { $0.packageType == .lifetime } }

    /// Returns the package matching the given type, or `nil`.
    public func package(for type: AppActorPackageType) -> AppActorPackage? {
        packages.first { $0.packageType == type }
    }

    /// Returns the package whose ``AppActorPackage/lookupKey`` strictly matches `lookupKey`,
    /// or `nil` if `lookupKey` is empty/blank or no package matches.
    ///
    /// Performs a case-sensitive exact match against ``AppActorPackage/lookupKey`` only —
    /// never falls back to ``AppActorPackage/id``, ``AppActorPackage/packageType``,
    /// ``AppActorPackage/productId``, or another package in the offering.
    public func package(lookupKey: String) -> AppActorPackage? {
        guard !lookupKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return packages.first { $0.lookupKey == lookupKey }
    }

    public static func == (lhs: AppActorOffering, rhs: AppActorOffering) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    // MARK: - Codable
    //
    // `AppActorPackage` is fully Codable, so the public Codable conformance round-trips
    // the complete offering — including `packages` — for third-party persistence/serialization.
    // The SDK's own offerings disk cache does NOT use this conformance: it serializes the
    // network DTO (see `AppActorOfferingsManager.CachedPayload`) and re-enriches packages from
    // StoreKit on load. `packages` decodes with a `[]` default so JSON persisted by older
    // versions (which omitted the key) still decodes successfully.

    private enum CodingKeys: String, CodingKey {
        case id, displayName, isCurrent, lookupKey, metadata, packages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        isCurrent = (try? c.decodeIfPresent(Bool.self, forKey: .isCurrent)) ?? false
        lookupKey = try? c.decodeIfPresent(String.self, forKey: .lookupKey)
        metadata = try? c.decodeIfPresent([String: String].self, forKey: .metadata)
        packages = (try? c.decodeIfPresent([AppActorPackage].self, forKey: .packages)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(isCurrent, forKey: .isCurrent)
        try c.encodeIfPresent(lookupKey, forKey: .lookupKey)
        try c.encodeIfPresent(metadata, forKey: .metadata)
        try c.encode(packages, forKey: .packages)
    }

    // MARK: - Internal Memberwise Init

    /// Internal init for SDK adapters (local mode and payment mode adapters).
    /// Not part of the public API — SDK consumers receive offerings from `AppActor`.
    init(
        id: String,
        displayName: String,
        isCurrent: Bool,
        lookupKey: String?,
        metadata: [String: String]?,
        packages: [AppActorPackage]
    ) {
        self.id = id
        self.displayName = displayName
        self.isCurrent = isCurrent
        self.lookupKey = lookupKey
        self.metadata = metadata
        self.packages = packages
    }

    func mapPackages(_ transform: (AppActorPackage) -> AppActorPackage) -> AppActorOffering {
        AppActorOffering(
            id: id,
            displayName: displayName,
            isCurrent: isCurrent,
            lookupKey: lookupKey,
            metadata: metadata,
            packages: packages.map(transform)
        )
    }
}

// MARK: - AppActorOfferings

/// Container for all available offerings, with a designated `.current` offering.
///
/// Used in both local mode and payment mode. `productEntitlements` is populated
/// only in payment mode (server-driven); it is `nil` in local mode.
public struct AppActorOfferings: Sendable, Codable {

    /// The current (default) offering, if set.
    public let current: AppActorOffering?

    /// All offerings keyed by their developer-defined ``AppActorOffering/offeringKey``
    /// (falling back to server `id` when no lookup key is set).
    ///
    /// Matches ``offering(_:)`` and the `offerings["key"]` subscript. For a list sorted with
    /// current first, use ``allOfferings``.
    public let all: [String: AppActorOffering]

    /// Every offering as a list: the current one first, then by ``AppActorOffering/offeringKey``.
    public var allOfferings: [AppActorOffering] {
        all.values.sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            return lhs.offeringKey < rhs.offeringKey
        }
    }

    /// Maps backend-defined product entitlement keys to entitlement identifiers.
    /// Used for offline entitlement derivation from active StoreKit transactions.
    /// `nil` in local mode; populated in payment mode.
    public let productEntitlements: [String: [String]]?

    /// How this offerings data was verified.
    public let verification: AppActorVerificationResult

    /// Returns the offering with the given server ID, or `nil`.
    public func offering(id: String) -> AppActorOffering? {
        all.values.first { $0.id == id } ?? all[id]
    }

    /// Returns the offering with the given ``AppActorOffering/offeringKey``, or `nil`.
    ///
    /// ```swift
    /// let onboarding = offerings.offering("onboarding")
    /// ```
    public func offering(_ offeringKey: String) -> AppActorOffering? {
        all[offeringKey] ?? all.values.first { $0.offeringKey == offeringKey }
    }

    /// `offerings["onboarding"]` — same as ``offering(_:)``.
    public subscript(offeringKey: String) -> AppActorOffering? {
        offering(offeringKey)
    }

    // MARK: - Internal Init

    private enum CodingKeys: String, CodingKey {
        case current, all, productEntitlements, verification
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.current = try container.decodeIfPresent(AppActorOffering.self, forKey: .current)
        let decodedAll = try container.decode([String: AppActorOffering].self, forKey: .all)
        var keyedAll: [String: AppActorOffering] = [:]
        keyedAll.reserveCapacity(decodedAll.count)
        for (_, offering) in decodedAll {
            keyedAll[offering.offeringKey] = offering
        }
        self.all = keyedAll
        self.productEntitlements = try container.decodeIfPresent([String: [String]].self, forKey: .productEntitlements)
        self.verification = (try? container.decodeIfPresent(AppActorVerificationResult.self, forKey: .verification)) ?? .notRequested
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(current, forKey: .current)
        try container.encode(all, forKey: .all)
        try container.encodeIfPresent(productEntitlements, forKey: .productEntitlements)
        try container.encode(verification, forKey: .verification)
    }

    init(
        current: AppActorOffering?,
        all: [String: AppActorOffering],
        productEntitlements: [String: [String]]? = nil,
        verification: AppActorVerificationResult = .notRequested
    ) {
        self.current = current
        self.all = all
        self.productEntitlements = productEntitlements
        self.verification = verification
    }

    /// Returns a copy where the offering matching `targetOfferingId` is promoted to ``current``
    /// (`isCurrent == true`), keeping every entry in ``all`` intact.
    func applyingExperimentOfferingOverride(targetOfferingId: String?) -> AppActorOfferings {
        guard let targetOfferingId, !targetOfferingId.isEmpty,
              let matched = offering(id: targetOfferingId) else {
            return self
        }
        var updatedAll: [String: AppActorOffering] = [:]
        updatedAll.reserveCapacity(all.count)
        var promotedCurrent: AppActorOffering?
        for (key, offering) in all {
            let isSelected = (offering.id == matched.id)
            let updated = AppActorOffering(
                id: offering.id,
                displayName: offering.displayName,
                isCurrent: isSelected,
                lookupKey: offering.lookupKey,
                metadata: offering.metadata,
                packages: offering.packages
            )
            updatedAll[key] = updated
            if isSelected {
                promotedCurrent = updated
            }
        }
        return AppActorOfferings(
            current: promotedCurrent ?? matched,
            all: updatedAll,
            productEntitlements: productEntitlements,
            verification: verification
        )
    }

    func clearingIntroOfferEligibility() -> AppActorOfferings {
        AppActorOfferings(
            current: current?.mapPackages { $0.clearingIntroOfferEligibility() },
            all: all.mapValues { $0.mapPackages { $0.clearingIntroOfferEligibility() } },
            productEntitlements: productEntitlements,
            verification: verification
        )
    }
}
