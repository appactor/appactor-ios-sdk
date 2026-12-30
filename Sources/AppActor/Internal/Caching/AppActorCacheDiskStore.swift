import Foundation

/// Actor managing file-based persistence of encrypted cache entries.
///
/// Each resource gets its own AES-GCM encrypted file under `Library/Application Support/appactor/http-cache-v2/`.
actor AppActorCacheDiskStore {

    private static let cacheExtension = "cache"
    private let directory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    private static let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    #else
    private static let options: Data.WritingOptions = .atomic
    #endif
    private let openCrypto: @Sendable (Data, String) -> AppActorCacheCryptoOpenResult
    private let sealCrypto: @Sendable (Data, String) -> Data?
    /// Tracks the source of the latest in-session customer write for each resource.
    /// Allows a mutation response whose `serverTime` was stamped at request start to replace an
    /// earlier GET snapshot, while preserving `isSnapshot(_:olderThan:)` ordering against seeded
    /// snapshots and parallel out-of-order mutations.
    enum CustomerWriteSource {
        case seed
        case get
        case mutation
    }

    private var lastCommittedSource: [AppActorCacheResource: CustomerWriteSource] = [:]
    private var lastCommittedEpoch: [AppActorCacheResource: UInt64] = [:]

    enum UpdateTimestampResult {
        case updated(AppActorCacheEntry)
        case etagMismatch
        case missing
    }

    init(
        directory: URL? = nil,
        legacyDirectory: URL? = nil,
        crypto: AppActorCacheCryptoEngine? = nil
    ) {
        let dir = directory ?? Self.defaultDirectory
        self.directory = dir
        if let source = legacyDirectory ?? (directory == nil ? Self.legacyDirectory : nil), source != dir {
            Self.migrate(from: source, to: dir)
        }
        if let crypto {
            self.openCrypto = { data, key in crypto.openResult(data, cacheKey: key) }
            self.sealCrypto = { data, key in crypto.seal(data, cacheKey: key) }
        } else {
            self.openCrypto = { data, key in AppActorCacheCrypto.openResult(data, cacheKey: key) }
            self.sealCrypto = { data, key in AppActorCacheCrypto.seal(data, cacheKey: key) }
        }

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        self.decoder = dec
    }

    // MARK: - CRUD

    func load(_ resource: AppActorCacheResource) -> AppActorCacheEntry? {
        let url = fileURL(for: resource)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: url)
        } catch {
            Log.cache.debug("Cache read failed for \(resource.cacheKey): \(error.localizedDescription)")
            return nil
        }
        switch openCrypto(rawData, resource.cacheKey) {
        case .opened(let plaintext):
            do {
                return try decoder.decode(AppActorCacheEntry.self, from: plaintext)
            } catch {
                Log.cache.debug("Cache decode failed for \(resource.cacheKey): \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        case .corruptedOrTampered:
            Log.cache.warn("Discarding unauthenticated or tampered cache entry for \(resource.cacheKey)")
            try? FileManager.default.removeItem(at: url)
            return nil
        case .keyUnavailable:
            Log.cache.debug("Cache read deferred for \(resource.cacheKey): cache key unavailable")
            return nil
        }
    }

    /// Compare and replace in one actor turn, including the ETag and verification metadata.
    @discardableResult
    func saveCustomer(
        _ info: AppActorCustomerInfo,
        entry: AppActorCacheEntry,
        for resource: AppActorCacheResource,
        source: CustomerWriteSource = .seed,
        mutationEpoch: UInt64? = nil,
        expectedBaseEpoch: UInt64? = nil
    ) -> Bool {
        guard !Task.isCancelled else { return false }
        let existingEpoch = lastCommittedEpoch[resource]
        if let incomingEpoch = mutationEpoch, let existingEpoch, incomingEpoch < existingEpoch {
            return false
        }
        if source == .mutation,
           let base = expectedBaseEpoch,
           let existingEpoch,
           existingEpoch > base,
           lastCommittedSource[resource] == .get {
            return false
        }
        let hasNewerCommittedEpoch = expectedBaseEpoch.map { (existingEpoch ?? 0) > $0 } ?? false
        let skipTimestampCheck: Bool
        if let incomingEpoch = mutationEpoch {
            skipTimestampCheck = source == .mutation
                && lastCommittedSource[resource] == .get
                && !hasNewerCommittedEpoch
                && (existingEpoch ?? 0) < incomingEpoch
        } else {
            skipTimestampCheck = false
        }
        if !skipTimestampCheck,
           let existing = load(resource), existing.resolvedVerification != .failed,
           let current = try? JSONDecoder().decode(AppActorCustomerInfo.self, from: existing.data),
           AppActor.isSnapshot(info, olderThan: current) {
            return false
        }
        guard save(entry, for: resource) else { return false }
        lastCommittedSource[resource] = source
        if let incomingEpoch = mutationEpoch {
            lastCommittedEpoch[resource] = max(existingEpoch ?? 0, incomingEpoch)
        }
        return true
    }

    @discardableResult
    func save(_ entry: AppActorCacheEntry, for resource: AppActorCacheResource) -> Bool {
        let plaintext: Data
        do {
            plaintext = try encoder.encode(entry)
        } catch {
            Log.cache.debug("Cache encode failed for \(resource.cacheKey): \(error.localizedDescription)")
            return false
        }
        guard let sealed = sealCrypto(plaintext, resource.cacheKey) else {
            Log.cache.debug("Cache seal failed for \(resource.cacheKey)")
            return false
        }
        Self.ensureDirectory(directory)
        do {
            try sealed.write(to: fileURL(for: resource), options: Self.options)
            return true
        } catch {
            Log.cache.debug("Cache write failed for \(resource.cacheKey): \(error.localizedDescription)")
            return false
        }
    }

    func updateTimestamp(for resource: AppActorCacheResource, rotatedETag: String? = nil) {
        guard let entry = load(resource) else { return }
        save(entry.refreshed(eTag: rotatedETag, verifiedAt: AppActorClock.calibratedNow()), for: resource)
    }

    /// Atomically updates timestamp + returns the updated entry in a single actor call.
    /// When `expectedETag` is non-nil, verifies the stored ETag still matches before mutating disk.
    func updateTimestampAndLoad(
        for resource: AppActorCacheResource,
        rotatedETag: String? = nil,
        metadata: ResponseMetadata? = nil,
        expectedETag: String? = nil
    ) -> AppActorCacheEntry? {
        if case .updated(let entry) = updateTimestampAndLoadResult(
            for: resource,
            rotatedETag: rotatedETag,
            metadata: metadata,
            expectedETag: expectedETag
        ) {
            return entry
        }
        return nil
    }

    func updateTimestampAndLoadResult(
        for resource: AppActorCacheResource,
        rotatedETag: String? = nil,
        metadata: ResponseMetadata? = nil,
        expectedETag: String? = nil
    ) -> UpdateTimestampResult {
        guard let entry = load(resource) else { return .missing }
        if let expectedETag {
            guard let storedETag = entry.eTag,
                  AppActorETagManager.weakETagsMatch(storedETag, expectedETag) else {
                return .etagMismatch
            }
        }
        let updated = entry.refreshed(eTag: rotatedETag, verifiedAt: AppActorClock.calibratedNow(), metadata: metadata)
        save(updated, for: resource)
        return .updated(updated)
    }

    /// Sets `cachedAt` to `.distantPast`, preserving data and eTag for conditional requests.
    /// This makes the cache appear stale so the next fetch goes to the server,
    /// but still sends `If-None-Match` for a potential 304 response.
    func resetFreshness(for resource: AppActorCacheResource) {
        guard let entry = load(resource) else { return }
        save(entry.refreshed(cachedAt: .distantPast), for: resource)
    }

    func clear(_ resource: AppActorCacheResource) {
        lastCommittedSource.removeValue(forKey: resource)
        lastCommittedEpoch.removeValue(forKey: resource)
        try? FileManager.default.removeItem(at: fileURL(for: resource))
    }

    func clear(prefix: String) {
        Self.removeEntries(in: directory, decoder: decoder, openCrypto: openCrypto, keyPrefixes: [prefix])
    }

    func clearAll() {
        lastCommittedSource.removeAll()
        lastCommittedEpoch.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes all cache files whose verification result resolved to `.failed`, and any file
    /// that can't be read or decoded. Keeps `.verified` and `.notRequested` entries intact.
    /// Used for hygiene cleanup at bootstrap when verification mode is enabled.
    func clearAllUnverified() {
        Self.removeEntries(in: directory, decoder: decoder, openCrypto: openCrypto) { entry in
            (entry?.resolvedVerification ?? .failed) == .failed
        }
    }

    private static let saltRouteKeyPrefixes = [
        AppActorCacheResource.offerings.cacheKey,
        AppActorCacheResource.offlineProductCatalog.cacheKey,
        AppActorCacheResource.remoteConfigsKeyPrefix
    ]

    /// Removes offerings, remote-config and offline-catalog entries that don't hold a verified
    /// response. Earlier SDK versions accepted unsigned responses on these salt-signed routes,
    /// so such an entry may carry a forged body. Run once per install: this SDK never stores an
    /// unsigned response from those routes, and the catalog it builds from bundled fallback
    /// offerings must survive relaunch.
    func clearUnverifiedSaltRouteEntries() {
        Self.removeEntries(
            in: directory,
            decoder: decoder,
            openCrypto: openCrypto,
            keyPrefixes: Self.saltRouteKeyPrefixes
        ) { entry in entry?.resolvedVerification.isVerified != true }
    }

    /// Synchronous variant used by sync `AppActor.configure(...)` before creating `etagManager`,
    /// avoiding a second disk-store actor racing with fallback or offerings writes.
    static func clearUnverifiedSaltRouteEntriesSync(
        directory: URL?,
        crypto: AppActorCacheCryptoEngine? = nil
    ) {
        let dir = directory ?? Self.defaultDirectory
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let openCrypto: (Data, String) -> AppActorCacheCryptoOpenResult = { data, key in
            if let crypto {
                return crypto.openResult(data, cacheKey: key)
            }
            return AppActorCacheCrypto.openResult(data, cacheKey: key)
        }
        removeEntries(
            in: dir,
            decoder: decoder,
            openCrypto: openCrypto,
            keyPrefixes: saltRouteKeyPrefixes
        ) { entry in entry?.resolvedVerification.isVerified != true }
    }

    /// Removes the cache files whose key starts with one of `keyPrefixes` (every file when nil)
    /// and that `shouldRemove` picks. `shouldRemove` gets nil for a file that can't be read or
    /// decoded; without it, every matching file is removed unread.
    private static func removeEntries(
        in directory: URL,
        decoder: JSONDecoder,
        openCrypto: (Data, String) -> AppActorCacheCryptoOpenResult,
        keyPrefixes: [String]? = nil,
        where shouldRemove: ((AppActorCacheEntry?) -> Bool)? = nil
    ) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == Self.cacheExtension || file.pathExtension == "json" {
            let cacheKey = file.deletingPathExtension().lastPathComponent
            if let keyPrefixes, !keyPrefixes.contains(where: { cacheKey.hasPrefix($0) }) {
                continue
            }
            if let shouldRemove {
                let entry: AppActorCacheEntry?
                if file.pathExtension == Self.cacheExtension {
                    guard let raw = try? Data(contentsOf: file) else { continue }
                    switch openCrypto(raw, cacheKey) {
                    case .opened(let plaintext):
                        entry = try? decoder.decode(AppActorCacheEntry.self, from: plaintext)
                    case .corruptedOrTampered:
                        entry = nil
                    case .keyUnavailable:
                        continue
                    }
                } else {
                    entry = nil
                }
                guard shouldRemove(entry) else { continue }
            }
            try? fm.removeItem(at: file)
        }
    }

    // MARK: - Internal

    private func fileURL(for resource: AppActorCacheResource) -> URL {
        directory.appendingPathComponent("\(resource.cacheKey).\(Self.cacheExtension)")
    }

    private static func ensureDirectory(_ directory: URL) {
        var url = directory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private static func migrate(from source: URL, to destination: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: source.deletingLastPathComponent().appendingPathComponent("http-cache"))
        guard let files = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { return }
        ensureDirectory(destination)
        for file in files where file.pathExtension == cacheExtension {
            let target = destination.appendingPathComponent(file.lastPathComponent)
            do {
                // Preserve ciphertext and give migrated files the same protection as new writes.
                if !fm.fileExists(atPath: target.path) {
                    try Data(contentsOf: file).write(to: target, options: options)
                }
                try fm.removeItem(at: file)
            } catch { continue }
        }
        if (try? fm.contentsOfDirectory(atPath: source.path).isEmpty) == true {
            try? fm.removeItem(at: source)
        }
    }

    private static var legacyDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("appactor/http-cache-v2", isDirectory: true)
    }

    static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("appactor/http-cache-v2", isDirectory: true)
    }
}
