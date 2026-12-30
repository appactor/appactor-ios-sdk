import Foundation
@_spi(AppActorScreens) import AppActor

/// Result of deterministic variant selection with optional sticky reuse.
public struct VariantSelection: Sendable, Equatable {
    public let variant: PublicScreenManifestVariant
    public let bucket: Int?
    public let usedStickyAssignment: Bool

    public init(variant: PublicScreenManifestVariant, bucket: Int?, usedStickyAssignment: Bool) {
        self.variant = variant
        self.bucket = bucket
        self.usedStickyAssignment = usedStickyAssignment
    }
}

/// Backup-excluded sticky `variantId` store keyed by `(campaignId, splitVersion)`.
///
/// Selection is strictly read-only: assignments are persisted only when `commitAssignment(...)`
/// is invoked from `PreparedPresentation.commitFirstVisibleFrame()`.
public actor PlacementAssignmentStore {
    private struct PersistedAssignmentsRecord: Codable, Sendable {
        let apiKeySha256: String
        let environment: ScreenEnvironment
        /// `campaignId -> splitVersionString -> variantId`
        let entries: [String: [String: String]]
    }

    private let namespace: ScreenStorageNamespace
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var loaded = false
    private var entries: [String: [String: String]] = [:]
    private let resetRegistration = ScreensResetRegistration()

    public init(namespace: ScreenStorageNamespace) {
        self.namespace = namespace
        resetRegistration.register { [weak self] apiKeySha256 in
            await self?.handleReset(apiKeySha256: apiKeySha256)
        }
    }

    func handleReset(apiKeySha256: String?) {
        guard apiKeySha256 == nil || apiKeySha256 == namespace.apiKeySha256 else { return }
        entries.removeAll()
        loaded = false
        try? FileManager.default.removeItem(at: namespace.assignmentsFileURL)
    }

    /// Selects a weighted variant for `campaign` without writing to disk.
    ///
    /// Reuses an existing sticky `variantId` for `(campaign.id, campaign.splitVersion)` whenever that variant
    /// remains present with `weightBp > 0` (`keep_existing`). Otherwise reselects deterministically via
    /// `MurmurHash3("\(installId):\(salt)", seed: 0) % 10_000`.
    public func selectVariant(
        campaign: PublicScreenManifestCampaign,
        installId: String
    ) -> VariantSelection? {
        guard !installId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let weightedVariants = campaign.variants.filter { $0.weightBp > 0 }
        guard !weightedVariants.isEmpty else {
            return nil
        }

        loadIfNeeded()

        let splitKey = String(campaign.splitVersion)
        if let stickyId = entries[campaign.id]?[splitKey],
           let surviving = weightedVariants.first(where: { $0.id == stickyId }) {
            return VariantSelection(variant: surviving, bucket: nil, usedStickyAssignment: true)
        }

        let weights = weightedVariants.map {
            MurmurHash3.VariantWeight(id: $0.id, weightBp: $0.weightBp, position: $0.position)
        }
        guard let selectedId = MurmurHash3.selectVariant(
            installId: installId,
            salt: campaign.salt,
            variants: weights
        ),
              let selected = weightedVariants.first(where: { $0.id == selectedId }) else {
            return nil
        }
        let bucket = MurmurHash3.bucket(installId: installId, salt: campaign.salt)
        return VariantSelection(variant: selected, bucket: bucket, usedStickyAssignment: false)
    }

    /// Returns the persisted sticky `variantId` for `(campaignId, splitVersion)`, if any.
    public func stickyVariantId(campaignId: String, splitVersion: Int) -> String? {
        loadIfNeeded()
        return entries[campaignId]?[String(splitVersion)]
    }

    /// Persists `(campaignId, splitVersion) -> variantId` atomically into `assignments.json`.
    public func commitAssignment(campaignId: String, splitVersion: Int, variantId: String) throws {
        guard !campaignId.isEmpty, !variantId.isEmpty else { return }
        loadIfNeeded()

        let splitKey = String(splitVersion)
        if entries[campaignId]?[splitKey] == variantId {
            return
        }

        var updated = entries
        var bySplit = updated[campaignId] ?? [:]
        bySplit[splitKey] = variantId
        updated[campaignId] = bySplit

        let record = PersistedAssignmentsRecord(
            apiKeySha256: namespace.apiKeySha256,
            environment: namespace.environment,
            entries: updated
        )
        let data = try encoder.encode(record)
        try ScreenStorageNamespace.writeAtomically(
            data,
            to: namespace.assignmentsFileURL,
            in: namespace.rootDirectory,
            tempPrefix: ".assignments-tmp-"
        )
        entries = updated
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true

        let url = namespace.assignmentsFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        guard let data = try? Data(contentsOf: url),
              let record = try? decoder.decode(PersistedAssignmentsRecord.self, from: data),
              record.apiKeySha256 == namespace.apiKeySha256,
              record.environment == namespace.environment else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        entries = record.entries
    }
}
