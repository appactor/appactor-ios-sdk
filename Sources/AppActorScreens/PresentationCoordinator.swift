import Foundation
import os
@_spi(AppActorScreens) import AppActor

/// Process-wide internal registry sharing the active presentation lock and `PlacementFrequencyStore`
/// across `PresentationCoordinator` instances pointing at the same standardized namespace root path.
final class PresentationNamespaceRegistry: @unchecked Sendable {
    static let shared = PresentationNamespaceRegistry()

    private struct LockEntry {
        let presentationId: String
        let apiKeySha256: String
    }

    private struct FrequencyEntry {
        let store: PlacementFrequencyStore
        let apiKeySha256: String
    }

    private struct State {
        var locks: [String: LockEntry] = [:]
        var frequencyStores: [String: FrequencyEntry] = [:]
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    static func key(for namespace: ScreenStorageNamespace) -> String {
        namespace.rootDirectory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    func tryAcquireLock(namespaceKey: String, presentationId: String, apiKeySha256: String) -> Bool {
        stateLock.withLock { state in
            if state.locks[namespaceKey] != nil {
                return false
            }
            state.locks[namespaceKey] = LockEntry(
                presentationId: presentationId,
                apiKeySha256: apiKeySha256
            )
            return true
        }
    }

    func releaseLock(namespaceKey: String, presentationId: String) {
        stateLock.withLock { state in
            if state.locks[namespaceKey]?.presentationId == presentationId {
                state.locks.removeValue(forKey: namespaceKey)
            }
        }
    }

    func frequencyStore(for namespace: ScreenStorageNamespace, leaseDuration: TimeInterval) -> PlacementFrequencyStore {
        let key = Self.key(for: namespace)
        return stateLock.withLock { state in
            if let existing = state.frequencyStores[key] {
                return existing.store
            }
            let store = PlacementFrequencyStore(namespace: namespace, leaseDuration: leaseDuration)
            state.frequencyStores[key] = FrequencyEntry(
                store: store,
                apiKeySha256: namespace.apiKeySha256
            )
            return store
        }
    }

    func reset(apiKeySha256: String?) async {
        let storesToReset = stateLock.withLock { state -> [PlacementFrequencyStore] in
            if let apiKeySha256 {
                state.locks = state.locks.filter { $0.value.apiKeySha256 != apiKeySha256 }
                var matched: [PlacementFrequencyStore] = []
                state.frequencyStores = state.frequencyStores.filter { _, entry in
                    if entry.apiKeySha256 == apiKeySha256 {
                        matched.append(entry.store)
                        return false
                    }
                    return true
                }
                return matched
            }
            state.locks.removeAll()
            let matched = state.frequencyStores.values.map(\.store)
            state.frequencyStores.removeAll()
            return matched
        }
        for store in storesToReset {
            await store.handleReset(apiKeySha256: apiKeySha256)
        }
    }
}

/// Whether a failed placement preparation may invoke a Tier 2 embedded offline fallback pack.
public enum FallbackEligibility: Sendable, Equatable {
    /// Online manifest or pack delivery was unavailable (network/timeout/signature/verification failure).
    case unavailable
    /// Online evaluation completed with targeting rejection, frequency cap, revocation, compatibility failure,
    /// empty no-match, or session change — Tier 2 fallback MUST NOT be invoked.
    case ineligible
}

/// Exposure event emitted exactly once when a prepared presentation commits its first visible frame.
public struct ScreenShownExposure: Codable, Sendable, Equatable {
    /// Equal to `placement.key`.
    public let placementId: String
    public let campaignId: String?
    public let variantId: String?
    public let splitVersion: Int?
    public let presentationId: String
    public let screenId: String
    public let revisionId: String
    public let buildId: String
    public let environment: ScreenEnvironment
    public let occurredAt: TimeInterval
    public let appUserId: String?

    public init(
        placementId: String,
        campaignId: String?,
        variantId: String?,
        splitVersion: Int?,
        presentationId: String,
        screenId: String,
        revisionId: String,
        buildId: String,
        environment: ScreenEnvironment,
        occurredAt: TimeInterval,
        appUserId: String?
    ) {
        self.placementId = placementId
        self.campaignId = campaignId
        self.variantId = variantId
        self.splitVersion = splitVersion
        self.presentationId = presentationId
        self.screenId = screenId
        self.revisionId = revisionId
        self.buildId = buildId
        self.environment = environment
        self.occurredAt = occurredAt
        self.appUserId = appUserId
    }
}

/// Immutable handle returned by `PresentationCoordinator.presentPlacement(...)`.
/// Owns lifecycle transitions (`commitFirstVisibleFrame`, `dismiss`, `cancel`) via the coordinator actor.
public final class PreparedPresentation: Sendable {
    public let presentationId: String
    public let placementKey: String
    public let campaignId: String?
    public let variantId: String?
    public let splitVersion: Int?
    public let screenId: String
    public let revisionId: String
    public let buildId: String
    public let environment: ScreenEnvironment
    public let pack: ScreenPackResult

    private let coordinator: PresentationCoordinator

    init(
        presentationId: String,
        placementKey: String,
        campaignId: String?,
        variantId: String?,
        splitVersion: Int?,
        screenId: String,
        revisionId: String,
        buildId: String,
        environment: ScreenEnvironment,
        pack: ScreenPackResult,
        coordinator: PresentationCoordinator
    ) {
        self.presentationId = presentationId
        self.placementKey = placementKey
        self.campaignId = campaignId
        self.variantId = variantId
        self.splitVersion = splitVersion
        self.screenId = screenId
        self.revisionId = revisionId
        self.buildId = buildId
        self.environment = environment
        self.pack = pack
        self.coordinator = coordinator
    }

    /// Atomically persists sticky `(campaignId, splitVersion) -> variantId`, commits the frequency reservation,
    /// and invokes `onScreenShown` at most once. Returns `true` only on the first successful commit.
    @discardableResult
    public func commitFirstVisibleFrame() async -> Bool {
        await commitFirstVisibleFrame(stepId: nil)
    }

    package func commitFirstVisibleFrame(stepId: String?) async -> Bool {
        await coordinator.commitFirstVisibleFrame(presentationId: presentationId, stepId: stepId)
    }

    package func recordStepTransition(to stepId: String, kind: ScreenStepTransition) async {
        await coordinator.recordStepTransition(presentationId: presentationId, to: stepId, kind: kind)
    }

    /// Releases the presentation lock (and any uncommitted reservation with zero exposure/stickiness).
    public func dismiss() async {
        await dismiss(reason: .hostDismissed)
    }

    package func dismiss(reason: ScreenDismissReason) async {
        await coordinator.releasePresentation(presentationId: presentationId, dismissal: reason)
    }

    /// Cancels presentation before commit (releasing reservation and lock with zero exposure/stickiness).
    /// No-op after `commitFirstVisibleFrame()` has started or succeeded (only `dismiss()` releases the lock).
    public func cancel() async {
        await coordinator.releasePresentation(presentationId: presentationId, dismissal: nil)
    }

    /// Returns an immutable, PII-free `AppActorScreenContext` snapshot for purchase attribution,
    /// or `nil` when `environment == .preview` so preview presentations never attribute purchases.
    @_spi(AppActorScreens)
    public func screenContext(packageKey: String? = nil, stepId: String? = nil) -> AppActorScreenContext? {
        guard environment != .preview, environment.supportsCatalogManifest else {
            return nil
        }
        return AppActorScreenContext(
            placementId: placementKey,
            campaignId: campaignId,
            variantId: variantId,
            splitVersion: splitVersion,
            presentationId: presentationId,
            screenId: screenId,
            revisionId: revisionId,
            buildId: buildId,
            environment: environment.rawValue,
            packageKey: packageKey,
            stepId: stepId
        )
    }
}

package enum ScreenStepTransition: Sendable {
    case forward, openSheet, back, dismissSheet
}

private struct PresentationTelemetry {
    let shown: ScreenTelemetryEvent
    var current: ScreenStepVisit?
    var underlying: ScreenStepVisit?

    mutating func transition(to stepId: String, kind: ScreenStepTransition, at now: TimeInterval) -> [ScreenTelemetryEvent] {
        guard current?.stepId != stepId else { return [] }
        var events: [ScreenTelemetryEvent] = []
        switch kind {
        case .forward, .openSheet:
            if let current {
                events.append(shown.followUp(.completed(current), at: now))
            }
            underlying = kind == .openSheet ? current : nil
        case .dismissSheet:
            if let underlying, underlying.stepId == stepId {
                current = underlying
                self.underlying = nil
                return []
            }
        case .back:
            underlying = nil
        }
        let next = ScreenStepVisit(stepId: stepId)
        current = next
        events.append(shown.followUp(.viewed(next), at: now))
        return events
    }
}

/// Coordinates single-owner presentation locking, preloading without side effects, local variant evaluation,
/// sticky assignment persistence, atomic frequency-cap reservation/commit, and Tier 2 offline fallback gating.
///
/// Attribute merging merges caller-supplied `attributes` over `snapshot.pendingCustomerAttributes`
/// (caller values override pending values; zero network calls).
public actor PresentationCoordinator {
    private struct ActivePresentation {
        let presentationId: String
        let namespaceKey: String
        let apiKeySha256: String
        let capturedConfig: AppActorScreensConfigurationSnapshot
        var state: State
        var dismissAfterCommit: ScreenDismissReason?

        enum State {
            case preparing
            case ready(ReadyEntry)
            case committing(ReadyEntry)
            case committed(PresentationTelemetry?)
        }
    }

    private struct ReadyEntry {
        let placementKey: String
        let campaignId: String?
        let variantId: String?
        let splitVersion: Int?
        let screenId: String
        let revisionId: String
        let buildId: String
        let environment: ScreenEnvironment
        let appUserId: String?
        let reservation: FrequencyReservation?
        let assignmentStore: PlacementAssignmentStore?
        let frequencyStore: PlacementFrequencyStore?
    }

    struct PreparedSelection {
        let campaignId: String?
        let variantId: String?
        let splitVersion: Int?
        let screenId: String
        let revisionId: String
        let buildId: String
        let pack: ScreenPackResult
        let reservation: FrequencyReservation?
        let assignmentStore: PlacementAssignmentStore?
        let frequencyStore: PlacementFrequencyStore?
    }

    let repository: ScreenRepository
    let configurationProvider: @Sendable () -> AppActorScreensConfigurationSnapshot?
    let storageBaseDirectory: URL
    let environment: ScreenEnvironment
    let appId: String?
    let countryProvider: @Sendable () -> String?
    let appVersionProvider: @Sendable () -> String?
    let platform: String
    let nowProvider: @Sendable () -> TimeInterval
    let monotonicNowProvider: @Sendable () -> TimeInterval
    let leaseDuration: TimeInterval
    private let telemetryQueue: ScreenTelemetryQueue?
    private let onScreenShown: (@Sendable (ScreenShownExposure) -> Void)?

    private var active: ActivePresentation?
    var assignmentStores: [String: PlacementAssignmentStore] = [:]
    var frequencyStores: [String: PlacementFrequencyStore] = [:]
    private let resetRegistration = ScreensResetRegistration()
    public private(set) var lastFallbackEligibility: FallbackEligibility?

    @_spi(AppActorScreens)
    public init(
        repository: ScreenRepository,
        configurationProvider: @escaping @Sendable () -> AppActorScreensConfigurationSnapshot?,
        storageBaseDirectory: URL = ScreenStorageNamespace.defaultBaseDirectory,
        environment: ScreenEnvironment = .production,
        appId: String? = nil,
        countryProvider: @escaping @Sendable () -> String? = { Locale.current.region?.identifier },
        appVersionProvider: @escaping @Sendable () -> String? = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        },
        platform: String = "ios",
        nowProvider: @escaping @Sendable () -> TimeInterval = { AppActorClock.calibratedTimestamp() },
        monotonicNowProvider: @escaping @Sendable () -> TimeInterval = { AppActorClock.monotonicSeconds() },
        leaseDuration: TimeInterval = PlacementFrequencyStore.defaultLeaseDuration,
        telemetryQueue: ScreenTelemetryQueue? = nil,
        onScreenShown: (@Sendable (ScreenShownExposure) -> Void)? = nil
    ) {
        self.repository = repository
        self.configurationProvider = configurationProvider
        self.storageBaseDirectory = storageBaseDirectory
        self.environment = environment
        self.appId = appId
        self.countryProvider = countryProvider
        self.appVersionProvider = appVersionProvider
        self.platform = platform
        self.nowProvider = nowProvider
        self.monotonicNowProvider = monotonicNowProvider
        self.leaseDuration = leaseDuration
        self.telemetryQueue = telemetryQueue
        self.onScreenShown = onScreenShown
        resetRegistration.register { [weak self] apiKeySha256 in
            await self?.handleReset(apiKeySha256: apiKeySha256)
        }
    }

    /// Merges caller-supplied attributes over locally cached `pendingCustomerAttributes`.
    /// Caller-supplied keys take precedence; non-scalar pending types (`.date`, `.array`) are omitted.
    @_spi(AppActorScreens)
    public static func mergeAttributes(
        pending: [String: AppActorAttributeValue],
        caller: [String: JSONValue]
    ) -> [String: JSONValue] {
        var merged: [String: JSONValue] = [:]
        merged.reserveCapacity(pending.count + caller.count)
        for (key, value) in pending {
            if let converted = jsonValue(from: value) {
                merged[key] = converted
            }
        }
        for (key, value) in caller {
            merged[key] = value
        }
        return merged
    }

    /// Classifies whether a `ScreenError` permits Tier 2 offline fallback.
    public static func fallbackEligibility(for error: ScreenError) -> FallbackEligibility {
        switch error {
        case .timeout, .failed:
            return .unavailable
        case .notConfigured, .skipped, .alreadyPresented, .noPresenter:
            return .ineligible
        }
    }

    /// Returns `true` while a presentation holds the single runtime presentation lock.
    public var hasActivePresentation: Bool {
        active != nil
    }

    /// Returns cached manifest generation and placement keys.
    @_spi(AppActorScreens)
    public func cachedManifestPlacementKeys() async -> (generation: Int, placementKeys: [String])? {
        guard let snapshot = await repository.currentManifest(environment: environment) else {
            return nil
        }
        return (snapshot.manifest.generation, snapshot.manifest.placements.map(\.key))
    }

    /// Prepares manifest and winning variant pack without acquiring the presentation lock,
    /// without reserving frequency, without persisting sticky assignment, and without emitting `screen_shown`.
    public func preloadPlacement(
        placementKey: String,
        preferredLocales: [String] = [],
        attributes: [String: JSONValue] = [:],
        deadline: TimeInterval? = nil
    ) async -> Result<ScreenPackResult, ScreenError> {
        guard let initialConfig = configurationProvider() else {
            return .failure(.notConfigured)
        }
        let outcome = await prepareSelection(
            placementKey: placementKey,
            preferredLocales: preferredLocales,
            attributes: attributes,
            deadline: deadline,
            reserveFrequency: false,
            capturedConfig: initialConfig
        )
        switch outcome {
        case .success(let prepared):
            return .success(prepared.pack)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Acquires the single presentation lock BEFORE async preparation, evaluates the placement,
    /// reserves one frequency slot, verifies/loads the winning pack, and returns a `PreparedPresentation`.
    /// Concurrent callers immediately receive `.failure(.alreadyPresented)` without mutating state.
    public func presentPlacement(
        placementKey: String,
        preferredLocales: [String] = [],
        attributes: [String: JSONValue] = [:],
        deadline: TimeInterval? = nil
    ) async -> Result<PreparedPresentation, ScreenError> {
        if Task.isCancelled {
            return .failure(.skipped(reason: "cancelled"))
        }
        guard active == nil else {
            return .failure(.alreadyPresented)
        }
        guard let initialConfig = configurationProvider() else {
            return .failure(.notConfigured)
        }

        // Acquire the single presentation lock synchronously (both local and namespace-shared)
        // before the first suspension point.
        let presentationId = UUID().uuidString
        let namespace = ScreenStorageNamespace(
            baseDirectory: storageBaseDirectory,
            apiKey: initialConfig.apiKey,
            environment: environment
        )
        let registryKey = PresentationNamespaceRegistry.key(for: namespace)
        guard PresentationNamespaceRegistry.shared.tryAcquireLock(
            namespaceKey: registryKey,
            presentationId: presentationId,
            apiKeySha256: namespace.apiKeySha256
        ) else {
            return .failure(.alreadyPresented)
        }
        active = ActivePresentation(
            presentationId: presentationId,
            namespaceKey: registryKey,
            apiKeySha256: namespace.apiKeySha256,
            capturedConfig: initialConfig,
            state: .preparing
        )

        let outcome = await prepareSelection(
            placementKey: placementKey,
            preferredLocales: preferredLocales,
            attributes: attributes,
            deadline: deadline,
            reserveFrequency: true,
            capturedConfig: initialConfig
        )

        switch outcome {
        case .failure(let error):
            clearActivePresentation(matching: presentationId)
            return .failure(error)

        case .success(let prepared):
            guard active?.presentationId == presentationId else {
                if let reservation = prepared.reservation, let freqStore = prepared.frequencyStore {
                    await freqStore.release(reservationId: reservation.reservationId)
                }
                return .failure(.skipped(reason: "presentation_cancelled"))
            }
            if Task.isCancelled {
                if let reservation = prepared.reservation, let freqStore = prepared.frequencyStore {
                    await freqStore.release(reservationId: reservation.reservationId)
                }
                clearActivePresentation(matching: presentationId)
                lastFallbackEligibility = .ineligible
                return .failure(.skipped(reason: "cancelled"))
            }
            if !isSessionUnchanged(captured: initialConfig) {
                if let reservation = prepared.reservation, let freqStore = prepared.frequencyStore {
                    await freqStore.release(reservationId: reservation.reservationId)
                }
                clearActivePresentation(matching: presentationId)
                return .failure(.skipped(reason: "session_changed"))
            }

            let entry = ReadyEntry(
                placementKey: placementKey,
                campaignId: prepared.campaignId,
                variantId: prepared.variantId,
                splitVersion: prepared.splitVersion,
                screenId: prepared.screenId,
                revisionId: prepared.revisionId,
                buildId: prepared.buildId,
                environment: environment,
                appUserId: initialConfig.appUserId,
                reservation: prepared.reservation,
                assignmentStore: prepared.assignmentStore,
                frequencyStore: prepared.frequencyStore
            )
            active?.state = .ready(entry)

            let handle = PreparedPresentation(
                presentationId: presentationId,
                placementKey: placementKey,
                campaignId: prepared.campaignId,
                variantId: prepared.variantId,
                splitVersion: prepared.splitVersion,
                screenId: prepared.screenId,
                revisionId: prepared.revisionId,
                buildId: prepared.buildId,
                environment: environment,
                pack: prepared.pack,
                coordinator: self
            )
            return .success(handle)
        }
    }

    // MARK: - Presentation Lifecycle (Called by PreparedPresentation)

    fileprivate func commitFirstVisibleFrame(presentationId: String, stepId: String?) async -> Bool {
        guard let current = active,
              current.presentationId == presentationId,
              case .ready(let entry) = current.state else {
            return false
        }

        guard isSessionUnchanged(captured: current.capturedConfig) else {
            if let reservation = entry.reservation, let freqStore = entry.frequencyStore {
                await freqStore.release(reservationId: reservation.reservationId)
            }
            clearActivePresentation(matching: presentationId)
            return false
        }

        // Transition synchronously to `.committing` before any `await` so concurrent calls are idempotent.
        active?.state = .committing(entry)

        let now = nowProvider()
        let monotonicNow = monotonicNowProvider()

        let blockedRevisions = await repository.allBlockedRevisionIds(environment: entry.environment)
        if blockedRevisions.contains(entry.revisionId.lowercased()) {
            if let reservation = entry.reservation, let freqStore = entry.frequencyStore {
                await freqStore.release(reservationId: reservation.reservationId)
            }
            finishFailedCommit(presentationId: presentationId)
            return false
        }

        if let reservation = entry.reservation, let freqStore = entry.frequencyStore {
            let stillReserved = await freqStore.hasActiveReservation(
                id: reservation.reservationId,
                monotonicNow: monotonicNow
            )
            guard stillReserved else {
                finishFailedCommit(presentationId: presentationId)
                return false
            }
        }

        guard isSessionUnchanged(captured: current.capturedConfig) else {
            if let reservation = entry.reservation, let freqStore = entry.frequencyStore {
                await freqStore.release(reservationId: reservation.reservationId)
            }
            finishFailedCommit(presentationId: presentationId)
            return false
        }

        var committedFrequencyReservation: FrequencyReservation?
        if let reservation = entry.reservation, let freqStore = entry.frequencyStore {
            do {
                let committed = try await freqStore.commit(
                    reservationId: reservation.reservationId,
                    now: now,
                    monotonicNow: monotonicNow
                )
                guard committed else {
                    finishFailedCommit(presentationId: presentationId)
                    return false
                }
                committedFrequencyReservation = reservation
            } catch {
                finishFailedCommit(presentationId: presentationId)
                return false
            }
        }

        guard isSessionUnchanged(captured: current.capturedConfig) else {
            if let committedFrequencyReservation, let freqStore = entry.frequencyStore {
                await freqStore.rollbackImpression(campaignId: committedFrequencyReservation.campaignId, timestamp: now)
            }
            finishFailedCommit(presentationId: presentationId)
            return false
        }

        if let campaignId = entry.campaignId,
           let splitVersion = entry.splitVersion,
           let variantId = entry.variantId,
           let assignStore = entry.assignmentStore {
            do {
                try await assignStore.commitAssignment(
                    campaignId: campaignId,
                    splitVersion: splitVersion,
                    variantId: variantId
                )
            } catch {
                if let committedFrequencyReservation, let freqStore = entry.frequencyStore {
                    await freqStore.rollbackImpression(campaignId: committedFrequencyReservation.campaignId, timestamp: now)
                }
                finishFailedCommit(presentationId: presentationId)
                return false
            }
        }

        let exposure = ScreenShownExposure(
            placementId: entry.placementKey,
            campaignId: entry.campaignId,
            variantId: entry.variantId,
            splitVersion: entry.splitVersion,
            presentationId: presentationId,
            screenId: entry.screenId,
            revisionId: entry.revisionId,
            buildId: entry.buildId,
            environment: entry.environment,
            occurredAt: now,
            appUserId: entry.appUserId
        )

        guard active?.presentationId == presentationId else { return false }
        var telemetry: PresentationTelemetry?
        if let telemetryQueue, let shown = ScreenTelemetryEvent(exposure: exposure) {
            let visit = stepId.map { ScreenStepVisit(stepId: $0) }
            var events = [shown]
            if let visit {
                events.append(shown.followUp(.viewed(visit), at: now))
            }
            if await telemetryQueue.enqueue(events) {
                telemetry = PresentationTelemetry(shown: shown, current: visit)
            }
        }
        guard active?.presentationId == presentationId else { return false }
        active?.state = .committed(telemetry)
        onScreenShown?(exposure)
        if let reason = active?.dismissAfterCommit {
            await releasePresentation(presentationId: presentationId, dismissal: reason)
        }
        return true
    }

    fileprivate func recordStepTransition(presentationId: String, to stepId: String, kind: ScreenStepTransition) async {
        guard let telemetryQueue, active?.presentationId == presentationId,
              case .committed(var telemetry?) = active?.state else { return }
        let events = telemetry.transition(to: stepId, kind: kind, at: nowProvider())
        active?.state = .committed(telemetry)
        if !events.isEmpty {
            await telemetryQueue.enqueue(events)
        }
    }

    fileprivate func releasePresentation(presentationId: String, dismissal: ScreenDismissReason?) async {
        guard let current = active, current.presentationId == presentationId else {
            return
        }
        switch current.state {
        case .preparing:
            clearActivePresentation(matching: presentationId)
        case .committed(let telemetry):
            guard let dismissal else { return }
            clearActivePresentation(matching: presentationId)
            if let telemetry, let telemetryQueue {
                let action = ScreenTelemetryEvent.Action.dismissed(dismissal, stepId: telemetry.current?.stepId)
                await telemetryQueue.enqueue([telemetry.shown.followUp(action, at: nowProvider())])
                Task.detached(priority: .utility) {
                    await telemetryQueue.handleScreenDismissed()
                }
            }
        case .ready(let entry):
            clearActivePresentation(matching: presentationId)
            if let reservation = entry.reservation, let freqStore = entry.frequencyStore {
                await freqStore.release(reservationId: reservation.reservationId)
            }
        case .committing:
            // A concurrent dismiss must follow the initial view, and only if the commit succeeds.
            if current.dismissAfterCommit == nil {
                active?.dismissAfterCommit = dismissal
            }
        }
    }

    private func finishFailedCommit(presentationId: String) {
        clearActivePresentation(matching: presentationId)
    }

    private func clearActivePresentation(matching presentationId: String) {
        guard let current = active, current.presentationId == presentationId else {
            return
        }
        active = nil
        PresentationNamespaceRegistry.shared.releaseLock(
            namespaceKey: current.namespaceKey,
            presentationId: current.presentationId
        )
    }

    func handleReset(apiKeySha256: String?) async {
        if let current = active, apiKeySha256 == nil || apiKeySha256 == current.apiKeySha256 {
            clearActivePresentation(matching: current.presentationId)
            lastFallbackEligibility = nil
        } else if apiKeySha256 == nil {
            lastFallbackEligibility = nil
        }

        func matches(_ key: String) -> Bool {
            guard let apiKeySha256 else { return true }
            return key.hasPrefix("\(apiKeySha256):")
        }
        for (key, store) in assignmentStores where matches(key) {
            await store.handleReset(apiKeySha256: apiKeySha256)
            assignmentStores.removeValue(forKey: key)
        }
        for (key, store) in frequencyStores where matches(key) {
            await store.handleReset(apiKeySha256: apiKeySha256)
            frequencyStores.removeValue(forKey: key)
        }
        await PresentationNamespaceRegistry.shared.reset(apiKeySha256: apiKeySha256)
        if let telemetryQueue {
            await telemetryQueue.handleReset(apiKeySha256: apiKeySha256)
        }
    }


    func recordFallbackEligibility(_ eligibility: FallbackEligibility, update: Bool) {
        if update {
            lastFallbackEligibility = eligibility
        }
    }
}
