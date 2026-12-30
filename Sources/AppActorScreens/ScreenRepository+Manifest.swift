import Foundation
@_spi(AppActorScreens) import AppActor

extension ScreenRepository {
    func triggerBackgroundRefresh(
        environment: ScreenEnvironment,
        capturedConfig: AppActorScreensConfigurationSnapshot,
        preferredLocales: [String]
    ) {
        let key = namespaceKey(apiKey: capturedConfig.apiKey, environment: environment)
        let deadlineInstant = ContinuousClock.now + .seconds(30)
        let task = getOrCreateManifestTask(
            key: key,
            environment: environment,
            capturedConfig: capturedConfig,
            preferredLocales: preferredLocales,
            timeoutInterval: 30,
            verifyEntryPacks: true
        )
        Task { [weak self] in
            guard let self else { return }
            guard let outcome = try? await task.value else { return }
            _ = try? await self.ensureManifestEntryPacksVerified(
                outcome: outcome,
                key: key,
                apiKey: capturedConfig.apiKey,
                environment: environment,
                preferredLocales: preferredLocales,
                capturedConfig: capturedConfig,
                deadlineInstant: deadlineInstant
            )
        }
    }

    func getOrCreateManifestTask(
        key: String,
        environment: ScreenEnvironment,
        capturedConfig: AppActorScreensConfigurationSnapshot,
        preferredLocales: [String],
        timeoutInterval: TimeInterval,
        verifyEntryPacks: Bool
    ) -> Task<ManifestFetchOutcome, Error> {
        if let existing = inFlightManifestTasks[key] {
            return existing.task
        }
        let nextSeq = (manifestSequence[key] ?? 0) + 1
        manifestSequence[key] = nextSeq
        let taskID = UUID()
        let task = Task<ManifestFetchOutcome, Error> { [weak self] in
            guard let self else { throw ScreenError.skipped(reason: "repository_deallocated") }
            defer {
                Task { await self.clearInFlightManifestTask(for: key, id: taskID) }
            }
            return try await self.performManifestFetch(
                key: key,
                fetchSeq: nextSeq,
                environment: environment,
                capturedConfig: capturedConfig,
                preferredLocales: preferredLocales,
                timeoutInterval: timeoutInterval,
                verifyEntryPacks: verifyEntryPacks
            )
        }
        inFlightManifestTasks[key] = (taskID, task)
        return task
    }

    private func performManifestFetch(
        key: String,
        fetchSeq: UInt64,
        environment: ScreenEnvironment,
        capturedConfig: AppActorScreensConfigurationSnapshot,
        preferredLocales: [String],
        timeoutInterval: TimeInterval,
        verifyEntryPacks: Bool
    ) async throws -> ManifestFetchOutcome {
        let apiKey = capturedConfig.apiKey
        let apiKeyHash = PublicCatalog.hash(Data(apiKey.utf8))
        let path = "\(PublicCatalog.prefix)\(apiKeyHash)/screens/\(environment.rawValue)/manifest"
        let url = capturedConfig.baseURL.appendingPathComponent(path)

        let now = nowProvider()
        let store = manifestStore(for: apiKey, environment: environment)
        let cache = packCache(for: apiKey, environment: environment)
        let existingValid = await validPreviousRecord(key: key, store: store, now: now)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutInterval
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        if let existingValid {
            request.setValue(existingValid.record.etag, forHTTPHeaderField: "If-None-Match")
        }

        let (body, http) = try await BoundedHTTPDownloader.fetch(
            request: request,
            configuration: session.configuration,
            maxBytes: Self.maxManifestBodyBytes,
            allowedStatusCodes: [200, 304],
            resourceName: "screen manifest"
        )
        guard http.value(forHTTPHeaderField: "X-AppActor-Signature-Mode")?.lowercased() == "catalog-v1" else {
            throw ScreenError.failed("Manifest response missing catalog-v1 signature mode.")
        }

        let verifyNow = nowProvider()
        let verifyResult = ResponseSignatureVerifier.verifyCatalog(
            http,
            body: body,
            apiKey: apiKey,
            target: path,
            sentETag: existingValid?.record.etag,
            digest: existingValid?.record.bodySha256,
            key: v1Key,
            keyring: keyring,
            now: verifyNow
        )
        guard verifyResult == .success else {
            throw ScreenError.failed("Manifest catalog-v1 verification failed: \(verifyResult).")
        }

        guard let signedAt = http.value(forHTTPHeaderField: "X-AppActor-Signature-Timestamp").flatMap(TimeInterval.init),
              let expiresAt = http.value(forHTTPHeaderField: "X-AppActor-Signature-Expires").flatMap(TimeInterval.init),
              let bodySha256 = http.value(forHTTPHeaderField: "X-AppActor-Body-SHA256"),
              let responseETag = http.value(forHTTPHeaderField: "ETag") else {
            throw ScreenError.failed("Manifest response missing required signed headers.")
        }
        let keyId = http.value(forHTTPHeaderField: "X-AppActor-Key-Id")

        // Guard against stale/superseded session before touching any state.
        try verifySessionUnchanged(captured: capturedConfig)
        await hydrateLatestAppliedSignedAtIfNeeded(key: key, store: store)

        if http.statusCode == 304 {
            guard let existingValid else {
                throw ScreenError.failed("Received 304 without valid cached manifest.")
            }
            guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
                throw ScreenError.skipped(reason: "manifest_superseded")
            }
            latestAppliedSequence[key] = fetchSeq
            latestAppliedSignedAt[key] = max(latestAppliedSignedAt[key] ?? -.infinity, signedAt)

            let mergedBlocked = await effectiveBlockedRevisions(
                key: key,
                apiKey: apiKey,
                environment: environment,
                additional: Set(existingValid.manifest.blockedRevisionIds)
            )
            try verifySessionUnchanged(captured: capturedConfig)
            guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
                throw ScreenError.skipped(reason: "manifest_superseded")
            }
            knownBlockedRevisions[key, default: []].formUnion(mergedBlocked)
            try await store.saveBlockedRevisions(knownBlockedRevisions[key]!)
            try verifySessionUnchanged(captured: capturedConfig)
            guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
                throw ScreenError.skipped(reason: "manifest_superseded")
            }

            let refreshedRecord = PersistedManifestRecord(
                apiKeySha256: existingValid.record.apiKeySha256,
                environment: environment,
                rawBody: existingValid.record.rawBody,
                etag: responseETag,
                bodySha256: existingValid.record.bodySha256,
                signedAt: signedAt,
                expiresAt: expiresAt,
                keyId: keyId,
                fetchedAt: verifyNow
            )
            let snapshot = ManifestSnapshot(
                manifest: existingValid.manifest,
                etag: refreshedRecord.etag,
                bodySha256: refreshedRecord.bodySha256,
                signedAt: refreshedRecord.signedAt,
                expiresAt: refreshedRecord.expiresAt,
                keyId: refreshedRecord.keyId,
                contentChanged: false
            )
            if !verifyEntryPacks {
                _ = try await promoteManifest(
                    snapshot: snapshot,
                    record: refreshedRecord,
                    fetchSeq: fetchSeq,
                    capturedConfig: capturedConfig,
                    key: key,
                    store: store
                )
            }
            return ManifestFetchOutcome(snapshot: snapshot, record: refreshedRecord, fetchSeq: fetchSeq)
        }

        let envelope: APIResponseEnvelope<PublicScreenManifest>
        do {
            envelope = try decoder.decode(APIResponseEnvelope<PublicScreenManifest>.self, from: body)
        } catch {
            throw ScreenError.failed("Manifest JSON decode failed: \(error.localizedDescription)")
        }
        let manifest = envelope.data
        guard manifest.schemaVersion == 1, manifest.environment == environment else {
            throw ScreenError.failed("Manifest schemaVersion or environment mismatch.")
        }

        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
            throw ScreenError.skipped(reason: "manifest_superseded")
        }
        latestAppliedSequence[key] = fetchSeq
        latestAppliedSignedAt[key] = max(latestAppliedSignedAt[key] ?? -.infinity, signedAt)

        // Immediately merge & persist blockedRevisionIds monotonically without clobbering the active manifest snapshot.
        let mergedBlocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: apiKey,
            environment: environment,
            additional: Set(manifest.blockedRevisionIds)
        )
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
            throw ScreenError.skipped(reason: "manifest_superseded")
        }
        knownBlockedRevisions[key, default: []].formUnion(mergedBlocked)
        let persistedBlocked = knownBlockedRevisions[key]!
        try await store.saveBlockedRevisions(persistedBlocked)
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
            throw ScreenError.skipped(reason: "manifest_superseded")
        }

        // Content change detection relies strictly on signed ETag / bodySha256 (never generation alone).
        let previousRecord = existingValid?.record
        let contentChanged: Bool
        if let previousRecord {
            contentChanged = previousRecord.bodySha256 != bodySha256
                || !ScreenETag.weakMatch(previousRecord.etag, responseETag)
        } else {
            contentChanged = true
        }

        let newRecord = PersistedManifestRecord(
            apiKeySha256: apiKeyHash,
            environment: environment,
            rawBody: body,
            etag: responseETag,
            bodySha256: bodySha256,
            signedAt: signedAt,
            expiresAt: expiresAt,
            keyId: keyId,
            fetchedAt: verifyNow
        )
        let snapshot = ManifestSnapshot(
            manifest: manifest,
            etag: responseETag,
            bodySha256: bodySha256,
            signedAt: signedAt,
            expiresAt: expiresAt,
            keyId: keyId,
            contentChanged: contentChanged
        )

        if verifyEntryPacks {
            return ManifestFetchOutcome(snapshot: snapshot, record: newRecord, fetchSeq: fetchSeq)
        }

        guard let existingValid else {
            // Cold start or previous active manifest expired: promote immediately.
            _ = try await promoteManifest(
                snapshot: snapshot,
                record: newRecord,
                fetchSeq: fetchSeq,
                capturedConfig: capturedConfig,
                key: key,
                store: store
            )
            return ManifestFetchOutcome(snapshot: snapshot, record: newRecord, fetchSeq: fetchSeq)
        }

        let latestBlocked = knownBlockedRevisions[key] ?? persistedBlocked
        let newIsComplete = await areAllNonBlockedEntriesVerified(
            manifest,
            cache: cache,
            preferredLocales: preferredLocales,
            blocked: latestBlocked
        )
        let shouldPromoteImmediately: Bool
        if newIsComplete {
            shouldPromoteImmediately = true
        } else {
            let existingIsComplete = await areAllNonBlockedEntriesVerified(
                existingValid.manifest,
                cache: cache,
                preferredLocales: preferredLocales,
                blocked: latestBlocked
            )
            shouldPromoteImmediately = !existingIsComplete
        }
        if shouldPromoteImmediately {
            _ = try await promoteManifest(
                snapshot: snapshot,
                record: newRecord,
                fetchSeq: fetchSeq,
                capturedConfig: capturedConfig,
                key: key,
                store: store
            )
            return ManifestFetchOutcome(snapshot: snapshot, record: newRecord, fetchSeq: fetchSeq)
        }

        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: signedAt) else {
            throw ScreenError.skipped(reason: "manifest_superseded")
        }
        // Keep previous valid unexpired active snapshot intact until all non-blocked entry packs verify.
        stagedManifests[key] = StagedManifestEntry(
            snapshot: snapshot,
            record: newRecord,
            fetchSeq: fetchSeq,
            capturedConfig: capturedConfig
        )
        return ManifestFetchOutcome(snapshot: snapshot, record: newRecord, fetchSeq: fetchSeq)
    }

    func ensureManifestEntryPacksVerified(
        outcome: ManifestFetchOutcome,
        key: String,
        apiKey: String,
        environment: ScreenEnvironment,
        preferredLocales: [String],
        capturedConfig: AppActorScreensConfigurationSnapshot,
        deadlineInstant: ContinuousClock.Instant
    ) async throws {
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: outcome.fetchSeq, signedAt: outcome.snapshot.signedAt) else {
            throw ScreenError.skipped(reason: "manifest_superseded")
        }

        let cache = packCache(for: apiKey, environment: environment)
        let store = manifestStore(for: apiKey, environment: environment)
        let blocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: apiKey,
            environment: environment,
            additional: Set(outcome.snapshot.manifest.blockedRevisionIds)
        )
        let downloader = makeDownloader()

        for entry in outcome.snapshot.manifest.entries.values {
            try verifySessionUnchanged(captured: capturedConfig)
            guard isSequenceCurrent(key: key, fetchSeq: outcome.fetchSeq, signedAt: outcome.snapshot.signedAt) else {
                throw ScreenError.skipped(reason: "manifest_superseded")
            }
            if isBlocked(entry.revisionId, in: blocked) {
                continue
            }
            try downloader.validateEntryCompatibility(entry)
            let resolved = ScreenLocaleResolver.resolve(
                preferredLocales: preferredLocales,
                availableLanguages: Set(entry.artifacts.keys)
            )
            guard let artifact = entry.artifacts[resolved.language] else {
                throw ScreenError.failed("Pack artifact missing for resolved language \"\(resolved.language)\".")
            }
            if await cache.load(jsonSha256: artifact.jsonSha256) != nil {
                continue
            }
            guard let packBaseUrl = outcome.snapshot.manifest.packBaseUrl else {
                throw ScreenError.failed("Manifest missing packBaseUrl for pack download.")
            }
            _ = try await fetchAndCachePack(
                artifact: artifact,
                packBaseUrl: packBaseUrl,
                key: key,
                environment: environment,
                preferredLocales: preferredLocales,
                cache: cache,
                capturedConfig: capturedConfig,
                downloader: downloader,
                deadlineInstant: deadlineInstant
            )
        }

        let postBlocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: apiKey,
            environment: environment,
            additional: Set(outcome.snapshot.manifest.blockedRevisionIds)
        )
        guard await areAllNonBlockedEntriesVerified(
            outcome.snapshot.manifest,
            cache: cache,
            preferredLocales: preferredLocales,
            blocked: postBlocked
        ) else {
            throw ScreenError.failed("Manifest entry pack verification incomplete before promotion.")
        }

        let promoted = try await promoteManifest(
            snapshot: outcome.snapshot,
            record: outcome.record,
            fetchSeq: outcome.fetchSeq,
            capturedConfig: capturedConfig,
            key: key,
            store: store
        )
        if !promoted {
            throw ScreenError.skipped(reason: "manifest_superseded")
        }
    }

    @discardableResult
    private func promoteManifest(
        snapshot: ManifestSnapshot,
        record: PersistedManifestRecord,
        fetchSeq: UInt64,
        capturedConfig: AppActorScreensConfigurationSnapshot,
        key: String,
        store: ScreenManifestStore
    ) async throws -> Bool {
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: snapshot.signedAt) else {
            return false
        }
        let mergedBlocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: capturedConfig.apiKey,
            environment: snapshot.manifest.environment,
            additional: Set(snapshot.manifest.blockedRevisionIds)
        )
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: snapshot.signedAt) else {
            return false
        }
        knownBlockedRevisions[key, default: []].formUnion(mergedBlocked)
        let persistedBlocked = knownBlockedRevisions[key]!
        try await store.save(record)
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: snapshot.signedAt) else {
            return false
        }
        try await store.saveBlockedRevisions(persistedBlocked)
        try verifySessionUnchanged(captured: capturedConfig)
        guard isSequenceCurrent(key: key, fetchSeq: fetchSeq, signedAt: snapshot.signedAt) else {
            return false
        }
        memoryManifests[key] = (snapshot, record)
        if let staged = stagedManifests[key], staged.fetchSeq <= fetchSeq {
            stagedManifests.removeValue(forKey: key)
        }
        return true
    }

    func tryPromoteStagedManifest(
        key: String,
        apiKey: String,
        environment: ScreenEnvironment,
        preferredLocales: [String]
    ) async {
        guard let staged = validStagedManifest(key: key, now: nowProvider()) else { return }
        guard isSequenceCurrent(key: key, fetchSeq: staged.fetchSeq, signedAt: staged.snapshot.signedAt) else {
            return
        }
        let cache = packCache(for: apiKey, environment: environment)
        let blocked = await effectiveBlockedRevisions(
            key: key,
            apiKey: apiKey,
            environment: environment,
            additional: Set(staged.snapshot.manifest.blockedRevisionIds)
        )
        guard await areAllNonBlockedEntriesVerified(
            staged.snapshot.manifest,
            cache: cache,
            preferredLocales: preferredLocales,
            blocked: blocked
        ) else {
            return
        }
        let store = manifestStore(for: apiKey, environment: environment)
        _ = try? await promoteManifest(
            snapshot: staged.snapshot,
            record: staged.record,
            fetchSeq: staged.fetchSeq,
            capturedConfig: staged.capturedConfig,
            key: key,
            store: store
        )
    }

    func areAllNonBlockedEntriesVerified(
        _ manifest: PublicScreenManifest,
        cache: ScreenPackDiskCache,
        preferredLocales: [String],
        blocked: Set<String>
    ) async -> Bool {
        let downloader = makeDownloader()
        for entry in manifest.entries.values {
            if isBlocked(entry.revisionId, in: blocked) {
                continue
            }
            do {
                try downloader.validateEntryCompatibility(entry)
            } catch {
                return false
            }
            let resolved = ScreenLocaleResolver.resolve(
                preferredLocales: preferredLocales,
                availableLanguages: Set(entry.artifacts.keys)
            )
            guard let artifact = entry.artifacts[resolved.language] else {
                return false
            }
            if await cache.load(jsonSha256: artifact.jsonSha256) == nil {
                return false
            }
        }
        return true
    }

}
