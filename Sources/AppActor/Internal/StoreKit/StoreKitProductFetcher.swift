import Foundation
import StoreKit

// MARK: - Protocol

/// Abstraction over StoreKit `Product.products(for:)` for testability.
protocol AppActorStoreKitProductFetcherProtocol: Sendable {
    func fetchProducts(for ids: Set<String>) async throws -> [String: Product]
}

// MARK: - Cache Expiry Policy

/// Decides whether a cached product is stale. Extracted from the fetcher so the
/// expiry policy can be unit-tested without fabricating StoreKit `Product`
/// values, which cannot be constructed in tests.
enum AppActorProductCachePolicy {
    /// Default time-to-live for a cached `Product`. Price, eligibility and
    /// storefront-derived fields can change while the process stays alive, so
    /// the cache must expire rather than live for the whole process lifetime.
    static let defaultTTL: TimeInterval = 60 * 60

    static func isStale(fetchedAt: Date, now: Date, ttl: TimeInterval) -> Bool {
        now.timeIntervalSince(fetchedAt) >= ttl
    }
}

// MARK: - Product Fetch Coordinator

/// Generic, unit-testable cache and in-flight coalescing coordinator for StoreKit product lookups.
///
/// - Coalesces concurrent requests for overlapping/subset IDs into shared batches without
///   re-fetching IDs already in flight or in cache.
/// - Isolates individual caller cancellation from shared in-flight batches so cancelling one
///   caller never cancels or poisons another waiter's batch.
/// - Tracks storefront changes via `storefrontId` and a monotonic `generation` counter so stale
///   cache entries, in-flight batches, and background TTL refreshes are invalidated and never
///   returned or stored across storefronts.
actor AppActorProductFetchCoordinator<Item: Sendable> {

    private struct CacheEntry {
        let item: Item
        let fetchedAt: Date
    }

    private struct InFlightBatch {
        let ids: Set<String>
        let generation: UInt64
        let task: Task<[String: Item], Error>
    }

    private static var maxGenerationAttempts: Int { 5 }

    private var cache: [String: CacheEntry] = [:]
    private var lastStorefrontId: String?
    private var generation: UInt64 = 0
    private var inFlightBatches: [UUID: InFlightBatch] = [:]
    private var refreshing: Set<String> = []

    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private let storefrontId: @Sendable () async -> String?
    private let itemId: @Sendable (Item) -> String
    private let loader: @Sendable (Set<String>) async throws -> [Item]

    init(
        ttl: TimeInterval = AppActorProductCachePolicy.defaultTTL,
        now: @escaping @Sendable () -> Date = { Date() },
        storefrontId: @escaping @Sendable () async -> String? = { nil },
        itemId: @escaping @Sendable (Item) -> String,
        loader: @escaping @Sendable (Set<String>) async throws -> [Item]
    ) {
        self.ttl = ttl
        self.now = now
        self.storefrontId = storefrontId
        self.itemId = itemId
        self.loader = loader
    }

    func fetch(ids: Set<String>) async throws -> [String: Item] {
        guard !ids.isEmpty else { return [:] }
        try Task.checkCancellation()

        await syncStorefront()
        try Task.checkCancellation()

        for _ in 0..<Self.maxGenerationAttempts {
            let startGen = generation
            let currentTime = now()

            var result: [String: Item] = [:]
            var staleIds = Set<String>()
            var missingIds = Set<String>()

            for id in ids {
                if let entry = cache[id] {
                    result[id] = entry.item
                    if AppActorProductCachePolicy.isStale(fetchedAt: entry.fetchedAt, now: currentTime, ttl: ttl) {
                        staleIds.insert(id)
                    }
                } else {
                    missingIds.insert(id)
                }
            }

            if !staleIds.isEmpty {
                scheduleBackgroundRefresh(of: staleIds, generation: startGen)
            }

            guard !missingIds.isEmpty else {
                return result
            }

            var uncoveredIds = missingIds
            var tasksToAwait: [Task<[String: Item], Error>] = []

            for batch in inFlightBatches.values where batch.generation == startGen {
                let covered = uncoveredIds.intersection(batch.ids)
                if !covered.isEmpty {
                    tasksToAwait.append(batch.task)
                    uncoveredIds.subtract(covered)
                }
            }

            if !uncoveredIds.isEmpty {
                let batchId = UUID()
                let requestedIds = uncoveredIds
                let loader = self.loader
                let task = Task<[String: Item], Error> { [weak self] in
                    do {
                        let items = try await loader(requestedIds)
                        guard let self else { throw CancellationError() }
                        return await self.finishBatch(
                            id: batchId,
                            generation: startGen,
                            result: .success(items)
                        )
                    } catch {
                        if let self {
                            _ = await self.finishBatch(
                                id: batchId,
                                generation: startGen,
                                result: .failure(error)
                            )
                        }
                        throw error
                    }
                }
                inFlightBatches[batchId] = InFlightBatch(
                    ids: requestedIds,
                    generation: startGen,
                    task: task
                )
                tasksToAwait.append(task)
            }

            let fetchedResults: [String: Item]
            do {
                fetchedResults = try await withThrowingTaskGroup(of: [String: Item].self) { group in
                    for task in tasksToAwait {
                        group.addTask {
                            try await Self.awaitUnowned(task)
                        }
                    }
                    var merged: [String: Item] = [:]
                    for try await partial in group {
                        for (key, value) in partial where ids.contains(key) {
                            merged[key] = value
                        }
                    }
                    return merged
                }
            } catch {
                try Task.checkCancellation()
                if generation != startGen {
                    continue
                }
                throw error
            }

            try Task.checkCancellation()
            if generation != startGen {
                continue
            }

            for (key, value) in fetchedResults {
                result[key] = value
            }
            return result
        }

        throw CancellationError()
    }

    func invalidate() {
        bumpGenerationAndClear()
    }

    private func syncStorefront() async {
        let currentStorefront = await storefrontId()
        if let currentStorefront {
            if let lastStorefrontId, currentStorefront != lastStorefrontId {
                bumpGenerationAndClear()
            }
            lastStorefrontId = currentStorefront
        }
    }

    private func bumpGenerationAndClear() {
        generation &+= 1
        cache.removeAll()
        let tasksToCancel = inFlightBatches.values.map(\.task)
        inFlightBatches.removeAll()
        refreshing.removeAll()
        tasksToCancel.forEach { $0.cancel() }
    }

    private func finishBatch(
        id: UUID,
        generation startGen: UInt64,
        result: Result<[Item], Error>
    ) async -> [String: Item] {
        guard generation == startGen else { return [:] }
        guard case .success(let items) = result else {
            inFlightBatches.removeValue(forKey: id)
            return [:]
        }
        let afterStorefront = await storefrontId()
        guard generation == startGen else { return [:] }
        if let afterStorefront {
            if let lastStorefrontId, afterStorefront != lastStorefrontId {
                bumpGenerationAndClear()
                self.lastStorefrontId = afterStorefront
                return [:]
            }
            if self.lastStorefrontId == nil {
                self.lastStorefrontId = afterStorefront
            }
        }
        inFlightBatches.removeValue(forKey: id)
        return store(items)
    }

    @discardableResult
    private func store(_ items: [Item]) -> [String: Item] {
        let fetchedAt = now()
        var mapped: [String: Item] = [:]
        mapped.reserveCapacity(items.count)
        for item in items {
            let key = itemId(item)
            mapped[key] = item
            cache[key] = CacheEntry(item: item, fetchedAt: fetchedAt)
        }
        return mapped
    }

    private func scheduleBackgroundRefresh(of ids: Set<String>, generation startGen: UInt64) {
        let pending = ids.subtracting(refreshing)
        guard !pending.isEmpty else { return }
        refreshing.formUnion(pending)
        let loader = self.loader
        Task { [weak self] in
            // Best effort: on failure leave the stale entries untouched so the next
            // call retries, rather than suppressing refresh for another full TTL.
            let fetched = try? await loader(pending)
            await self?.finishBackgroundRefresh(ids: pending, fetched: fetched, generation: startGen)
        }
    }

    private func finishBackgroundRefresh(ids: Set<String>, fetched: [Item]?, generation startGen: UInt64) async {
        guard generation == startGen else { return }
        guard let fetched else {
            refreshing.subtract(ids)
            return
        }
        let afterStorefront = await storefrontId()
        guard generation == startGen else { return }
        if let afterStorefront {
            if let lastStorefrontId, afterStorefront != lastStorefrontId {
                bumpGenerationAndClear()
                self.lastStorefrontId = afterStorefront
                return
            }
            if self.lastStorefrontId == nil {
                self.lastStorefrontId = afterStorefront
            }
        }
        refreshing.subtract(ids)
        store(fetched)
    }

    /// Awaits a shared batch `Task` without propagating this caller's cancellation to the batch,
    /// while still returning promptly with `CancellationError` if the caller is cancelled.
    private static func awaitUnowned(_ task: Task<[String: Item], Error>) async throws -> [String: Item] {
        try Task.checkCancellation()
        let state = BatchWaiterState<[String: Item]>()
        let bridge = Task {
            do {
                let value = try await task.value
                state.finish(with: .success(value))
            } catch {
                state.finish(with: .failure(error))
            }
        }
        defer { bridge.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation)
            }
        } onCancel: {
            state.finish(with: .failure(CancellationError()))
        }
    }
}

private final class BatchWaiterState<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pending: Result<Value, Error>?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        let early: Result<Value, Error>? = lock.withLock {
            if let pending {
                self.pending = nil
                return pending
            }
            self.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(with: early)
        }
    }

    func finish(with result: Result<Value, Error>) {
        let cont: CheckedContinuation<Value, Error>? = lock.withLock {
            guard let continuation else {
                if pending == nil {
                    pending = result
                }
                return nil
            }
            self.continuation = nil
            return continuation
        }
        cont?.resume(with: result)
    }
}

// MARK: - Default Implementation

/// Caching wrapper around StoreKit 2 `Product.products(for:)`.
///
/// Products that have never been fetched are loaded synchronously (with retry),
/// coalesced across concurrent callers. Products whose cache entry has exceeded
/// the TTL are served immediately from cache and refreshed in the background, so
/// a TTL refresh never adds latency to the caller — important because this runs
/// on the purchase hot path. A background refresh that fails leaves the stale
/// entry untouched so the next call retries (ios-7).
actor AppActorDefaultStoreKitProductFetcher: AppActorStoreKitProductFetcherProtocol {

    private let coordinator: AppActorProductFetchCoordinator<Product>

    init(ttl: TimeInterval = AppActorProductCachePolicy.defaultTTL) {
        self.coordinator = AppActorProductFetchCoordinator(
            ttl: ttl,
            storefrontId: { await Storefront.current?.id },
            itemId: { $0.id },
            loader: { ids in
                let fetched = try await Self.fetchFromStoreKit(ids)
                let missingAfterFetch = ids.subtracting(fetched.map(\.id))
                if !missingAfterFetch.isEmpty {
                    Log.storeKit.warn("StoreKit products not found: \(missingAfterFetch.sorted().joined(separator: ", "))")
                }
                return fetched
            }
        )
    }

    func fetchProducts(for ids: Set<String>) async throws -> [String: Product] {
        try await coordinator.fetch(ids: ids)
    }

    func invalidate() async {
        await coordinator.invalidate()
    }

    private static func fetchFromStoreKit(_ ids: Set<String>) async throws -> [Product] {
        let maxAttempts = 3
        let backoffDelays: [TimeInterval] = [0, 1.0, 2.0]
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            do {
                try Task.checkCancellation()
                if attempt > 0 {
                    let delay = backoffDelays[min(attempt, backoffDelays.count - 1)]
                    if delay > 0 {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    }
                    Log.storeKit.debug("StoreKit product fetch retry \(attempt + 1)/\(maxAttempts)")
                }
                return try await Product.products(for: ids)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                lastError = error
                Log.storeKit.warn("StoreKit product fetch failed (attempt \(attempt + 1)/\(maxAttempts)): \(error.localizedDescription)")
            }
        }

        if let lastError { throw lastError }
        return []
    }
}
