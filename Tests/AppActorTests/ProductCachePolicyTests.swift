import XCTest
@testable import AppActor

/// Unit tests for the StoreKit product cache expiry policy (ios-7). The policy
/// is tested in isolation because StoreKit `Product` values cannot be
/// constructed in tests, so the caching actor itself stays integration-mocked.
final class ProductCachePolicyTests: XCTestCase {

    func testEntryIsFreshBeforeTTLElapses() {
        let fetchedAt = Date(timeIntervalSince1970: 1_000)
        let ttl: TimeInterval = 60 * 60
        XCTAssertFalse(
            AppActorProductCachePolicy.isStale(
                fetchedAt: fetchedAt,
                now: fetchedAt.addingTimeInterval(ttl - 1),
                ttl: ttl
            )
        )
    }

    func testEntryIsStaleAtAndAfterTTL() {
        let fetchedAt = Date(timeIntervalSince1970: 1_000)
        let ttl: TimeInterval = 60 * 60

        // Exactly at the TTL boundary counts as stale.
        XCTAssertTrue(
            AppActorProductCachePolicy.isStale(
                fetchedAt: fetchedAt,
                now: fetchedAt.addingTimeInterval(ttl),
                ttl: ttl
            )
        )
        // Well past the TTL is stale.
        XCTAssertTrue(
            AppActorProductCachePolicy.isStale(
                fetchedAt: fetchedAt,
                now: fetchedAt.addingTimeInterval(ttl + 600),
                ttl: ttl
            )
        )
    }

    func testDefaultTTLIsOneHour() {
        XCTAssertEqual(AppActorProductCachePolicy.defaultTTL, 60 * 60)
    }

    // MARK: - AppActorProductFetchCoordinator

    func testCoordinatorCoalescesOverlappingAndSubsetFetchesAndSkipsCachedIds() async throws {
        struct FakeItem: Sendable, Equatable {
            let id: String
            let value: String
        }

        let gateAB = AsyncGate()
        let gateC = AsyncGate()
        let abStarted = expectation(description: "loader started for a,b")
        let cStarted = expectation(description: "loader started for c")
        let recordedCalls = LockedArray<Set<String>>()

        let coordinator = AppActorProductFetchCoordinator<FakeItem>(
            itemId: \.id,
            loader: { ids in
                recordedCalls.append(ids)
                if ids == Set(["a", "b"]) {
                    abStarted.fulfill()
                    await gateAB.wait()
                } else if ids == Set(["c"]) {
                    cStarted.fulfill()
                    await gateC.wait()
                }
                return ids.sorted().map { FakeItem(id: $0, value: "\($0):v1") }
            }
        )

        let taskAB = Task { try await coordinator.fetch(ids: ["a", "b"]) }
        await fulfillment(of: [abStarted], timeout: 1.0)

        let taskSubsetA = Task { try await coordinator.fetch(ids: ["a"]) }
        let taskOverlapBC = Task { try await coordinator.fetch(ids: ["b", "c"]) }
        await fulfillment(of: [cStarted], timeout: 1.0)

        await gateAB.open()
        await gateC.open()

        let resultAB = try await taskAB.value
        let resultA = try await taskSubsetA.value
        let resultBC = try await taskOverlapBC.value

        XCTAssertEqual(Set(resultAB.keys), Set(["a", "b"]))
        XCTAssertEqual(Set(resultA.keys), Set(["a"]))
        XCTAssertEqual(Set(resultBC.keys), Set(["b", "c"]))
        XCTAssertEqual(recordedCalls.snapshot(), [Set(["a", "b"]), Set(["c"])])

        let cachedAC = try await coordinator.fetch(ids: ["a", "c"])
        XCTAssertEqual(Set(cachedAC.keys), Set(["a", "c"]))
        XCTAssertEqual(recordedCalls.snapshot().count, 2, "Cached IDs must not trigger another loader call")
    }

    func testCoordinatorStorefrontChangeInvalidatesCacheAndDiscardsInFlightResults() async throws {
        struct FakeItem: Sendable, Equatable {
            let id: String
            let storefront: String
        }

        let storefront = LockedBox("US")
        let usGate = AsyncGate()
        let usStarted = expectation(description: "US loader started")
        let usCallCount = LockedCounter()
        let gbCallCount = LockedCounter()

        let coordinator = AppActorProductFetchCoordinator<FakeItem>(
            storefrontId: { storefront.get() },
            itemId: \.id,
            loader: { ids in
                let active = storefront.get()
                if ids == Set(["cached"]) {
                    return [FakeItem(id: "cached", storefront: active)]
                }
                if usCallCount.value == 0 {
                    usCallCount.increment()
                    usStarted.fulfill()
                    await usGate.wait()
                    // Intentionally ignores cancellation and returns stale US data.
                    return ids.map { FakeItem(id: $0, storefront: "US") }
                }
                gbCallCount.increment()
                return ids.map { FakeItem(id: $0, storefront: "GB") }
            }
        )

        let initialCached = try await coordinator.fetch(ids: ["cached"])
        XCTAssertEqual(initialCached["cached"]?.storefront, "US")

        let callerA = Task { try await coordinator.fetch(ids: ["x"]) }
        await fulfillment(of: [usStarted], timeout: 1.0)

        storefront.set("GB")

        // Sees GB storefront, invalidates cache & old US in-flight batch, loads GB.
        let callerB = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(callerB["x"]?.storefront, "GB")

        let refreshedCached = try await coordinator.fetch(ids: ["cached"])
        XCTAssertEqual(refreshedCached["cached"]?.storefront, "GB")

        // Release old US loader; callerA must discard US results and retry cleanly on GB.
        await usGate.open()
        let resultA = try await callerA.value
        XCTAssertEqual(resultA["x"]?.storefront, "GB")

        // Subsequent read must still serve GB (never poisoned by late US result).
        let afterA = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(afterA["x"]?.storefront, "GB")
        XCTAssertEqual(usCallCount.value, 1)
        XCTAssertGreaterThanOrEqual(gbCallCount.value, 1)
    }

    func testCoordinatorCallerCancellationDoesNotCancelOrPoisonSharedBatch() async throws {
        struct FakeItem: Sendable, Equatable {
            let id: String
            let value: String
        }

        let gate = AsyncGate()
        let started = expectation(description: "shared batch started")
        let calls = LockedCounter()

        let coordinator = AppActorProductFetchCoordinator<FakeItem>(
            itemId: \.id,
            loader: { ids in
                calls.increment()
                started.fulfill()
                await gate.wait()
                return ids.map { FakeItem(id: $0, value: "ok") }
            }
        )

        let callerA = Task { try await coordinator.fetch(ids: ["a"]) }
        await fulfillment(of: [started], timeout: 1.0)

        let callerB = Task { try await coordinator.fetch(ids: ["a"]) }
        await Task.yield()

        callerA.cancel()
        do {
            _ = try await callerA.value
            XCTFail("Expected CancellationError for cancelled caller")
        } catch is CancellationError {
            // Expected while shared batch is still blocked.
        }

        await gate.open()
        let resultB = try await callerB.value
        XCTAssertEqual(resultB["a"], FakeItem(id: "a", value: "ok"))
        XCTAssertEqual(calls.value, 1, "Shared batch must not be restarted after single caller cancels")

        let cachedC = try await coordinator.fetch(ids: ["a"])
        XCTAssertEqual(cachedC["a"], FakeItem(id: "a", value: "ok"))
        XCTAssertEqual(calls.value, 1, "Shared batch result must populate cache cleanly")
    }

    func testCoordinatorSingleCallerStorefrontChangeMidFlightRetriesOnNewStorefront() async throws {
        struct FakeItem: Sendable, Equatable {
            let id: String
            let storefront: String
        }

        let storefront = LockedBox("US")
        let calls = LockedCounter()

        let coordinator = AppActorProductFetchCoordinator<FakeItem>(
            storefrontId: { storefront.get() },
            itemId: \.id,
            loader: { ids in
                calls.increment()
                if calls.value == 1 {
                    storefront.set("GB")
                    return ids.map { FakeItem(id: $0, storefront: "US") }
                }
                return ids.map { FakeItem(id: $0, storefront: storefront.get()) }
            }
        )

        let result = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(result["x"]?.storefront, "GB")
        XCTAssertEqual(calls.value, 2, "Isolated single caller must discard US result and re-fetch on GB")

        let cached = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(cached["x"]?.storefront, "GB")
        XCTAssertEqual(calls.value, 2)
    }

    func testCoordinatorBackgroundRefreshStorefrontFlipDiscardsStaleWrite() async throws {
        struct FakeItem: Sendable, Equatable {
            let id: String
            let storefront: String
        }

        let clock = LockedBox(Date(timeIntervalSince1970: 1_000))
        let storefront = LockedBox("US")
        let refreshStarted = expectation(description: "background refresh started")
        let refreshGate = AsyncGate()
        let calls = LockedCounter()

        let coordinator = AppActorProductFetchCoordinator<FakeItem>(
            ttl: 60,
            now: { clock.get() },
            storefrontId: { storefront.get() },
            itemId: \.id,
            loader: { ids in
                calls.increment()
                if calls.value == 2 {
                    refreshStarted.fulfill()
                    await refreshGate.wait()
                    return ids.map { FakeItem(id: $0, storefront: "US") }
                }
                return ids.map { FakeItem(id: $0, storefront: storefront.get()) }
            }
        )

        let initial = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(initial["x"]?.storefront, "US")

        clock.set(Date(timeIntervalSince1970: 1_100))
        let staleServed = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(staleServed["x"]?.storefront, "US")
        await fulfillment(of: [refreshStarted], timeout: 1.0)

        storefront.set("GB")
        await refreshGate.open()
        try await Task.sleep(nanoseconds: 50_000_000)

        let refreshed = try await coordinator.fetch(ids: ["x"])
        XCTAssertEqual(refreshed["x"]?.storefront, "GB")
        XCTAssertEqual(calls.value, 3)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let toResume = waiters
        waiters.removeAll()
        toResume.forEach { $0.resume() }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []

    func append(_ element: Element) { lock.withLock { elements.append(element) } }
    func snapshot() -> [Element] { lock.withLock { elements } }
}
