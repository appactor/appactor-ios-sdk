import CryptoKit
import Foundation
import os
@_spi(AppActorScreens) import AppActor

/// Coordinates verified manifest loading, coalescing, cold-start deadlines, `screens-cas` pack caching,
/// session-generation guarding, Tier 2 offline fallback registration, and isolated QR preview resolution.
public actor ScreenRepository {
    public static let defaultColdStartDeadline: TimeInterval = 5.0
    public static let defaultStaleAfterSeconds: TimeInterval = 300.0
    static let maxManifestBodyBytes = 2 * 1024 * 1024

    let configurationProvider: @Sendable () -> AppActorScreensConfigurationSnapshot?
    let session: URLSession
    private let storageBaseDirectory: URL
    private let allowInsecureLocalhost: Bool
    private let currentSdkVersion: String
    private let supportedCapabilities: Set<String>
    let v1Key: Curve25519.Signing.PublicKey?
    let keyring: [String: Curve25519.Signing.PublicKey]
    private let allowedKeyIds: Set<String>
    let nowProvider: @Sendable () -> TimeInterval
    let coldStartDeadline: TimeInterval
    let staleAfterSeconds: TimeInterval
    private let maxCacheBytes: Int
    private let maxCachePacks: Int

    struct ManifestFetchOutcome: Sendable {
        let snapshot: ManifestSnapshot
        let record: PersistedManifestRecord
        let fetchSeq: UInt64
    }

    struct StagedManifestEntry {
        let snapshot: ManifestSnapshot
        let record: PersistedManifestRecord
        let fetchSeq: UInt64
        let capturedConfig: AppActorScreensConfigurationSnapshot
    }

    var memoryManifests: [String: (snapshot: ManifestSnapshot, record: PersistedManifestRecord)] = [:]
    var stagedManifests: [String: StagedManifestEntry] = [:]
    var knownBlockedRevisions: [String: Set<String>] = [:]
    var manifestSequence: [String: UInt64] = [:]
    var latestAppliedSequence: [String: UInt64] = [:]
    var latestAppliedSignedAt: [String: TimeInterval] = [:]
    var inFlightManifestTasks: [String: (id: UUID, task: Task<ManifestFetchOutcome, Error>)] = [:]
    var inFlightPackTasks: [String: (id: UUID, task: Task<Data, Error>)] = [:]
    private var manifestStores: [String: ScreenManifestStore] = [:]
    private var packCaches: [String: ScreenPackDiskCache] = [:]
    private var fallbackEnvelopes: [String: Data] = [:]
    var decoder = JSONDecoder()
    private let resetRegistration = ScreensResetRegistration()

    @_spi(AppActorScreens)
    public init(
        configurationProvider: @escaping @Sendable () -> AppActorScreensConfigurationSnapshot?,
        session: URLSession? = nil,
        storageBaseDirectory: URL = ScreenStorageNamespace.defaultBaseDirectory,
        allowInsecureLocalhost: Bool = false,
        currentSdkVersion: String = AppActor.sdkVersion,
        supportedCapabilities: Set<String>? = nil,
        v1PublicKey: Curve25519.Signing.PublicKey? = nil,
        keyring: [String: Curve25519.Signing.PublicKey]? = nil,
        nowProvider: (@Sendable () -> TimeInterval)? = nil,
        coldStartDeadline: TimeInterval = ScreenRepository.defaultColdStartDeadline,
        staleAfterSeconds: TimeInterval = ScreenRepository.defaultStaleAfterSeconds,
        maxCacheBytes: Int = ScreenPackDiskCache.defaultMaxBytes,
        maxCachePacks: Int = ScreenPackDiskCache.defaultMaxPacks
    ) {
        self.configurationProvider = configurationProvider
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.httpShouldSetCookies = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 30
            self.session = URLSession(configuration: config)
        }
        self.storageBaseDirectory = storageBaseDirectory
        self.allowInsecureLocalhost = allowInsecureLocalhost
        self.currentSdkVersion = currentSdkVersion
        self.supportedCapabilities = supportedCapabilities ?? ScreenCompatibilityValidator.defaultSupportedCapabilities
        self.v1Key = v1PublicKey ?? ResponseSignatureVerifier.v1PublicKey
        let resolvedKeyring = keyring ?? ResponseSignatureVerifier.v1Keyring
        self.keyring = resolvedKeyring
        self.allowedKeyIds = Set(resolvedKeyring.keys)
        self.nowProvider = nowProvider ?? { AppActorClock.calibratedTimestamp() }
        self.coldStartDeadline = max(0.01, coldStartDeadline)
        self.staleAfterSeconds = max(0, staleAfterSeconds)
        self.maxCacheBytes = maxCacheBytes
        self.maxCachePacks = maxCachePacks
        resetRegistration.register { [weak self] apiKeySha256 in
            await self?.handleReset(apiKeySha256: apiKeySha256)
        }
    }

    // MARK: - Manifest Loading

    /// Returns the currently valid (unexpired) verified manifest snapshot for the active API key and environment.
    public func currentManifest(environment: ScreenEnvironment) async -> ManifestSnapshot? {
        guard environment.supportsCatalogManifest,
              let config = configurationProvider() else {
            return nil
        }
        let key = namespaceKey(apiKey: config.apiKey, environment: environment)
        let now = nowProvider()

        if let mem = memoryManifests[key] {
            if isRecordValid(mem.record, now: now) {
                return mem.snapshot
            }
            memoryManifests.removeValue(forKey: key)
        }

        let store = manifestStore(for: config.apiKey, environment: environment)
        if let loaded = await diskRecordForRevalidation(key: key, store: store, now: now), !loaded.isExpired {
            let snapshot = loaded.snapshot
            memoryManifests[key] = (snapshot, loaded.record)
            return snapshot
        }
        return nil
    }

    /// Loads a verified manifest within one single total cold-start deadline.
    /// - Valid unexpired cache returns immediately (`0 ms`), scheduling background refresh if stale.
    /// - Cold start awaits the coalesced in-flight request bounded by the remaining deadline.
    /// - On transient fetch failure, normal placement loads may use expired disk state with CAS packs only.
    /// - When `verifyEntryPacks` is `true`, non-blocked entry packs are verified and cached before
    ///   promoting the new manifest over the previous complete active snapshot; any new
    ///   `blockedRevisionIds` are merged and persisted immediately even if pack verification fails.
    public func loadManifest(
        environment: ScreenEnvironment,
        forceRefresh: Bool = false,
        deadline: TimeInterval? = nil,
        verifyEntryPacks: Bool = false,
        preferredLocales: [String] = []
    ) async -> Result<ManifestSnapshot, ScreenError> {
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
        }
        guard environment.supportsCatalogManifest else {
            return .failure(.failed("Manifest endpoint does not support environment \"\(environment.rawValue)\"."))
        }
        guard let initialConfig = configurationProvider() else {
            return .failure(.notConfigured)
        }
        if let deadline, deadline.isNaN || deadline <= 0 {
            return .failure(.timeout)
        }

        let totalDeadline = Self.clampedDeadlineSeconds(deadline, fallback: coldStartDeadline)
        let deadlineInstant = ContinuousClock.now + .milliseconds(Int64((totalDeadline * 1000).rounded()))
        let key = namespaceKey(apiKey: initialConfig.apiKey, environment: environment)
        let now = nowProvider()

        let effectiveLocales = preferredLocales.isEmpty ? Locale.preferredLanguages : preferredLocales

        if !forceRefresh, let cached = await currentManifest(environment: environment) {
            let canReuseCached: Bool
            if verifyEntryPacks {
                let cache = packCache(for: initialConfig.apiKey, environment: environment)
                let blocked = await effectiveBlockedRevisions(
                    key: key,
                    apiKey: initialConfig.apiKey,
                    environment: environment,
                    additional: []
                )
                canReuseCached = await areAllNonBlockedEntriesVerified(
                    cached.manifest,
                    cache: cache,
                    preferredLocales: effectiveLocales,
                    blocked: blocked
                )
            } else {
                canReuseCached = true
            }
            if canReuseCached {
                if now - cached.signedAt >= staleAfterSeconds {
                    triggerBackgroundRefresh(
                        environment: environment,
                        capturedConfig: initialConfig,
                        preferredLocales: effectiveLocales
                    )
                }
                return .success(cached)
            }
        }

        let remainingTimeout = max(0.5, Self.remainingSeconds(until: deadlineInstant))
        let task = getOrCreateManifestTask(
            key: key,
            environment: environment,
            capturedConfig: initialConfig,
            preferredLocales: effectiveLocales,
            timeoutInterval: remainingTimeout,
            verifyEntryPacks: verifyEntryPacks
        )
        do {
            let outcome: ManifestFetchOutcome
            do {
                outcome = try await Self.awaitWithDeadline(task: task, deadline: deadlineInstant)
            } catch where !forceRefresh && !verifyEntryPacks && Self.isTransientManifestError(error) {
                let store = manifestStore(for: initialConfig.apiKey, environment: environment)
                guard let loaded = await diskRecordForRevalidation(key: key, store: store, now: nowProvider()),
                      loaded.isExpired else { throw error }
                try Task.checkCancellation()
                try verifySessionUnchanged(captured: initialConfig)
                return .success(loaded.snapshot)
            }
            if Task.isCancelled {
                return .failure(.skipped(reason: "cancelled"))
            }
            try verifySessionUnchanged(captured: initialConfig)
            if verifyEntryPacks {
                try await ensureManifestEntryPacksVerified(
                    outcome: outcome,
                    key: key,
                    apiKey: initialConfig.apiKey,
                    environment: environment,
                    preferredLocales: effectiveLocales,
                    capturedConfig: initialConfig,
                    deadlineInstant: deadlineInstant
                )
            }
            if Task.isCancelled {
                return .failure(.skipped(reason: "cancelled"))
            }
            return .success(outcome.snapshot)
        } catch is CancellationError {
            return .failure(.skipped(reason: "cancelled"))
        } catch let error as URLError where error.code == .cancelled {
            return .failure(.skipped(reason: "cancelled"))
        } catch let error as ScreenError {
            return .failure(error)
        } catch {
            if Task.isCancelled {
                return .failure(.skipped(reason: "cancelled"))
            }
            return .failure(.failed(error.localizedDescription))
        }
    }

    private static func isTransientManifestError(_ error: Error) -> Bool {
        if let http = error as? BoundedHTTPDownloader.HTTPStatusError {
            return (500...599).contains(http.statusCode)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
                 .callIsActive:
                return true
            default:
                return false
            }
        }
        return error as? ScreenError == .timeout
    }

    // MARK: - Blocklist (Tier 0 / 1 / 2)

    /// Returns `true` when `revisionId` appears in any verified manifest's `blockedRevisionIds` for `(apiKey, env)`.
    public func isRevisionBlocked(_ revisionId: String, environment: ScreenEnvironment) async -> Bool {
        guard let config = configurationProvider() else { return false }
        let key = namespaceKey(apiKey: config.apiKey, environment: environment)
        let blocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: config.apiKey,
            environment: environment,
            additional: []
        )
        return isBlocked(revisionId, in: blocked)
    }

    /// Returns the merged monotonic lowercase `blockedRevisionIds` set for the active `(apiKey, env)`,
    /// re-reading persisted `blocked-revisions.json` so newly persisted revocations take effect immediately.
    func allBlockedRevisionIds(environment: ScreenEnvironment) async -> Set<String> {
        guard let config = configurationProvider() else { return [] }
        let key = namespaceKey(apiKey: config.apiKey, environment: environment)
        let store = manifestStore(for: config.apiKey, environment: environment)
        let diskBlocked = await store.loadBlockedRevisions()
        let combined = await effectiveBlockedRevisions(
            key: key,
            apiKey: config.apiKey,
            environment: environment,
            additional: diskBlocked
        )
        knownBlockedRevisions[key, default: []].formUnion(combined)
        return knownBlockedRevisions[key] ?? combined
    }

    /// Checks `minSdkVersion` and `capabilities` compatibility for a catalog entry without performing I/O.
    func validateCompatibility(of entry: ScreenCatalogEntry) -> ScreenError? {
        do {
            try makeDownloader().validateEntryCompatibility(entry)
            return nil
        } catch let error as ScreenError {
            return error
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Tier 2 Embedded Offline Fallback

    /// Registers an embedded Ed25519-v2 offline fallback envelope for explicit offline-only use.
    /// Never overrides targeting rejections, frequency caps, known revocations, or successful online no-matches.
    public func registerFallbackScreen(placementKey: String, data: Data) {
        fallbackEnvelopes[placementKey] = data
    }

    /// Verifies and decodes a registered Tier 2 embedded fallback envelope, rejecting known blocked revisions.
    public func loadOfflineFallback(
        placementKey: String,
        appId: String,
        environment: ScreenEnvironment,
        preferredLocales: [String],
        blockedRevisionIds: Set<String> = []
    ) async -> Result<ScreenPackResult, ScreenError> {
        guard let data = fallbackEnvelopes[placementKey] else {
            return .failure(.skipped(reason: "no_fallback_registered"))
        }

        let mergedBlocked: Set<String>
        if let config = configurationProvider() {
            let key = namespaceKey(apiKey: config.apiKey, environment: environment)
            mergedBlocked = await effectiveBlockedRevisions(
                key: key,
                apiKey: config.apiKey,
                environment: environment,
                additional: blockedRevisionIds
            )
        } else {
            mergedBlocked = Set(blockedRevisionIds.map { $0.lowercased() })
        }

        let verification = OfflinePackV2Verifier.verify(
            data: data,
            expectedAppId: appId,
            expectedEnvironment: environment,
            preferredLocales: preferredLocales,
            blockedRevisionIds: mergedBlocked,
            keyring: keyring,
            currentSdkVersion: currentSdkVersion,
            supportedCapabilities: supportedCapabilities,
            now: nowProvider()
        )

        switch verification {
        case .success(let verified):
            return .success(
                ScreenPackResult(
                    environment: verified.environment,
                    source: .offlineFallback,
                    screenRowId: verified.screenRowId,
                    screenKey: verified.screenKey,
                    buildId: verified.buildId,
                    revisionId: verified.revisionId,
                    revisionNumber: verified.revisionNumber,
                    language: verified.resolvedLocale.language,
                    direction: verified.resolvedLocale.direction,
                    jsonData: verified.jsonData,
                    jsonSha256: verified.jsonSha256,
                    manifestGeneration: nil,
                    needsRefresh: verified.needsRefresh
                )
            )
        case .failure(.revisionBlocked):
            return .failure(.skipped(reason: "revision_blocked"))
        case .failure(.expired):
            return .failure(.skipped(reason: "offline_pack_expired"))
        case .failure(let reason):
            return .failure(.failed("Offline fallback rejected: \(reason)"))
        }
    }

    // MARK: - QR Preview

    /// Resolves a scoped QR preview token into the isolated `preview` namespace without touching
    /// production/sandbox caches or assignment state.
    public func resolvePreview(token: String, deadline: TimeInterval? = nil) async -> Result<ScreenPackResult, ScreenError> {
        guard let config = configurationProvider() else {
            return .failure(.notConfigured)
        }
        if let deadline, deadline.isNaN || deadline <= 0 {
            return .failure(.timeout)
        }
        let totalDeadline = Self.clampedDeadlineSeconds(deadline, fallback: coldStartDeadline)
        let resolver = ScreenPreviewResolver(
            session: session,
            downloader: makeDownloader(),
            v1Key: v1Key,
            keyring: keyring,
            storageBaseDirectory: storageBaseDirectory,
            nowProvider: nowProvider
        )
        do {
            let result = try await resolver.resolve(token: token, snapshot: config, timeoutInterval: totalDeadline)
            return .success(result)
        } catch let error as ScreenError {
            return .failure(error)
        } catch {
            return .failure(.failed(error.localizedDescription))
        }
    }

    // MARK: - Internal Helpers

    func handleReset(apiKeySha256: String?) {
        func matches(_ key: String) -> Bool {
            guard let apiKeySha256 else { return true }
            return key.hasPrefix("\(apiKeySha256):")
        }
        for (key, entry) in inFlightManifestTasks where matches(key) {
            entry.task.cancel()
            inFlightManifestTasks.removeValue(forKey: key)
        }
        for (key, entry) in inFlightPackTasks where matches(key) {
            entry.task.cancel()
            inFlightPackTasks.removeValue(forKey: key)
        }
        memoryManifests = memoryManifests.filter { !matches($0.key) }
        stagedManifests = stagedManifests.filter { !matches($0.key) }
        knownBlockedRevisions = knownBlockedRevisions.filter { !matches($0.key) }
        manifestSequence = manifestSequence.filter { !matches($0.key) }
        latestAppliedSequence = latestAppliedSequence.filter { !matches($0.key) }
        latestAppliedSignedAt = latestAppliedSignedAt.filter { !matches($0.key) }
        manifestStores = manifestStores.filter { !matches($0.key) }
        packCaches = packCaches.filter { !matches($0.key) }
        if let apiKeySha256 {
            let projectDir = storageBaseDirectory.appendingPathComponent(apiKeySha256, isDirectory: true)
            try? FileManager.default.removeItem(at: projectDir)
        }
    }

    func validStagedManifest(key: String, now: TimeInterval) -> StagedManifestEntry? {
        guard let staged = stagedManifests[key] else { return nil }
        if !isRecordValid(staged.record, now: now) {
            stagedManifests.removeValue(forKey: key)
            return nil
        }
        return staged
    }

    private func isRecordValid(_ record: PersistedManifestRecord, now: TimeInterval) -> Bool {
        !ScreenManifestStore.isExpired(signedAt: record.signedAt, expiresAt: record.expiresAt, now: now)
            && ScreenManifestStore.isKeyAllowed(record.keyId, allowedKeyIds: allowedKeyIds)
    }

    func activeProtectedPackHashes(
        key: String,
        apiKey: String,
        environment: ScreenEnvironment,
        preferredLocales: [String]
    ) async -> Set<String> {
        guard let active = await currentManifest(environment: environment) else {
            return []
        }
        let blocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: apiKey,
            environment: environment,
            additional: Set(active.manifest.blockedRevisionIds)
        )
        var hashes = Set<String>()
        for entry in active.manifest.entries.values where !isBlocked(entry.revisionId, in: blocked) {
            let resolved = ScreenLocaleResolver.resolve(
                preferredLocales: preferredLocales,
                availableLanguages: Set(entry.artifacts.keys)
            )
            if let artifact = entry.artifacts[resolved.language] {
                hashes.insert(artifact.jsonSha256)
            }
        }
        return hashes
    }

    func hydrateLatestAppliedSignedAtIfNeeded(key: String, store: ScreenManifestStore) async {
        guard latestAppliedSignedAt[key] == nil else { return }
        // Ignore expiry so a persisted newer manifest blocks older still-valid responses after restart.
        let loadedSignedAt = await store.loadRecord(now: nowProvider())?.record.signedAt
        if latestAppliedSignedAt[key] == nil {
            latestAppliedSignedAt[key] = loadedSignedAt ?? -.infinity
        }
    }

    func isSequenceCurrent(key: String, fetchSeq: UInt64, signedAt: TimeInterval) -> Bool {
        let appliedSeq = latestAppliedSequence[key] ?? 0
        let appliedSignedAt = latestAppliedSignedAt[key] ?? -.infinity
        return fetchSeq >= appliedSeq && signedAt >= appliedSignedAt
    }

    static func findSlug(
        for entry: ScreenCatalogEntry,
        in entries: [String: ScreenCatalogEntry]
    ) -> String? {
        if let match = entries.first(where: { $0.value.revisionId == entry.revisionId }) {
            return match.key
        }
        if let match = entries.first(where: { $0.value.buildId == entry.buildId }) {
            return match.key
        }
        return entries.first(where: { $0.value.screenRowId == entry.screenRowId })?.key
    }

    func recordForRevalidation(
        key: String,
        store: ScreenManifestStore,
        now: TimeInterval
    ) async -> ScreenManifestStore.LoadedManifest? {
        if let mem = memoryManifests[key], isRecordValid(mem.record, now: now) {
            return .init(record: mem.record, manifest: mem.snapshot.manifest, isExpired: false)
        }
        return await diskRecordForRevalidation(key: key, store: store, now: now)
    }

    private func diskRecordForRevalidation(
        key: String,
        store: ScreenManifestStore,
        now: TimeInterval
    ) async -> ScreenManifestStore.LoadedManifest? {
        guard let loaded = await store.loadRecord(now: now) else { return nil }
        // Retain revocations even when the signing key has since been retired.
        let persistedBlocked = await store.loadBlockedRevisions()
        recordBlockedRevisions(Array(persistedBlocked) + loaded.manifest.blockedRevisionIds, key: key, replace: false)
        return loaded.canRevalidate(now: now, allowedKeyIds: allowedKeyIds) ? loaded : nil
    }

    func verifySessionUnchanged(captured: AppActorScreensConfigurationSnapshot) throws {
        guard let current = configurationProvider() else {
            throw ScreenError.notConfigured
        }
        guard current.sessionGeneration == captured.sessionGeneration,
              current.apiKey == captured.apiKey else {
            throw ScreenError.skipped(reason: "session_changed")
        }
    }

    private func recordBlockedRevisions(_ ids: [String], key: String, replace: Bool) {
        let normalized = Set(ids.map { $0.lowercased() })
        if replace {
            knownBlockedRevisions[key] = normalized
        } else if !normalized.isEmpty {
            knownBlockedRevisions[key, default: []].formUnion(normalized)
        }
    }

    func effectiveBlockedRevisions(
        key: String,
        apiKey: String,
        environment: ScreenEnvironment,
        additional: Set<String>
    ) async -> Set<String> {
        var combined: Set<String>
        if let hydrated = knownBlockedRevisions[key] {
            combined = hydrated
        } else {
            let store = manifestStore(for: apiKey, environment: environment)
            let persistedBlocked = await store.loadBlockedRevisions()
            // Ignore manifest expiry so persisted revocations remain enforced on cold start offline.
            let manifestBlocked = await store.loadRecord(now: nowProvider())
                .map { Set($0.manifest.blockedRevisionIds.map { $0.lowercased() }) } ?? []
            combined = persistedBlocked.union(manifestBlocked)
            knownBlockedRevisions[key, default: []].formUnion(combined)
            combined = knownBlockedRevisions[key]!
        }
        for id in additional {
            combined.insert(id.lowercased())
        }
        return combined
    }

    func isBlocked(_ revisionId: String, in blocked: Set<String>) -> Bool {
        blocked.contains(revisionId.lowercased())
    }

    func namespaceKey(apiKey: String, environment: ScreenEnvironment) -> String {
        "\(ScreenHex.sha256Hex(Data(apiKey.utf8))):\(environment.rawValue)"
    }

    func manifestStore(for apiKey: String, environment: ScreenEnvironment) -> ScreenManifestStore {
        let key = namespaceKey(apiKey: apiKey, environment: environment)
        if let existing = manifestStores[key] { return existing }
        let namespace = ScreenStorageNamespace(baseDirectory: storageBaseDirectory, apiKey: apiKey, environment: environment)
        let store = ScreenManifestStore(namespace: namespace)
        manifestStores[key] = store
        return store
    }

    func packCache(for apiKey: String, environment: ScreenEnvironment) -> ScreenPackDiskCache {
        let key = namespaceKey(apiKey: apiKey, environment: environment)
        if let existing = packCaches[key] { return existing }
        let namespace = ScreenStorageNamespace(baseDirectory: storageBaseDirectory, apiKey: apiKey, environment: environment)
        let cache = ScreenPackDiskCache(
            directory: namespace.casDirectoryURL,
            maxBytes: maxCacheBytes,
            maxPacks: maxCachePacks,
            nowProvider: nowProvider
        )
        packCaches[key] = cache
        return cache
    }

    func makeDownloader() -> ScreenPackDownloader {
        ScreenPackDownloader(
            sessionConfiguration: session.configuration,
            allowInsecureLocalhost: allowInsecureLocalhost,
            currentSdkVersion: currentSdkVersion,
            supportedCapabilities: supportedCapabilities
        )
    }

    func clearInFlightManifestTask(for key: String, id: UUID) {
        if inFlightManifestTasks[key]?.id == id {
            inFlightManifestTasks.removeValue(forKey: key)
        }
    }

    func clearInFlightPackTask(for key: String, id: UUID) {
        if inFlightPackTasks[key]?.id == id {
            inFlightPackTasks.removeValue(forKey: key)
        }
    }

    static func awaitWithDeadline<T: Sendable>(
        task: Task<T, Error>,
        deadline: ContinuousClock.Instant
    ) async throws -> T {
        let remaining = remainingDuration(until: deadline)
        if remaining <= .zero {
            throw ScreenError.timeout
        }
        return try await DeadlineRace<T>().start(task: task, remaining: remaining)
    }

    private final class DeadlineRace<T: Sendable>: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var continuation: CheckedContinuation<T, Error>?
            var result: Result<T, Error>?
            var finished = false
            var workTask: Task<Void, Never>?
            var sleepTask: Task<Void, Never>?
        }

        func start(task: Task<T, Error>, remaining: Duration) async throws -> T {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let alreadyResult = lock.withLock { state -> Result<T, Error>? in
                        if state.finished {
                            return state.result
                        }
                        state.continuation = continuation
                        return nil
                    }
                    if let alreadyResult {
                        continuation.resume(with: alreadyResult)
                        return
                    }

                    let workTask = Task { [weak self] in
                        do {
                            let value = try await task.value
                            self?.finish(with: .success(value))
                        } catch {
                            self?.finish(with: .failure(error))
                        }
                    }
                    let sleepTask = Task { [weak self] in
                        do {
                            try await Task.sleep(for: remaining)
                            self?.finish(with: .failure(ScreenError.timeout))
                        } catch {
                            // Sleep cancelled because work or caller finished first.
                        }
                    }

                    let shouldCancel = lock.withLock { state -> Bool in
                        if state.finished {
                            return true
                        }
                        state.workTask = workTask
                        state.sleepTask = sleepTask
                        return false
                    }
                    if shouldCancel {
                        workTask.cancel()
                        sleepTask.cancel()
                    }
                }
            } onCancel: {
                self.finish(with: .failure(CancellationError()))
            }
        }

        private func finish(with result: Result<T, Error>) {
            let pending = lock.withLock { state -> (CheckedContinuation<T, Error>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard !state.finished else { return (nil, nil, nil) }
                state.finished = true
                state.result = result
                let cont = state.continuation
                let work = state.workTask
                let sleep = state.sleepTask
                state.continuation = nil
                state.workTask = nil
                state.sleepTask = nil
                return (cont, work, sleep)
            }
            pending.1?.cancel()
            pending.2?.cancel()
            pending.0?.resume(with: result)
        }
    }

    static let maxDeadlineSeconds: TimeInterval = 3_600

    static func clampedDeadlineSeconds(_ deadline: TimeInterval?, fallback: TimeInterval) -> TimeInterval {
        let safeFallback = fallback.isFinite ? min(max(fallback, 0.001), maxDeadlineSeconds) : 10
        guard let candidate = deadline else { return safeFallback }
        guard candidate.isFinite else {
            return candidate == .infinity ? maxDeadlineSeconds : 0.001
        }
        return min(max(candidate, 0.001), maxDeadlineSeconds)
    }

    private static func remainingDuration(until deadline: ContinuousClock.Instant) -> Duration {
        ContinuousClock.now.duration(to: deadline)
    }

    static func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let c = remainingDuration(until: deadline).components
        return Double(c.seconds) + Double(c.attoseconds) / 1_000_000_000_000_000_000.0
    }
}
