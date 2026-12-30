import XCTest
import StoreKit
@testable import AppActor

private final class PurchaseIntentCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func value() -> Int {
        lock.lock()
        let snapshot = count
        lock.unlock()
        return snapshot
    }
}

// MARK: - PurchaseIntentWatcher Lifecycle Tests

/// Tests for PurchaseIntentWatcher actor lifecycle and AppActor integration.
@available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *)
final class PurchaseIntentWatcherTests: XCTestCase {

    // MARK: - Watcher Start/Stop

    /// Verifies that calling start() twice only creates one listener task (idempotent).
    func testWatcherStartIsIdempotent() async {
        let watcher = AppActorPurchaseIntentWatcher { _ in }

        // Start twice — should only create one listener task
        await watcher.start()
        await watcher.start()

        // Stop and verify clean shutdown (no crash, no deadlock)
        await watcher.stop()
    }

    /// Verifies that stop() without a prior start() is a no-op (doesn't crash).
    func testWatcherStopWhenNotStartedIsNoOp() async {
        let watcher = AppActorPurchaseIntentWatcher { _ in }

        // Stop without start — should not crash
        await watcher.stop()
    }

    /// Verifies that the watcher can be restarted after being stopped.
    func testWatcherStartAfterStopCreatesNewListener() async {
        let watcher = AppActorPurchaseIntentWatcher { _ in }

        await watcher.start()
        await watcher.stop()

        // Start again — should work (re-create listener task)
        await watcher.start()
        await watcher.stop()
    }

    /// Verifies that the watcher can be initialized with an intent handler closure.
    func testWatcherInitWithHandler() async {
        let callCount = PurchaseIntentCallCounter()
        let watcher = AppActorPurchaseIntentWatcher { _ in
            callCount.increment()
        }

        // Start and immediately stop — no intents will arrive in unit tests
        await watcher.start()
        await watcher.stop()

        // callCount stays 0 because PurchaseIntent.intents never yields in unit tests
        XCTAssertEqual(callCount.value(), 0)
    }
}

// MARK: - Pre-Bootstrap Intent Queue Tests

/// Tests for the pending intents queue that holds intents received before bootstrap completes.
@MainActor
final class PurchaseIntentQueueTests: XCTestCase {

    /// Verifies that the pendingPurchaseIntents array exists and is initially empty.
    func testPendingIntentsStartsEmpty() {
        let ctx = AppActorPaymentContext()
        XCTAssertTrue(ctx.pendingPurchaseIntents.isEmpty,
                      "pendingPurchaseIntents should start empty")
    }

    /// Verifies that objects can be added to and cleared from the pending queue.
    ///
    /// Uses string placeholders since PurchaseIntent has no public initializer.
    func testPendingIntentsQueueAndClear() {
        let ctx = AppActorPaymentContext()

        // Simulate queuing (using a placeholder since PurchaseIntent has no public init)
        ctx.pendingPurchaseIntents.append("placeholder_intent_1")
        ctx.pendingPurchaseIntents.append("placeholder_intent_2")
        XCTAssertEqual(ctx.pendingPurchaseIntents.count, 2)

        ctx.pendingPurchaseIntents.removeAll()
        XCTAssertTrue(ctx.pendingPurchaseIntents.isEmpty)
    }

    /// Verifies that purchaseIntentWatcher starts as nil (not configured until bootstrap).
    func testPurchaseIntentWatcherStartsNil() {
        let ctx = AppActorPaymentContext()
        XCTAssertNil(ctx.purchaseIntentWatcher,
                     "purchaseIntentWatcher should be nil until bootstrap runs")
    }

    /// Verifies that the watcher property can store and retrieve an Any? value.
    ///
    /// The property is Any? to avoid @available on a stored property.
    func testPurchaseIntentWatcherPropertyIsReadWrite() {
        let ctx = AppActorPaymentContext()

        // Store a placeholder
        ctx.purchaseIntentWatcher = "test_watcher_placeholder"
        XCTAssertNotNil(ctx.purchaseIntentWatcher)

        // Clear it
        ctx.purchaseIntentWatcher = nil
        XCTAssertNil(ctx.purchaseIntentWatcher)
    }
}

// MARK: - API Method Signature Tests

/// Compile-time and runtime verifications of the public purchase(intent:) API.
@MainActor
final class PurchaseIntentAPITests: XCTestCase {

    /// Verifies that purchase(intent:) method signature exists on AppActor (compile-time check).
    func testPurchaseIntentMethodExists() {
        if #available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *) {
            let _: (PurchaseIntent) async throws -> AppActorPurchaseResult =
                AppActor.shared.purchase(intent:)
        }
    }

    /// Verifies that the watcher and pending queue properties are accessible on AppActor.
    func testPurchaseIntentPropertiesExistOnPaymentContext() {
        let actor = AppActor.shared
        // Access through paymentContext (internal, accessible via @testable)
        _ = actor.paymentContext.purchaseIntentWatcher
        _ = actor.paymentContext.pendingPurchaseIntents
    }

    /// Verifies that onPurchaseIntent callback property exists on AppActor.
    func testOnPurchaseIntentCallbackPropertyExists() {
        if #available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *) {
            let actor = AppActor.shared
            // Verify getter works (returns nil when not set)
            let callback = actor.onPurchaseIntent
            XCTAssertNil(callback, "onPurchaseIntent should be nil by default")
        }
    }

    /// Verifies that onPurchaseIntent callback can be set and cleared.
    func testOnPurchaseIntentCallbackCanBeSetAndCleared() {
        if #available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *) {
            let actor = AppActor.shared

            // Set a callback
            actor.onPurchaseIntent = { _ in }
            XCTAssertNotNil(actor.onPurchaseIntent)

            // Clear it
            actor.onPurchaseIntent = nil
            XCTAssertNil(actor.onPurchaseIntent)
        }
    }

    func testCaptureBuyerIdentityRejectsActiveIdentityTransition() async throws {
        let appactor = AppActor.shared
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId("user_a")
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_identity_gate_purchase",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: MockPaymentClient(), storage: storage)
        defer {
            Task { @MainActor in await appactor.reset() }
        }

        try await appactor.paymentContext.identityGate.acquire()
        XCTAssertThrowsError(try appactor.captureBuyerIdentity()) { error in
            XCTAssertEqual((error as? AppActorError)?.code, "STATE_CHANGED")
        }

        appactor.paymentContext.identityGate.release()
        let captured = try appactor.captureBuyerIdentity()
        XCTAssertEqual(captured.appUserId, "user_a")
    }

    func testWaitForIdentityTransitionToSettleWakesAllWaitersAfterQueueDrainsAndHandlesInvalidate() async throws {
        let appactor = AppActor.shared
        let gate = appactor.paymentContext.identityGate
        try await gate.acquire()

        var events: [String] = []
        let queuedLogin = Task { @MainActor in
            try await gate.acquire()
            events.append("login_b_start")
            gate.release()
        }
        let waiter1 = Task { @MainActor in
            try await appactor.waitForIdentityTransitionToSettle()
            events.append("waiter_1")
        }
        let waiter2 = Task { @MainActor in
            try await appactor.waitForIdentityTransitionToSettle()
            events.append("waiter_2")
        }

        await Task.yield()
        XCTAssertTrue(events.isEmpty)

        gate.release()
        try await queuedLogin.value
        try await waiter1.value
        try await waiter2.value

        XCTAssertEqual(events.first, "login_b_start")
        XCTAssertEqual(Set(events.dropFirst()), Set(["waiter_1", "waiter_2"]))
        XCTAssertFalse(gate.busy)

        try await gate.acquire()
        let invalidatedWaiter = Task { @MainActor in
            try await gate.waitUntilIdle()
        }
        await Task.yield()
        gate.invalidate()
        do {
            try await invalidatedWaiter.value
            XCTFail("Expected AppActorError.notConfigured on invalidate")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notConfigured)
        }
    }
}
