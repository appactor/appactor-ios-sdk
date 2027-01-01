import Foundation

// MARK: - Payment Lifecycle State

/// Lifecycle state machine for payment mode (`.idle` → `.configured` → `.resetting` → `.idle`).
enum AppActorPaymentLifecycle: Sendable {
    case idle
    case configured
    case resetting
}

// MARK: - Payment State Accessors (delegating to PaymentContext)

extension AppActor {
    var paymentLifecycle: AppActorPaymentLifecycle {
        get { paymentContext.lifecycle }
        set {
            paymentContext.lifecycle = newValue
            AppActorPaymentContext._lifecycle = newValue
            if newValue != .configured {
                finishLaunchCustomer(.failure(AppActorError.notConfigured))
                paymentContext.queuedLaunchReceipt = nil
                Self.clearCachedScreensConfigurationSnapshot()
                paymentContext.identityGate.invalidate()
                paymentContext.identityGate = IdentityTransitionGate()
            }
            if newValue == .configured {
                paymentContext.sessionGeneration &+= 1
            }
        }
    }

    /// Identifies the configured session; it advances each time the lifecycle becomes
    /// `.configured`. Work that awaits captures it and checks ``isSessionCurrent(_:)`` before it
    /// writes, so a result that lands after `reset()` (or a cancelled startup) never reaches
    /// storage or the session configured after it.
    var sessionGeneration: UInt64 { paymentContext.sessionGeneration }

    func isSessionCurrent(_ generation: UInt64) -> Bool {
        paymentLifecycle == .configured && paymentContext.sessionGeneration == generation
    }

    /// Executes `read` for the active session and user, retrying if SDK state changes mid-flight.
    func guardedRead<Value: Sendable>(
        _ read: (_ appUserId: String?) async throws -> (Value, requestId: String?),
        publish: (Value) -> Void = { _ in }
    ) async throws -> Value {
        // One logIn can cancel a read up to four times (its clears, the switch, the entitlement
        // change); the bound only stops a pathological loop.
        for _ in 0..<5 {
            guard paymentLifecycle == .configured else { throw AppActorError.notConfigured }
            let session = sessionGeneration
            let appUserId = paymentStorage?.currentAppUserId
            let value: Value
            let requestId: String?
            do {
                (value, requestId) = try await read(appUserId)
            } catch is CancellationError where !Task.isCancelled {
                continue
            }
            guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else { continue }

            publish(value)
            if let requestId {
                paymentStorage?.setLastRequestId(requestId)
            }
            return value
        }
        throw AppActorError.stateChangedDuringOperation
    }

    var paymentConfig: AppActorPaymentConfiguration? {
        get { paymentContext.config }
        set { paymentContext.config = newValue }
    }

    var paymentStorage: (any AppActorPaymentStorage)? {
        get { paymentContext.storage }
        set {
            paymentContext.storage = newValue
            AppActorPaymentContext._storage = newValue
        }
    }

    var paymentClient: (any AppActorPaymentClientProtocol)? {
        get { paymentContext.client }
        set { paymentContext.client = newValue }
    }

    var paymentETagManager: AppActorETagManager? {
        get { paymentContext.etagManager }
        set { paymentContext.etagManager = newValue }
    }

    var lifecycleObservers: [NSObjectProtocol] {
        get { paymentContext.lifecycleObservers }
        set { paymentContext.lifecycleObservers = newValue }
    }

    var asaTask: Task<Void, Never>? {
        get { paymentContext.asaTask }
        set { paymentContext.asaTask = newValue }
    }

    var foregroundTask: Task<Void, Never>? {
        get { paymentContext.foregroundTask }
        set { paymentContext.foregroundTask = newValue }
    }

    var stalenessTimerTask: Task<Void, Never>? {
        get { paymentContext.stalenessTimerTask }
        set { paymentContext.stalenessTimerTask = newValue }
    }

    var offeringsPrefetchTask: Task<Void, Never>? {
        get { paymentContext.offeringsPrefetchTask }
        set { paymentContext.offeringsPrefetchTask = newValue }
    }

    var profileContextSyncTask: Task<Void, Never>? {
        get { paymentContext.profileContextSyncTask }
        set { paymentContext.profileContextSyncTask = newValue }
    }

    var asaManager: AppActorASAManager? {
        get { paymentContext.asaManager }
        set { paymentContext.asaManager = newValue }
    }

    var storeKitSilentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)? {
        get { paymentContext.storeKitSilentSyncFetcher }
        set { paymentContext.storeKitSilentSyncFetcher = newValue }
    }

    var subscriptionStatusSyncCoordinator: AppActorSubscriptionStatusSyncCoordinator? {
        get { paymentContext.subscriptionStatusSyncCoordinator }
        set { paymentContext.subscriptionStatusSyncCoordinator = newValue }
    }

    var customerAttributesManager: AppActorCustomerAttributesManager {
        paymentContext.customerAttributesManager
    }
}

/// A session owns its own FIFO. A reset wakes queued callers without waiting for
/// the in-flight network request or letting its eventual release unlock a new session.
@MainActor
final class IdentityTransitionGate {
    nonisolated init() {}
    private(set) var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var idleWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func acquire() async throws {
        try Task.checkCancellation()
        guard busy else {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                // Release or reset may have resumed this waiter already.
                guard let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                self.waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Suspends until no identity transition is active or queued.
    /// Does not acquire the gate, so concurrent callers wake together once idle.
    func waitUntilIdle() async throws {
        try Task.checkCancellation()
        guard busy else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { idleWaiters.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.idleWaiters.firstIndex(where: { $0.id == id }) else { return }
                self.idleWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
            let pendingIdle = idleWaiters
            idleWaiters.removeAll()
            for waiter in pendingIdle { waiter.continuation.resume() }
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    func invalidate() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.continuation.resume(throwing: AppActorError.notConfigured) }
        let pendingIdle = idleWaiters
        idleWaiters.removeAll()
        for waiter in pendingIdle { waiter.continuation.resume(throwing: AppActorError.notConfigured) }
    }
}
