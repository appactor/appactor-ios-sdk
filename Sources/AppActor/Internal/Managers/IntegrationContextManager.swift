import Foundation
import os

private final class LockedOptionalStringBox: Sendable {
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

    private struct ActiveSessionContext: Sendable {
        let installId: String
        let sessionId: String
        let environment: AppActorIntegrationEnvironment
        let proof: String
    }

    private struct ClearCoalesceKey: Hashable {
        let userId: String
        let installId: String
        let isNarrowing: Bool
        let scopeKind: String
        let key: String
    }

    private nonisolated let installIdBox = LockedOptionalStringBox()
    private nonisolated let freshlyMintedAnonymousBox = LockedOptionalStringBox()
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

    /// Handles `logOut`:
    /// - If NO active integration session exists for `appUserId`, sends ZERO HTTP requests.
    /// - If an active integration session exists, sends best-effort `POST /v1/payment/logout`
    ///   with `{ appUserId, installId, sessionId }` + `x-appactor-install-proof`.
    /// - Stores the old proof in the separate narrowing Keychain slot ONLY when pending
    ///   `clear_identifier` / `set_consent(denied)` commands exist for the outgoing user.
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

                // Verified 404 for genuinely newly minted anonymous identity only:
                // ETag-less GET /v1/customers then 1 retry, checking identity before and after.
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

    private func makeSetConsentPending(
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

    private func makeClearIdentifierPending(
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

    private func flushActiveQueueIfNeeded(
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

    private func sendCommandBatch(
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

    private func flushNarrowingQueueIfNeeded(isCurrent: () async -> Bool) async {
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

    private func clearNarrowingState() {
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

    private static func isNarrowingCandidate(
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

    private func invalidateActiveSessionAndDropQueuedWrites(forUserId userId: String) {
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

    private static func versionKey(scopeKind: String, key: String) -> String {
        "\(scopeKind):\(key)"
    }

    private static func purpose(forKey key: String) -> String? {
        if key == AppActorIntegrationValidation.idfaSpec.key {
            return AppActorIntegrationValidation.idfaSpec.purpose.rawValue
        }
        if key == AppActorIntegrationValidation.idfvSpec.key {
            return AppActorIntegrationValidation.idfvSpec.purpose.rawValue
        }
        guard let identifier = AppActorIntegrationIdentifier(rawValue: key) else { return nil }
        return AppActorIntegrationValidation.spec(for: identifier).purpose.rawValue
    }

    private static func isSetIdentifier(_ command: IntegrationContextCommandDTO) -> Bool {
        if case .setIdentifier = command { return true }
        return false
    }

    private static func isSetConsentGranted(_ command: IntegrationContextCommandDTO) -> Bool {
        if case let .setConsent(_, _, decision, _, _) = command {
            return decision == AppActorIntegrationConsentDecision.granted.rawValue
        }
        return false
    }

    private static func isLiveOnlyAdvertisingDeviceId(_ command: IntegrationContextCommandDTO) -> Bool {
        guard case let .setIdentifier(_, _, _, key, _, _, _, _, _) = command else {
            return false
        }
        return key == AppActorIntegrationValidation.idfaSpec.key
    }

    private static func commandPurpose(_ command: IntegrationContextCommandDTO) -> String? {
        switch command {
        case let .setConsent(_, purpose, _, _, _):
            return purpose
        case let .setIdentifier(_, _, _, key, _, _, _, _, _),
             let .clearIdentifier(_, _, _, key, _, _):
            return purpose(forKey: key)
        }
    }

    private static func coalesceClearCommands(
        _ queue: [PendingIntegrationCommand]
    ) -> (commands: [PendingIntegrationCommand], removedOperationIds: Set<String>) {
        var winners: [ClearCoalesceKey: (index: Int, clientSeq: Int64)] = [:]
        for (index, entry) in queue.enumerated() {
            guard case let .clearIdentifier(_, scopeKind, _, key, clientSeq, _) = entry.command else {
                continue
            }
            let coalesceKey = ClearCoalesceKey(
                userId: entry.userId,
                installId: entry.installId,
                isNarrowing: entry.isNarrowing,
                scopeKind: scopeKind,
                key: key
            )
            if let existing = winners[coalesceKey] {
                if clientSeq >= existing.clientSeq {
                    winners[coalesceKey] = (index: index, clientSeq: clientSeq)
                }
            } else {
                winners[coalesceKey] = (index: index, clientSeq: clientSeq)
            }
        }

        var commands: [PendingIntegrationCommand] = []
        commands.reserveCapacity(queue.count)
        var removedOperationIds = Set<String>()
        for (index, entry) in queue.enumerated() {
            if case let .clearIdentifier(operationId, scopeKind, _, key, _, _) = entry.command {
                let coalesceKey = ClearCoalesceKey(
                    userId: entry.userId,
                    installId: entry.installId,
                    isNarrowing: entry.isNarrowing,
                    scopeKind: scopeKind,
                    key: key
                )
                if winners[coalesceKey]?.index != index {
                    removedOperationIds.insert(operationId)
                    continue
                }
            }
            commands.append(entry)
        }
        return (commands: commands, removedOperationIds: removedOperationIds)
    }

    private static func chunkCommandsRespectingUniqueKeys(
        _ commands: [PendingIntegrationCommand],
        maxBatchSize: Int = AppActorIntegrationValidation.maxBatchSize
    ) -> [[PendingIntegrationCommand]] {
        var chunks: [[PendingIntegrationCommand]] = []
        var current: [PendingIntegrationCommand] = []
        var currentKeys = Set<String>()

        for entry in commands {
            let batchKey: String
            switch entry.command {
            case let .setConsent(_, purpose, _, _, _):
                batchKey = "consent:\(purpose)"
            case let .setIdentifier(_, scopeKind, scopeId, key, _, _, _, _, _),
                 let .clearIdentifier(_, scopeKind, scopeId, key, _, _):
                batchKey = "\(scopeKind):\(scopeId ?? entry.userId):\(key)"
            }
            if !current.isEmpty && (current.count >= maxBatchSize || currentKeys.contains(batchKey)) {
                chunks.append(current)
                current = []
                currentKeys = []
            }
            current.append(entry)
            currentKeys.insert(batchKey)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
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
        // Defense in depth: advertising device IDs (`idfa`) are never persisted to disk.
        let persistable = commands.filter { !Self.isLiveOnlyAdvertisingDeviceId($0.command) }
        if persistable.isEmpty {
            queueBlobStore.delete()
            return
        }
        let plaintext = try JSONEncoder().encode(persistable)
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
        let coalesced = Self.coalesceClearCommands(queue).commands
        try saveQueue(coalesced)
    }

    private func removeCommands(operationIds: Set<String>) {
        removeCommandsAndInvalidatedWrites(operationIds: operationIds, userId: nil, invalidatedPurposes: [])
    }

    private func removeCommandsAndInvalidatedWrites(
        operationIds: Set<String>,
        userId: String?,
        invalidatedPurposes: Set<String>,
        alsoDropQueuedGrants: Bool = false
    ) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { entry in
                if operationIds.contains(entry.command.operationId) {
                    return true
                }
                if let userId,
                   !invalidatedPurposes.isEmpty,
                   entry.userId == userId,
                   !entry.isNarrowing,
                   let purpose = entry.purpose ?? Self.commandPurpose(entry.command),
                   invalidatedPurposes.contains(purpose) {
                    if Self.isSetIdentifier(entry.command) {
                        return true
                    }
                    if alsoDropQueuedGrants, Self.isSetConsentGranted(entry.command) {
                        return true
                    }
                }
                return false
            }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not prune integration queue (preserving ciphertext): \(error.localizedDescription)")
        }
    }

    private func removeSupersededCommandsForDenial(forUserId userId: String, purpose: String) {
        removeCommandsAndInvalidatedWrites(
            operationIds: [],
            userId: userId,
            invalidatedPurposes: [purpose],
            alsoDropQueuedGrants: true
        )
    }

    private func removeQueuedSetIdentifiers(
        forUserId userId: String,
        installId: String,
        scopeKind: String,
        key: String
    ) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { entry in
                guard !entry.isNarrowing,
                      entry.userId == userId,
                      entry.installId == installId,
                      case let .setIdentifier(_, entryScopeKind, _, entryKey, _, _, _, _, _) = entry.command else {
                    return false
                }
                return entryScopeKind == scopeKind && entryKey == key
            }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not prune superseded set_identifier commands (preserving ciphertext): \(error.localizedDescription)")
        }
    }

    private func dropNonNarrowingCommands(forUserId userId: String) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { $0.userId == userId && !$0.isNarrowing }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not drop non-narrowing integration commands (preserving ciphertext): \(error.localizedDescription)")
        }
    }

    private func removeNarrowingCommands(matching narrowing: IntegrationNarrowingSessionMeta? = nil) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { entry in
                if let narrowing {
                    return Self.isNarrowingCandidate(entry, for: narrowing)
                }
                return entry.isNarrowing
            }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not remove narrowing integration commands (preserving ciphertext): \(error.localizedDescription)")
        }
    }
}
