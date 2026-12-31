import Foundation
@_spi(AppActorScreens) import AppActorScreens

/// Schedules flow preloading and idle background warming.
@MainActor
final class ScreenPreloadScheduler {
    struct OperationToken: Sendable, Equatable {
        let id: UUID
        let generation: UInt64
    }

    struct PlacementPack: Sendable {
        let deduplicationKey: String
        let jsonData: Data
    }

    enum PlacementLoadOutcome: Sendable {
        case pack(PlacementPack)
        case skipped
        case retryableFailure
    }

    struct BackgroundWarmupContext: Sendable {
        let loadPlacements: @Sendable () async -> (generation: Int, placementKeys: [String])?
        let loadPack: @Sendable (_ placementKey: String) async -> PlacementLoadOutcome
        let warmPack: @Sendable (_ jsonData: Data) async -> Void
        let maxConcurrentPlacements: Int

        init(
            loadPlacements: @escaping @Sendable () async -> (generation: Int, placementKeys: [String])?,
            loadPack: @escaping @Sendable (_ placementKey: String) async -> PlacementLoadOutcome,
            warmPack: @escaping @Sendable (_ jsonData: Data) async -> Void,
            maxConcurrentPlacements: Int = ScreenPreloadScheduler.defaultMaxConcurrentPlacements
        ) {
            self.loadPlacements = loadPlacements
            self.loadPack = loadPack
            self.warmPack = warmPack
            self.maxConcurrentPlacements = max(1, maxConcurrentPlacements)
        }
    }

    nonisolated static let defaultMaxConcurrentPlacements = 3

    private(set) var generation: UInt64 = 0
    private(set) var activeHighPriorityIDs: Set<UUID> = []
    private var highPriorityTasks: [UUID: Task<Void, Never>] = [:]
    // Share the original 15-second window when presentation joins a still-running preload.
    private var packStarts: [UUID: (hash: String, start: TimeInterval)] = [:]

    func mediaStart(for hash: String, token: OperationToken, startedAt: TimeInterval) -> TimeInterval {
        guard isCurrent(token), !hash.isEmpty else {
            return startedAt
        }
        packStarts[token.id] = (hash, startedAt)
        return packStarts.values.filter { $0.hash == hash }.map(\.start).min() ?? startedAt
    }

    private(set) var backgroundTask: Task<Void, Never>?
    private var backgroundRunID: UUID?
    private(set) var warmedManifestGeneration: Int?
    private(set) var warmedPlacementKeys: Set<String> = []

    /// Starts a foreground preload and cancels idle warming.
    func beginHighPriorityOperation() -> OperationToken {
        backgroundTask?.cancel()
        backgroundTask = nil
        backgroundRunID = nil

        let id = UUID()
        activeHighPriorityIDs.insert(id)
        return OperationToken(id: id, generation: generation)
    }

    func isCurrent(_ token: OperationToken) -> Bool {
        token.generation == generation && activeHighPriorityIDs.contains(token.id)
    }

    /// Tracks a task for an active preload.
    func trackHighPriorityTask(token: OperationToken, task: Task<Void, Never>) {
        guard isCurrent(token) else {
            task.cancel()
            return
        }
        if let previous = highPriorityTasks[token.id], previous != task {
            previous.cancel()
        }
        highPriorityTasks[token.id] = task
    }

    /// Finishes a preload operation.
    func finishHighPriorityOperation(
        token: OperationToken,
        continuationTask: Task<Void, Never>?,
        warmedPlacementKey: String?,
        manifestGeneration: Int?,
        scheduleBackgroundWhenIdle: Bool,
        backgroundContextProvider: (() -> BackgroundWarmupContext?)? = nil
    ) {
        guard isCurrent(token) else {
            continuationTask?.cancel()
            return
        }
        guard let continuationTask else {
            highPriorityTasks.removeValue(forKey: token.id)
            activeHighPriorityIDs.remove(token.id)
            packStarts[token.id] = nil
            recordWarmedPlacement(key: warmedPlacementKey, manifestGeneration: manifestGeneration)
            if scheduleBackgroundWhenIdle && activeHighPriorityIDs.isEmpty {
                scheduleBackgroundIfPossible(contextProvider: backgroundContextProvider)
            }
            return
        }
        if let previous = highPriorityTasks[token.id], previous != continuationTask {
            previous.cancel()
        }
        highPriorityTasks[token.id] = continuationTask
        Task { @MainActor [weak self] in
            await continuationTask.value
            self?.completeHighPriorityTask(
                token: token,
                wasCancelled: continuationTask.isCancelled,
                warmedPlacementKey: warmedPlacementKey,
                manifestGeneration: manifestGeneration,
                scheduleBackgroundWhenIdle: scheduleBackgroundWhenIdle,
                backgroundContextProvider: backgroundContextProvider
            )
        }
    }

    /// Cancels a tracked preload operation.
    func cancelHighPriorityOperation(
        token: OperationToken,
        scheduleBackgroundWhenIdle: Bool = false,
        backgroundContextProvider: (() -> BackgroundWarmupContext?)? = nil
    ) {
        guard token.generation == generation else { return }
        let task = highPriorityTasks.removeValue(forKey: token.id)
        packStarts[token.id] = nil
        guard activeHighPriorityIDs.remove(token.id) != nil else {
            task?.cancel()
            return
        }
        task?.cancel()
        if scheduleBackgroundWhenIdle && activeHighPriorityIDs.isEmpty {
            scheduleBackgroundIfPossible(contextProvider: backgroundContextProvider)
        }
    }

    /// Schedules background warming for cached placements.
    func scheduleBackgroundWarmup(
        debounceNanoseconds: UInt64 = 0,
        coordinator: PresentationCoordinator,
        preferredLocales: [String],
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool
    ) {
        let context = Self.makeBackgroundContext(
            coordinator: coordinator,
            preferredLocales: preferredLocales,
            imageLoader: imageLoader,
            videoCache: videoCache,
            reduceMotion: reduceMotion,
            allowInsecureLocalhost: allowInsecureLocalhost
        )
        scheduleBackgroundWarmup(debounceNanoseconds: debounceNanoseconds, context: context)
    }

    /// Schedules background warming with a given context.
    func scheduleBackgroundWarmup(
        debounceNanoseconds: UInt64 = 0,
        context: BackgroundWarmupContext
    ) {
        guard activeHighPriorityIDs.isEmpty, backgroundTask == nil else { return }
        let expectedGen = generation
        let runID = UUID()
        backgroundRunID = runID

        backgroundTask = Task<Void, Never>(priority: .utility) { [weak self] in
            defer {
                self?.clearBackgroundTask(expectedGen: expectedGen, runID: runID)
            }
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard let self,
                  !Task.isCancelled,
                  self.generation == expectedGen,
                  self.backgroundRunID == runID,
                  self.activeHighPriorityIDs.isEmpty else {
                return
            }
            guard let manifest = await context.loadPlacements() else {
                return
            }
            guard !Task.isCancelled,
                  self.generation == expectedGen,
                  self.backgroundRunID == runID,
                  self.activeHighPriorityIDs.isEmpty else {
                return
            }
            let remainingKeys = self.prepareRemainingKeys(for: manifest)
            guard !remainingKeys.isEmpty else { return }

            await Self.warmPlacements(
                remainingKeys,
                context: context
            ) { [weak self] placementKey in
                self?.recordWarmedPlacementIfCurrent(
                    key: placementKey,
                    manifestGeneration: manifest.generation,
                    expectedGen: expectedGen,
                    runID: runID
                )
            }
        }
    }

    /// Cancels all preloading and resets tracking.
    func cancelAll() {
        generation &+= 1
        let bgTask = backgroundTask
        let tasks = Array(highPriorityTasks.values)
        backgroundTask = nil
        backgroundRunID = nil
        highPriorityTasks.removeAll()
        activeHighPriorityIDs.removeAll()
        packStarts.removeAll()
        warmedManifestGeneration = nil
        warmedPlacementKeys.removeAll()

        bgTask?.cancel()
        for task in tasks {
            task.cancel()
        }
    }

    static func makeBackgroundContext(
        coordinator: PresentationCoordinator,
        preferredLocales: [String],
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool
    ) -> BackgroundWarmupContext {
        BackgroundWarmupContext(
            loadPlacements: {
                await coordinator.cachedManifestPlacementKeys()
            },
            loadPack: { placementKey in
                let result = await coordinator.preloadPlacement(
                    placementKey: placementKey,
                    preferredLocales: preferredLocales,
                    attributes: [:],
                    deadline: nil
                )
                switch result {
                case .success(let pack):
                    return .pack(PlacementPack(
                        deduplicationKey: "\(pack.revisionId)|\(pack.buildId)|\(pack.language)",
                        jsonData: pack.jsonData
                    ))
                case .failure(let error):
                    switch error {
                    case .skipped(let reason):
                        return reason == "cancelled" ? .retryableFailure : .skipped
                    case .timeout, .failed, .notConfigured, .alreadyPresented, .noPresenter:
                        return .retryableFailure
                    }
                }
            },
            warmPack: { jsonData in
                guard let flow = try? JSONDecoder().decode(ResolvedFlow.self, from: jsonData) else {
                    return
                }
                await ScreenMediaPreloader.warmFlowAllMedia(
                    flow: flow,
                    imageLoader: imageLoader,
                    videoCache: videoCache,
                    reduceMotion: reduceMotion,
                    allowInsecureLocalhost: allowInsecureLocalhost,
                    priority: .background
                )
            }
        )
    }

    // MARK: - Private Helpers

    private func completeHighPriorityTask(
        token: OperationToken,
        wasCancelled: Bool,
        warmedPlacementKey: String?,
        manifestGeneration: Int?,
        scheduleBackgroundWhenIdle: Bool,
        backgroundContextProvider: (() -> BackgroundWarmupContext?)?
    ) {
        guard isCurrent(token) else {
            return
        }
        highPriorityTasks.removeValue(forKey: token.id)
        activeHighPriorityIDs.remove(token.id)
        packStarts[token.id] = nil
        if !wasCancelled {
            recordWarmedPlacement(key: warmedPlacementKey, manifestGeneration: manifestGeneration)
        }
        if scheduleBackgroundWhenIdle && activeHighPriorityIDs.isEmpty {
            scheduleBackgroundIfPossible(contextProvider: backgroundContextProvider)
        }
    }

    private func scheduleBackgroundIfPossible(contextProvider: (() -> BackgroundWarmupContext?)?) {
        guard activeHighPriorityIDs.isEmpty,
              backgroundTask == nil,
              let context = contextProvider?() else {
            return
        }
        scheduleBackgroundWarmup(debounceNanoseconds: 0, context: context)
    }

    private func prepareRemainingKeys(for manifest: (generation: Int, placementKeys: [String])) -> [String] {
        if warmedManifestGeneration != manifest.generation {
            warmedManifestGeneration = manifest.generation
            warmedPlacementKeys.removeAll()
        }
        var seen = Set<String>()
        return manifest.placementKeys.filter { key in
            !warmedPlacementKeys.contains(key) && seen.insert(key).inserted
        }
    }

    private func recordWarmedPlacement(key: String?, manifestGeneration: Int?) {
        guard let key else { return }
        if let manifestGeneration, warmedManifestGeneration != manifestGeneration {
            warmedManifestGeneration = manifestGeneration
            warmedPlacementKeys.removeAll()
        }
        warmedPlacementKeys.insert(key)
    }

    private func recordWarmedPlacementIfCurrent(
        key: String,
        manifestGeneration: Int,
        expectedGen: UInt64,
        runID: UUID
    ) {
        guard generation == expectedGen,
              backgroundRunID == runID,
              warmedManifestGeneration == manifestGeneration else {
            return
        }
        warmedPlacementKeys.insert(key)
    }

    private func clearBackgroundTask(expectedGen: UInt64, runID: UUID) {
        guard generation == expectedGen, backgroundRunID == runID else { return }
        backgroundTask = nil
        backgroundRunID = nil
    }

    nonisolated private static func warmPlacements(
        _ keys: [String],
        context: BackgroundWarmupContext,
        onCompleted: @escaping @MainActor (String) -> Void
    ) async {
        let cursor = PlacementCursor(keys: keys)
        let deduplicator = PackWarmupDeduplicator()
        let workerCount = min(context.maxConcurrentPlacements, keys.count)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask(priority: .utility) {
                    while !Task.isCancelled {
                        guard let key = await cursor.next() else { break }
                        let outcome = await context.loadPack(key)
                        guard !Task.isCancelled else { break }
                        switch outcome {
                        case .pack(let pack):
                            await deduplicator.warmOnce(key: pack.deduplicationKey) {
                                await context.warmPack(pack.jsonData)
                            }
                            guard !Task.isCancelled else { break }
                            await onCompleted(key)
                        case .skipped:
                            await onCompleted(key)
                        case .retryableFailure:
                            break
                        }
                    }
                }
            }
            await group.waitForAll()
        }
        if Task.isCancelled {
            await deduplicator.cancelAll()
        }
    }

    private actor PlacementCursor {
        private let keys: [String]
        private var index = 0

        init(keys: [String]) {
            self.keys = keys
        }

        func next() -> String? {
            guard index < keys.count else { return nil }
            let key = keys[index]
            index += 1
            return key
        }
    }

    private actor PackWarmupDeduplicator {
        private var tasks: [String: Task<Void, Never>] = [:]

        func warmOnce(key: String, work: @escaping @Sendable () async -> Void) async {
            let task: Task<Void, Never>
            if let existing = tasks[key] {
                task = existing
            } else {
                let created = Task<Void, Never>(priority: .utility) {
                    await work()
                }
                tasks[key] = created
                task = created
            }
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                Task { await self.cancelAll() }
            }
        }

        func cancelAll() {
            for task in tasks.values {
                task.cancel()
            }
        }
    }
}
