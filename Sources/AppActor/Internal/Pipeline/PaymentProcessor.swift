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

/// Single-actor payment pipeline: the ONLY code path allowed to POST receipts,
/// finish transactions, or retry.
///
/// ## Architecture
///
/// All receipt processing flows through this actor:
/// - `enqueueAndAwait()` — purchase flow (awaits server result via continuation)
/// - `enqueue()` — background flows (Transaction.updates, restore, sweep)
/// - `kick()` — triggers the drain loop
///
/// ## 3-Layer Dedup
///
/// | Layer | Where | Mechanism |
/// |-------|-------|-----------|
/// | A — Disk | `store.upsert()` | Key-based merge |
/// | B — Runtime | `inFlight` set | Skip already-POSTing keys |
/// | C — Server | `idempotency_key` | Backend unique constraint |
///
/// ## Claim/Lock Protocol
///
/// 1. `claimReady()` → phase=.posting + claimedAt persisted to disk
/// 2. POST to backend
/// 3. On response: transition phase + persist
/// 4. Crash recovery: claims read back from disk load as `.needsPost`; in-process claims older than 2 min are reclaimed
actor AppActorPaymentProcessor {

    private let store: AppActorPaymentQueueStoreProtocol
    private let client: AppActorPaymentClientProtocol
    private let beforeReceipt: @Sendable (String) async -> Void

    /// Wake-up stream continuation. yield() = "check the queue".
    /// bufferingNewest(1) = natural coalescing (10 yields during drain → 1 pending signal).
    private var streamContinuation: AsyncStream<Void>.Continuation?

    /// Long-lived listener task — calls drainOnce() on each stream signal.
    private var listenerTask: Task<Void, Never>?

    /// Retry timer task. Yields to the stream when the deadline arrives.
    private var retryTask: Task<Void, Never>?

    /// Set to `true` by `stop()` to prevent re-entrant `kick()` from
    /// starting a new drain while `stop()` is awaiting the old one.
    private var isStopped = false

    /// Layer B dedup: keys currently being POSTed.
    private var inFlight: Set<String> = []

    /// Active tasks for in-flight receipt items so `drainAllWithSummary()` can await
    /// work already started by concurrent `kick()` / `listenerTask` drains.
    private struct InFlightTaskEntry {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var inFlightTasks: [String: InFlightTaskEntry] = [:]
    /// Active in-flight item user IDs keyed by receipt key, used to detect overlapping same-user POSTs.
    private var inFlightUserIds: [String: String] = [:]

    /// Identifies the current in-flight task entry so `stop()` never self-awaits.
    @TaskLocal private static var currentInFlightEntryId: UUID?

    /// Per-drain outcome collectors keyed by drain call ID so concurrent drains do not steal outcomes.
    private var activeDrainCollectors: [UUID: AppActorQueueDrainSummary] = [:]

    private struct ReceiptProcessingOutcome: Sendable {
        let userId: String?
        let succeeded: Bool
        let hadCompleteVerifiedCustomer: Bool
        let hadFailureOrRetry: Bool
        let hadRevocation: Bool
    }

    /// Live transaction references for finish gating.
    private var transactionMap: [String: Transaction] = [:]

    /// Purchase flow continuations awaiting server result.
    private var pendingResults: [String: CheckedContinuation<AppActorReceiptPostResult, Never>] = [:]

    /// Timeout tasks for purchase flow — cancelled on normal completion (F5 fix).
    private var timeoutTasks: [String: Task<Void, Never>] = [:]

    /// Recently completed terminal POST results keyed by receipt key.
    ///
    /// This bridges the race where `Transaction.updates` posts a receipt before
    /// the foreground purchase flow reaches `enqueueAndAwait`.
    private var completedResults: [String: CompletedReceiptResult] = [:]

    /// Receipt keys whose server POST finished while `markPostedFinishAndRemove` or
    /// `onCustomerInfoUpdated` is still committing state.
    private var inFlightCommitKeys: Set<String> = []

    /// Callers waiting in `enqueueAndAwait` for an in-flight `onCustomerInfoUpdated` commit.
    private var postCommitWaiters: [String: [CheckedContinuation<AppActorReceiptPostResult, Never>]] = [:]

    /// Maximum concurrent POSTs in the drain loop.
    private var maxConcurrentPosts = 3

    /// Retain terminal results briefly so foreground purchase flows can recover
    /// them after a watcher-led POST wins the race.
    private static let completedResultRetention: TimeInterval = 60

    /// Rate limit cooldown: skip POSTs until this time.
    private var rateLimitCooldownUntil: Date?

    /// Callback for pipeline events with product and user context.
    var onPipelineEvent: (@Sendable (AppActorReceiptPipelineEventDetail) -> Void)?

    /// Callback for customer info updates from successful receipt POSTs.
    /// Fired when the server returns customer info in a receipt response.
    /// Includes receipt context so the caller can verify identity and deferred-purchase state.
    private var onCustomerInfoUpdated: (@Sendable (AppActorCustomerInfo, AppActorReceiptCustomerUpdateContext) async -> Void)?

    /// Callback for a `REVOKED_TRANSACTION` answer: the server has processed a refund or revoke,
    /// and that answer carries no customer info, so the owner fetches it.
    private var onRevokedTransaction: (@Sendable () -> Void)?

    private struct CompletedReceiptResult {
        let result: AppActorReceiptPostResult
        let recordedAt: Date
    }

    private static func isRateLimitCode(_ code: String?) -> Bool {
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

    private let clock: @Sendable () -> Date
    private let jitter: @Sendable () -> Double

    init(store: AppActorPaymentQueueStoreProtocol, client: AppActorPaymentClientProtocol,
         beforeReceipt: @escaping @Sendable (String) async -> Void = { _ in },
         clock: @escaping @Sendable () -> Date = { Date() },
         jitter: @escaping @Sendable () -> Double = { Double.random(in: -0.25...0.25) }) {
        self.beforeReceipt = beforeReceipt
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

    /// Enqueues a payment queue item (fire-and-forget). Used by background callers
    /// (Transaction.updates, restore, sweep).
    ///
    /// Skips enqueue if the item is already posted (duplicate prevention, see `isAlreadyPosted`).
    /// Finishes the transaction directly when skipping to prevent it from reappearing
    /// in `Transaction.unfinished` on subsequent boots.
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

    /// Enqueues a payment queue item and awaits the server result. Used by the
    /// purchase flow to return a synchronous result to the caller.
    ///
    /// If the server doesn't respond within `purchaseAwaitTimeout` (35 s), returns
    /// `.queued` so `purchase()` never blocks indefinitely. The queue item stays
    /// and will be retried on the next drain cycle.
    ///
    /// Also checks the posted ledger — the same transaction may have been enqueued
    /// and posted by `Transaction.updates` before the purchase flow runs.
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
            // F1 fix: resume any existing continuation for this key to prevent leak
            if let existing = pendingResults.removeValue(forKey: key) {
                existing.resume(returning: .queued)
                Log.receipts.debug("[key=\(key)] Overwriting pending continuation")
            }
            pendingResults[key] = continuation
            kick()

            // Hard timeout: guarantee purchase() never blocks longer than 35s
            // F5 fix: store the timeout task so it can be cancelled on normal completion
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

    /// Moves receipts an older SDK queued under an app user ID the server rejects, and never
    /// got to post, to `appUserId`. Posted under that ID they would be refused and finished,
    /// the purchase never recorded, so the drain leaves them until this runs: at launch, and
    /// again on foreground, since a launch before the first unlock can't read the queue.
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

        // Cancel all timeout tasks (F5 fix)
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

    /// Marks keys as posted in the ledger and removes any matching queued items.
    /// Used by bulk restore to close the dedup gap after finishing transactions directly.
    func markPostedAndReconcile(keys: [String]) {
        guard !isStopped else { return }
        let keysToReconcile = Set(keys)
        let existingItems = store.snapshot()
        for key in keys {
            store.markPosted(key: key)
        }
        for item in existingItems
        where (keysToReconcile.contains(item.ledgerKey) || keysToReconcile.contains(item.key))
            && item.phase != .deadLettered {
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

    // MARK: - Drain Loop

    /// Single drain pass. Returns `true` if any work was done.
    ///
    /// 1. Hydrate persisted rate-limit cooldown (first drain only)
    /// 2. Handle `.needsFinish` items (finish tx + remove)
    /// 3. Check rate-limit cooldown — exit entirely if still active
    /// 4. Claim ready items (`.needsPost` due + stale `.posting`)
    /// 5. POST in parallel via task group
    /// 6. Loop while there's work
    @discardableResult
    private func drainOnce() async -> Bool {
        guard !isStopped else { return false }
        // Purge expired posted ledger entries on every drain (90 days retention)
        store.purgeExpiredLedgerEntries(olderThan: 90 * 24 * 60 * 60)
        let purgedDeadLetters = store.purgeExpiredDeadLetters()
        if purgedDeadLetters > 0 {
            Log.receipts.info("Purged \(purgedDeadLetters) expired dead-lettered item(s)")
        }

        // Hydrate persisted cooldown on first drain (survives app restart)
        if rateLimitCooldownUntil == nil, let persisted = store.getRateLimitCooldown() {
            if persisted > clock() {
                rateLimitCooldownUntil = persisted
                Log.receipts.debug("Restored rate-limit cooldown until \(persisted)")
            } else {
                // Expired — clear from disk
                store.setRateLimitCooldown(nil)
            }
        }

        var hasWork = true
        var didWork = false

        while hasWork && !isStopped && !Task.isCancelled {
            hasWork = false
            let now = clock()

            // Step 1: Handle items that need finishing (from previous POST results or crash recovery)
            // Also remove stale items that are already in the posted ledger (crash recovery edge case)
            let allItems = store.snapshot()
            let finishItems = allItems.filter { $0.phase == .needsFinish }
            for item in finishItems {
                hasWork = true
                didWork = true
                await finishAndRemove(item)
                guard !isStopped else { return didWork }
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: Self.isRevokedItem(item)
                ))
            }
            // Remove stale items that are in the posted ledger but not yet removed (crash recovery edge case).
            // Excludes .deadLettered items — those are intentionally kept in the store for diagnostics
            // even though they are also written to the posted ledger (to prevent re-enqueue on StoreKit re-delivery).
            let stalePosted = allItems.filter {
                $0.phase != .needsFinish && $0.phase != .deadLettered && isAlreadyPosted($0)
            }
            for item in stalePosted {
                hasWork = true
                didWork = true
                await finishAndRemove(item)
                guard !isStopped else { return didWork }
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: Self.isRevokedItem(item)
                ))
                Log.receipts.debug("[key=\(item.key)] Removed stale item — already in posted ledger")
            }

            // Step 2: Check rate-limit cooldown BEFORE claiming — no disk writes wasted
            if let cooldown = rateLimitCooldownUntil {
                if now < cooldown {
                    Log.receipts.debug("Rate-limit cooldown active, skipping POST cycle")
                    break
                } else {
                    // Cooldown expired — clear
                    rateLimitCooldownUntil = nil
                    store.setRateLimitCooldown(nil)
                }
            }

            // Step 3: Claim ready items — claimReady sets phase=.posting and persists
            guard !isStopped else { return false }
            let claimed = store.claimReady(limit: maxConcurrentPosts, now: now)

            if !claimed.isEmpty {
                // Filter out items already in-flight (Layer B dedup)
                let newWork = claimed.filter { !inFlight.contains($0.key) }

                if !newWork.isEmpty {
                    hasWork = true
                    didWork = true

                    // Track in-flight keys and tasks before awaiting any of them
                    var spawned: [Task<Void, Never>] = []
                    spawned.reserveCapacity(newWork.count)
                    for item in newWork {
                        if inFlightUserIds.values.contains(item.appUserId) {
                            markOverlappingSameUserPosts()
                        }
                        let entryId = UUID()
                        inFlight.insert(item.key)
                        inFlightUserIds[item.key] = item.appUserId
                        let task = Task<Void, Never> { [weak self] in
                            await Self.$currentInFlightEntryId.withValue(entryId) {
                                _ = await self?.processItem(item, entryId: entryId)
                            }
                        }
                        inFlightTasks[item.key] = InFlightTaskEntry(id: entryId, task: task)
                        spawned.append(task)
                    }

                    await withTaskCancellationHandler {
                        for task in spawned {
                            await task.value
                        }
                    } onCancel: {
                        for task in spawned {
                            task.cancel()
                        }
                    }
                }
            }
        }

        return didWork
    }

    // MARK: - Item Processing

    /// POSTs a single item to the server and handles the response.
    private func processItem(_ item: AppActorPaymentQueueItem, entryId: UUID) async {
        defer {
            inFlight.remove(item.key)
            if inFlightTasks[item.key]?.id == entryId {
                inFlightTasks.removeValue(forKey: item.key)
                inFlightUserIds.removeValue(forKey: item.key)
            }
        }
        guard !isStopped else { return }
        await beforeReceipt(item.appUserId)
        guard !isStopped else { return }
        let request = Self.makeRequest(from: item)
        let isRevoked = Self.isRevokedItem(item)

        do {
            let response = try await client.postReceipt(request)
            guard !isStopped else { return }
            let outcome = await handleResponse(item: item, response: response)
            recordDrainOutcome(outcome)
        } catch where isStopped {
            return
        } catch let paymentError as AppActorError where paymentError.kind == .decoding {
            // HTTP 200 decoding error: keep unfinished and retryable instead of dead-lettering
            // or calling transaction.finish() so paid purchases are never silently lost.
            let delay = Self.unverifiedResponseBackoffDelay(attempt: item.attemptCount + 1)
            Log.receipts.warn("[key=\(item.key)] Decode mismatch (attempt \(item.attemptCount + 1)) — keeping unfinished for retry: \(paymentError.localizedDescription)")
            scheduleRetry(
                item: item,
                backoff: delay,
                errorDescription: "decode_mismatch: \(paymentError.localizedDescription)",
                errorCode: "DECODE_MISMATCH"
            )
            recordDrainOutcome(ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: false,
                hadCompleteVerifiedCustomer: false,
                hadFailureOrRetry: true,
                hadRevocation: isRevoked
            ))
        } catch {
            if let appError = error as? AppActorError, appError.isRetryableReceiptClientError {
                let delay = nextDelay(attempt: item.attemptCount + 1, serverRetryAfter: appError.retryAfterSeconds)
                Log.receipts.warn("[key=\(item.key)] Deferred client error treated as retryable: \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: appError.code)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            } else if let appError = error as? AppActorError, appError.isPermanentClientError {
                // Only verified payload rejections (400, non-merge 409, 413, 422) dead-letter permanently.
                // Consumable purchases NEVER call finishTransaction or markPosted on HTTP 4xx failures so
                // paid consumable tokens are never destroyed without explicit backend fulfillment.
                var updated = item
                updated.attemptCount += 1
                updated.claimedAt = nil
                let isConsumable = item.isConsumable == true
                let rejectionErrorCode = appError.code ?? "HTTP_\(appError.httpStatus ?? 0)"
                let rejectionResult = AppActorReceiptPostResult.permanentlyRejected(
                    errorCode: rejectionErrorCode,
                    message: error.localizedDescription,
                    requestId: appError.requestId
                )
                rememberCompletedResult(key: item.key, result: rejectionResult)
                if !isConsumable {
                    store.markPosted(key: item.ledgerKey)
                }
                updated.phase = .deadLettered
                updated.lastError = "permanent_client_error: \(error.localizedDescription)"
                store.update(updated)
                if !isConsumable {
                    await finishTransaction(updated)
                }

                Log.receipts.warn("[key=\(item.key)] Permanent client error (HTTP \(appError.httpStatus ?? 0)) — dead-lettered (consumable=\(isConsumable))")
                emitEvent(.permanentlyRejected(
                    transactionId: item.transactionId,
                    errorCode: rejectionErrorCode
                ), item: item)
                emitEvent(.deadLettered(
                    transactionId: item.transactionId,
                    attemptCount: updated.attemptCount,
                    lastErrorCode: rejectionErrorCode
                ), item: item)
                resumeContinuation(key: item.key, result: rejectionResult)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked || rejectionErrorCode == "REVOKED_TRANSACTION"
                ))
            } else if let appError = error as? AppActorError, appError.isSignatureError {
                let delay = Self.unverifiedResponseBackoffDelay(attempt: item.attemptCount + 1)
                Log.receipts.warn("[key=\(item.key)] Signature/clock verification failed (queued for retry): \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: appError.code)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            } else if let appError = error as? AppActorError, appError.isTransient {
                let effectiveErrorCode = appError.code ?? (appError.httpStatus == 429 ? "RATE_LIMIT_EXCEEDED" : nil)
                let delay = nextDelay(attempt: item.attemptCount + 1, serverRetryAfter: appError.retryAfterSeconds)
                if Self.isRateLimitCode(effectiveErrorCode) {
                    let cooldownDate = clock().addingTimeInterval(delay)
                    rateLimitCooldownUntil = cooldownDate
                    store.setRateLimitCooldown(cooldownDate)
                    Log.receipts.debug("[key=\(item.key)] Rate-limit cooldown set until \(cooldownDate)")
                }
                Log.receipts.warn("[key=\(item.key)] Transient receipt POST failure (queued for retry): \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: effectiveErrorCode)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            } else {
                let delay = error is CancellationError
                    ? Self.backoffDelay(attempt: item.attemptCount + 1)
                    : Self.unverifiedResponseBackoffDelay(attempt: item.attemptCount + 1)
                Log.receipts.warn("[key=\(item.key)] Receipt POST failed (queued for retry): \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: (error as? AppActorError)?.code)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            }
        }
    }

    /// Handles the server response for a POSTed item.
    private func handleResponse(item: AppActorPaymentQueueItem, response: AppActorReceiptPostResponse) async -> ReceiptProcessingOutcome {
        let isRevokedItem = Self.isRevokedItem(item)
        switch response.status {
        case "ok":
            if item.isConsumable == true {
                guard response.finishTransaction == true, response.customer != nil else {
                    let delay = nextDelay(
                        attempt: item.attemptCount + 1,
                        serverRetryAfter: response.retryAfterSeconds
                    )
                    Log.receipts.warn("[key=\(item.key)] Consumable OK response missing explicit finishTransaction=true or customer confirmation — leaving unfinished")
                    scheduleRetry(
                        item: item,
                        backoff: delay,
                        errorDescription: "consumable_confirmation_missing",
                        errorCode: "CONSUMABLE_UNCONFIRMED"
                    )
                    return ReceiptProcessingOutcome(
                        userId: item.appUserId,
                        succeeded: false,
                        hadCompleteVerifiedCustomer: false,
                        hadFailureOrRetry: true,
                        hadRevocation: isRevokedItem
                    )
                }
            }

            let verification = AppActorVerificationResult.from(signatureVerified: response.signatureVerified)
            let customerInfo = response.customer.map {
                AppActorCustomerInfo(dto: $0, appUserId: item.appUserId, requestDate: response.requestDate,
                                     requestId: response.requestId).withVerification(verification)
            }
            var commitKeyRegistered = false
            defer {
                if commitKeyRegistered {
                    inFlightCommitKeys.remove(item.key)
                    if let remainingWaiters = postCommitWaiters.removeValue(forKey: item.key) {
                        for waiter in remainingWaiters {
                            waiter.resume(returning: .alreadyPosted)
                        }
                    }
                }
            }
            if customerInfo != nil {
                inFlightCommitKeys.insert(item.key)
                commitKeyRegistered = true
            }
            let shouldFinish = response.finishTransaction ?? true
            if shouldFinish {
                await markPostedFinishAndRemove(item)
            } else {
                store.markPosted(key: item.ledgerKey)
                transactionMap.removeValue(forKey: item.key)
                store.remove(key: item.key)
            }

            Log.receipts.info("[key=\(item.key)] Transaction \(item.transactionId) posted ok (request_id: \(response.requestId ?? "none"), finish: \(response.finishTransaction ?? true))")
            emitEvent(.postedOk(transactionId: item.transactionId), item: item)
            if let customerInfo {
                await onCustomerInfoUpdated?(customerInfo, AppActorReceiptCustomerUpdateContext(item: item))
                inFlightCommitKeys.remove(item.key)
                commitKeyRegistered = false
                let waiters = postCommitWaiters.removeValue(forKey: item.key) ?? []
                for waiter in waiters {
                    waiter.resume(returning: .success(customerInfo))
                }
                if waiters.isEmpty && !isStopped {
                    rememberCompletedResult(key: item.key, result: .success(customerInfo))
                }
            } else if !isStopped {
                rememberCompletedResult(key: item.key, result: .success(nil))
            }
            resumeContinuation(key: item.key, result: .success(customerInfo))
            return ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: true,
                hadCompleteVerifiedCustomer: response.customer != nil && response.signatureVerified,
                hadFailureOrRetry: false,
                hadRevocation: isRevokedItem
            )

        case "permanent_error":
            let errorCode = response.error?.code
            let shouldFinish = response.finishTransaction ?? true
            let rejectionResult = AppActorReceiptPostResult.permanentlyRejected(
                errorCode: errorCode,
                message: response.error?.message,
                requestId: response.requestId
            )

            if shouldFinish {
                rememberCompletedResult(key: item.key, result: rejectionResult)
                await markPostedFinishAndRemove(item)
            } else {
                // When finishTransaction=false (consumable protection): do NOT mark as posted
                // and do NOT finish the StoreKit transaction. The transaction stays in
                // Transaction.unfinished so sweepUnfinished can re-enqueue it on next launch,
                // giving the server another chance to process it.
                transactionMap.removeValue(forKey: item.key)
                store.remove(key: item.key)
            }

            Log.receipts.warn("Receipt rejected by server (code: \(errorCode ?? "unknown"), finish: \(shouldFinish))")
            emitEvent(.permanentlyRejected(transactionId: item.transactionId, errorCode: errorCode), item: item)
            resumeContinuation(key: item.key, result: rejectionResult)
            let isRevoked = errorCode == "REVOKED_TRANSACTION" || isRevokedItem
            if errorCode == "REVOKED_TRANSACTION" {
                onRevokedTransaction?()
            }
            return ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: false,
                hadCompleteVerifiedCustomer: false,
                hadFailureOrRetry: true,
                hadRevocation: isRevoked
            )

        default:
            let errorCode = response.error?.code
            let backoff = nextDelay(
                attempt: item.attemptCount + 1,
                serverRetryAfter: response.retryAfterSeconds
            )
            if Self.isRateLimitCode(errorCode) {
                let cooldownDate = clock().addingTimeInterval(backoff)
                rateLimitCooldownUntil = cooldownDate
                store.setRateLimitCooldown(cooldownDate)
                Log.receipts.debug("[key=\(item.key)] Rate-limit cooldown set until \(cooldownDate)")
            }
            let reason = response.status == "retryable_error"
                ? "retryable_error\(errorCode.map { ": \($0)" } ?? "")"
                : "unknown status: \(response.status)"
            Log.receipts.debug("[key=\(item.key)] Retry scheduled (attempt \(item.attemptCount + 1), code: \(errorCode ?? "none"))")
            scheduleRetry(item: item, backoff: backoff, errorDescription: reason, errorCode: errorCode)
            return ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: false,
                hadCompleteVerifiedCustomer: false,
                hadFailureOrRetry: true,
                hadRevocation: isRevokedItem
            )
        }
    }

    private func scheduleRetry(
        item: AppActorPaymentQueueItem,
        backoff: TimeInterval,
        errorDescription: String,
        errorCode: String?
    ) {
        var updated = item
        updated.attemptCount += 1
        updated.claimedAt = nil
        updated.phase = .needsPost
        updated.nextRetryAt = clock().addingTimeInterval(backoff)
        updated.lastError = errorDescription
        store.update(updated)

        emitEvent(.retryScheduled(
            transactionId: item.transactionId,
            attempt: updated.attemptCount,
            nextAttemptAt: updated.nextRetryAt,
            errorCode: errorCode
        ), item: item)
        resumeContinuation(key: item.key, result: .queued)
    }

    // MARK: - Finish + Remove

    /// Finishes the StoreKit transaction without removing the item from the store.
    /// Used for dead-lettered items that need the transaction cleared from
    /// `Transaction.unfinished` but should remain in the store for diagnostics.
    ///
    /// Only uses `transactionMap` (fast-path). If the transaction isn't in the map,
    /// it's already been finished by `sweepUnfinished` or was lost to a crash.
    /// `sweepUnfinished` runs at boot and re-enqueues unfinished transactions,
    /// so the map will be populated for any transaction that needs finishing.
    private func finishTransaction(_ item: AppActorPaymentQueueItem) async {
        if let transaction = transactionMap.removeValue(forKey: item.key) {
            // A revoked transaction is finished only once the server has its revocation. StoreKit
            // can deliver the revocation while the purchase is being posted or waits to be
            // finished; unfinished, the next sweep posts it.
            guard transaction.revocationDate == nil || store.isPosted(key: item.revocationLedgerKey) else {
                Log.receipts.info("[key=\(item.key)] Revocation not posted yet — left unfinished for the next sweep")
                return
            }
            await transaction.finish()
            Log.receipts.debug("[key=\(item.key)] Transaction \(item.transactionId) finished")
        } else {
            Log.receipts.debug("[key=\(item.key)] Transaction \(item.transactionId) already finished")
        }
    }

    /// Finishes the StoreKit transaction and removes the item from the store.
    ///
    /// Uses `transactionMap` to find the live transaction reference.
    /// If not in the map, the transaction was already finished elsewhere
    /// (e.g. by `sweepUnfinished` at boot). Removes the item regardless.
    private func finishAndRemove(_ item: AppActorPaymentQueueItem) async {
        await finishTransaction(item)
        guard !isStopped else { return }
        store.remove(key: item.key)
    }

    /// Atomically marks an item as posted, transitions to `.needsFinish`, and finishes
    /// the StoreKit transaction — all with a single disk write for crash safety.
    private func markPostedFinishAndRemove(_ item: AppActorPaymentQueueItem) async {
        var updated = item
        updated.phase = .needsFinish
        updated.claimedAt = nil
        store.markPostedAndUpdate(key: item.ledgerKey, item: updated)
        await finishAndRemove(updated)
    }

    // MARK: - Continuation Management

    private func resumeContinuation(key: String, result: AppActorReceiptPostResult) {
        // F5 fix: cancel timeout task on normal completion
        timeoutTasks.removeValue(forKey: key)?.cancel()
        if let continuation = pendingResults.removeValue(forKey: key) {
            continuation.resume(returning: result)
        }
    }

    /// Resumes a pending purchase continuation with `.queued` on timeout.
    /// No-op if the continuation was already resumed by the drain loop (exactly-once guarantee).
    private func timeoutContinuation(key: String) {
        timeoutTasks.removeValue(forKey: key) // Clean up self-reference
        if let continuation = pendingResults.removeValue(forKey: key) {
            Log.receipts.debug("[key=\(key)] Purchase await timed out, returning .queued")
            continuation.resume(returning: .queued)
        }
    }

    private func rememberCompletedResult(key: String, result: AppActorReceiptPostResult) {
        purgeExpiredCompletedResults()
        completedResults[key] = CompletedReceiptResult(result: result, recordedAt: Date())
    }

    private func purgeExpiredCompletedResults(referenceDate: Date = Date()) {
        let cutoff = referenceDate.addingTimeInterval(-Self.completedResultRetention)
        completedResults = completedResults.filter { $0.value.recordedAt >= cutoff }
    }

    // MARK: - Static Helpers

    /// Builds a `PaymentQueueItem` from a verified StoreKit transaction.
    static func makePaymentQueueItem(
        from transaction: Transaction,
        jws: String,
        source: AppActorPaymentQueueItem.Source,
        appUserId: String,
        jwsPayload: [String: Any]? = nil,
        environment: AppActorTransactionEnvironment? = nil,
        signedAppTransactionInfo: String? = nil,
        offeringId: String? = nil,
        packageId: String? = nil,
        clientPurchaseContext: AppActorClientPurchaseContext? = nil,
        integrationInstallId: String? = nil
    ) -> AppActorPaymentQueueItem {
        let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
        let resolvedJWSPayload = jwsPayload ?? AppActorASATransactionSupport.decodeJWSPayload(jws)
        let resolvedEnvironment = (
            environment ?? AppActorASATransactionSupport.resolveEnvironment(
                for: transaction,
                jwsPayload: resolvedJWSPayload
            )
        ).rawValue

        var storefront: String? = nil
        if #available(iOS 17.0, macOS 14.0, *) {
            storefront = transaction.storefrontCountryCode
        }

        let now = Date()
        let transactionId = String(transaction.id)
        return AppActorPaymentQueueItem(
            key: AppActorPaymentQueueItem.makeKey(transactionId: transactionId),
            bundleId: bundleId,
            environment: resolvedEnvironment,
            transactionId: transactionId,
            jws: jws,
            signedAppTransactionInfo: signedAppTransactionInfo,
            appUserId: appUserId,
            productId: transaction.productID,
            isConsumable: transaction.productType == .consumable,
            originalTransactionId: String(transaction.originalID),
            storefront: storefront,
            offeringId: offeringId,
            packageId: packageId,
            clientPurchaseContext: clientPurchaseContext ?? AppActorClientPurchaseContext.forQueueSource(source, observedAt: now),
            integrationInstallId: AppActorIntegrationValidation.normalizeOptionalInstallId(integrationInstallId),
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: now,
            firstSeenAt: now,
            lastSeenAt: now,
            lastError: nil,
            sources: [source],
            sourceIntent: Self.sourceIntent(for: source),
            claimedAt: nil
        )
    }

    /// Builds a `AppActorReceiptPostRequest` from a `AppActorPaymentQueueItem`.
    static func makeRequest(from item: AppActorPaymentQueueItem) -> AppActorReceiptPostRequest {
        let context = item.attemptCount > 0
            ? item.clientPurchaseContext?.replacingDeliverySource(.queueRetry)
            : item.clientPurchaseContext
        return AppActorReceiptPostRequest(
            appUserId: item.appUserId,
            appId: item.bundleId,
            environment: item.environment,
            bundleId: item.bundleId,
            storefront: item.storefront,
            sourceIntent: AppActorPaymentQueueItem.resolvedSourceIntent(
                stored: item.sourceIntent,
                sources: item.sources
            ).rawValue,
            signedTransactionInfo: item.jws,
            signedAppTransactionInfo: item.signedAppTransactionInfo,
            transactionId: item.transactionId,
            productId: item.productId,
            idempotencyKey: item.key,
            originalTransactionId: item.originalTransactionId,
            offeringId: item.offeringId,
            packageId: item.packageId,
            placement: context?.hasPurchaseAttempt == true ? context?.placement : nil,
            clientPurchaseAttemptStartedAt: context?.clientPurchaseAttemptStartedAtString,
            clientObservedAt: context?.clientObservedAtString,
            clientDeliverySource: context?.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: context?.clientPurchaseAttemptId,
            sdkOriginated: context?.sdkOriginated,
            sdkVersion: context?.sdkVersion,
            integrationInstallId: item.integrationInstallId
        )
    }

    private static func sourceIntent(for source: AppActorPaymentQueueItem.Source) -> AppActorPaymentQueueItem.SourceIntent {
        switch source {
        case .restore:
            return .restore
        case .sweep:
            return .sync
        case .transactionUpdates:
            return .queue
        case .purchase:
            return .purchase
        }
    }

    private static func sourceIntent(for sources: Set<AppActorPaymentQueueItem.Source>) -> AppActorPaymentQueueItem.SourceIntent {
        AppActorPaymentQueueItem.inferredSourceIntent(from: sources)
    }

    /// Preserve checkout latency, then spread retries across devices.
    static func backoffDelay(attempt: Int, jitter: Double = 0) -> TimeInterval {
        switch attempt {
        case 0:  return 0       // Immediate
        case 1:  return 0.75    // 750ms
        case 2:  return 3
        default: return min(300, 3 * pow(2, Double(attempt) - 2)) * (1 + jitter)
        }
    }

    /// Backoff for a response that can't be verified or an unexpected error: 2^n s, capped at
    /// 10 minutes. Transient failures (offline, 5xx) keep ``backoffDelay(attempt:)``. The cap stays
    /// in minutes because the launch and foreground drains respect `nextRetryAt`: it bounds how
    /// long a queued purchase waits once the cause is fixed, on the device clock (a clock that was
    /// set ahead and put back also holds it back by the difference).
    static func unverifiedResponseBackoffDelay(attempt: Int) -> TimeInterval {
        min(pow(2, Double(attempt)), 10 * 60)
    }

    /// Computes retry delay, respecting server `retryAfterSeconds` if provided.
    /// Background queue retries should honor the server throttle contract even if
    /// the delay exceeds the interactive purchase await timeout.
    private func nextDelay(attempt: Int, serverRetryAfter: Double?) -> TimeInterval {
        Self.retryDelay(attempt: attempt, serverRetryAfter: serverRetryAfter, jitter: jitter())
    }

    static func retryDelay(attempt: Int, serverRetryAfter: Double?, jitter: Double = 0) -> TimeInterval {
        let backoff = backoffDelay(attempt: attempt, jitter: jitter)
        guard let serverDelay = serverRetryAfter,
              serverDelay.isFinite, serverDelay > 0 else {
            return backoff
        }
        return max(backoff, min(Date.distantFuture.timeIntervalSince1970, serverDelay * (1 + abs(jitter))))
    }

    /// Scans `Transaction.unfinished` to re-obtain a `Transaction` by ID.
    static func findUnfinishedTransaction(id: String) async -> Transaction? {
        for await result in Transaction.unfinished {
            if case .verified(let tx) = result, String(tx.id) == id {
                return tx
            }
        }
        return nil
    }

    // MARK: - Private

    private static func isRevokedItem(_ item: AppActorPaymentQueueItem) -> Bool {
        item.ledgerKey == item.revocationLedgerKey
    }

    private func markOverlappingSameUserPosts() {
        guard !activeDrainCollectors.isEmpty else { return }
        for id in activeDrainCollectors.keys {
            activeDrainCollectors[id]?.hadOverlappingSameUserPosts = true
        }
    }

    private func recordDrainOutcome(_ outcome: ReceiptProcessingOutcome) {
        guard !activeDrainCollectors.isEmpty else { return }
        for id in activeDrainCollectors.keys {
            guard var summary = activeDrainCollectors[id] else { continue }
            summary.processedCount += 1
            if outcome.succeeded {
                summary.succeededCount += 1
                if !outcome.hadCompleteVerifiedCustomer {
                    summary.allSucceededHadCompleteVerifiedCustomer = false
                }
            }
            if let userId = outcome.userId {
                summary.postedUserIds.insert(userId)
            }
            if outcome.hadFailureOrRetry {
                summary.hadFailuresOrRetries = true
            }
            if outcome.hadRevocation {
                summary.hadRevocations = true
            }
            activeDrainCollectors[id] = summary
        }
    }

    private func emitEvent(_ event: AppActorReceiptPipelineEvent, item: AppActorPaymentQueueItem) {
        if let handler = onPipelineEvent {
            handler(AppActorReceiptPipelineEventDetail(
                event: event, productId: item.productId, appUserId: item.appUserId
            ))
        }
    }
}
