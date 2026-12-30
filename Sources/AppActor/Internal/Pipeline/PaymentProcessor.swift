import Foundation
import StoreKit

struct AppActorPendingEntitlementReceipts: Sendable, Equatable {
    let confirmedNonConsumableProductIds: Set<String>
    let legacyUnknownConsumableProductIds: Set<String>

    var isEmpty: Bool {
        confirmedNonConsumableProductIds.isEmpty && legacyUnknownConsumableProductIds.isEmpty
    }
}

struct AppActorReceiptCustomerUpdateContext: Sendable, Equatable {
    let appUserId: String
    let productId: String
    let clientPurchaseContext: AppActorClientPurchaseContext?

    // Explicit because declaring init(item:) suppresses the synthesized memberwise init.
    init(appUserId: String, productId: String, clientPurchaseContext: AppActorClientPurchaseContext?) {
        self.appUserId = appUserId
        self.productId = productId
        self.clientPurchaseContext = clientPurchaseContext
    }

    init(item: AppActorPaymentQueueItem) {
        self.init(appUserId: item.appUserId, productId: item.productId, clientPurchaseContext: item.clientPurchaseContext)
    }

    var isDeferredPurchaseResolution: Bool {
        guard let clientPurchaseContext,
              clientPurchaseContext.hasPurchaseAttempt else {
            return false
        }

        switch clientPurchaseContext.clientDeliverySource {
        case .transactionUpdates, .unfinished:
            return true
        case .purchaseFlow, .currentEntitlements, .restoreFlow, .queueRetry, .foregroundSync:
            return false
        }
    }
}

/// Summary of work performed during a queue drain pass.
struct AppActorQueueDrainSummary: Sendable, Equatable {
    var processedCount: Int = 0
    var succeededCount: Int = 0
    var postedUserIds: Set<String> = []
    var allSucceededHadCompleteVerifiedCustomer: Bool = true
    var hadFailuresOrRetries: Bool = false
    var hadRevocations: Bool = false
    var hadOverlappingSameUserPosts: Bool = false
    var remainingPendingCount: Int = 0

    func coversCompleteCustomerState(for appUserId: String) -> Bool {
        processedCount > 0
            && succeededCount == processedCount
            && postedUserIds == [appUserId]
            && allSucceededHadCompleteVerifiedCustomer
            && !hadFailuresOrRetries
            && !hadRevocations
            && !hadOverlappingSameUserPosts
            && remainingPendingCount == 0
    }
}

/// Single-actor receipt pipeline coordinating queue persistence, posting, retries, and transaction finishing.
actor AppActorPaymentProcessor {

    let store: AppActorPaymentQueueStoreProtocol
    let client: AppActorPaymentClientProtocol
    let beforeReceipt: @Sendable (String) async -> Void

    /// Wake-up stream continuation. yield() = "check the queue".
    /// bufferingNewest(1) = natural coalescing (10 yields during drain → 1 pending signal).
    private var streamContinuation: AsyncStream<Void>.Continuation?

    /// Long-lived listener task — calls drainOnce() on each stream signal.
    private var listenerTask: Task<Void, Never>?

    /// Retry timer task. Yields to the stream when the deadline arrives.
    private var retryTask: Task<Void, Never>?

    /// Set to `true` by `stop()` to prevent re-entrant `kick()` from
    /// starting a new drain while `stop()` is awaiting the old one.
    var isStopped = false

    /// Layer B dedup: keys currently being POSTed.
    var inFlight: Set<String> = []

    /// Active tasks for in-flight receipt items so `drainAllWithSummary()` can await
    /// work already started by concurrent `kick()` / `listenerTask` drains.
    struct InFlightTaskEntry {
        let id: UUID
        let task: Task<Void, Never>
    }
    var inFlightTasks: [String: InFlightTaskEntry] = [:]
    /// Active in-flight item user IDs keyed by receipt key, used to detect overlapping same-user POSTs.
    var inFlightUserIds: [String: String] = [:]

    /// Identifies the current in-flight task entry so `stop()` never self-awaits.
    @TaskLocal static var currentInFlightEntryId: UUID?

    /// Per-drain outcome collectors keyed by drain call ID so concurrent drains do not steal outcomes.
    var activeDrainCollectors: [UUID: AppActorQueueDrainSummary] = [:]

    struct ReceiptProcessingOutcome: Sendable {
        let userId: String?
        let succeeded: Bool
        let hadCompleteVerifiedCustomer: Bool
        let hadFailureOrRetry: Bool
        let hadRevocation: Bool
    }

    /// Live transaction references for finish gating.
    var transactionMap: [String: Transaction] = [:]

    /// Purchase flow continuations awaiting server result.
    var pendingResults: [String: CheckedContinuation<AppActorReceiptPostResult, Never>] = [:]

    /// Timeout tasks for purchase flow — cancelled on normal completion.
    var timeoutTasks: [String: Task<Void, Never>] = [:]

    /// Recently completed terminal POST results keyed by receipt key.
    ///
    /// This bridges the race where `Transaction.updates` posts a receipt before
    /// the foreground purchase flow reaches `enqueueAndAwait`.
    var completedResults: [String: CompletedReceiptResult] = [:]

    /// Receipt keys whose server POST finished while `markPostedFinishAndRemove` or
    /// `onCustomerInfoUpdated` is still committing state.
    var inFlightCommitKeys: Set<String> = []

    /// Callers waiting in `enqueueAndAwait` for an in-flight `onCustomerInfoUpdated` commit.
    var postCommitWaiters: [String: [CheckedContinuation<AppActorReceiptPostResult, Never>]] = [:]

    /// Maximum concurrent POSTs in the drain loop.
    var maxConcurrentPosts = 3

    /// Retain terminal results briefly so foreground purchase flows can recover
    /// them after a watcher-led POST wins the race.
    static let completedResultRetention: TimeInterval = 60

    /// Rate limit cooldown: skip POSTs until this time.
    var rateLimitCooldownUntil: Date?

    /// Callback for pipeline events with product and user context.
    var onPipelineEvent: (@Sendable (AppActorReceiptPipelineEventDetail) -> Void)?

    /// Callback for customer info updates from successful receipt POSTs.
    /// Fired when the server returns customer info in a receipt response.
    /// Includes receipt context so the caller can verify identity and deferred-purchase state.
    var onCustomerInfoUpdated: (@Sendable (AppActorCustomerInfo, AppActorReceiptCustomerUpdateContext) async -> Void)?

    /// Callback for a `REVOKED_TRANSACTION` answer: the server has processed a refund or revoke,
    /// and that answer carries no customer info, so the owner fetches it.
    var onRevokedTransaction: (@Sendable () -> Void)?

    struct CompletedReceiptResult {
        let result: AppActorReceiptPostResult
        let recordedAt: Date
    }

    static func isRateLimitCode(_ code: String?) -> Bool {
        switch code {
        case "RATE_LIMIT", "RATE_LIMIT_EXCEEDED":
            return true
        default:
            return false
        }
    }

    /// Legacy retry threshold retained for metrics/tests. Retryable receipt failures
    /// intentionally stay queued beyond this threshold; only decode mismatches and
    /// permanent errors dead-letter.
    static let maxRetryAttempts = 3

    /// Maximum retry attempts for decode mismatches (HTTP 200 but body can't be parsed).
    /// These won't self-resolve, so dead-letter after a short bounded retry window.
    static let maxDecodeRetryAttempts = 3

    /// Timeout for purchase flow await — returns `.queued` if server doesn't respond within this window.
    /// Kept generous so identity establishment and receipt retries can still resolve inline when possible.
    static let purchaseAwaitTimeout: TimeInterval = 35

    let clock: @Sendable () -> Date
    let jitter: @Sendable () -> Double

    init(store: AppActorPaymentQueueStoreProtocol, client: AppActorPaymentClientProtocol,
         beforeReceipt: @escaping @Sendable (String) async -> Void = { _ in },
         onCustomerInfoUpdated: (@Sendable (AppActorCustomerInfo, AppActorReceiptCustomerUpdateContext) async -> Void)? = nil,
         onRevokedTransaction: (@Sendable () -> Void)? = nil,
         clock: @escaping @Sendable () -> Date = { Date() },
         jitter: @escaping @Sendable () -> Double = { Double.random(in: -0.25...0.25) }) {
        self.beforeReceipt = beforeReceipt
        self.onCustomerInfoUpdated = onCustomerInfoUpdated
        self.onRevokedTransaction = onRevokedTransaction
        self.clock = clock
        self.jitter = jitter
        self.store = store
        self.client = client
    }

    /// Lazily creates the stream + listener on first kick().
    /// Cannot be done in init because actor self-capture is not allowed there.
    private func ensureListening() {
        guard listenerTask == nil, !isStopped else { return }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.streamContinuation = continuation
        listenerTask = Task { [weak self] in
            for await _ in stream {
                guard let self else { return }
                await self.drainOnce()
                await self.scheduleNextDrainIfNeeded()
            }
        }
    }

    // MARK: - Public API

    /// Enqueues a payment queue item for background delivery, skipping already-posted transactions.
    func enqueue(item: AppActorPaymentQueueItem, transaction: Transaction) async {
        guard !isStopped else { return }
        if isAlreadyPosted(item) {
            Log.receipts.debug("[key=\(item.key)] Skipped enqueue — already in posted ledger")
            emitEvent(.duplicateSkipped(key: item.key), item: item)
            await transaction.finish()
            return
        }
        store.upsert(item)
        transactionMap[item.key] = transaction
        kick()
    }

    /// Enqueues a payment queue item and awaits the server result (up to `purchaseAwaitTimeout`).
    func enqueueAndAwait(item: AppActorPaymentQueueItem, transaction: Transaction) async -> AppActorReceiptPostResult {
        guard !isStopped else { return .queued }
        if isAlreadyPosted(item) {
            Log.receipts.debug("[key=\(item.key)] Skipped enqueueAndAwait — already in posted ledger")
            emitEvent(.duplicateSkipped(key: item.key), item: item)
            await transaction.finish()
            return await resolveAlreadyPostedResult(for: item.key)
        }
        store.upsert(item)
        transactionMap[item.key] = transaction

        let timeoutNanos = UInt64(Self.purchaseAwaitTimeout * 1_000_000_000)
        let key = item.key

        return await withCheckedContinuation { continuation in
            // Resume any existing continuation for this key to prevent a leak.
            if let existing = pendingResults.removeValue(forKey: key) {
                existing.resume(returning: .queued)
                Log.receipts.debug("[key=\(key)] Overwriting pending continuation")
            }
            pendingResults[key] = continuation
            kick()

            // Hard timeout: guarantee purchase() never blocks longer than 35s
            // Store the timeout task so it can be cancelled on normal completion.
            timeoutTasks[key]?.cancel()
            timeoutTasks[key] = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: timeoutNanos)
                } catch {
                    return // Cancelled — do not fire timeout
                }
                await self?.timeoutContinuation(key: key)
            }
        }
    }

    /// Whether the server already has what posting `item` would tell it: the transaction, or, for
    /// a JWS with a revocationDate, the revocation (see `AppActorPaymentQueueItem.ledgerKey`).
    func isAlreadyPosted(_ item: AppActorPaymentQueueItem) -> Bool {
        store.isPosted(key: item.ledgerKey)
    }

    func isPostedInLedger(key: String) -> Bool {
        store.isPosted(key: key)
    }

    /// Reassigns unposted queued items whose stored app user ID is invalid to `appUserId`.
    func reassignUnpostedItemsWithRejectedAppUserId(to appUserId: String) {
        for var item in store.snapshot() where (item.phase == .needsPost || item.phase == .posting)
            && !item.hasPostableAppUserId {
            item.appUserId = appUserId
            store.update(item)
        }
    }

    /// Signals the drain loop to process the queue.
    /// If a drain is already running, the signal is buffered (bufferingNewest(1))
    /// and a new drain cycle starts automatically after the current one finishes.
    func kick() {
        guard !isStopped else { return }
        ensureListening()
        streamContinuation?.yield()
    }

    /// Drains the queue synchronously until no more work remains.
    /// Bypasses the stream for deterministic, test-friendly behavior.
    /// Schedules a retry timer for any items left with future `nextRetryAt`.
    func drainAll() async {
        _ = await drainAllWithSummary()
    }

    /// Begins collecting drain outcomes before a sweep runs so receipts processed during sweep are captured.
    func beginDrainObservation() -> UUID {
        let id = UUID()
        activeDrainCollectors[id] = AppActorQueueDrainSummary()
        return id
    }

    /// Removes an unconsumed drain observer registered via `beginDrainObservation()`.
    func endDrainObservation(_ id: UUID) {
        activeDrainCollectors.removeValue(forKey: id)
    }

    /// Drains all immediately ready work and awaits any already in-flight receipt tasks
    /// (without waiting for future `nextRetryAt` backoff or active rate-limit cooldowns).
    func drainAllWithSummary(observerId: UUID? = nil) async -> AppActorQueueDrainSummary {
        guard !isStopped else {
            if let observerId {
                activeDrainCollectors.removeValue(forKey: observerId)
            }
            return AppActorQueueDrainSummary(remainingPendingCount: pendingCount())
        }
        let collectorId = observerId ?? UUID()
        if activeDrainCollectors[collectorId] == nil {
            activeDrainCollectors[collectorId] = AppActorQueueDrainSummary()
        }
        defer { activeDrainCollectors.removeValue(forKey: collectorId) }

        while !isStopped && !Task.isCancelled {
            let passDidWork = await drainOnce()
            if !passDidWork {
                if !inFlightTasks.isEmpty {
                    let activeTasks = inFlightTasks.values.map(\.task)
                    for task in activeTasks {
                        guard !isStopped && !Task.isCancelled else { break }
                        await task.value
                    }
                } else {
                    break
                }
            }
        }

        // Schedule retry for items that need future processing (e.g. failed with backoff).
        // drainOnce() is pure — scheduling lives in the caller.
        if !isStopped {
            ensureListening()
            scheduleNextDrainIfNeeded()
        }

        var summary = activeDrainCollectors.removeValue(forKey: collectorId) ?? AppActorQueueDrainSummary()
        summary.remainingPendingCount = pendingCount()
        return summary
    }

    /// Cancels the in-flight drain loop, waits for it to finish, and clears
    /// pending continuations. Deterministic shutdown — when this returns,
    /// no drain work is in progress.
    func stop() async {
        isStopped = true          // Prevent re-entrant kick() during await

        // Close the stream — listener loop exits naturally after current drainOnce() finishes
        streamContinuation?.finish()
        streamContinuation = nil

        // Cancel and await the listener (waits for in-progress drainOnce to complete)
        listenerTask?.cancel()
        _ = await listenerTask?.value
        listenerTask = nil

        // Cancel any non-listener in-flight receipt tasks (never self-await if invoked from a handler,
        // and don't block stop() on uncooperative drainAll callers waiting for reset()/stop() to return).
        let currentEntryId = Self.currentInFlightEntryId
        let activeEntries = inFlightTasks.values.filter { $0.id != currentEntryId }
        for entry in activeEntries {
            entry.task.cancel()
        }
        inFlightTasks.removeAll()
        inFlightUserIds.removeAll()
        inFlight.removeAll()

        // Cancel and await retry timer
        retryTask?.cancel()
        _ = await retryTask?.value
        retryTask = nil

        // Cancel all timeout tasks.
        for (_, task) in timeoutTasks {
            task.cancel()
        }
        timeoutTasks.removeAll()

        // Resume any pending purchase continuations so callers don't hang
        for (key, continuation) in pendingResults {
            continuation.resume(returning: .queued)
            Log.receipts.debug("[key=\(key)] Processor stopped — continuation resumed with .queued")
        }
        pendingResults.removeAll()
        inFlightCommitKeys.removeAll()
        for (key, waiters) in postCommitWaiters {
            for waiter in waiters {
                waiter.resume(returning: .queued)
                Log.receipts.debug("[key=\(key)] Processor stopped — post-commit waiter resumed with .queued")
            }
        }
        postCommitWaiters.removeAll()
        completedResults.removeAll()
    }

    /// Checks for pending items after a drain pass and schedules the next wake-up.
    /// Called from the listener loop — not from drainOnce() — to keep drainOnce() pure.
    private func scheduleNextDrainIfNeeded() {
        guard !isStopped else { return }
        // Not the items claimReady leaves (hasPostableAppUserId): they would wake the drain at once, forever.
        let pending = store.snapshot().filter { $0.phase == .needsPost && $0.hasPostableAppUserId }
        if var earliest = pending.compactMap(\.nextRetryAt).min() {
            // Respect the global rate-limit cooldown to avoid a spin loop:
            // items may have nextRetryAt in the past while the cooldown is still active.
            if let cooldown = rateLimitCooldownUntil, cooldown > earliest {
                earliest = cooldown
            }
            if earliest <= clock() {
                streamContinuation?.yield()
            } else {
                scheduleRetry(at: earliest)
            }
        }
    }

    /// Schedules a retry timer that yields to the stream when the deadline arrives.
    private func scheduleRetry(at deadline: Date) {
        retryTask?.cancel()
        // Re-evaluate long server deadlines periodically without overflowing nanoseconds.
        let delay = min(86_400, max(deadline.timeIntervalSince(clock()), 0.5))
        retryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch { return }
            await self?.kick()
        }
    }

    // MARK: - Observability

    /// Number of pending (not dead-lettered) items, including keys actively in-flight.
    func pendingCount() -> Int {
        if inFlight.isEmpty {
            return store.pendingCount()
        }
        let pendingStoreKeys = Set(
            store.snapshot()
                .filter { $0.phase == .needsPost || $0.phase == .posting }
                .map(\.key)
        )
        return pendingStoreKeys.union(inFlight).count
    }

    /// Returns pending or in-flight non-revoked entitlement receipts for `appUserId`,
    /// separating confirmed non-consumables from legacy items with unknown `isConsumable`.
    func pendingEntitlementReceipts(for appUserId: String) -> AppActorPendingEntitlementReceipts {
        var confirmed = Set<String>()
        var legacyUnknown = Set<String>()
        for item in store.snapshot() {
            guard item.appUserId == appUserId,
                  (item.phase == .needsPost || item.phase == .posting
                      || (inFlight.contains(item.key) && item.phase != .deadLettered && item.phase != .needsFinish)),
                  !Self.isRevokedItem(item) else {
                continue
            }
            switch item.isConsumable {
            case false:
                confirmed.insert(item.productId)
            case nil:
                legacyUnknown.insert(item.productId)
            case true:
                break
            }
        }
        return AppActorPendingEntitlementReceipts(
            confirmedNonConsumableProductIds: confirmed,
            legacyUnknownConsumableProductIds: legacyUnknown
        )
    }

    /// Number of dead-lettered items.
    func deadLetteredCount() -> Int {
        store.deadLetteredCount()
    }

    /// Returns a snapshot of all items for diagnostic purposes.
    func snapshot() -> [AppActorReceiptEventSummary] {
        store.snapshot().map { item in
            AppActorReceiptEventSummary(
                id: item.key,
                productId: item.productId,
                status: item.phase.rawValue,
                attemptCount: item.attemptCount,
                nextAttemptAt: item.nextRetryAt,
                lastError: item.lastError
            )
        }
    }

    /// Returns and clears dead-letter records purged from local retention.
    func consumePurgedDeadLetters() -> [AppActorPurgedDeadLetterSummary] {
        store.consumePurgedDeadLetters()
    }

    /// Resets retry backoff on queued `.needsPost` items so explicit restore drains them immediately.
    func makeItemsImmediatelyClaimable(transactionIds: Set<String>) {
        guard !transactionIds.isEmpty, !isStopped else { return }
        let now = clock()
        for var item in store.snapshot()
        where transactionIds.contains(item.transactionId)
            && item.phase == .needsPost
            && item.nextRetryAt > now {
            item.nextRetryAt = now
            store.update(item)
        }
    }

    /// Returns whether any item in `transactionIds` remains pending, in-flight,
    /// or unposted in the ledger for `appUserId` after a drain pass.
    func hasUnsettledItems(transactionIds: Set<String>, appUserId: String) -> Bool {
        guard !transactionIds.isEmpty else { return false }
        return store.snapshot().contains { item in
            guard transactionIds.contains(item.transactionId),
                  item.appUserId == appUserId else {
                return false
            }
            if item.phase == .needsPost || item.phase == .posting || inFlight.contains(item.key) {
                return true
            }
            return !store.isPosted(key: item.ledgerKey) && !store.isPosted(key: item.key)
        }
    }

    /// Returns transaction IDs of queued unposted, non-dead-lettered items carrying `screenContext`
    /// so bulk restore excludes them and preserves their attributed `/receipt` POST.
    func attributedUnpostedTransactionIds() -> Set<String> {
        var ids = Set<String>()
        for item in store.snapshot()
        where item.phase != .deadLettered
            && item.phase != .needsFinish
            && item.hasScreenContext
            && !store.isPosted(key: item.ledgerKey)
            && !store.isPosted(key: item.key) {
            ids.insert(item.transactionId)
        }
        return ids
    }

    /// Marks keys as posted in the ledger and removes any matching queued items.
    /// Used by bulk restore to close the dedup gap after finishing transactions directly.
    /// Preserves unposted queued items carrying `screenContext` so their attributed `/receipt` POST survives.
    func markPostedAndReconcile(keys: [String]) {
        guard !isStopped else { return }
        let keysToReconcile = Set(keys)
        let existingItems = store.snapshot()
        var preservedAttributedKeys = Set<String>()
        for item in existingItems
        where (keysToReconcile.contains(item.ledgerKey) || keysToReconcile.contains(item.key))
            && item.phase != .deadLettered
            && item.phase != .needsFinish
            && item.hasScreenContext {
            preservedAttributedKeys.insert(item.key)
            preservedAttributedKeys.insert(item.ledgerKey)
        }
        for key in keys where !preservedAttributedKeys.contains(key) {
            store.markPosted(key: key)
        }
        for item in existingItems
        where (keysToReconcile.contains(item.ledgerKey) || keysToReconcile.contains(item.key))
            && item.phase != .deadLettered
            && !preservedAttributedKeys.contains(item.key) {
            store.remove(key: item.key)
        }
    }

    /// Clears posted-ledger entries scoped to `appUserId` (used on identity switches).
    func clearPostedLedger(forAppUserId appUserId: String? = nil) {
        store.clearPostedLedger(forAppUserId: appUserId)
    }

    /// Sets the pipeline event handler.
    func setPipelineEventHandler(_ handler: (@Sendable (AppActorReceiptPipelineEventDetail) -> Void)?) {
        self.onPipelineEvent = handler
    }

    /// Sets the handler called when a receipt POST returns updated customer info.
    func setCustomerInfoUpdateHandler(_ handler: (@Sendable (AppActorCustomerInfo, AppActorReceiptCustomerUpdateContext) async -> Void)?) {
        self.onCustomerInfoUpdated = handler
    }

    var hasCustomerInfoUpdateHandler: Bool {
        onCustomerInfoUpdated != nil
    }

    /// Sets the handler called when the server answers a receipt with `REVOKED_TRANSACTION`.
    func setRevokedTransactionHandler(_ handler: (@Sendable () -> Void)?) {
        self.onRevokedTransaction = handler
    }

    /// Returns and clears the most recent terminal result for a receipt key.
    ///
    /// Internal so tests can validate the watcher/purchase reconciliation path.
    func consumeCompletedResult(for key: String) -> AppActorReceiptPostResult? {
        purgeExpiredCompletedResults()
        return completedResults.removeValue(forKey: key)?.result
    }

    func resolveAlreadyPostedResult(for key: String) async -> AppActorReceiptPostResult {
        if !isStopped && inFlightCommitKeys.contains(key) {
            return await withCheckedContinuation { continuation in
                postCommitWaiters[key, default: []].append(continuation)
            }
        }
        return consumeCompletedResult(for: key) ?? .alreadyPosted
    }

}
