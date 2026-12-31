import Foundation

/// Backup-excluded disk persistence for verified `catalog-v1` manifest snapshots.
/// Enforces `calibratedTimestamp() < expiresAt` on every read so expired manifests
/// are never treated as valid online state.
actor ScreenManifestStore {
    static let maxClockBackwardDrift: TimeInterval = 300

    static func isExpired(signedAt: TimeInterval, expiresAt: TimeInterval, now: TimeInterval) -> Bool {
        !(signedAt <= now + maxClockBackwardDrift && now < expiresAt)
    }

    /// Returns `true` when `keyId` is absent or present in the active keyring.
    static func isKeyAllowed(_ keyId: String?, allowedKeyIds: Set<String>) -> Bool {
        guard let keyId else { return true }
        return allowedKeyIds.contains(keyId)
    }

    private let namespace: ScreenStorageNamespace
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(namespace: ScreenStorageNamespace) {
        self.namespace = namespace
    }

    struct LoadedManifest: Sendable {
        let record: PersistedManifestRecord
        let manifest: PublicScreenManifest
        let isExpired: Bool

        var snapshot: ManifestSnapshot {
            var snapshot = ManifestSnapshot(
                manifest: manifest, etag: record.etag, bodySha256: record.bodySha256,
                signedAt: record.signedAt, expiresAt: record.expiresAt,
                keyId: record.keyId, contentChanged: false
            )
            snapshot.isStaleIfError = isExpired
            return snapshot
        }

        /// Expiry permits revalidation, but a clock rollback or a retired key does not.
        func canRevalidate(now: TimeInterval, allowedKeyIds: Set<String>) -> Bool {
            record.signedAt <= now + ScreenManifestStore.maxClockBackwardDrift
                && ScreenManifestStore.isKeyAllowed(record.keyId, allowedKeyIds: allowedKeyIds)
        }
    }

    /// Loads a manifest record from disk, validating namespace binding, body SHA-256, ETag, and JSON decoding.
    /// Returns `nil` if missing, corrupt, tampered, or mismatched. Expired records are flagged via `isExpired`.
    func loadRecord(now: TimeInterval) -> LoadedManifest? {
        let url = namespace.manifestFileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let record = try? decoder.decode(PersistedManifestRecord.self, from: data) else {
            return nil
        }

        guard record.apiKeySha256 == namespace.apiKeySha256,
              record.environment == namespace.environment,
              ScreenHex.isLowercaseHex(record.bodySha256, count: 64),
              ScreenHex.sha256Hex(record.rawBody) == record.bodySha256,
              ScreenETag.weakMatch(record.etag, "\"\(record.bodySha256)\""),
              record.signedAt.isFinite,
              record.expiresAt.isFinite,
              record.expiresAt > record.signedAt,
              record.expiresAt - record.signedAt <= 86400 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        guard let envelope = try? decoder.decode(APIResponseEnvelope<PublicScreenManifest>.self, from: record.rawBody),
              envelope.data.schemaVersion == 1,
              envelope.data.environment == namespace.environment else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        let isExpired = Self.isExpired(signedAt: record.signedAt, expiresAt: record.expiresAt, now: now)
        return LoadedManifest(record: record, manifest: envelope.data, isExpired: isExpired)
    }

    private struct PersistedBlockedRevisionsRecord: Codable, Sendable {
        let apiKeySha256: String
        let environment: ScreenEnvironment
        let blockedRevisionIds: [String]
    }

    /// Persists a freshly verified manifest snapshot atomically without backups.
    func save(_ record: PersistedManifestRecord) throws {
        guard record.apiKeySha256 == namespace.apiKeySha256,
              record.environment == namespace.environment else {
            throw ScreenError.failed("Manifest namespace mismatch.")
        }
        let encoded = try encoder.encode(record)
        try writeAtomically(encoded, to: namespace.manifestFileURL, tempPrefix: ".manifest-tmp-")
    }

    /// Loads persisted blocked revision IDs (independent of manifest expiry).
    func loadBlockedRevisions() -> Set<String> {
        let url = namespace.blockedRevisionsFileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let record = try? decoder.decode(PersistedBlockedRevisionsRecord.self, from: data) else {
            return []
        }
        guard record.apiKeySha256 == namespace.apiKeySha256,
              record.environment == namespace.environment else {
            try? FileManager.default.removeItem(at: url)
            return []
        }
        return Set(record.blockedRevisionIds.map { $0.lowercased() })
    }

    /// Persists blocked revision IDs atomically without clobbering the active manifest snapshot.
    func saveBlockedRevisions(_ ids: Set<String>) throws {
        let record = PersistedBlockedRevisionsRecord(
            apiKeySha256: namespace.apiKeySha256,
            environment: namespace.environment,
            blockedRevisionIds: ids.map { $0.lowercased() }.sorted()
        )
        let encoded = try encoder.encode(record)
        try writeAtomically(encoded, to: namespace.blockedRevisionsFileURL, tempPrefix: ".blocked-tmp-")
    }

    func clear() {
        try? FileManager.default.removeItem(at: namespace.manifestFileURL)
        try? FileManager.default.removeItem(at: namespace.blockedRevisionsFileURL)
    }

    private func writeAtomically(_ data: Data, to destination: URL, tempPrefix: String) throws {
        try ScreenStorageNamespace.ensureNoBackupDirectory(namespace.rootDirectory)
        let tempURL = namespace.rootDirectory.appendingPathComponent("\(tempPrefix)\(UUID().uuidString)", isDirectory: false)
        do {
            try data.write(to: tempURL, options: ScreenStorageNamespace.protectedWriteOptions)
            if Darwin.rename(tempURL.path, destination.path) != 0 {
                let errnoCode = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw POSIXError(POSIXErrorCode(rawValue: errnoCode) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
