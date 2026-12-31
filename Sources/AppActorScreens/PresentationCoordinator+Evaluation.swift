import Foundation
@_spi(AppActorScreens) import AppActor

extension PresentationCoordinator {
    // MARK: - Shared Selection & Prep

    /// Startup only warms the first placement, without reserving frequency or recording exposure.
    package func preloadFirstPlacement(preferredLocales: [String]) async {
        guard let config = configurationProvider() else { return }
        _ = await prepareSelection(
            placementKey: nil,
            preferredLocales: preferredLocales,
            attributes: [:],
            deadline: nil,
            reserveFrequency: false,
            capturedConfig: config
        )
    }

    func prepareSelection(
        placementKey: String?,
        preferredLocales: [String],
        attributes: [String: JSONValue],
        deadline: TimeInterval?,
        reserveFrequency: Bool,
        capturedConfig: AppActorScreensConfigurationSnapshot
    ) async -> Result<PreparedSelection, ScreenError> {
        let recordEligibility = reserveFrequency
        if Task.isCancelled {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "cancelled"))
        }

        if let deadline, deadline.isNaN {
            recordFallbackEligibility(.unavailable, update: recordEligibility)
            return .failure(.timeout)
        }
        let totalDeadline = ScreenRepository.clampedDeadlineSeconds(deadline, fallback: repository.coldStartDeadline)
        let deadlineEnd = monotonicNowProvider() + totalDeadline

        let effectiveLocales = preferredLocales.isEmpty ? Locale.preferredLanguages : preferredLocales
        let manifestRemaining = deadlineEnd - monotonicNowProvider()
        if manifestRemaining <= 0 {
            recordFallbackEligibility(.unavailable, update: recordEligibility)
            return .failure(.timeout)
        }
        let manifestResult = await repository.loadManifest(
            environment: environment,
            deadline: manifestRemaining,
            preferredLocales: effectiveLocales
        )

        if Task.isCancelled {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "cancelled"))
        }
        guard isSessionUnchanged(captured: capturedConfig) else {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "session_changed"))
        }

        let snapshot: ManifestSnapshot
        switch manifestResult {
        case .success(let loaded):
            snapshot = loaded
        case .failure(let error):
            let eligibility = Self.fallbackEligibility(for: error)
            recordFallbackEligibility(eligibility, update: recordEligibility)
            if eligibility == .unavailable, let placementKey {
                return await tryOfflineFallback(
                    placementKey: placementKey,
                    preferredLocales: effectiveLocales,
                    originalError: error,
                    capturedConfig: capturedConfig,
                    recordEligibility: recordEligibility
                )
            }
            return .failure(error)
        }

        guard let placementKey = placementKey ?? snapshot.manifest.placements.first?.key else {
            return .failure(.skipped(reason: "no_campaigns"))
        }
        let campaigns = snapshot.manifest.placements.first(where: { $0.key == placementKey })?.campaigns ?? []
        let mergedBlocked = await repository.allBlockedRevisionIds(environment: environment)
            .union(snapshot.manifest.blockedRevisionIds.map { $0.lowercased() })

        if Task.isCancelled {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "cancelled"))
        }
        guard isSessionUnchanged(captured: capturedConfig) else {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "session_changed"))
        }

        let assignStore = assignmentStore(for: capturedConfig.apiKey)
        let freqStore = frequencyStore(for: capturedConfig.apiKey)
        let mergedAttributes = Self.mergeAttributes(
            pending: capturedConfig.pendingCustomerAttributes,
            caller: attributes
        )
        let now = nowProvider()
        let monotonicNow = monotonicNowProvider()
        var impressionCounts = await freqStore.activeImpressions(
            for: campaigns,
            now: now,
            monotonicNow: monotonicNow
        )

        let country = countryProvider()
        let appVersion = appVersionProvider()

        while true {
            let context = PlacementEvaluationContext(
                now: now,
                country: country,
                appVersion: appVersion,
                platform: platform,
                entitlements: capturedConfig.activeEntitlementKeys,
                attributes: mergedAttributes,
                campaignImpressions: impressionCounts
            )
            let evalResult = PlacementRuleEngine.evaluate(
                campaigns: campaigns,
                entries: snapshot.manifest.entries,
                blockedRevisionIds: mergedBlocked,
                context: context
            )
            guard let matched = evalResult.matched else {
                // Online evaluation completed cleanly with no match: NEVER fall back to Tier 2 offline pack.
                recordFallbackEligibility(.ineligible, update: recordEligibility)
                return .failure(.skipped(reason: evalResult.decisionReason.rawValue))
            }

            guard let installId = capturedConfig.installId,
                  !installId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                recordFallbackEligibility(.ineligible, update: recordEligibility)
                return .failure(.skipped(reason: "missing_install_id"))
            }

            guard let selection = await assignStore.selectVariant(campaign: matched, installId: installId),
                  let entry = snapshot.manifest.entries[selection.variant.screenId] else {
                recordFallbackEligibility(.ineligible, update: recordEligibility)
                return .failure(.skipped(reason: "missing_target"))
            }

            if let compatibilityError = await repository.validateCompatibility(of: entry) {
                recordFallbackEligibility(.ineligible, update: recordEligibility)
                return .failure(compatibilityError)
            }

            let reservation: FrequencyReservation?
            if reserveFrequency, matched.frequencyCap != nil {
                guard let acquired = await freqStore.reserve(
                    campaign: matched,
                    now: now,
                    monotonicNow: monotonicNow
                ) else {
                    // Mark exhausted and continue to the next lower-priority eligible campaign.
                    impressionCounts[matched.id] = max(matched.frequencyCap?.maxImpressions ?? 1, (impressionCounts[matched.id] ?? 0) + 1)
                    continue
                }
                reservation = acquired
            } else {
                reservation = nil
            }

            let packRemaining = deadlineEnd - monotonicNowProvider()
            // A manifest timeout can exhaust the network budget. A stale selection only reads local CAS.
            if !snapshot.isStaleIfError && packRemaining <= 0 {
                if let reservation {
                    await freqStore.release(reservationId: reservation.reservationId)
                }
                recordFallbackEligibility(.unavailable, update: recordEligibility)
                return .failure(.timeout)
            }
            let packResult = await repository.loadExactPack(
                for: entry,
                packBaseUrl: snapshot.manifest.packBaseUrl,
                environment: environment,
                preferredLocales: effectiveLocales,
                blockedRevisionIds: mergedBlocked,
                manifestGeneration: snapshot.manifest.generation,
                cacheOnly: snapshot.isStaleIfError,
                deadline: snapshot.isStaleIfError ? nil : packRemaining
            )

            switch packResult {
            case .success(let pack):
                if Task.isCancelled {
                    if let reservation {
                        await freqStore.release(reservationId: reservation.reservationId)
                    }
                    recordFallbackEligibility(.ineligible, update: recordEligibility)
                    return .failure(.skipped(reason: "cancelled"))
                }
                guard isSessionUnchanged(captured: capturedConfig) else {
                    if let reservation {
                        await freqStore.release(reservationId: reservation.reservationId)
                    }
                    recordFallbackEligibility(.ineligible, update: recordEligibility)
                    return .failure(.skipped(reason: "session_changed"))
                }
                recordFallbackEligibility(.ineligible, update: recordEligibility)
                return .success(
                    PreparedSelection(
                        campaignId: matched.id,
                        variantId: selection.variant.id,
                        splitVersion: matched.splitVersion,
                        screenId: selection.variant.screenId,
                        revisionId: pack.revisionId,
                        buildId: pack.buildId,
                        pack: pack,
                        reservation: reservation,
                        assignmentStore: assignStore,
                        frequencyStore: freqStore
                    )
                )

            case .failure(let error):
                if let reservation {
                    await freqStore.release(reservationId: reservation.reservationId)
                }
                if Task.isCancelled {
                    recordFallbackEligibility(.ineligible, update: recordEligibility)
                    return .failure(.skipped(reason: "cancelled"))
                }
                let eligibility = Self.fallbackEligibility(for: error)
                recordFallbackEligibility(eligibility, update: recordEligibility)
                if eligibility == .unavailable {
                    return await tryOfflineFallback(
                        placementKey: placementKey,
                        preferredLocales: effectiveLocales,
                        originalError: error,
                        capturedConfig: capturedConfig,
                        recordEligibility: recordEligibility
                    )
                }
                return .failure(error)
            }
        }
    }

    private func tryOfflineFallback(
        placementKey: String,
        preferredLocales: [String],
        originalError: ScreenError,
        capturedConfig: AppActorScreensConfigurationSnapshot,
        recordEligibility: Bool
    ) async -> Result<PreparedSelection, ScreenError> {
        if Task.isCancelled {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "cancelled"))
        }
        guard let appId, !appId.isEmpty else {
            return .failure(originalError)
        }
        let blocked = await repository.allBlockedRevisionIds(environment: environment)
        if Task.isCancelled {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "cancelled"))
        }
        let fallbackResult = await repository.loadOfflineFallback(
            placementKey: placementKey,
            appId: appId,
            environment: environment,
            preferredLocales: preferredLocales,
            blockedRevisionIds: blocked
        )
        if Task.isCancelled {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "cancelled"))
        }
        guard isSessionUnchanged(captured: capturedConfig) else {
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "session_changed"))
        }
        switch fallbackResult {
        case .success(let pack):
            return .success(
                PreparedSelection(
                    campaignId: nil,
                    variantId: nil,
                    splitVersion: nil,
                    screenId: pack.screenKey ?? pack.screenRowId,
                    revisionId: pack.revisionId,
                    buildId: pack.buildId,
                    pack: pack,
                    reservation: nil,
                    assignmentStore: nil,
                    frequencyStore: nil
                )
            )
        case .failure(.skipped(reason: "no_fallback_registered")):
            return .failure(originalError)
        case .failure(.skipped(reason: "revision_blocked")):
            recordFallbackEligibility(.ineligible, update: recordEligibility)
            return .failure(.skipped(reason: "revision_blocked"))
        case .failure(let fallbackError):
            return .failure(fallbackError)
        }
    }


    func isSessionUnchanged(captured: AppActorScreensConfigurationSnapshot) -> Bool {
        guard let current = configurationProvider() else { return false }
        return current.sessionGeneration == captured.sessionGeneration
            && current.identityGeneration == captured.identityGeneration
            && current.apiKey == captured.apiKey
            && current.appUserId == captured.appUserId
    }

    private func assignmentStore(for apiKey: String) -> PlacementAssignmentStore {
        let key = namespaceKey(apiKey: apiKey)
        if let existing = assignmentStores[key] { return existing }
        let namespace = ScreenStorageNamespace(baseDirectory: storageBaseDirectory, apiKey: apiKey, environment: environment)
        let store = PlacementAssignmentStore(namespace: namespace)
        assignmentStores[key] = store
        return store
    }

    private func frequencyStore(for apiKey: String) -> PlacementFrequencyStore {
        let key = namespaceKey(apiKey: apiKey)
        if let existing = frequencyStores[key] { return existing }
        let namespace = ScreenStorageNamespace(baseDirectory: storageBaseDirectory, apiKey: apiKey, environment: environment)
        let store = PresentationNamespaceRegistry.shared.frequencyStore(for: namespace, leaseDuration: leaseDuration)
        frequencyStores[key] = store
        return store
    }

    private func namespaceKey(apiKey: String) -> String {
        "\(ScreenHex.sha256Hex(Data(apiKey.utf8))):\(environment.rawValue)"
    }

    static func jsonValue(from attribute: AppActorAttributeValue) -> JSONValue? {
        switch attribute {
        case .string(let value):
            return .string(value)
        case .number(let value):
            return value.isFinite ? .double(value) : nil
        case .bool(let value):
            return .bool(value)
        case .date, .array:
            return nil
        }
    }
}
