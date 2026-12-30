import Foundation
import os

extension AppActorIntegrationContextManager {
    func writeValidatedIdentifiers(
        _ entries: [(spec: AppActorIntegrationIdentifierSpec, value: String)],
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: () async -> Bool
    ) async throws {
        try await ensureCurrent(isCurrent)
        await alignStateToUser(appUserId)
        await flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
        try await ensureCurrent(isCurrent)

        let session = try await ensureActiveSessionAndSeeded(
            appUserId: appUserId,
            isAnonymous: isAnonymous,
            isCurrent: isCurrent
        )
        try await ensureCurrent(isCurrent)

        try await flushActiveQueueIfNeeded(
            session: session,
            appUserId: appUserId,
            isCurrent: isCurrent
        )
        try await ensureCurrent(isCurrent)

        // Verify local consent for every entry BEFORE incrementing clientSeq or sending anything.
        for entry in entries {
            try assertConsentGranted(for: entry.spec.purpose)
        }

        let observedAt = isoTimestamp()
        var commands: [PendingIntegrationCommand] = []
        commands.reserveCapacity(entries.count)
        for entry in entries {
            let seq = try nextClientSeq()
            let scopeId: String? = entry.spec.scopeKind == .install ? session.installId : nil
            let versionKey = Self.versionKey(
                scopeKind: entry.spec.scopeKind.rawValue,
                key: entry.spec.key
            )
            let cachedVersion = metadata.identifierServerVersions[versionKey]
            let expectedServerVersion: Int? = (entry.spec.scopeKind == .user && (cachedVersion ?? 0) > 0)
                ? cachedVersion
                : nil
            let expectedConsentVersion = metadata.consents[entry.spec.purpose.rawValue]?.version ?? 0

            let command = IntegrationContextCommandDTO.setIdentifier(
                operationId: AppActorIntegrationValidation.generateOperationId(),
                scopeKind: entry.spec.scopeKind.rawValue,
                scopeId: scopeId,
                key: entry.spec.key,
                value: entry.value,
                clientSeq: seq,
                expectedConsentVersion: expectedConsentVersion,
                expectedServerVersion: expectedServerVersion,
                observedAt: observedAt
            )
            commands.append(PendingIntegrationCommand(
                userId: appUserId,
                installId: session.installId,
                sessionId: session.sessionId,
                environment: session.environment,
                isNarrowing: false,
                purpose: entry.spec.purpose.rawValue,
                command: command
            ))
        }

        // Advertising device IDs (`idfa`) are live-send only and never persisted to disk.
        let persistable = commands.filter { !Self.isLiveOnlyAdvertisingDeviceId($0.command) }
        if !persistable.isEmpty {
            try enqueueAndPersist(persistable)
        }

        for chunk in Self.chunkCommandsRespectingUniqueKeys(commands) {
            try await sendCommandBatch(
                chunk,
                appUserId: appUserId,
                installId: session.installId,
                installProof: session.proof,
                isNarrowing: false,
                isCurrent: isCurrent
            )
        }
    }

    func makeSetConsentPending(
        purpose: AppActorIntegrationConsentPurpose,
        decision: AppActorIntegrationConsentDecision,
        appUserId: String,
        session: ActiveSessionContext
    ) -> PendingIntegrationCommand {
        let expectedVersion = metadata.consents[purpose.rawValue]?.version ?? 0
        let command = IntegrationContextCommandDTO.setConsent(
            operationId: AppActorIntegrationValidation.generateOperationId(),
            purpose: purpose.rawValue,
            decision: decision.rawValue,
            policyVersion: AppActorIntegrationValidation.policyVersion,
            expectedVersion: expectedVersion
        )
        return PendingIntegrationCommand(
            userId: appUserId,
            installId: session.installId,
            sessionId: session.sessionId,
            environment: session.environment,
            isNarrowing: false,
            purpose: purpose.rawValue,
            command: command
        )
    }

    func makeClearIdentifierPending(
        spec: AppActorIntegrationIdentifierSpec,
        appUserId: String,
        session: ActiveSessionContext
    ) throws -> PendingIntegrationCommand {
        let seq = try nextClientSeq()
        let scopeId: String? = spec.scopeKind == .install ? session.installId : nil
        let command = IntegrationContextCommandDTO.clearIdentifier(
            operationId: AppActorIntegrationValidation.generateOperationId(),
            scopeKind: spec.scopeKind.rawValue,
            scopeId: scopeId,
            key: spec.key,
            clientSeq: seq,
            observedAt: isoTimestamp()
        )
        return PendingIntegrationCommand(
            userId: appUserId,
            installId: session.installId,
            sessionId: session.sessionId,
            environment: session.environment,
            isNarrowing: false,
            purpose: spec.purpose.rawValue,
            command: command
        )
    }

    func flushActiveQueueIfNeeded(
        session: ActiveSessionContext,
        appUserId: String,
        isCurrent: () async -> Bool
    ) async throws {
        while true {
            try await ensureCurrent(isCurrent)
            let loaded = try loadQueue()
            // Unconditionally drop any legacy persisted `idfa` entry; IDFA is live-send only.
            // Defense in depth: also drop any queued set_identifier or set_consent(granted)
            // for a purpose currently in locallyDeniedPurposes if denial cleanup was interrupted.
            let sanitized = loaded.filter { entry in
                if Self.isLiveOnlyAdvertisingDeviceId(entry.command) {
                    return false
                }
                if metadata.stateUserId == appUserId,
                   entry.userId == appUserId,
                   !entry.isNarrowing,
                   !metadata.locallyDeniedPurposes.isEmpty,
                   let purpose = entry.purpose ?? Self.commandPurpose(entry.command),
                   metadata.locallyDeniedPurposes.contains(purpose),
                   Self.isSetIdentifier(entry.command) || Self.isSetConsentGranted(entry.command) {
                    return false
                }
                return true
            }
            let coalescedResult = Self.coalesceClearCommands(sanitized)
            if sanitized.count != loaded.count || !coalescedResult.removedOperationIds.isEmpty {
                try saveQueue(coalescedResult.commands)
            }
            let matching = coalescedResult.commands.filter {
                !$0.isNarrowing
                    && $0.userId == appUserId
                    && $0.installId == session.installId
                    && $0.environment == session.environment
                    && $0.sessionId == session.sessionId
            }
            guard let chunk = Self.chunkCommandsRespectingUniqueKeys(matching).first else {
                return
            }
            let chunkOpIds = Set(chunk.map(\.command.operationId))
            try await sendCommandBatch(
                chunk,
                appUserId: appUserId,
                installId: session.installId,
                installProof: session.proof,
                isNarrowing: false,
                throwItemOutcomeErrors: false,
                isCurrent: isCurrent
            )
            // Guard against omitted result entries causing an infinite drain loop.
            let remainingIds = Set((try loadQueue()).map(\.command.operationId))
            if !chunkOpIds.isDisjoint(with: remainingIds) {
                return
            }
        }
    }

    func sendCommandBatch(
        _ batch: [PendingIntegrationCommand],
        appUserId: String,
        installId: String,
        installProof: String,
        isNarrowing: Bool,
        throwItemOutcomeErrors: Bool = true,
        isCurrent: () async -> Bool
    ) async throws {
        var busyAttempt = 0
        let request = IntegrationContextWriteRequest(
            installId: installId,
            commands: batch.map(\.command)
        )

        while true {
            if !isNarrowing {
                try await ensureCurrent(isCurrent)
            }
            do {
                let response = try await client.postIntegrationContext(
                    appUserId: appUserId,
                    request: request,
                    installProof: installProof
                )
                if !isNarrowing {
                    try await ensureCurrent(isCurrent)
                }
                try await processBatchResults(
                    response.results,
                    batch: batch,
                    appUserId: appUserId,
                    installId: installId,
                    installProof: installProof,
                    isNarrowing: isNarrowing,
                    throwItemOutcomeErrors: throwItemOutcomeErrors,
                    isCurrent: isCurrent
                )
                return
            } catch let error as AppActorError {
                if !isNarrowing {
                    try await ensureCurrent(isCurrent)
                }
                if error.httpStatus == 403, error.isSignatureVerified {
                    if isNarrowing {
                        clearNarrowingState()
                    } else {
                        invalidateActiveSessionAndDropQueuedWrites(forUserId: appUserId)
                    }
                    throw error
                }
                if isNarrowing,
                   error.httpStatus == 400,
                   error.isSignatureVerified,
                   error.code == "VALIDATION_ERROR" {
                    removeCommands(operationIds: Set(batch.map(\.command.operationId)))
                    throw error
                }
                if error.httpStatus == 503, error.code == "INTEGRATION_CONTEXT_BUSY", busyAttempt < Self.maxBusyRetries {
                    busyAttempt += 1
                    try await sleepForBusy(retryAfter: error.retryAfterSeconds, attempt: busyAttempt)
                    continue
                }
                throw error
            }
        }
    }

    private func processBatchResults(
        _ results: [IntegrationContextItemResultDTO],
        batch: [PendingIntegrationCommand],
        appUserId: String,
        installId: String,
        installProof: String,
        isNarrowing: Bool,
        throwItemOutcomeErrors: Bool,
        isCurrent: () async -> Bool
    ) async throws {
        var removeOpIds = Set<String>()
        var invalidatedPurposes = Set<String>()
        var firstError: AppActorError?
        var needsContextRefresh = false

        for item in results {
            switch item.status {
            case "applied", "duplicate":
                removeOpIds.insert(item.operationId)
                if !isNarrowing {
                    let batchEntry = batch.first { $0.command.operationId == item.operationId }
                    if item.kind == "set_consent", let purpose = item.purpose {
                        if let current = item.currentConsent {
                            metadata.consents[purpose] = IntegrationStoredConsent(
                                decision: current.decision,
                                policyVersion: current.policyVersion,
                                version: current.version
                            )
                            if current.decision == AppActorIntegrationConsentDecision.granted.rawValue,
                               batchEntry.map({ Self.isSetConsentGranted($0.command) }) == true {
                                metadata.locallyDeniedPurposes.remove(purpose)
                            } else if current.decision == AppActorIntegrationConsentDecision.denied.rawValue {
                                metadata.locallyDeniedPurposes.insert(purpose)
                            }
                        } else if let version = item.version {
                            let existing = metadata.consents[purpose]
                            metadata.consents[purpose] = IntegrationStoredConsent(
                                decision: existing?.decision ?? "unknown",
                                policyVersion: existing?.policyVersion,
                                version: version
                            )
                        }
                    } else if let key = item.key, let version = item.version, version > 0 {
                        let vKey = Self.versionKey(scopeKind: item.scopeKind, key: key)
                        metadata.identifierServerVersions[vKey] = version
                    }
                }

            case "conflict":
                removeOpIds.insert(item.operationId)
                let reason = item.reason ?? "conflict"
                if !isNarrowing {
                    switch reason {
                    case "consent_version_conflict":
                        if let purpose = item.purpose, let current = item.currentConsent {
                            metadata.consents[purpose] = IntegrationStoredConsent(
                                decision: current.decision,
                                policyVersion: current.policyVersion,
                                version: current.version
                            )
                            if current.decision == AppActorIntegrationConsentDecision.denied.rawValue {
                                metadata.locallyDeniedPurposes.insert(purpose)
                            }
                            // Never clear locallyDeniedPurposes on consent_version_conflict:
                            // a denied write conflicting with "granted" keeps local denial enforced
                            // until an explicit setConsent(.granted) is confirmed by the server.
                        }
                        if firstError == nil {
                            firstError = AppActorError.serverError(
                                httpStatus: 409,
                                code: "CONSENT_VERSION_CONFLICT",
                                message: "Consent version conflict; adopted authoritative server state.",
                                details: item.purpose,
                                requestId: nil,
                                isSignatureVerified: true
                            )
                        }

                    case "consent_version_mismatch":
                        needsContextRefresh = true
                        if firstError == nil {
                            firstError = AppActorError.serverError(
                                httpStatus: 409,
                                code: "CONSENT_VERSION_MISMATCH",
                                message: "Consent version mismatch; refreshed context without replaying write.",
                                details: item.key,
                                requestId: nil,
                                isSignatureVerified: true
                            )
                        }

                    case "version_conflict":
                        if let key = item.key,
                           let authoritative = item.currentServerVersion ?? item.version,
                           authoritative > 0 {
                            let vKey = Self.versionKey(scopeKind: item.scopeKind, key: key)
                            metadata.identifierServerVersions[vKey] = authoritative
                        }
                        if firstError == nil {
                            firstError = AppActorError.serverError(
                                httpStatus: 409,
                                code: "IDENTIFIER_VERSION_CONFLICT",
                                message: "Identifier version conflict; adopted authoritative serverVersion.",
                                details: item.key,
                                requestId: nil,
                                isSignatureVerified: true
                            )
                        }

                    default:
                        if firstError == nil {
                            firstError = AppActorError.serverError(
                                httpStatus: 409,
                                code: reason.uppercased(),
                                message: "Integration context conflict: \(reason).",
                                details: item.key ?? item.purpose,
                                requestId: nil,
                                isSignatureVerified: true
                            )
                        }
                    }
                }

            case "rejected":
                removeOpIds.insert(item.operationId)
                let reason = item.reason ?? "rejected"
                if !isNarrowing {
                    if reason == "consent_denied" || reason == "consent_unknown" {
                        let batchEntry = batch.first { $0.command.operationId == item.operationId }
                        if let purpose = batchEntry?.purpose
                            ?? item.purpose
                            ?? item.key.flatMap(Self.purpose(forKey:)) {
                            let existing = metadata.consents[purpose]
                            if reason == "consent_denied" {
                                if let current = item.currentConsent,
                                   current.decision == AppActorIntegrationConsentDecision.denied.rawValue {
                                    metadata.consents[purpose] = IntegrationStoredConsent(
                                        decision: current.decision,
                                        policyVersion: current.policyVersion,
                                        version: current.version
                                    )
                                } else {
                                    metadata.consents[purpose] = IntegrationStoredConsent(
                                        decision: AppActorIntegrationConsentDecision.denied.rawValue,
                                        policyVersion: existing?.policyVersion,
                                        version: item.currentConsentVersion ?? existing?.version ?? 0
                                    )
                                }
                                metadata.locallyDeniedPurposes.insert(purpose)
                            } else {
                                if let current = item.currentConsent,
                                   current.decision != AppActorIntegrationConsentDecision.granted.rawValue {
                                    metadata.consents[purpose] = IntegrationStoredConsent(
                                        decision: current.decision,
                                        policyVersion: current.policyVersion,
                                        version: current.version
                                    )
                                    if current.decision == AppActorIntegrationConsentDecision.denied.rawValue {
                                        metadata.locallyDeniedPurposes.insert(purpose)
                                    }
                                } else {
                                    metadata.consents[purpose] = IntegrationStoredConsent(
                                        decision: "unknown",
                                        policyVersion: existing?.policyVersion,
                                        version: item.currentConsentVersion ?? existing?.version ?? 0
                                    )
                                }
                            }
                            invalidatedPurposes.insert(purpose)
                        }
                    }
                    if firstError == nil {
                        firstError = AppActorError.serverError(
                            httpStatus: 422,
                            code: reason.uppercased(),
                            message: "Integration context command rejected: \(reason).",
                            details: item.key ?? item.purpose,
                            requestId: nil,
                            isSignatureVerified: true
                        )
                    }
                }

            default:
                break
            }
        }

        if !removeOpIds.isEmpty || !invalidatedPurposes.isEmpty {
            removeCommandsAndInvalidatedWrites(
                operationIds: removeOpIds,
                userId: appUserId,
                invalidatedPurposes: isNarrowing ? [] : invalidatedPurposes
            )
        }
        persistMetadata()

        if needsContextRefresh && !isNarrowing {
            try? await seedContext(
                appUserId: appUserId,
                installId: installId,
                installProof: installProof,
                isCurrent: isCurrent
            )
        }

        if throwItemOutcomeErrors, let firstError {
            throw firstError
        }
    }

    func flushNarrowingQueueIfNeeded(isCurrent: () async -> Bool) async {
        guard let narrowing = metadata.narrowingSession else { return }
        let proofAccount = (narrowing.usesActiveProofSlot == true)
            ? activeProofAccount
            : narrowingProofAccount

        let proof: String?
        do {
            proof = try proofStore.readProof(account: proofAccount)
        } catch {
            Log.sdk.warn("Keychain unavailable reading narrowing proof; preserving narrowing state for retry: \(error.localizedDescription)")
            return
        }
        guard let proof else {
            clearNarrowingState()
            return
        }

        let loadedQueue: [PendingIntegrationCommand]
        do {
            loadedQueue = try loadQueue()
        } catch {
            Log.sdk.warn("Keychain unavailable loading narrowing queue; preserving ciphertext and narrowing state for retry: \(error.localizedDescription)")
            return
        }

        let coalescedResult = Self.coalesceClearCommands(loadedQueue)
        if !coalescedResult.removedOperationIds.isEmpty {
            do {
                try saveQueue(coalescedResult.commands)
            } catch {
                Log.sdk.warn("Keychain unavailable saving coalesced narrowing queue; preserving ciphertext: \(error.localizedDescription)")
                return
            }
        }

        let narrowingCommands = coalescedResult.commands.filter {
            Self.isNarrowingCandidate($0, for: narrowing)
        }
        guard !narrowingCommands.isEmpty else {
            clearNarrowingState()
            return
        }

        for chunk in Self.chunkCommandsRespectingUniqueKeys(narrowingCommands) {
            do {
                try await sendCommandBatch(
                    chunk,
                    appUserId: narrowing.userId,
                    installId: narrowing.installId,
                    installProof: proof,
                    isNarrowing: true,
                    isCurrent: isCurrent
                )
            } catch let error as AppActorError
                where (error.httpStatus == 403 || error.httpStatus == 404) && error.isSignatureVerified {
                clearNarrowingState()
                return
            } catch let error as AppActorError
                where error.httpStatus == 400 && error.isSignatureVerified && error.code == "VALIDATION_ERROR" {
                Log.sdk.warn("Dropped unrecoverable narrowing batch after verified 400 VALIDATION_ERROR")
                continue
            } catch {
                // Keep narrowing record + remaining commands for a future retry.
                return
            }
        }

        do {
            let remaining = try loadQueue().filter { Self.isNarrowingCandidate($0, for: narrowing) }
            if remaining.isEmpty {
                clearNarrowingState()
            }
        } catch {
            Log.sdk.warn("Keychain unavailable checking remaining narrowing queue; preserving narrowing state for retry: \(error.localizedDescription)")
        }
    }

    func clearNarrowingState() {
        let narrowing = metadata.narrowingSession
        if narrowing?.usesActiveProofSlot == true {
            if metadata.activeSession == nil {
                proofStore.deleteProof(account: activeProofAccount)
            }
        } else {
            proofStore.deleteProof(account: narrowingProofAccount)
        }
        metadata.narrowingSession = nil
        removeNarrowingCommands(matching: narrowing)
        persistMetadata()
    }

    static func isNarrowingCandidate(
        _ entry: PendingIntegrationCommand,
        for narrowing: IntegrationNarrowingSessionMeta
    ) -> Bool {
        if entry.isNarrowing {
            return entry.userId == narrowing.userId && entry.installId == narrowing.installId
        }
        return entry.userId == narrowing.userId
            && entry.installId == narrowing.installId
            && entry.sessionId == narrowing.sessionId
            && entry.command.isNarrowingAllowed
    }

    func invalidateActiveSessionAndDropQueuedWrites(forUserId userId: String) {
        proofStore.deleteProof(account: activeProofAccount)
        metadata.activeSession = nil
        metadata.consents = [:]
        metadata.identifierServerVersions = [:]
        dropNonNarrowingCommands(forUserId: userId)
        persistMetadata()
    }

    private func assertConsentGranted(for purpose: AppActorIntegrationConsentPurpose) throws {
        if metadata.locallyDeniedPurposes.contains(purpose.rawValue) {
            throw AppActorError.clientError(
                kind: .validation,
                code: "CONSENT_DENIED",
                message: "Consent for purpose '\(purpose.rawValue)' is denied."
            )
        }
        let decision = metadata.consents[purpose.rawValue]?.decision ?? "unknown"
        if decision == AppActorIntegrationConsentDecision.denied.rawValue {
            throw AppActorError.clientError(
                kind: .validation,
                code: "CONSENT_DENIED",
                message: "Consent for purpose '\(purpose.rawValue)' is denied."
            )
        }
        guard decision == AppActorIntegrationConsentDecision.granted.rawValue else {
            throw AppActorError.clientError(
                kind: .validation,
                code: "CONSENT_UNKNOWN",
                message: "Consent for purpose '\(purpose.rawValue)' must be granted before setting identifiers."
            )
        }
    }

    private func nextClientSeq() throws -> Int64 {
        guard metadata.clientSeq < AppActorIntegrationValidation.maxClientSeq else {
            throw AppActorError.validationError("Integration client sequence counter reached MAX_SAFE_INTEGER.")
        }
        metadata.clientSeq += 1
        persistMetadata()
        return metadata.clientSeq
    }

    func sleepForBusy(retryAfter: Double?, attempt: Int) async throws {
        let base = max(retryAfter ?? Self.defaultBusyRetryAfter, Self.defaultBusyRetryAfter * pow(2.0, Double(attempt - 1)))
        let jitter = max(0, min(jitterProvider(), 1.0)) * Self.maxBusyJitter
        let delay = min(base + jitter, Self.maxRetryDelay)
        try await sleepProvider(delay)
    }

    private func isoTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: nowProvider())
    }

}
