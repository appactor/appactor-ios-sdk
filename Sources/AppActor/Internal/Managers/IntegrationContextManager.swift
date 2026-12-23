import Foundation
import os

private final class LockedInstallIdBox: Sendable {
    private let state = OSAllocatedUnfairLock<String?>(initialState: nil)

    func get() -> String? {
        state.withLock { $0 }
    }

    func set(_ value: String?) {
        state.withLock { $0 = value }
    }
}

/// Serialized manager for integration install sessions, consent state,
/// encrypted offline command persistence, and offline-logout narrowing.
actor AppActorIntegrationContextManager {

    private let projectScope: String
    private let environmentOverride: AppActorIntegrationEnvironment?
    private let storage: any AppActorPaymentStorage
    private let client: any AppActorPaymentClientProtocol
    private let proofStore: any AppActorIntegrationProofStore
    private let queueCrypto: any AppActorIntegrationQueueCrypto
    private let queueBlobStore: any AppActorIntegrationQueueBlobStore
    private let silentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)?
    private let deviceIdentifierProvider: any AppActorDeviceIdentifierProvider
    private let receiptFileNameProvider: @Sendable () -> String?
    private let nowProvider: @Sendable () -> Date
    private let sleepProvider: @Sendable (TimeInterval) async throws -> Void
    private let jitterProvider: @Sendable () -> Double

    private nonisolated let installIdBox = LockedInstallIdBox()
    private var metadata: IntegrationContextMetadata
    private var isOperationBusy = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReset = false

    private static let maxBusyRetries = 3
    private static let defaultBusyRetryAfter: TimeInterval = 2.0
    private static let maxRetryDelay: TimeInterval = 30.0
    private static let maxBusyJitter: TimeInterval = 0.5

    init(
        apiKey: String,
        environmentOverride: AppActorIntegrationEnvironment? = nil,
        storage: any AppActorPaymentStorage,
        client: any AppActorPaymentClientProtocol,
        proofStore: (any AppActorIntegrationProofStore)? = nil,
        queueCrypto: any AppActorIntegrationQueueCrypto = SystemIntegrationQueueCrypto(),
        queueBlobStore: any AppActorIntegrationQueueBlobStore,
        silentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)? = nil,
        deviceIdentifierProvider: any AppActorDeviceIdentifierProvider = SystemDeviceIdentifierProvider(),
        receiptFileNameProvider: @escaping @Sendable () -> String? = { Bundle.main.appStoreReceiptURL?.lastPathComponent },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        sleepProvider: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        jitterProvider: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.projectScope = AppActorCacheResource.apiKeyHash(apiKey)
        self.environmentOverride = environmentOverride
        self.storage = storage
        self.client = client
        self.proofStore = proofStore ?? AppActorIntegrationProofKeychain.default
        self.queueCrypto = queueCrypto
        self.queueBlobStore = queueBlobStore
        self.silentSyncFetcher = silentSyncFetcher
        self.deviceIdentifierProvider = deviceIdentifierProvider
        self.receiptFileNameProvider = receiptFileNameProvider
        self.nowProvider = nowProvider
        self.sleepProvider = sleepProvider
        self.jitterProvider = jitterProvider

        var loaded = Self.loadMetadata(from: storage)
        if let storedInstallId = AppActorIntegrationValidation.normalizeOptionalInstallId(
            storage.string(forKey: AppActorPaymentStorageKey.integrationInstallId)
        ) {
            loaded.installId = storedInstallId
        } else if let metaInstallId = AppActorIntegrationValidation.normalizeOptionalInstallId(loaded.installId) {
            storage.set(metaInstallId, forKey: AppActorPaymentStorageKey.integrationInstallId)
        }
        self.metadata = loaded
        self.installIdBox.set(loaded.installId)
    }

    // MARK: - Non-Blocking Cached Install ID

    /// Synchronous, lock-only read of the cached `integrationInstallId` for receipt paths.
    /// Performs ZERO network, Keychain, consent, or session waits.
    nonisolated var cachedInstallId: String? {
        installIdBox.get()
    }

    /// Synchronously ensures a local `inst_<uuid>` exists in UserDefaults and memory cache.
    /// Called during `configure` so receipts carry a stable install reference without blocking.
    @discardableResult
    static func seedCachedInstallId(in storage: any AppActorPaymentStorage) -> String {
        if let existing = AppActorIntegrationValidation.normalizeOptionalInstallId(
            storage.string(forKey: AppActorPaymentStorageKey.integrationInstallId)
        ) {
            return existing
        }
        let generated = AppActorIntegrationValidation.generateInstallId()
        storage.set(generated, forKey: AppActorPaymentStorageKey.integrationInstallId)
        return generated
    }

    // MARK: - Public Operations

    func setConsent(
        purpose: AppActorIntegrationConsentPurpose,
        decision: AppActorIntegrationConsentDecision,
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        try await serialized {
            try await self.ensureCurrent(isCurrent)
            await self.alignStateToUser(appUserId)

            if decision == .denied {
                // Local denial immediately blocks queued and future set_identifier writes for this purpose.
                self.metadata.locallyDeniedPurposes.insert(purpose.rawValue)
                var queue = (try? self.loadQueue()) ?? []
                queue.removeAll { pending in
                    pending.userId == appUserId
                        && !pending.isNarrowing
                        && pending.purpose == purpose.rawValue
                        && Self.isSetIdentifier(pending.command)
                }
                try? self.saveQueue(queue)
                self.persistMetadata()
            }

            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
            try await self.ensureCurrent(isCurrent)

            let session = try await self.ensureActiveSessionAndSeeded(
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)

            let expectedVersion = self.metadata.consents[purpose.rawValue]?.version ?? 0
            let command = IntegrationContextCommandDTO.setConsent(
                operationId: AppActorIntegrationValidation.generateOperationId(),
                purpose: purpose.rawValue,
                decision: decision.rawValue,
                policyVersion: AppActorIntegrationValidation.policyVersion,
                expectedVersion: expectedVersion
            )
            let pending = PendingIntegrationCommand(
                userId: appUserId,
                installId: session.installId,
                isNarrowing: false,
                purpose: purpose.rawValue,
                command: command
            )
            try self.enqueueAndPersist([pending])
            try await self.sendCommandBatch(
                [pending],
                appUserId: appUserId,
                installId: session.installId,
                installProof: session.proof,
                isNarrowing: false,
                isCurrent: isCurrent
            )
        }
    }

    func setIdentifiers(
        _ identifiers: [AppActorIntegrationIdentifier: String],
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        guard !identifiers.isEmpty else {
            throw AppActorError.validationError("identifiers dictionary must not be empty.")
        }

        // Validate every entry upfront before touching session, sequence, or network.
        var validatedEntries: [(spec: AppActorIntegrationIdentifierSpec, value: String)] = []
        validatedEntries.reserveCapacity(identifiers.count)
        for identifier in identifiers.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let raw = identifiers[identifier]!
            let spec = AppActorIntegrationValidation.spec(for: identifier)
            let normalized = try AppActorIntegrationValidation.validateValue(raw, spec: spec)
            validatedEntries.append((spec: spec, value: normalized))
        }

        try await serialized {
            try await self.writeValidatedIdentifiers(
                validatedEntries,
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
        }
    }

    func clearIdentifier(
        _ identifier: AppActorIntegrationIdentifier,
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        let spec = AppActorIntegrationValidation.spec(for: identifier)

        try await serialized {
            try await self.ensureCurrent(isCurrent)
            await self.alignStateToUser(appUserId)
            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
            try await self.ensureCurrent(isCurrent)

            let session = try await self.ensureActiveSessionAndSeeded(
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)

            let seq = try self.nextClientSeq()
            let scopeId: String? = spec.scopeKind == .install ? session.installId : nil
            let command = IntegrationContextCommandDTO.clearIdentifier(
                operationId: AppActorIntegrationValidation.generateOperationId(),
                scopeKind: spec.scopeKind.rawValue,
                scopeId: scopeId,
                key: spec.key,
                clientSeq: seq,
                observedAt: self.isoTimestamp()
            )
            let pending = PendingIntegrationCommand(
                userId: appUserId,
                installId: session.installId,
                isNarrowing: false,
                purpose: spec.purpose.rawValue,
                command: command
            )
            try self.enqueueAndPersist([pending])
            try await self.sendCommandBatch(
                [pending],
                appUserId: appUserId,
                installId: session.installId,
                installProof: session.proof,
                isNarrowing: false,
                isCurrent: isCurrent
            )
        }
    }

    func collectDeviceIdentifiers(
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        try await serialized {
            try await self.ensureCurrent(isCurrent)
            await self.alignStateToUser(appUserId)

            // Fast no-op when already seeded and neither purpose is eligible.
            if self.isSessionSeeded(for: appUserId)
                && !self.isConsentGrantedLocally(for: .advertising)
                && !self.isConsentGrantedLocally(for: .attribution) {
                return
            }

            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
            try await self.ensureCurrent(isCurrent)

            _ = try await self.ensureActiveSessionAndSeeded(
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)

            var entries: [(spec: AppActorIntegrationIdentifierSpec, value: String)] = []
            if self.isConsentGrantedLocally(for: .advertising) {
                let rawIDFA = await self.deviceIdentifierProvider.trackingAuthorizedIDFA()
                if let validIDFA = AppActorIntegrationValidation.validatedDeviceUUID(rawIDFA) {
                    entries.append((spec: AppActorIntegrationValidation.idfaSpec, value: validIDFA))
                }
            }
            if self.isConsentGrantedLocally(for: .attribution) {
                let rawIDFV = await self.deviceIdentifierProvider.vendorIDFV()
                if let validIDFV = AppActorIntegrationValidation.validatedDeviceUUID(rawIDFV) {
                    entries.append((spec: AppActorIntegrationValidation.idfvSpec, value: validIDFV))
                }
            }

            guard !entries.isEmpty else { return }
            try await self.ensureCurrent(isCurrent)
            try await self.writeValidatedIdentifiers(
                entries,
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
        }
    }

    // MARK: - Identity Lifecycle

    /// Invalidates the old user's session, proof, and pending non-narrowing queue on `logIn`.
    /// Preserves `installId` and install-scoped `clientSeq`.
    func handleIdentityChanged(previousUserId: String, newUserId: String) async {
        await serializedNoThrow {
            guard !self.isReset else { return }
            self.proofStore.deleteProof(account: self.activeProofAccount)
            self.metadata.activeSession = nil
            self.metadata.stateUserId = newUserId
            self.metadata.consents = [:]
            self.metadata.locallyDeniedPurposes = []
            self.metadata.identifierServerVersions = [:]
            self.dropNonNarrowingCommands(forUserId: previousUserId)
            self.persistMetadata()
        }
    }

    /// Handles `logOut`:
    /// - If NO active integration session exists for `appUserId`, sends ZERO HTTP requests.
    /// - If an active integration session exists, sends best-effort `POST /v1/payment/logout`
    ///   with `{ appUserId, installId, sessionId }` + `x-appactor-install-proof`.
    /// - Stores the old proof in the separate narrowing Keychain slot ONLY when pending
    ///   `clear_identifier` / `set_consent(denied)` commands exist for the outgoing user.
    func handleLogout(appUserId: String) async {
        await serializedNoThrow {
            guard !self.isReset else { return }
            guard let active = self.metadata.activeSession,
                  active.userId == appUserId,
                  let installId = self.metadata.installId else {
                self.dropNonNarrowingCommands(forUserId: appUserId)
                if self.metadata.stateUserId == appUserId {
                    self.metadata.consents = [:]
                    self.metadata.locallyDeniedPurposes = []
                    self.metadata.identifierServerVersions = [:]
                    self.metadata.stateUserId = nil
                    self.persistMetadata()
                }
                return
            }

            let activeProof = try? self.proofStore.readProof(account: self.activeProofAccount)
            if let activeProof {
                do {
                    _ = try await self.client.postLogout(
                        IntegrationLogoutRequest(
                            appUserId: appUserId,
                            installId: installId,
                            sessionId: active.sessionId
                        ),
                        installProof: activeProof
                    )
                } catch {
                    Log.identity.warn("Integration logout request failed (continuing local logout): \(error.localizedDescription)")
                }
            }

            var queue = (try? self.loadQueue()) ?? []
            var hasNarrowingForOutgoingUser = false
            queue = queue.compactMap { entry in
                guard entry.userId == appUserId else { return entry }
                guard entry.command.isNarrowingAllowed else { return nil }
                var narrowed = entry
                narrowed.isNarrowing = true
                hasNarrowingForOutgoingUser = true
                return narrowed
            }
            try? self.saveQueue(queue)

            if hasNarrowingForOutgoingUser, let activeProof {
                do {
                    try self.proofStore.writeProof(activeProof, account: self.narrowingProofAccount)
                    self.metadata.narrowingSession = IntegrationNarrowingSessionMeta(
                        userId: appUserId,
                        installId: installId,
                        sessionId: active.sessionId,
                        environment: active.environment
                    )
                } catch {
                    self.proofStore.deleteProof(account: self.narrowingProofAccount)
                    self.metadata.narrowingSession = nil
                    self.removeNarrowingCommands()
                    Log.identity.warn("Keychain unavailable for narrowing proof; dropping pending narrowing queue")
                }
            } else {
                self.proofStore.deleteProof(account: self.narrowingProofAccount)
                self.metadata.narrowingSession = nil
                self.removeNarrowingCommands()
            }

            self.proofStore.deleteProof(account: self.activeProofAccount)
            self.metadata.activeSession = nil
            self.metadata.consents = [:]
            self.metadata.locallyDeniedPurposes = []
            self.metadata.identifierServerVersions = [:]
            self.metadata.stateUserId = nil
            self.persistMetadata()
        }
    }

    /// Wipes all persisted and in-memory integration state including `installId`,
    /// session, proofs, narrowing state, consents, sequence counters, and encrypted queue.
    func reset() async {
        isReset = true
        await acquireOperationLock()
        defer { releaseOperationLock() }

        proofStore.deleteProof(account: activeProofAccount)
        proofStore.deleteProof(account: narrowingProofAccount)
        queueBlobStore.delete()
        storage.remove(forKey: AppActorPaymentStorageKey.integrationInstallId)
        storage.remove(forKey: AppActorPaymentStorageKey.integrationMetadata)
        metadata = IntegrationContextMetadata()
        installIdBox.set(nil)
    }

    /// Test/internal hook to flush queued narrowing commands (if any) using the logout-revoked proof.
    func flushNarrowingQueue(isCurrent: @escaping @Sendable () async -> Bool = { true }) async {
        await serializedNoThrow {
            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
        }
    }

    /// Test/internal hook to stage a narrowing-eligible command on the current active session
    /// before verifying offline-logout narrowing behavior.
    func enqueuePendingCommandForTesting(_ command: PendingIntegrationCommand) throws {
        try enqueueAndPersist([command])
    }

    func currentMetadataSnapshot() -> IntegrationContextMetadata {
        metadata
    }

    func pendingQueueSnapshot() throws -> [PendingIntegrationCommand] {
        try loadQueue()
    }

    // MARK: - Internal Helpers

    private var activeProofAccount: String {
        AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")
    }

    private var narrowingProofAccount: String {
        AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "narrowing")
    }

    private var queueCacheKey: String {
        "integration-queue-v1:\(projectScope)"
    }

    private func acquireOperationLock() async {
        guard isOperationBusy else {
            isOperationBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperationLock() {
        if operationWaiters.isEmpty {
            isOperationBusy = false
        } else {
            operationWaiters.removeFirst().resume()
        }
    }

    private func serialized<T>(_ operation: () async throws -> T) async throws -> T {
        await acquireOperationLock()
        defer { releaseOperationLock() }
        return try await operation()
    }

    private func serializedNoThrow(_ operation: () async -> Void) async {
        await acquireOperationLock()
        defer { releaseOperationLock() }
        await operation()
    }

    private func ensureCurrent(_ isCurrent: () async -> Bool) async throws {
        guard !isReset, !Task.isCancelled else { throw AppActorError.notConfigured }
        guard await isCurrent() else { throw AppActorError.stateChangedDuringOperation }
    }

    private func alignStateToUser(_ appUserId: String) async {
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

    private func isSessionSeeded(for appUserId: String) -> Bool {
        guard let active = metadata.activeSession,
              active.userId == appUserId,
              active.isContextSeeded,
              metadata.stateUserId == appUserId else {
            return false
        }
        return true
    }

    private func isConsentGrantedLocally(for purpose: AppActorIntegrationConsentPurpose) -> Bool {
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

    private func ensureActiveSessionAndSeeded(
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: () async -> Bool
    ) async throws -> (installId: String, proof: String) {
        try await ensureCurrent(isCurrent)
        let installId = ensureInstallId()

        if var active = metadata.activeSession,
           active.userId == appUserId,
           let storedProof = try proofStore.readProof(account: activeProofAccount) {
            if !active.isContextSeeded {
                try await seedContext(
                    appUserId: appUserId,
                    installId: installId,
                    installProof: storedProof,
                    isCurrent: isCurrent
                )
                active.isContextSeeded = true
                metadata.activeSession = active
                persistMetadata()
            }
            return (installId: installId, proof: storedProof)
        }

        // Issue a fresh session.
        let environment = await resolveEnvironment()
        try await ensureCurrent(isCurrent)

        let hadSessionBefore = metadata.usersWithSessionHistory.contains(appUserId)
        let issued = try await createSessionWithRetries(
            appUserId: appUserId,
            installId: installId,
            environment: environment,
            allowAnonymousBootstrap: isAnonymous && !hadSessionBefore,
            isCurrent: isCurrent
        )
        try await ensureCurrent(isCurrent)

        // Fail closed if Keychain cannot persist the proof.
        try proofStore.writeProof(issued.installProof, account: activeProofAccount)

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
            isCurrent: isCurrent
        )
        try await ensureCurrent(isCurrent)

        metadata.activeSession?.isContextSeeded = true
        persistMetadata()
        return (installId: installId, proof: issued.installProof)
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

                // Verified 404 for first-time anonymous identity only: ETag-less GET /v1/customers then 1 retry.
                if error.httpStatus == 404,
                   error.isSignatureVerified,
                   error.code == "NOT_FOUND" || error.code == nil {
                    if allowAnonymousBootstrap && !didAnonymousBootstrap {
                        didAnonymousBootstrap = true
                        _ = try await client.getCustomer(appUserId: appUserId, eTag: nil)
                        continue
                    }
                    throw error
                }

                // Verified 409 ALIAS_NOT_CANONICAL: wait for canonical login.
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

                // Verified 409 CONFLICT on concurrent rotation: 1 bounded retry.
                if error.httpStatus == 409, error.isSignatureVerified, error.code == "CONFLICT", !didRetryConflict {
                    didRetryConflict = true
                    continue
                }

                // 503 INTEGRATION_CONTEXT_BUSY: honor Retry-After (default 2s) + jittered backoff.
                if error.httpStatus == 503, error.code == "INTEGRATION_CONTEXT_BUSY", busyAttempt < Self.maxBusyRetries {
                    busyAttempt += 1
                    try await sleepForBusy(retryAfter: error.retryAfterSeconds, attempt: busyAttempt)
                    continue
                }

                throw error
            }
        }
    }

    private func seedContext(
        appUserId: String,
        installId: String,
        installProof: String,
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
                applySeededState(state, appUserId: appUserId)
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

    private func applySeededState(_ state: IntegrationContextStateResponseDTO, appUserId: String) {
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
        }
        metadata.consents = nextConsents

        var nextVersions: [String: Int] = [:]
        for item in state.identifiers {
            let key = Self.versionKey(scopeKind: item.scopeKind, scopeId: item.scopeId, key: item.key)
            nextVersions[key] = item.serverVersion
        }
        metadata.identifierServerVersions = nextVersions
        persistMetadata()
    }

    private func writeValidatedIdentifiers(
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
            let effectiveScopeId = scopeId ?? appUserId
            let versionKey = Self.versionKey(
                scopeKind: entry.spec.scopeKind.rawValue,
                scopeId: effectiveScopeId,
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
                isNarrowing: false,
                purpose: entry.spec.purpose.rawValue,
                command: command
            ))
        }

        try enqueueAndPersist(commands)

        var offset = 0
        while offset < commands.count {
            let end = min(offset + AppActorIntegrationValidation.maxBatchSize, commands.count)
            let chunk = Array(commands[offset..<end])
            try await sendCommandBatch(
                chunk,
                appUserId: appUserId,
                installId: session.installId,
                installProof: session.proof,
                isNarrowing: false,
                isCurrent: isCurrent
            )
            offset = end
        }
    }

    private func sendCommandBatch(
        _ batch: [PendingIntegrationCommand],
        appUserId: String,
        installId: String,
        installProof: String,
        isNarrowing: Bool,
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
        isCurrent: () async -> Bool
    ) async throws {
        var removeOpIds = Set<String>()
        var firstError: AppActorError?
        var needsContextRefresh = false

        for item in results {
            switch item.status {
            case "applied", "duplicate":
                removeOpIds.insert(item.operationId)
                if !isNarrowing {
                    if item.kind == "set_consent", let purpose = item.purpose {
                        if let current = item.currentConsent {
                            metadata.consents[purpose] = IntegrationStoredConsent(
                                decision: current.decision,
                                policyVersion: current.policyVersion,
                                version: current.version
                            )
                            if current.decision == AppActorIntegrationConsentDecision.granted.rawValue {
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
                        let vKey = Self.versionKey(scopeKind: item.scopeKind, scopeId: item.scopeId, key: key)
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
                            if current.decision == AppActorIntegrationConsentDecision.granted.rawValue {
                                metadata.locallyDeniedPurposes.remove(purpose)
                            } else if current.decision == AppActorIntegrationConsentDecision.denied.rawValue {
                                metadata.locallyDeniedPurposes.insert(purpose)
                            }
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
                            let vKey = Self.versionKey(scopeKind: item.scopeKind, scopeId: item.scopeId, key: key)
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
                if !isNarrowing, firstError == nil {
                    firstError = AppActorError.serverError(
                        httpStatus: 422,
                        code: reason.uppercased(),
                        message: "Integration context command rejected: \(reason).",
                        details: item.key ?? item.purpose,
                        requestId: nil,
                        isSignatureVerified: true
                    )
                }

            default:
                break
            }
        }

        if !removeOpIds.isEmpty {
            removeCommands(operationIds: removeOpIds)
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

        if let firstError {
            throw firstError
        }
    }

    private func flushNarrowingQueueIfNeeded(isCurrent: () async -> Bool) async {
        guard let narrowing = metadata.narrowingSession else { return }
        guard let proof = try? proofStore.readProof(account: narrowingProofAccount) else {
            clearNarrowingState()
            return
        }
        let queue = (try? loadQueue()) ?? []
        let narrowingCommands = queue.filter {
            $0.isNarrowing && $0.userId == narrowing.userId && $0.installId == narrowing.installId
        }
        guard !narrowingCommands.isEmpty else {
            clearNarrowingState()
            return
        }

        var offset = 0
        while offset < narrowingCommands.count {
            let end = min(offset + AppActorIntegrationValidation.maxBatchSize, narrowingCommands.count)
            let chunk = Array(narrowingCommands[offset..<end])
            do {
                try await sendCommandBatch(
                    chunk,
                    appUserId: narrowing.userId,
                    installId: narrowing.installId,
                    installProof: proof,
                    isNarrowing: true,
                    isCurrent: isCurrent
                )
            } catch let error as AppActorError where error.httpStatus == 403 && error.isSignatureVerified {
                clearNarrowingState()
                return
            } catch {
                // Keep narrowing record + remaining commands for a future retry.
                return
            }
            offset = end
        }

        let remaining = ((try? loadQueue()) ?? []).filter { $0.isNarrowing }
        if remaining.isEmpty {
            clearNarrowingState()
        }
    }

    private func clearNarrowingState() {
        proofStore.deleteProof(account: narrowingProofAccount)
        metadata.narrowingSession = nil
        removeNarrowingCommands()
        persistMetadata()
    }

    private func invalidateActiveSessionAndDropQueuedWrites(forUserId userId: String) {
        proofStore.deleteProof(account: activeProofAccount)
        metadata.activeSession = nil
        metadata.consents = [:]
        metadata.locallyDeniedPurposes = []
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

    private func sleepForBusy(retryAfter: Double?, attempt: Int) async throws {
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

    private static func versionKey(scopeKind: String, scopeId: String, key: String) -> String {
        "\(scopeKind):\(scopeId):\(key)"
    }

    private static func isSetIdentifier(_ command: IntegrationContextCommandDTO) -> Bool {
        if case .setIdentifier = command { return true }
        return false
    }

    // MARK: - Persistence

    private static func loadMetadata(from storage: any AppActorPaymentStorage) -> IntegrationContextMetadata {
        guard let raw = storage.string(forKey: AppActorPaymentStorageKey.integrationMetadata),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(IntegrationContextMetadata.self, from: data) else {
            return IntegrationContextMetadata()
        }
        return decoded
    }

    private func persistMetadata() {
        guard let data = try? JSONEncoder().encode(metadata),
              let raw = String(data: data, encoding: .utf8) else {
            return
        }
        storage.set(raw, forKey: AppActorPaymentStorageKey.integrationMetadata)
    }

    private func loadQueue() throws -> [PendingIntegrationCommand] {
        guard let ciphertext = queueBlobStore.read(), !ciphertext.isEmpty else {
            return []
        }
        switch queueCrypto.openResult(ciphertext, cacheKey: queueCacheKey) {
        case .opened(let plaintext):
            guard let decoded = try? JSONDecoder().decode([PendingIntegrationCommand].self, from: plaintext) else {
                queueBlobStore.delete()
                return []
            }
            return decoded
        case .corruptedOrTampered:
            Log.sdk.warn("Encrypted integration queue was corrupted or tampered; discarding queue.")
            queueBlobStore.delete()
            return []
        case .keyUnavailable:
            throw AppActorError.clientError(
                kind: .notAvailable,
                code: "KEYCHAIN_UNAVAILABLE",
                message: "Secure Keychain key is unavailable to decrypt pending integration commands."
            )
        }
    }

    private func saveQueue(_ commands: [PendingIntegrationCommand]) throws {
        if commands.isEmpty {
            queueBlobStore.delete()
            return
        }
        let plaintext = try JSONEncoder().encode(commands)
        guard let sealed = queueCrypto.seal(plaintext, cacheKey: queueCacheKey) else {
            throw AppActorError.clientError(
                kind: .notAvailable,
                code: "KEYCHAIN_UNAVAILABLE",
                message: "Secure Keychain key is unavailable to encrypt pending integration commands."
            )
        }
        try queueBlobStore.write(sealed)
    }

    private func enqueueAndPersist(_ items: [PendingIntegrationCommand]) throws {
        var queue = try loadQueue()
        queue.append(contentsOf: items)
        try saveQueue(queue)
    }

    private func removeCommands(operationIds: Set<String>) {
        guard var queue = try? loadQueue() else { return }
        queue.removeAll { operationIds.contains($0.command.operationId) }
        try? saveQueue(queue)
    }

    private func dropNonNarrowingCommands(forUserId userId: String) {
        guard var queue = try? loadQueue() else { return }
        queue.removeAll { $0.userId == userId && !$0.isNarrowing }
        try? saveQueue(queue)
    }

    private func removeNarrowingCommands() {
        guard var queue = try? loadQueue() else { return }
        queue.removeAll { $0.isNarrowing }
        try? saveQueue(queue)
    }
}
