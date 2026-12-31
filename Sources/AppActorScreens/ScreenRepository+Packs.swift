import Foundation
@_spi(AppActorScreens) import AppActor

extension ScreenRepository {
    // MARK: - Pack Loading

    /// Resolves the best matching language pack for `entry`, checks `blockedRevisionIds` across Tier 0/1/2,
    /// validates compatibility, checks `screens-cas`, and fetches via coalesced streaming download if absent.
    public func loadPack(
        for entry: ScreenCatalogEntry,
        packBaseUrl: String?,
        preferredLocales: [String],
        environment: ScreenEnvironment,
        blockedRevisionIds: Set<String> = [],
        manifestGeneration: Int? = nil,
        deadline: TimeInterval? = nil
    ) async -> Result<ScreenPackResult, ScreenError> {
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
        }
        guard let initialConfig = configurationProvider() else {
            return .failure(.notConfigured)
        }

        let totalDeadline = Self.clampedDeadlineSeconds(deadline, fallback: coldStartDeadline)
        let deadlineInstant = ContinuousClock.now + .milliseconds(Int64((totalDeadline * 1000).rounded()))
        let key = namespaceKey(apiKey: initialConfig.apiKey, environment: environment)

        let combinedBlocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: initialConfig.apiKey,
            environment: environment,
            additional: blockedRevisionIds
        )
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
        }
        if isBlocked(entry.revisionId, in: combinedBlocked) {
            return .failure(.skipped(reason: "revision_blocked"))
        }

        let now = nowProvider()
        let active = await currentManifest(environment: environment)
        let staged = validStagedManifest(key: key, now: now)

        let stagedCandidate: (slug: String, entry: ScreenCatalogEntry, packBaseUrl: String?, generation: Int)?
        if let staged {
            let slug = Self.findSlug(for: entry, in: staged.snapshot.manifest.entries)
                ?? active.flatMap { Self.findSlug(for: entry, in: $0.manifest.entries) }
            if let slug, let stagedEntry = staged.snapshot.manifest.entries[slug] {
                stagedCandidate = (
                    slug: slug,
                    entry: stagedEntry,
                    packBaseUrl: staged.snapshot.manifest.packBaseUrl,
                    generation: staged.snapshot.manifest.generation
                )
            } else {
                stagedCandidate = nil
            }
        } else {
            stagedCandidate = nil
        }

        let effectiveLocales = preferredLocales.isEmpty ? Locale.preferredLanguages : preferredLocales

        if let candidate = stagedCandidate {
            if isBlocked(candidate.entry.revisionId, in: combinedBlocked) {
                return .failure(.skipped(reason: "revision_blocked"))
            }
            let stagedResult = await loadSinglePack(
                entry: candidate.entry,
                packBaseUrl: candidate.packBaseUrl,
                preferredLocales: effectiveLocales,
                environment: environment,
                blockedRevisionIds: blockedRevisionIds,
                manifestGeneration: candidate.generation,
                key: key,
                initialConfig: initialConfig,
                deadlineInstant: deadlineInstant
            )
            switch stagedResult {
            case .success(let pack):
                await tryPromoteStagedManifest(
                    key: key,
                    apiKey: initialConfig.apiKey,
                    environment: environment,
                    preferredLocales: effectiveLocales
                )
                return .success(pack)
            case .failure(let stagedError):
                guard case .failed = stagedError,
                      let active = await currentManifest(environment: environment),
                      let fallbackEntry = active.manifest.entries[candidate.slug] else {
                    return .failure(stagedError)
                }
                let postBlocked = await effectiveBlockedRevisions(
                    key: key,
                    apiKey: initialConfig.apiKey,
                    environment: environment,
                    additional: blockedRevisionIds
                )
                if isBlocked(fallbackEntry.revisionId, in: postBlocked) {
                    return .failure(.skipped(reason: "revision_blocked"))
                }
                let activePackBaseUrl = active.manifest.packBaseUrl ?? packBaseUrl
                guard fallbackEntry.revisionId != candidate.entry.revisionId
                        || fallbackEntry.buildId != candidate.entry.buildId
                        || activePackBaseUrl != candidate.packBaseUrl else {
                    return .failure(stagedError)
                }
                return await loadSinglePack(
                    entry: fallbackEntry,
                    packBaseUrl: activePackBaseUrl,
                    preferredLocales: effectiveLocales,
                    environment: environment,
                    blockedRevisionIds: blockedRevisionIds,
                    manifestGeneration: active.manifest.generation,
                    key: key,
                    initialConfig: initialConfig,
                    deadlineInstant: deadlineInstant
                )
            }
        }

        let result = await loadSinglePack(
            entry: entry,
            packBaseUrl: packBaseUrl,
            preferredLocales: effectiveLocales,
            environment: environment,
            blockedRevisionIds: blockedRevisionIds,
            manifestGeneration: manifestGeneration,
            key: key,
            initialConfig: initialConfig,
            deadlineInstant: deadlineInstant
        )
        if case .success = result {
            await tryPromoteStagedManifest(
                key: key,
                apiKey: initialConfig.apiKey,
                environment: environment,
                preferredLocales: effectiveLocales
            )
        }
        return result
    }

    /// Loads and verifies the exact evaluated `entry` without substituting any staged manifest revision
    /// for the same slug, so targeting/attribution and pack content always come from the same generation.
    func loadExactPack(
        for entry: ScreenCatalogEntry,
        packBaseUrl: String?,
        environment: ScreenEnvironment,
        preferredLocales: [String],
        blockedRevisionIds: Set<String> = [],
        manifestGeneration: Int? = nil,
        cacheOnly: Bool = false,
        deadline: TimeInterval? = nil
    ) async -> Result<ScreenPackResult, ScreenError> {
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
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

        let combinedBlocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: initialConfig.apiKey,
            environment: environment,
            additional: blockedRevisionIds
        )
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
        }
        if isBlocked(entry.revisionId, in: combinedBlocked) {
            return .failure(.skipped(reason: "revision_blocked"))
        }

        let effectiveLocales = preferredLocales.isEmpty ? Locale.preferredLanguages : preferredLocales
        return await loadSinglePack(
            entry: entry,
            packBaseUrl: packBaseUrl,
            preferredLocales: effectiveLocales,
            environment: environment,
            blockedRevisionIds: blockedRevisionIds,
            manifestGeneration: manifestGeneration,
            key: key,
            initialConfig: initialConfig,
            cacheOnly: cacheOnly,
            deadlineInstant: deadlineInstant
        )
    }

    private func loadSinglePack(
        entry: ScreenCatalogEntry,
        packBaseUrl: String?,
        preferredLocales: [String],
        environment: ScreenEnvironment,
        blockedRevisionIds: Set<String>,
        manifestGeneration: Int?,
        key: String,
        initialConfig: AppActorScreensConfigurationSnapshot,
        cacheOnly: Bool = false,
        deadlineInstant: ContinuousClock.Instant
    ) async -> Result<ScreenPackResult, ScreenError> {
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
        }
        let downloader = makeDownloader()
        do {
            try downloader.validateEntryCompatibility(entry)
        } catch is CancellationError {
            return .failure(.skipped(reason: "cancelled"))
        } catch let error as ScreenError {
            return .failure(error)
        } catch {
            return .failure(.failed(error.localizedDescription))
        }

        let resolved = ScreenLocaleResolver.resolve(
            preferredLocales: preferredLocales,
            availableLanguages: Set(entry.artifacts.keys)
        )
        guard let artifact = entry.artifacts[resolved.language] else {
            return .failure(.failed("Pack artifact missing for resolved language \"\(resolved.language)\"."))
        }

        let cache = packCache(for: initialConfig.apiKey, environment: environment)
        if let cachedJSON = await cache.load(jsonSha256: artifact.jsonSha256), cachedJSON.count == artifact.jsonBytes {
            if Task.isCancelled {
                return .failure(.skipped(reason: "cancelled"))
            }
            return .success(
                ScreenPackResult(
                    environment: environment,
                    source: .cache,
                    screenRowId: entry.screenRowId,
                    screenKey: nil,
                    buildId: entry.buildId,
                    revisionId: entry.revisionId,
                    revisionNumber: entry.revisionNumber,
                    language: resolved.language,
                    direction: resolved.direction,
                    jsonData: cachedJSON,
                    jsonSha256: artifact.jsonSha256,
                    manifestGeneration: manifestGeneration
                )
            )
        }

        guard !cacheOnly else {
            return .failure(.failed("Offline pack unavailable in cache."))
        }
        guard let packBaseUrl else {
            return .failure(.failed("Manifest missing packBaseUrl for pack download."))
        }

        do {
            let jsonData = try await fetchAndCachePack(
                artifact: artifact,
                packBaseUrl: packBaseUrl,
                key: key,
                environment: environment,
                preferredLocales: preferredLocales,
                cache: cache,
                capturedConfig: initialConfig,
                downloader: downloader,
                deadlineInstant: deadlineInstant
            )
            try verifySessionUnchanged(captured: initialConfig)
            if Task.isCancelled {
                return .failure(.skipped(reason: "cancelled"))
            }
            let postBlocked = await effectiveBlockedRevisions(
                key: key,
                apiKey: initialConfig.apiKey,
                environment: environment,
                additional: blockedRevisionIds
            )
            if Task.isCancelled {
                return .failure(.skipped(reason: "cancelled"))
            }
            if isBlocked(entry.revisionId, in: postBlocked) {
                return .failure(.skipped(reason: "revision_blocked"))
            }
            return .success(
                ScreenPackResult(
                    environment: environment,
                    source: .network,
                    screenRowId: entry.screenRowId,
                    screenKey: nil,
                    buildId: entry.buildId,
                    revisionId: entry.revisionId,
                    revisionNumber: entry.revisionNumber,
                    language: resolved.language,
                    direction: resolved.direction,
                    jsonData: jsonData,
                    jsonSha256: artifact.jsonSha256,
                    manifestGeneration: manifestGeneration
                )
            )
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

    func fetchAndCachePack(
        artifact: ScreenBuildArtifact,
        packBaseUrl: String,
        key: String,
        environment: ScreenEnvironment,
        preferredLocales: [String],
        cache: ScreenPackDiskCache,
        capturedConfig: AppActorScreensConfigurationSnapshot,
        downloader: ScreenPackDownloader,
        deadlineInstant: ContinuousClock.Instant
    ) async throws -> Data {
        let packKey = "\(key):\(artifact.gzipSha256)"
        let remainingTimeout = max(0.5, Self.remainingSeconds(until: deadlineInstant))
        let task: Task<Data, Error>
        if let existing = inFlightPackTasks[packKey] {
            task = existing.task
        } else {
            let taskID = UUID()
            let newTask = Task<Data, Error> { [weak self] in
                guard let self else { throw ScreenError.skipped(reason: "repository_deallocated") }
                defer {
                    Task { await self.clearInFlightPackTask(for: packKey, id: taskID) }
                }
                let data = try await downloader.fetchAndVerify(
                    artifact: artifact,
                    packBaseUrl: packBaseUrl,
                    timeoutInterval: remainingTimeout
                )
                try await self.verifySessionUnchanged(captured: capturedConfig)
                let protectedHashes = await self.activeProtectedPackHashes(
                    key: key,
                    apiKey: capturedConfig.apiKey,
                    environment: environment,
                    preferredLocales: preferredLocales
                )
                // Verification is complete. A full or unwritable CAS must not prevent delivery.
                try? await cache.store(jsonData: data, jsonSha256: artifact.jsonSha256, protectedHashes: protectedHashes)
                return data
            }
            inFlightPackTasks[packKey] = (taskID, newTask)
            task = newTask
        }
        return try await Self.awaitWithDeadline(task: task, deadline: deadlineInstant)
    }

}
