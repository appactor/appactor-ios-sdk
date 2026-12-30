import Foundation
import os

final class LockedOptionalStringBox: Sendable {
    private let state = OSAllocatedUnfairLock<String?>(initialState: nil)

    func get() -> String? {
        state.withLock { $0 }
    }

    func set(_ value: String?) {
        state.withLock { $0 = value }
    }

    func clearIfMatching(_ value: String) {
        state.withLock { current in
            if current == value {
                current = nil
            }
        }
    }
}

/// Serialized manager for integration install sessions, consent state,
/// encrypted offline command persistence, and offline-logout narrowing.
actor AppActorIntegrationContextManager {

    let projectScope: String
    let environmentOverride: AppActorIntegrationEnvironment?
    let storage: any AppActorPaymentStorage
    let client: any AppActorPaymentClientProtocol
    let proofStore: any AppActorIntegrationProofStore
    let queueCrypto: any AppActorIntegrationQueueCrypto
    let queueBlobStore: any AppActorIntegrationQueueBlobStore
    let silentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)?
    let deviceIdentifierProvider: any AppActorDeviceIdentifierProvider
    let receiptFileNameProvider: @Sendable () -> String?
    let nowProvider: @Sendable () -> Date
    let sleepProvider: @Sendable (TimeInterval) async throws -> Void
    let jitterProvider: @Sendable () -> Double

    struct ActiveSessionContext: Sendable {
        let installId: String
        let sessionId: String
        let environment: AppActorIntegrationEnvironment
        let proof: String
    }

    struct ClearCoalesceKey: Hashable {
        let userId: String
        let installId: String
        let isNarrowing: Bool
        let scopeKind: String
        let key: String
    }

    nonisolated let installIdBox = LockedOptionalStringBox()
    nonisolated let freshlyMintedAnonymousBox = LockedOptionalStringBox()
    var metadata: IntegrationContextMetadata
    var isOperationBusy = false
    var operationWaiters: [CheckedContinuation<Void, Never>] = []
    var isReset = false

    static let maxBusyRetries = 3
    static let defaultBusyRetryAfter: TimeInterval = 2.0
    static let maxRetryDelay: TimeInterval = 30.0
    static let maxBusyJitter: TimeInterval = 0.5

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
        freshlyMintedAnonymousAppUserId: String? = nil,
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
        self.freshlyMintedAnonymousBox.set(freshlyMintedAnonymousAppUserId)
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
                // Local denial immediately blocks queued and future set_identifier/set_consent(granted) writes for this purpose.
                self.metadata.locallyDeniedPurposes.insert(purpose.rawValue)
                self.persistMetadata()
                self.removeSupersededCommandsForDenial(forUserId: appUserId, purpose: purpose.rawValue)
            }

            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
            try await self.ensureCurrent(isCurrent)

            let session = try await self.ensureActiveSessionAndSeeded(
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                preservingDeniedPurposes: decision == .denied ? [purpose.rawValue] : [],
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)

            do {
                try await self.flushActiveQueueIfNeeded(
                    session: session,
                    appUserId: appUserId,
                    isCurrent: isCurrent
                )
            } catch let error as AppActorError where decision == .denied && error.isTransient {
                let pending = self.makeSetConsentPending(
                    purpose: purpose,
                    decision: decision,
                    appUserId: appUserId,
                    session: session
                )
                do {
                    try self.enqueueAndPersist([pending])
                } catch {
                    Log.sdk.warn("Could not enqueue offline consent denial: \(error.localizedDescription)")
                }
                throw error
            }
            try await self.ensureCurrent(isCurrent)

            let pending = self.makeSetConsentPending(
                purpose: purpose,
                decision: decision,
                appUserId: appUserId,
                session: session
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
            if let existingInstallId = self.metadata.installId {
                self.removeQueuedSetIdentifiers(
                    forUserId: appUserId,
                    installId: existingInstallId,
                    scopeKind: spec.scopeKind.rawValue,
                    key: spec.key
                )
            }
            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
            try await self.ensureCurrent(isCurrent)

            let session = try await self.ensureActiveSessionAndSeeded(
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)
            self.removeQueuedSetIdentifiers(
                forUserId: appUserId,
                installId: session.installId,
                scopeKind: spec.scopeKind.rawValue,
                key: spec.key
            )

            do {
                try await self.flushActiveQueueIfNeeded(
                    session: session,
                    appUserId: appUserId,
                    isCurrent: isCurrent
                )
            } catch let error as AppActorError where error.isTransient {
                if let pending = try? self.makeClearIdentifierPending(spec: spec, appUserId: appUserId, session: session) {
                    do {
                        try self.enqueueAndPersist([pending])
                    } catch {
                        Log.sdk.warn("Could not enqueue offline clear_identifier: \(error.localizedDescription)")
                    }
                }
                throw error
            }
            try await self.ensureCurrent(isCurrent)

            let pending = try self.makeClearIdentifierPending(spec: spec, appUserId: appUserId, session: session)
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
        idfa: String? = nil,
        isCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        let normalizedIDFA: String?
        if let rawIDFA = idfa {
            let trimmed = rawIDFA.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == AppActorIntegrationValidation.zeroUUID {
                normalizedIDFA = nil
            } else if let validIDFA = AppActorIntegrationValidation.validatedDeviceUUID(trimmed) {
                normalizedIDFA = validIDFA
            } else {
                throw AppActorError.validationError("Invalid idfa format; expected a valid UUID string.")
            }
        } else {
            normalizedIDFA = nil
        }

        try await serialized {
            try await self.ensureCurrent(isCurrent)
            await self.alignStateToUser(appUserId)

            // Fast no-op when already seeded, queue blob is empty, and neither purpose is eligible.
            if self.isSessionSeeded(for: appUserId)
                && !self.isConsentGrantedLocally(for: .advertising)
                && !self.isConsentGrantedLocally(for: .attribution)
                && self.queueBlobStore.read() == nil {
                return
            }

            await self.flushNarrowingQueueIfNeeded(isCurrent: isCurrent)
            try await self.ensureCurrent(isCurrent)

            let session = try await self.ensureActiveSessionAndSeeded(
                appUserId: appUserId,
                isAnonymous: isAnonymous,
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)
            try await self.flushActiveQueueIfNeeded(
                session: session,
                appUserId: appUserId,
                isCurrent: isCurrent
            )
            try await self.ensureCurrent(isCurrent)

            var entries: [(spec: AppActorIntegrationIdentifierSpec, value: String)] = []
            if self.isConsentGrantedLocally(for: .advertising), let validIDFA = normalizedIDFA {
                entries.append((spec: AppActorIntegrationValidation.idfaSpec, value: validIDFA))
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

    func setFreshlyMintedAnonymousAppUserId(_ appUserId: String?) async {
        await serializedNoThrow {
            guard !self.isReset else { return }
            self.freshlyMintedAnonymousBox.set(appUserId)
        }
    }

    /// Synchronous lock-only clear so `getCustomerInfo()` and purchase `.alreadyPosted`
    /// never wait on an in-flight integration request.
    nonisolated func clearFreshlyMintedAnonymousAppUserId(matching appUserId: String) {
        freshlyMintedAnonymousBox.clearIfMatching(appUserId)
    }

    /// Invalidates the old user's session, proof, and pending non-narrowing queue on `logIn`.
    /// Preserves `installId` and install-scoped `clientSeq`.
    func handleIdentityChanged(previousUserId: String, newUserId: String) async {
        await serializedNoThrow {
            guard !self.isReset else { return }
            self.freshlyMintedAnonymousBox.set(nil)
            if self.metadata.narrowingSession?.usesActiveProofSlot != true {
                self.proofStore.deleteProof(account: self.activeProofAccount)
            }
            self.metadata.activeSession = nil
            self.metadata.stateUserId = newUserId
            self.metadata.consents = [:]
            self.metadata.locallyDeniedPurposes = []
            self.metadata.identifierServerVersions = [:]
            self.dropNonNarrowingCommands(forUserId: previousUserId)
            self.persistMetadata()
        }
    }

    /// Ends the active integration session during logout and retains narrowing commands if queued.
    func handleLogout(appUserId: String) async {
        await serializedNoThrow {
            guard !self.isReset else { return }
            self.freshlyMintedAnonymousBox.set(nil)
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

            let activeProof: String?
            do {
                activeProof = try self.proofStore.readProof(account: self.activeProofAccount)
            } catch {
                // Transient Keychain error: preserve encrypted queue blob and narrowing state untouched.
                Log.identity.warn("Keychain unavailable reading active proof during logout (preserving narrowing state): \(error.localizedDescription)")
                self.metadata.activeSession = nil
                self.metadata.consents = [:]
                self.metadata.locallyDeniedPurposes = []
                self.metadata.identifierServerVersions = [:]
                self.metadata.stateUserId = nil
                self.persistMetadata()
                return
            }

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

            let loadedQueue: [PendingIntegrationCommand]
            do {
                loadedQueue = try self.loadQueue()
            } catch {
                // Transient Keychain/decrypt error: preserve encrypted queue blob, active proof, and narrowing state untouched.
                Log.identity.warn("Keychain unavailable loading queue during logout (preserving ciphertext, active proof, and narrowing state): \(error.localizedDescription)")
                self.metadata.activeSession = nil
                self.metadata.consents = [:]
                self.metadata.locallyDeniedPurposes = []
                self.metadata.identifierServerVersions = [:]
                self.metadata.stateUserId = nil
                self.persistMetadata()
                return
            }

            var hasNarrowingForOutgoingUser = false
            let filteredQueue: [PendingIntegrationCommand] = loadedQueue.compactMap { entry in
                guard entry.userId == appUserId else { return entry }
                guard entry.command.isNarrowingAllowed else { return nil }
                var narrowed = entry
                narrowed.isNarrowing = true
                hasNarrowingForOutgoingUser = true
                return narrowed
            }
            let coalescedQueue = Self.coalesceClearCommands(filteredQueue).commands

            var shouldDeleteActiveProof = false
            if hasNarrowingForOutgoingUser, let activeProof {
                var wroteNarrowingProof = false
                do {
                    try self.proofStore.writeProof(activeProof, account: self.narrowingProofAccount)
                    wroteNarrowingProof = true
                } catch {
                    Log.identity.warn("Keychain unavailable writing narrowing proof; preserving queue ciphertext and active proof")
                }

                if wroteNarrowingProof {
                    var queueSaved = true
                    if coalescedQueue != loadedQueue {
                        do {
                            try self.saveQueue(coalescedQueue)
                        } catch {
                            queueSaved = false
                            Log.identity.warn("Keychain unavailable saving narrowed queue during logout (preserving ciphertext): \(error.localizedDescription)")
                        }
                    }
                    self.metadata.narrowingSession = IntegrationNarrowingSessionMeta(
                        userId: appUserId,
                        installId: installId,
                        sessionId: active.sessionId,
                        environment: active.environment,
                        usesActiveProofSlot: false
                    )
                    shouldDeleteActiveProof = queueSaved
                } else if self.metadata.narrowingSession == nil {
                    // Transient Keychain write failure with no prior narrowing session:
                    // keep queue ciphertext and activeProofAccount intact so flushNarrowingQueueIfNeeded
                    // can drain matching narrowing-eligible commands before the next session overwrites it.
                    self.metadata.narrowingSession = IntegrationNarrowingSessionMeta(
                        userId: appUserId,
                        installId: installId,
                        sessionId: active.sessionId,
                        environment: active.environment,
                        usesActiveProofSlot: true
                    )
                }
            } else {
                var queueSaved = true
                if coalescedQueue != loadedQueue {
                    do {
                        try self.saveQueue(coalescedQueue)
                    } catch {
                        queueSaved = false
                        Log.identity.warn("Keychain unavailable saving narrowed queue during logout (preserving ciphertext): \(error.localizedDescription)")
                    }
                }
                shouldDeleteActiveProof = queueSaved
                let hasExistingNarrowingCommands = self.metadata.narrowingSession.map { existing in
                    coalescedQueue.contains(where: { Self.isNarrowingCandidate($0, for: existing) })
                } ?? coalescedQueue.contains(where: { $0.isNarrowing })
                if queueSaved, !hasExistingNarrowingCommands {
                    self.proofStore.deleteProof(account: self.narrowingProofAccount)
                    self.metadata.narrowingSession = nil
                    self.removeNarrowingCommands()
                }
            }

            if shouldDeleteActiveProof {
                self.proofStore.deleteProof(account: self.activeProofAccount)
            }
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
        freshlyMintedAnonymousBox.set(nil)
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

}
