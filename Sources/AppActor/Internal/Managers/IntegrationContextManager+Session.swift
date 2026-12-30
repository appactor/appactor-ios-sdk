import Foundation
import os

extension AppActorIntegrationContextManager {
    // MARK: - Internal Helpers

    var activeProofAccount: String {
        AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")
    }

    var narrowingProofAccount: String {
        AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "narrowing")
    }

    var queueCacheKey: String {
        "integration-queue-v1:\(projectScope)"
    }

    func acquireOperationLock() async {
        guard isOperationBusy else {
            isOperationBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    func releaseOperationLock() {
        if operationWaiters.isEmpty {
            isOperationBusy = false
        } else {
            operationWaiters.removeFirst().resume()
        }
    }

    func serialized<T>(_ operation: () async throws -> T) async throws -> T {
        await acquireOperationLock()
        defer { releaseOperationLock() }
        return try await operation()
    }

    func serializedNoThrow(_ operation: () async -> Void) async {
        await acquireOperationLock()
        defer { releaseOperationLock() }
        await operation()
    }

    func ensureCurrent(_ isCurrent: () async -> Bool) async throws {
        guard !isReset, !Task.isCancelled else { throw AppActorError.notConfigured }
        guard await isCurrent() else { throw AppActorError.stateChangedDuringOperation }
    }

    func alignStateToUser(_ appUserId: String) async {
        guard metadata.stateUserId != appUserId else { return }
        if let active = metadata.activeSession, active.userId != appUserId {
            proofStore.deleteProof(account: activeProofAccount)
            metadata.activeSession = nil
        }
        metadata.stateUserId = appUserId
        metadata.consents = [:]
        metadata.locallyDeniedPurposes = []
        metadata.identifierServerVersions = [:]
        persistMetadata()
    }

    func isSessionSeeded(for appUserId: String) -> Bool {
        guard let active = metadata.activeSession,
              active.userId == appUserId,
              active.isContextSeeded,
              metadata.stateUserId == appUserId else {
            return false
        }
        return true
    }

    func isConsentGrantedLocally(for purpose: AppActorIntegrationConsentPurpose) -> Bool {
        guard !metadata.locallyDeniedPurposes.contains(purpose.rawValue) else {
            return false
        }
        return metadata.consents[purpose.rawValue]?.decision == AppActorIntegrationConsentDecision.granted.rawValue
    }

    private func ensureInstallId() -> String {
        if let existing = AppActorIntegrationValidation.normalizeOptionalInstallId(metadata.installId) {
            installIdBox.set(existing)
            return existing
        }
        let generated = Self.seedCachedInstallId(in: storage)
        metadata.installId = generated
        installIdBox.set(generated)
        persistMetadata()
        return generated
    }

    private func resolveEnvironment() async -> AppActorIntegrationEnvironment {
        if let environmentOverride {
            return environmentOverride
        }
        if let appTx = await silentSyncFetcher?.appTransaction() {
            switch appTx.environment.lowercased() {
            case "sandbox": return .sandbox
            case "production": return .production
            default: break
            }
        }
        if let receiptFileName = receiptFileNameProvider(), !receiptFileName.isEmpty {
            return receiptFileName == "sandboxReceipt" ? .sandbox : .production
        }
        return .production
    }

    func ensureActiveSessionAndSeeded(
        appUserId: String,
        isAnonymous: Bool,
        preservingDeniedPurposes: Set<String> = [],
        isCurrent: () async -> Bool
    ) async throws -> ActiveSessionContext {
        try await ensureCurrent(isCurrent)
        let installId = ensureInstallId()
        let environment = await resolveEnvironment()
        try await ensureCurrent(isCurrent)

        if let active = metadata.activeSession, active.userId == appUserId {
            if active.environment != environment {
                invalidateActiveSessionAndDropQueuedWrites(forUserId: appUserId)
            } else if let storedProof = try proofStore.readProof(account: activeProofAccount) {
                var currentActive = active
                if !currentActive.isContextSeeded {
                    try await seedContext(
                        appUserId: appUserId,
                        installId: installId,
                        installProof: storedProof,
                        preservingDeniedPurposes: preservingDeniedPurposes,
                        isCurrent: isCurrent
                    )
                    currentActive.isContextSeeded = true
                    metadata.activeSession = currentActive
                    persistMetadata()
                }
                return ActiveSessionContext(
                    installId: installId,
                    sessionId: currentActive.sessionId,
                    environment: currentActive.environment,
                    proof: storedProof
                )
            }
        }

        // Never overwrite a still-live narrowing fallback proof in activeProofAccount.
        if let narrowing = metadata.narrowingSession, narrowing.usesActiveProofSlot == true {
            if let fallbackProof = try proofStore.readProof(account: activeProofAccount) {
                try proofStore.writeProof(fallbackProof, account: narrowingProofAccount)
                metadata.narrowingSession = IntegrationNarrowingSessionMeta(
                    userId: narrowing.userId,
                    installId: narrowing.installId,
                    sessionId: narrowing.sessionId,
                    environment: narrowing.environment,
                    usesActiveProofSlot: false
                )
                persistMetadata()
                proofStore.deleteProof(account: activeProofAccount)
            } else {
                clearNarrowingState()
            }
        }

        // Issue a fresh session.
        let hadSessionBefore = metadata.usersWithSessionHistory.contains(appUserId)
        let allowAnonymousBootstrap = isAnonymous
            && freshlyMintedAnonymousBox.get() == appUserId
            && !hadSessionBefore
        let issued = try await createSessionWithRetries(
            appUserId: appUserId,
            installId: installId,
            environment: environment,
            allowAnonymousBootstrap: allowAnonymousBootstrap,
            isCurrent: isCurrent
        )
        try await ensureCurrent(isCurrent)

        // Fail closed if Keychain cannot persist the proof.
        try proofStore.writeProof(issued.installProof, account: activeProofAccount)

        freshlyMintedAnonymousBox.clearIfMatching(appUserId)
        let active = IntegrationActiveSessionMeta(
            userId: appUserId,
            sessionId: issued.sessionId,
            environment: AppActorIntegrationEnvironment(rawValue: issued.environment) ?? environment,
            isContextSeeded: false
        )
        metadata.activeSession = active
        metadata.stateUserId = appUserId
        metadata.usersWithSessionHistory.insert(appUserId)
        persistMetadata()

        try await seedContext(
            appUserId: appUserId,
            installId: installId,
            installProof: issued.installProof,
            preservingDeniedPurposes: preservingDeniedPurposes,
            isCurrent: isCurrent
        )
        try await ensureCurrent(isCurrent)

        metadata.activeSession?.isContextSeeded = true
        persistMetadata()
        return ActiveSessionContext(
            installId: installId,
            sessionId: active.sessionId,
            environment: active.environment,
            proof: issued.installProof
        )
    }

    private func createSessionWithRetries(
        appUserId: String,
        installId: String,
        environment: AppActorIntegrationEnvironment,
        allowAnonymousBootstrap: Bool,
        isCurrent: () async -> Bool
    ) async throws -> IntegrationSessionResponseDTO {
        var didAnonymousBootstrap = false
        var didRetryConflict = false
        var busyAttempt = 0

        while true {
            try await ensureCurrent(isCurrent)
            do {
                let request = IntegrationSessionCreateRequest(
                    installId: installId,
                    environment: environment.rawValue
                )
                return try await client.createIntegrationSession(appUserId: appUserId, request: request)
            } catch let error as AppActorError {
                try await ensureCurrent(isCurrent)

                // Bootstrap a newly minted anonymous user once on 404 before retrying.
                if error.httpStatus == 404,
                   error.isSignatureVerified,
                   error.code == "NOT_FOUND" || error.code == nil {
                    if allowAnonymousBootstrap,
                       !didAnonymousBootstrap,
                       freshlyMintedAnonymousBox.get() == appUserId,
                       !metadata.usersWithSessionHistory.contains(appUserId) {
                        didAnonymousBootstrap = true
                        try await ensureCurrent(isCurrent)
                        let customerResult = try await client.getCustomer(appUserId: appUserId, eTag: nil)
                        try await ensureCurrent(isCurrent)
                        if case .fresh(_, _, _, let verified) = customerResult, verified {
                            freshlyMintedAnonymousBox.clearIfMatching(appUserId)
                        }
                        continue
                    }
                    throw error
                }

                // Wait for canonical login before establishing integration context.
                if error.httpStatus == 409, error.isSignatureVerified, error.code == "ALIAS_NOT_CANONICAL" {
                    throw AppActorError.serverError(
                        httpStatus: 409,
                        code: "ALIAS_NOT_CANONICAL",
                        message: "Canonical appUserId is required before setting integration context; complete login first.",
                        details: error.details,
                        requestId: error.requestId,
                        isSignatureVerified: true
                    )
                }

                // Retry once on concurrent rotation conflict.
                if error.httpStatus == 409, error.isSignatureVerified, error.code == "CONFLICT", !didRetryConflict {
                    didRetryConflict = true
                    continue
                }

                // Retry transient busy responses with bounded backoff.
                if error.httpStatus == 503, error.code == "INTEGRATION_CONTEXT_BUSY", busyAttempt < Self.maxBusyRetries {
                    busyAttempt += 1
                    try await sleepForBusy(retryAfter: error.retryAfterSeconds, attempt: busyAttempt)
                    continue
                }

                throw error
            }
        }
    }

    func seedContext(
        appUserId: String,
        installId: String,
        installProof: String,
        preservingDeniedPurposes: Set<String> = [],
        isCurrent: () async -> Bool
    ) async throws {
        var busyAttempt = 0
        while true {
            try await ensureCurrent(isCurrent)
            do {
                let state = try await client.getIntegrationContext(
                    appUserId: appUserId,
                    installId: installId,
                    installProof: installProof
                )
                try await ensureCurrent(isCurrent)
                applySeededState(
                    state,
                    appUserId: appUserId,
                    preservingDeniedPurposes: preservingDeniedPurposes
                )
                return
            } catch let error as AppActorError {
                try await ensureCurrent(isCurrent)
                if error.httpStatus == 403, error.isSignatureVerified {
                    invalidateActiveSessionAndDropQueuedWrites(forUserId: appUserId)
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

    private func applySeededState(
        _ state: IntegrationContextStateResponseDTO,
        appUserId: String,
        preservingDeniedPurposes: Set<String> = []
    ) {
        _ = preservingDeniedPurposes
        metadata.stateUserId = appUserId

        var nextConsents: [String: IntegrationStoredConsent] = [:]
        for (purpose, snapshot) in state.consents {
            nextConsents[purpose] = IntegrationStoredConsent(
                decision: snapshot.decision,
                policyVersion: snapshot.policyVersion,
                version: snapshot.version
            )
            if snapshot.decision == AppActorIntegrationConsentDecision.denied.rawValue {
                metadata.locallyDeniedPurposes.insert(purpose)
            }
            // Never remove from locallyDeniedPurposes during GET refresh; only an explicit
            // set_consent(granted) confirmed as applied/duplicate by the server clears it.
        }
        metadata.consents = nextConsents

        var nextVersions: [String: Int] = [:]
        for item in state.identifiers {
            let key = Self.versionKey(scopeKind: item.scopeKind, key: item.key)
            nextVersions[key] = item.serverVersion
        }
        metadata.identifierServerVersions = nextVersions
        persistMetadata()
    }

}
