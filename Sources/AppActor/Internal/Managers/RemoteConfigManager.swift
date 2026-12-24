import Foundation

/// Core actor that manages the remote config pipeline:
/// network fetch → caching → typed access.
///
/// Features:
/// - **Single-flight**: concurrent `getRemoteConfigs()` calls coalesce into one network request.
/// - **TTL**: in-memory cache with 5-minute TTL.
/// - **Disk cache**: persists raw DTOs via centralized ETagManager for cold-start recovery.
/// - **ETag**: conditional requests (If-None-Match) to avoid redundant downloads.
actor AppActorRemoteConfigManager {

    // MARK: - Dependencies

    private let client: AppActorPaymentClientProtocol
    private let etagManager: AppActorETagManager
    private let experiments: AppActorExperimentManager?
    private let onRevalidation: (@MainActor @Sendable (AppActorRemoteConfigManager, String?, AppActorRemoteConfigs) -> Void)?
    private let dateProvider: @Sendable () -> Date

    // MARK: - In-Memory State

    private struct CacheContext: Hashable, Sendable {
        let appUserId: String?
        let appVersion: String?
        let country: String?
    }

    private struct ModeContext: Hashable, Sendable {
        let appVersion: String?
        let country: String?
    }

    private enum FetchMode: Sendable, Equatable {
        case publicOnly
        case requiresUser
    }

    private struct ModeDecision: Sendable {
        let mode: FetchMode
        let decidedAt: Date
    }

    private var cachedConfigs: [CacheContext: AppActorRemoteConfigs] = [:]
    private var cachedAt: [CacheContext: Date] = [:]
    private var requiresUserContextByContext: [CacheContext: Bool] = [:]
    private var modeDecisions: [ModeContext: ModeDecision] = [:]
    private var lastRequestId: String?
    private var inFlightTasks: [CacheContext: Task<AppActorRemoteConfigs, Error>] = [:]
    private var inFlightGenerations: [CacheContext: UInt64] = [:]
    private var nextInFlightGeneration: UInt64 = 0
    private var lastCacheContext: CacheContext?
    /// Advances on every `clearCache(appUserId:)`, for a disk read that no fetch in flight guards.
    private var clearCount: UInt64 = 0
    private var revalidating: [CacheContext: CacheContext] = [:]
    #if DEBUG
    private var clearCacheHook: (@Sendable () async -> Void)?

    func setClearCacheHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        clearCacheHook = hook
    }
    #endif

    // MARK: - TTL

    private static let cacheTTL: TimeInterval = 5 * 60 // 5 minutes

    // MARK: - Init

    init(
        client: AppActorPaymentClientProtocol,
        etagManager: AppActorETagManager,
        experiments: AppActorExperimentManager? = nil,
        onRevalidation: (@MainActor @Sendable (AppActorRemoteConfigManager, String?, AppActorRemoteConfigs) -> Void)? = nil,
        dateProvider: @escaping @Sendable () -> Date = { AppActorClock.calibratedNow() }
    ) {
        self.client = client
        self.etagManager = etagManager
        self.onRevalidation = onRevalidation
        self.experiments = experiments
        self.dateProvider = dateProvider
    }

    // MARK: - Public API

    /// Returns remote configs, using cache when fresh or fetching from network.
    ///
    /// - If memory cache is fresh → returns immediately.
    /// - A verified cold disk hit returns immediately and revalidates in the background if stale.
    /// - A cache miss or forced refresh waits for the network.
    /// - On network/5xx error → falls back to disk cache.
    func getRemoteConfigs(
        appUserId: String?,
        appVersion: String?,
        country: String?,
        forceRefresh: Bool = false
    ) async throws -> AppActorRemoteConfigs {
        // Before any await: a clear anywhere in this call voids the disk fallback below.
        let clears = clearCount
        let userContext = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country)
        let publicContext = normalizedContext(appUserId: nil, appVersion: appVersion, country: country.flatMap(PublicCatalog.validCountry))
        let modeContext = ModeContext(appVersion: publicContext.appVersion, country: publicContext.country)
        if !forceRefresh, let active = revalidating[userContext], let cached = cachedConfigs[active] {
            return cached
        }
        if !forceRefresh, cachedConfigs[publicContext] == nil, cachedConfigs[userContext] == nil,
           let disk = try await coldConfigs(user: userContext, publicContext: publicContext,
                                            mode: modeContext, clears: clears) {
            return disk
        }
        if modeDecisions[modeContext] == nil, userContext.appUserId != nil,
           let marker = await etagManager.cached(Bool.self, for: modeResource(publicContext)),
           marker.verification == .verified, marker.value, modeDecisions[modeContext] == nil {
            guard clears == clearCount else { throw CancellationError() }
            modeDecisions[modeContext] = ModeDecision(mode: .requiresUser, decidedAt: marker.cachedAt)
        }
        guard clears == clearCount else { throw CancellationError() }
        let preferredContext = preferredContext(
            userContext: userContext,
            publicContext: publicContext,
            modeContext: modeContext
        )

        if !forceRefresh, let cached = freshMemoryCache(for: preferredContext) {
            if shouldRefetchPublicResultWithUser(publicContext: preferredContext, userContext: userContext) {
                return try await refetchWithUserContext(
                    userContext: userContext,
                    publicContext: preferredContext,
                    modeContext: modeContext,
                    publicResult: cached
                )
            }
            lastCacheContext = preferredContext
            return cached
        }

        let configs: AppActorRemoteConfigs
        do {
            configs = try await fetchCoalesced(context: preferredContext)
        } catch let error as AppActorError where error.isNetworkOrServerError
            && freshModeDecision(for: modeContext) != .publicOnly
            && shouldRefetchPublicResultWithUser(publicContext: preferredContext, userContext: userContext) {
            // The probe reached neither the server nor a public copy on disk. A project that
            // needs the user context keeps none: each user-context fetch discards it, and the
            // decision that skips the probe expires after cacheTTL.
            // The user's own copy is the one to fall back to. It is read from disk, not fetched:
            // a user-context request would only repeat the retry cycle that just failed.
            guard let cached = try await loadUserCopyAfterFailedProbe(context: userContext, clearsAtStart: clears) else {
                throw error
            }
            Log.sdk.debug("Network/5xx error — returning the user's disk-cached remote configs")
            return cached
        }
        if preferredContext.appUserId == nil {
            guard shouldRefetchPublicResultWithUser(publicContext: preferredContext, userContext: userContext) else {
                updateModeDecision(modeContext: modeContext, requiresUserContext: requiresUserContextByContext[preferredContext])
                return configs
            }

            return try await refetchWithUserContext(
                userContext: userContext,
                publicContext: preferredContext,
                modeContext: modeContext,
                publicResult: configs,
                forceRefresh: forceRefresh
            )
        }

        updateModeDecision(modeContext: modeContext, requiresUserContext: requiresUserContextByContext[preferredContext])
        return configs
    }

    /// Returns the current in-memory cached configs, or `nil`.
    var cached: AppActorRemoteConfigs? {
        guard let lastCacheContext else { return nil }
        return cachedConfigs[lastCacheContext]
    }

    /// The last `request_id` from a remote config response.
    var requestId: String? { lastRequestId }

    func cancelInFlight() {
        clearCount &+= 1
        revalidating.removeAll()
        for task in inFlightTasks.values { task.cancel() }
        inFlightTasks.removeAll()
        inFlightGenerations.removeAll()
    }

    /// Clears both in-memory and disk caches.
    /// Cancels any in-flight fetch to prevent actor-reentrancy stale writes.
    func clearCache(appUserId: String?) async {
        clearCount &+= 1
        revalidating.removeAll()
        let normalized = AppActorPaymentValidation.nonBlankAppUserId(appUserId)
        let appUserIdsToClear = appUserIdsToClear(for: normalized)
        let taskContexts = inFlightTasks.keys.filter { appUserIdsToClear.contains($0.appUserId) }
        for context in taskContexts {
            inFlightTasks[context]?.cancel()
            inFlightTasks.removeValue(forKey: context)
            inFlightGenerations.removeValue(forKey: context)
        }
        cachedConfigs = cachedConfigs.filter { !appUserIdsToClear.contains($0.key.appUserId) }
        cachedAt = cachedAt.filter { !appUserIdsToClear.contains($0.key.appUserId) }
        requiresUserContextByContext = requiresUserContextByContext.filter { !appUserIdsToClear.contains($0.key.appUserId) }
        lastRequestId = nil
        if let last = lastCacheContext, appUserIdsToClear.contains(last.appUserId) {
            lastCacheContext = nil
        }
        #if DEBUG
        if let clearCacheHook {
            await clearCacheHook()
        }
        #endif
        await etagManager.clearRemoteConfigs(appUserId: normalized)
        if normalized != nil {
            await etagManager.clearRemoteConfigs(appUserId: nil)
        }
    }

    func clearCache() async {
        await clearCache(appUserId: lastCacheContext?.appUserId)
    }

    // MARK: - Single-Flight Coalescing

    private func fetchCoalesced(context: CacheContext) async throws -> AppActorRemoteConfigs {
        if let existing = inFlightTasks[context] {
            return try await existing.value
        }

        nextInFlightGeneration &+= 1
        let generation = nextInFlightGeneration
        let task = Task<AppActorRemoteConfigs, Error> { [weak self] in
            guard let self else { throw AppActorError.notConfigured }
            do {
                return try await self.executePipeline(context: context, generation: generation)
            } catch let error as AppActorError where error.isNetworkOrServerError {
                // Network / 5xx fallback: return disk-cached configs if available
                try await self.ensureFetchStillCurrent(context: context, generation: generation)
                if let cached = try await self.loadFromDiskCache(context: context, generation: generation) {
                    Log.sdk.debug("Network/5xx error — returning disk-cached remote configs")
                    return cached
                }
                throw error
            }
        }

        inFlightTasks[context] = task
        inFlightGenerations[context] = generation

        do {
            let result = try await task.value
            if inFlightGenerations[context] == generation {
                inFlightTasks.removeValue(forKey: context)
                inFlightGenerations.removeValue(forKey: context)
            }
            return result
        } catch {
            if inFlightGenerations[context] == generation {
                inFlightTasks.removeValue(forKey: context)
                inFlightGenerations.removeValue(forKey: context)
            }
            throw error
        }
    }

    // MARK: - Pipeline

    private func executePipeline(context: CacheContext, generation: UInt64) async throws -> AppActorRemoteConfigs {
        let cacheResource = resource(for: context)

        // 1. Load cached eTag for conditional request
        let lastETag = await etagManager.eTag(for: cacheResource)

        // 2. Fetch remote configs from API (conditional)
        let previous = await etagManager.metadata(for: cacheResource)
        let (result, metadata) = try await client.fetchRemoteConfigs(
            appUserId: context.appUserId,
            appVersion: context.appVersion,
            country: context.country,
            eTag: lastETag, cachedBodySha256: previous?.bodySha256
        )
        try ensureFetchStillCurrent(context: context, generation: generation)
        await experiments?.observeCatalog(metadata.experiments)
        try ensureFetchStillCurrent(context: context, generation: generation)

        switch result {
        case .fresh(let dtos, let eTag, let requestId, let signatureVerified, let requiresUserContext):
            lastRequestId = requestId
            recordRequiresUserContext(requiresUserContext, for: context)

            let configs = buildPublicModel(from: dtos)

            // Save DTOs + eTag to centralized cache. If invalidation wins while
            // persistence is in progress, remove the just-written context entry.
            try await storeFreshIfCurrent(
                dtos,
                for: cacheResource,
                eTag: eTag,
                verified: signatureVerified,
                metadata: metadata,
                context: context,
                generation: generation
            )

            // Update in-memory cache
            cachedConfigs[context] = configs
            cachedAt[context] = dateProvider()
            lastCacheContext = context

            Log.sdk.info("Remote configs loaded: \(configs.items.count) item(s)")
            return configs

        case .notModified(let eTag, let requestId, let requiresUserContext):
            lastRequestId = requestId
            recordRequiresUserContext(requiresUserContext ?? previous?.requiresUserContext, for: context)

            // If we have in-memory cache, just update its timestamp
            if let existing = cachedConfigs[context] {
                _ = try await handleNotModifiedIfCurrent(
                    [AppActorRemoteConfigItemDTO].self,
                    for: cacheResource,
                    rotatedETag: eTag,
                    metadata: metadata,
                    context: context,
                    generation: generation
                )
                cachedAt[context] = dateProvider()
                lastCacheContext = context
                Log.sdk.debug("Remote configs not modified (304), using in-memory cache")
                return existing
            }

            // No in-memory cache — try disk cache via ETagManager
            if let result = try await handleNotModifiedIfCurrent(
                [AppActorRemoteConfigItemDTO].self,
                for: cacheResource,
                rotatedETag: eTag,
                metadata: metadata,
                context: context,
                generation: generation
            ) {
                let configs = buildPublicModel(from: result.value)
                cachedConfigs[context] = configs
                cachedAt[context] = dateProvider()
                lastCacheContext = context
                Log.sdk.debug("Remote configs not modified (304), loaded from disk cache")
                return configs
            }

            // 304 but no cache available — retry without eTag (force 200)
            Log.sdk.debug("Cache miss on 304, refreshing remote configs")
            let (retry, retryMetadata) = try await client.fetchRemoteConfigs(
                appUserId: context.appUserId, appVersion: context.appVersion, country: context.country, eTag: nil, cachedBodySha256: nil
            )
            try ensureFetchStillCurrent(context: context, generation: generation)
            await experiments?.observeCatalog(retryMetadata.experiments)
            try ensureFetchStillCurrent(context: context, generation: generation)
            guard case .fresh(let dtos, let retryETag, let retryReqId, let retryVerified, let retryRequiresUserContext) = retry else {
                throw AppActorError.serverError(
                    httpStatus: 304,
                    code: "CACHE_INCONSISTENCY",
                    message: "Server returned 304 but local remote config cache is unavailable",
                    details: nil,
                    requestId: requestId
                )
            }
            lastRequestId = retryReqId
            recordRequiresUserContext(retryRequiresUserContext, for: context)
            let configs = buildPublicModel(from: dtos)
            try await storeFreshIfCurrent(
                dtos,
                for: cacheResource,
                eTag: retryETag,
                verified: retryVerified,
                metadata: retryMetadata,
                context: context,
                generation: generation
            )
            cachedConfigs[context] = configs
            cachedAt[context] = dateProvider()
            lastCacheContext = context
            Log.sdk.debug("Remote configs refreshed: \(configs.items.count) item(s)")
            return configs
        }
    }

    // MARK: - Model Building

    private func buildPublicModel(from dtos: [AppActorRemoteConfigItemDTO]) -> AppActorRemoteConfigs {
        let items = dtos.map { dto in
            AppActorRemoteConfigItem(
                key: dto.key,
                value: dto.value,
                valueType: AppActorConfigValueType(rawValue: dto.valueType) ?? .string
            )
        }
        return AppActorRemoteConfigs(items: items)
    }

    // MARK: - Cold Start (Disk Cache)

    /// A public probe is usable for a user only when the server explicitly declared it public.
    private func coldConfigs(
        user: CacheContext, publicContext: CacheContext, mode: ModeContext, clears: UInt64
    ) async throws -> AppActorRemoteConfigs? {
        for context in user.appUserId == nil ? [publicContext] : [publicContext, user] {
            let key = resource(for: context)
            guard let entry = await etagManager.cached([AppActorRemoteConfigItemDTO].self, for: key),
                  entry.verification == .verified else { continue }
            let requiresUser = entry.metadata?.requiresUserContext
            guard clearCount == clears else { throw CancellationError() }
            if context.appUserId == nil && (requiresUser == true || (user.appUserId != nil && requiresUser != false)) {
                continue
            }
            if let current = cachedConfigs[context] { return current }
            let configs = buildPublicModel(from: entry.value)
            cachedConfigs[context] = configs
            cachedAt[context] = entry.cachedAt
            lastCacheContext = context
            let scoped = context.appUserId != nil
            recordRequiresUserContext(requiresUser ?? (scoped ? true : nil), for: context)
            modeDecisions[mode] = ModeDecision(mode: scoped ? .requiresUser : .publicOnly, decidedAt: entry.cachedAt)
            if freshMemoryCache(for: context) == nil {
                revalidating[user] = context
                Task {
                    guard clearCount == clears else { return }
                    let result = try? await getRemoteConfigs(appUserId: user.appUserId, appVersion: user.appVersion,
                                                             country: user.country, forceRefresh: true)
                    guard clearCount == clears else { return }
                    revalidating[user] = nil
                    if let result { await onRevalidation?(self, user.appUserId, result) }
                }
            }
            return configs
        }
        guard clearCount == clears else { throw CancellationError() }
        return nil
    }

    /// Attempts to load remote configs from disk cache.
    /// Returns `nil` if no cache exists. Does not throw.
    private func loadFromDiskCache(context: CacheContext, generation: UInt64) async throws -> AppActorRemoteConfigs? {
        try ensureFetchStillCurrent(context: context, generation: generation)
        lastCacheContext = context
        guard let entry = await etagManager.cached(
            [AppActorRemoteConfigItemDTO].self,
            for: resource(for: context)
        ) else {
            return nil
        }
        try ensureFetchStillCurrent(context: context, generation: generation)

        recordRequiresUserContext(entry.metadata?.requiresUserContext, for: context)
        let configs = buildPublicModel(from: entry.value)
        cachedConfigs[context] = configs
        cachedAt[context] = entry.cachedAt
        Log.sdk.debug("Loaded remote configs from disk cache (cached at \(entry.cachedAt))")
        return configs
    }

    /// Reads `context`'s copy from disk outside any fetch, so no in-flight generation guards it:
    /// a clear since the call began throws `CancellationError`, which the caller fetches again
    /// after (see `AppActor.getRemoteConfigs()`), rather than serving what was just cleared.
    private func loadUserCopyAfterFailedProbe(
        context: CacheContext,
        clearsAtStart: UInt64
    ) async throws -> AppActorRemoteConfigs? {
        guard clearCount == clearsAtStart else { throw CancellationError() }
        guard let entry = await etagManager.cached([AppActorRemoteConfigItemDTO].self, for: resource(for: context)) else {
            return nil
        }
        guard clearCount == clearsAtStart else { throw CancellationError() }
        recordRequiresUserContext(entry.metadata?.requiresUserContext, for: context)
        let configs = buildPublicModel(from: entry.value)
        cachedConfigs[context] = configs
        cachedAt[context] = entry.cachedAt
        lastCacheContext = context
        return configs
    }

    private func preferredContext(
        userContext: CacheContext,
        publicContext: CacheContext,
        modeContext: ModeContext
    ) -> CacheContext {
        guard userContext.appUserId != nil,
              let decision = freshModeDecision(for: modeContext),
              decision == .requiresUser else {
            return publicContext
        }
        return userContext
    }

    private func freshMemoryCache(for context: CacheContext) -> AppActorRemoteConfigs? {
        guard let cached = cachedConfigs[context], let at = cachedAt[context] else {
            return nil
        }
        let age = dateProvider().timeIntervalSince(at)
        guard age >= -AppActorETagManager.maxClockBackwardDrift, age < Self.cacheTTL else {
            return nil
        }
        return cached
    }

    private func freshModeDecision(for context: ModeContext) -> FetchMode? {
        guard let decision = modeDecisions[context] else { return nil }
        let age = dateProvider().timeIntervalSince(decision.decidedAt)
        guard age >= -AppActorETagManager.maxClockBackwardDrift, age < Self.cacheTTL else {
            modeDecisions.removeValue(forKey: context)
            return nil
        }
        return decision.mode
    }

    private func updateModeDecision(modeContext: ModeContext, requiresUserContext: Bool?) {
        guard let requiresUserContext else { return }
        modeDecisions[modeContext] = ModeDecision(
            mode: requiresUserContext ? .requiresUser : .publicOnly,
            decidedAt: dateProvider()
        )
    }

    private func shouldRefetchPublicResultWithUser(publicContext: CacheContext, userContext: CacheContext) -> Bool {
        guard publicContext.appUserId == nil, userContext.appUserId != nil else {
            return false
        }
        return requiresUserContextByContext[publicContext] != false
    }

    /// Re-runs the fetch with the user context after a public probe.
    ///
    /// Two cases, and they differ in whether the public body is *safe*.
    ///
    /// **The server said this project needs the user context.** Then the public
    /// body is a probe that is wrong for this user, and it must not survive --
    /// on disk or anywhere else. It is dropped before the refetch, so a later
    /// process cannot find it either, and a failed refetch is an error.
    ///
    /// **We have never been told.** That is the offline cold start: the probe
    /// never reached the server, it fell back to a perfectly good document on
    /// disk, and the refetch cannot reach the network either. Dropping the
    /// public copy first threw that document away and left the caller with an
    /// error -- a value that was on disk did not load, and the SDK looked
    /// like it had cached nothing. Here the copy is kept until a user-context
    /// answer exists to replace it, and a network failure falls back to it.
    private func refetchWithUserContext(
        userContext: CacheContext,
        publicContext: CacheContext,
        modeContext: ModeContext,
        publicResult: AppActorRemoteConfigs?,
        forceRefresh: Bool = false
    ) async throws -> AppActorRemoteConfigs {
        let publicBodyIsUnsafe = requiresUserContextByContext[publicContext] == true
        if publicBodyIsUnsafe {
            updateModeDecision(modeContext: modeContext, requiresUserContext: true)
            await discardPublicProbeCache(context: publicContext)
        }

        if !forceRefresh, let cached = freshMemoryCache(for: userContext) {
            updateModeDecision(modeContext: modeContext, requiresUserContext: true)
            if !publicBodyIsUnsafe { await discardPublicProbeCache(context: publicContext) }
            lastCacheContext = userContext
            return cached
        }

        do {
            let configs = try await fetchCoalesced(context: userContext)
            updateModeDecision(modeContext: modeContext, requiresUserContext: true)
            if !publicBodyIsUnsafe { await discardPublicProbeCache(context: publicContext) }
            return configs
        } catch let error as AppActorError where error.isNetworkOrServerError {
            guard !publicBodyIsUnsafe, let publicResult else { throw error }
            // The mode decision stays unrecorded on this path. Writing
            // "needs the user context" from a refetch that never reached the
            // server pins every later call to a context it cannot fetch --
            // so the first offline failure made all the ones after it fail
            // too, even though the answer was on disk the whole time.
            Log.sdk.debug("Remote config user-context refetch failed offline — keeping the public result")
            lastCacheContext = publicContext
            return publicResult
        }
    }

    private func recordRequiresUserContext(_ requiresUserContext: Bool?, for context: CacheContext) {
        requiresUserContextByContext[context] = requiresUserContext
    }

    private func modeResource(_ context: CacheContext) -> AppActorCacheResource {
        .remoteConfigMode(appVersion: context.appVersion, country: context.country)
    }

    private func discardPublicProbeCache(context: CacheContext) async {
        cachedConfigs.removeValue(forKey: context)
        cachedAt.removeValue(forKey: context)
        if lastCacheContext == context {
            lastCacheContext = nil
        }
        // Keep the mode independently, even if the user fetch fails. Never retain the probe body.
        let resource = resource(for: context)
        if let probe = await etagManager.cached([AppActorRemoteConfigItemDTO].self, for: resource),
           probe.verification == .verified, probe.metadata?.requiresUserContext == true {
            await etagManager.storeFresh(true, for: modeResource(context), eTag: nil, verified: true)
        }
        await etagManager.clear(resource)
    }

    private func appUserIdsToClear(for normalized: String?) -> Set<String?> {
        if normalized == nil {
            return [nil]
        }
        return [normalized, nil]
    }

    private func normalizedContext(appUserId: String?, appVersion: String?, country: String?) -> CacheContext {
        CacheContext(
            appUserId: AppActorPaymentValidation.nonBlankAppUserId(appUserId),
            appVersion: normalizedOptional(appVersion),
            country: normalizedOptional(country)?.uppercased()
        )
    }

    private func normalizedOptional(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private func resource(for context: CacheContext) -> AppActorCacheResource {
        .remoteConfigsContext(appUserId: context.appUserId, appVersion: context.appVersion, country: context.country)
    }

    private func storeFreshIfCurrent<T: Encodable & Sendable>(
        _ value: T,
        for resource: AppActorCacheResource,
        eTag: String?,
        verified: Bool,
        metadata: ResponseMetadata,
        context: CacheContext,
        generation: UInt64
    ) async throws {
        try ensureFetchStillCurrent(context: context, generation: generation)
        var metadata = metadata
        metadata.requiresUserContext = requiresUserContextByContext[context] ?? (context.appUserId == nil ? nil : true)
        if context.appUserId == nil, metadata.requiresUserContext != true {
            await etagManager.clear(modeResource(context))
            try ensureFetchStillCurrent(context: context, generation: generation)
        }
        await etagManager.storeFresh(value, for: resource, eTag: eTag, verified: verified, metadata: metadata)
        do {
            try ensureFetchStillCurrent(context: context, generation: generation)
        } catch {
            await etagManager.clear(resource)
            throw error
        }
    }

    private func handleNotModifiedIfCurrent<T: Decodable & Sendable>(
        _ type: T.Type,
        for resource: AppActorCacheResource,
        rotatedETag: String?,
        metadata: ResponseMetadata,
        context: CacheContext,
        generation: UInt64
    ) async throws -> (value: T, verification: AppActorVerificationResult)? {
        try ensureFetchStillCurrent(context: context, generation: generation)
        var metadata = metadata
        metadata.requiresUserContext = requiresUserContextByContext[context]
        let result = await etagManager.handleNotModified(type, for: resource, rotatedETag: rotatedETag, metadata: metadata)
        do {
            try ensureFetchStillCurrent(context: context, generation: generation)
        } catch {
            await etagManager.clear(resource)
            throw error
        }
        return result
    }

    private func ensureFetchStillCurrent(context: CacheContext, generation: UInt64) throws {
        try Task.checkCancellation()
        guard inFlightGenerations[context] == generation else {
            throw CancellationError()
        }
    }
}
