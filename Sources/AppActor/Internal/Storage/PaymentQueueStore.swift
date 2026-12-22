import Foundation

// MARK: - Protocol

/// Persistence layer for payment queue items awaiting server validation.
///
/// **Not an actor** — owned exclusively by `PaymentProcessor` and called
/// synchronously within its isolation context.
protocol AppActorPaymentQueueStoreProtocol: AnyObject, Sendable {
    /// Inserts or updates an item by `key`. Merges sources, updates jws,
    /// preserves retry metadata on existing items.
    func upsert(_ item: AppActorPaymentQueueItem)

    /// Claims items ready for POSTing:
    /// - `.needsPost` items whose `nextRetryAt <= now` (claims read back from disk load as `.needsPost`)
    /// - Stale `.posting` items (claimedAt > 2 min ago)
    ///
    /// Never an item without a postable app user ID (see `hasPostableAppUserId`).
    /// `.needsFinish` items are handled separately by the drain loop.
    /// Sets `phase = .posting` and `claimedAt = now`, persists, then returns.
    func claimReady(limit: Int, now: Date) -> [AppActorPaymentQueueItem]

    /// Updates an existing item in the store.
    func update(_ item: AppActorPaymentQueueItem)

    /// Removes an item by its key.
    func remove(key: String)

    /// Removes all items.
    func clear()

    /// Number of items in `.needsPost` or `.posting` phase.
    func pendingCount() -> Int

    /// Number of items in `.deadLettered` phase.
    func deadLetteredCount() -> Int

    /// Returns all items for diagnostic purposes.
    func snapshot() -> [AppActorPaymentQueueItem]

    /// Returns the persisted rate-limit cooldown timestamp, or `nil` if none/expired.
    func getRateLimitCooldown() -> Date?

    /// Persists (or clears) the rate-limit cooldown timestamp.
    func setRateLimitCooldown(_ date: Date?)

    // MARK: - Posted Ledger (Duplicate POST Prevention)

    /// Returns `true` if the given key was already successfully posted.
    func isPosted(key: String) -> Bool

    /// Marks a key as successfully posted with the current timestamp.
    func markPosted(key: String)

    /// Removes posted-ledger entries for `appUserId` (and any legacy unscoped entries),
    /// or clears all entries when `appUserId` is `nil`.
    func clearPostedLedger(forAppUserId appUserId: String?)

    /// Removes ledger entries older than the given retention interval.
    func purgeExpiredLedgerEntries(olderThan retention: TimeInterval)

    /// Returns and clears dead-letter items purged during disk hydration.
    func consumePurgedDeadLetters() -> [AppActorPurgedDeadLetterSummary]

    /// Removes dead-lettered items older than 30 days. Returns the count of purged items.
    func purgeExpiredDeadLetters() -> Int

    /// Atomically marks `key` as posted AND updates `item` (stored under `item.key`) in a single
    /// disk write. Eliminates the crash window between separate `markPosted` and `update` calls.
    func markPostedAndUpdate(key: String, item: AppActorPaymentQueueItem)
}

// MARK: - File-Based Implementation

/// File-backed payment queue store with atomic JSON writes.
///
/// Uses `Library/Application Support/appactor/payment_queue.json`.
/// Maintains an in-memory cache; all mutations write through to disk atomically, except while
/// the file exists but can't be read yet (see `isFileUnreadable`).
/// Dead-lettered items older than 30 days are purged on first load.
///
/// Marked `@unchecked Sendable` because it is owned exclusively by the
/// `PaymentProcessor` actor and never accessed concurrently.
final class AppActorAtomicJSONQueueStore: AppActorPaymentQueueStoreProtocol, @unchecked Sendable {

    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// In-memory cache. Loaded lazily from disk on first access.
    private var items: [String: AppActorPaymentQueueItem]?

    /// Whether payment_queue.json exists but couldn't be read: before the first unlock after a
    /// reboot the file is class C. The queue then reads as empty, but nothing is cached or written
    /// over the file, upserts wait in `stagedUpserts`, and the next access reads it again.
    private var isFileUnreadable = false
    /// Upserts made while the file couldn't be read, merged in once it can.
    private var stagedUpserts: [AppActorPaymentQueueItem] = []

    /// In-memory cache for persisted rate-limit cooldown.
    private var cachedCooldown: Date?
    /// Whether `cachedCooldown` has been loaded from disk.
    private var cooldownLoaded: Bool = false

    /// Dead-lettered items older than this are purged on first load.
    static let deadLetterRetentionDays: TimeInterval = 30 * 24 * 60 * 60

    /// Dead-letter items purged during the last disk load, consumed by the pipeline.
    private var purgedDeadLetters: [AppActorPurgedDeadLetterSummary] = []

    /// Stale claim threshold: claims older than this are considered abandoned.
    static let staleClaimThreshold: TimeInterval = 2 * 60

    /// Creates a queue store.
    /// - Parameter directory: Override for testing. Defaults to `Library/Application Support/appactor/`.
    init(directory: URL? = nil) {
        let dir = directory ?? Self.defaultDirectory
        self.fileURL = dir.appendingPathComponent("payment_queue.json")

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        self.decoder = dec
        if FileManager.default.fileExists(atPath: fileURL.path) { excludeFromBackup() }
    }

    /// In-memory cache for the posted ledger. Keys → postedAt timestamps.
    private var postedLedger: [String: TimeInterval]?

    /// Posted ledger entries older than this are purged on first load.
    static let ledgerRetentionDays: TimeInterval = 90 * 24 * 60 * 60

    /// Maximum number of ledger entries to keep.
    static let maxLedgerEntries: Int = 5000

    /// On-disk envelope: items + metadata. Backward-compatible with legacy `[PaymentQueueItem]` format.
    private struct PersistedState: Codable {
        var items: [AppActorPaymentQueueItem]
        var rateLimitCooldownUntil: Date?
        /// Keys that were successfully posted, mapped to postedAt (secondsSince1970).
        var postedKeys: [String: TimeInterval]?
    }

    // MARK: - PaymentQueueStoreProtocol

    func upsert(_ item: AppActorPaymentQueueItem) {
        var map = loadFromDisk()
        guard !isFileUnreadable else {
            stagedUpserts.append(item)
            return
        }
        Self.merge(item, into: &map)
        save(map)
    }

    private static func merge(_ item: AppActorPaymentQueueItem, into map: inout [String: AppActorPaymentQueueItem]) {
        if var existing = map[item.key] {
            existing.mergeFrom(item)
            map[item.key] = existing
        } else {
            map[item.key] = item
        }
    }

    /// Caches and persists `map`, unless the file couldn't be read (see `isFileUnreadable`).
    private func save(_ map: [String: AppActorPaymentQueueItem]) {
        guard !isFileUnreadable else { return }
        items = map
        writeToDisk(map)
    }

    func claimReady(limit: Int, now: Date) -> [AppActorPaymentQueueItem] {
        var map = loadFromDisk()
        let staleThreshold = now.addingTimeInterval(-Self.staleClaimThreshold)

        var claimed: [AppActorPaymentQueueItem] = []

        for (key, item) in map {
            guard claimed.count < limit else { break }

            let shouldClaim: Bool
            switch item.phase {
            case .needsPost:
                shouldClaim = item.nextRetryAt <= now
            case .posting:
                // Stale claim — previous processor crashed or timed out
                shouldClaim = item.claimedAt.map { $0 < staleThreshold } ?? true
            case .needsFinish:
                // Handled separately by drain loop Step 1, not claimed for POSTing
                shouldClaim = false
            case .deadLettered:
                shouldClaim = false
            }

            if shouldClaim, item.hasPostableAppUserId {
                var updated = item
                updated.phase = .posting
                updated.claimedAt = now
                map[key] = updated
                claimed.append(updated)
            }
        }

        if !claimed.isEmpty {
            save(map)
        }

        return claimed
    }

    func update(_ item: AppActorPaymentQueueItem) {
        var map = loadFromDisk()
        map[item.key] = item
        save(map)
    }

    func remove(key: String) {
        var map = loadFromDisk()
        map.removeValue(forKey: key)
        save(map)
    }

    func clear() {
        isFileUnreadable = false
        stagedUpserts = []
        items = [:]
        cachedCooldown = nil
        cooldownLoaded = true
        postedLedger = [:]
        purgedDeadLetters = []
        writeToDisk([:])
    }

    func pendingCount() -> Int {
        let map = loadFromDisk()
        return map.values.filter {
            $0.phase == .needsPost || $0.phase == .posting
        }.count
    }

    func deadLetteredCount() -> Int {
        let map = loadFromDisk()
        return map.values.filter { $0.phase == .deadLettered }.count
    }

    func snapshot() -> [AppActorPaymentQueueItem] {
        Array(loadFromDisk().values)
    }

    func getRateLimitCooldown() -> Date? {
        if cooldownLoaded { return cachedCooldown }
        // Force load from disk to populate cachedCooldown
        _ = loadFromDisk()
        return cachedCooldown
    }

    func setRateLimitCooldown(_ date: Date?) {
        cachedCooldown = date
        cooldownLoaded = true
        let map = loadFromDisk()
        writeToDisk(map)
    }

    // MARK: - Posted Ledger

    func isPosted(key: String) -> Bool {
        let ledger = loadLedger()
        return ledger[key] != nil
    }

    func markPosted(key: String) {
        var ledger = loadLedger()
        // The ledger on disk wasn't read: kept in memory, this one would replace it.
        guard !isFileUnreadable else { return }
        ledger[key] = Date().timeIntervalSince1970
        enforceLedgerCap(&ledger)
        postedLedger = ledger
        let map = loadFromDisk()
        writeToDisk(map)
    }

    func markPostedAndUpdate(key: String, item: AppActorPaymentQueueItem) {
        // Atomically mark posted + update item phase in a single disk write.
        // This eliminates the crash window between separate markPosted and update calls.
        var ledger = loadLedger()
        guard !isFileUnreadable else { return }
        ledger[key] = Date().timeIntervalSince1970
        enforceLedgerCap(&ledger)
        postedLedger = ledger

        var map = loadFromDisk()
        map[item.key] = item
        save(map)
    }

    private func enforceLedgerCap(_ ledger: inout [String: TimeInterval]) {
        if ledger.count > Self.maxLedgerEntries {
            let cutoff = Date().timeIntervalSince1970 - Self.ledgerRetentionDays
            ledger = ledger.filter { $0.value > cutoff }
            if ledger.count > Self.maxLedgerEntries {
                let sorted = ledger.sorted { $0.value > $1.value }
                ledger = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maxLedgerEntries).map { ($0.key, $0.value) })
            }
        }
    }

    func purgeExpiredLedgerEntries(olderThan retention: TimeInterval) {
        var ledger = loadLedger()
        guard !isFileUnreadable else { return }
        let cutoff = Date().timeIntervalSince1970 - retention

        let originalCount = ledger.count
        // Remove entries older than retention
        ledger = ledger.filter { $0.value > cutoff }

        // If still over max, keep only the newest entries
        if ledger.count > Self.maxLedgerEntries {
            let sorted = ledger.sorted { $0.value > $1.value }
            ledger = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maxLedgerEntries).map { ($0.key, $0.value) })
        }

        guard ledger.count != originalCount else { return }
        postedLedger = ledger
        let map = loadFromDisk()
        writeToDisk(map)
    }

    func clearPostedLedger(forAppUserId appUserId: String?) {
        var ledger = loadLedger()
        guard !isFileUnreadable else { return }
        if let appUserId {
            let userPrefix = "\(appUserId):"
            ledger = ledger.filter { !$0.key.hasPrefix(userPrefix) && !$0.key.hasPrefix("apple:") }
        } else {
            ledger.removeAll()
        }
        postedLedger = ledger
        let map = loadFromDisk()
        writeToDisk(map)
    }

    func consumePurgedDeadLetters() -> [AppActorPurgedDeadLetterSummary] {
        _ = loadFromDisk()
        let purged = purgedDeadLetters
        purgedDeadLetters.removeAll()
        return purged
    }

    func purgeExpiredDeadLetters() -> Int {
        var map = loadFromDisk()
        let cutoff = Date().addingTimeInterval(-Self.deadLetterRetentionDays)
        let keysToPurge = map.compactMap { key, item in
            item.phase == .deadLettered && item.firstSeenAt < cutoff ? key : nil
        }
        let purgedCount = keysToPurge.count
        keysToPurge.forEach { key in
            map.removeValue(forKey: key)
        }
        if purgedCount > 0 {
            save(map)
        }
        return purgedCount
    }

    private func loadLedger() -> [String: TimeInterval] {
        if let cached = postedLedger { return cached }
        // Force disk load to populate postedLedger
        _ = loadFromDisk()
        return postedLedger ?? [:]
    }

    /// Read just the transaction keys, without opening, migrating or updating a different store.
    static func otherProjectKeys(root: URL, current: URL?) -> Set<String> {
        struct Item: Decodable { let key: String }
        struct Queue: Decodable { let items: [Item] }
        let projects = root.appendingPathComponent("projects", isDirectory: true)
        let others = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        var keys = Set<String>()
        let decoder = JSONDecoder()
        for directory in [root] + others where directory.standardizedFileURL.path != current?.standardizedFileURL.path {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("payment_queue.json")) else { continue }
            let items = (try? decoder.decode(Queue.self, from: data).items) ?? (try? decoder.decode([Item].self, from: data))
            if let items { keys.formUnion(items.map(\.key)) }
        }
        return keys
    }

    // MARK: - Disk I/O

    private func loadFromDisk() -> [String: AppActorPaymentQueueItem] {
        if let cached = items { return cached }

        var list: [AppActorPaymentQueueItem] = []
        var cooldown: Date?
        var ledger: [String: TimeInterval] = [:]
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let data = try? Data(contentsOf: fileURL) else {
                if !isFileUnreadable {
                    Log.storage.warn("Payment queue can't be read yet (device not unlocked since boot?); reading it again on next access")
                }
                isFileUnreadable = true
                return [:]
            }
            // Try new PersistedState format first, fall back to legacy [PaymentQueueItem]; a
            // corrupt file reads as empty.
            if let state = try? decoder.decode(PersistedState.self, from: data) {
                list = state.items
                cooldown = state.rateLimitCooldownUntil
                ledger = state.postedKeys ?? [:]
            } else if let legacyList = try? decoder.decode([AppActorPaymentQueueItem].self, from: data) {
                list = legacyList
            }
        }
        isFileUnreadable = false
        if !cooldownLoaded {
            cachedCooldown = cooldown
            cooldownLoaded = true
        }
        if postedLedger == nil {
            postedLedger = ledger
        }

        // Build map keyed by item.key
        var map: [String: AppActorPaymentQueueItem] = [:]
        for item in list {
            map[item.key] = item
        }

        // Purge dead-lettered items older than 30 days
        let cutoff = Date().addingTimeInterval(-Self.deadLetterRetentionDays)
        var purgedCount = 0
        map = map.filter { _, item in
            guard item.phase == .deadLettered && item.firstSeenAt < cutoff else { return true }
            purgedDeadLetters.append(AppActorPurgedDeadLetterSummary(
                transactionId: item.transactionId,
                productId: item.productId,
                attemptCount: item.attemptCount,
                lastError: item.lastError
            ))
            purgedCount += 1
            return false
        }
        if purgedCount > 0 {
            Log.storage.info("Purged \(purgedCount) dead-lettered payment queue item(s) older than 30 days")
            writeToDisk(map)
        }

        // A claim on disk was made by an earlier store, in practice an earlier process that died
        // mid-POST: nothing will finish that POST, so the receipt is due now rather than once
        // the claim goes stale, and the launch drain posts it. After reset() and configure() in
        // one process the old POST may still be running; the server dedups by transaction.
        for (key, item) in map where item.phase == .posting {
            map[key]?.phase = .needsPost
            map[key]?.claimedAt = nil
        }

        // After that reset, as for any upsert: a merge takes the incoming owner only when the
        // item isn't mid-POST.
        if !stagedUpserts.isEmpty {
            stagedUpserts.forEach { Self.merge($0, into: &map) }
            stagedUpserts = []
            writeToDisk(map)
        }

        items = map
        return map
    }

    /// Writes the current items + cooldown state to disk atomically.
    /// Always reads `cachedCooldown` for the cooldown value.
    private func writeToDisk(_ map: [String: AppActorPaymentQueueItem]) {
        // It would replace a queue that is still there (see `isFileUnreadable`).
        guard !isFileUnreadable else { return }
        let state = PersistedState(
            items: Array(map.values),
            rateLimitCooldownUntil: cachedCooldown,
            postedKeys: postedLedger
        )
        let data: Data
        do {
            data = try encoder.encode(state)
        } catch {
            Log.storage.error("Queue encode failed: \(error.localizedDescription)")
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: dir.path
        )
        do {
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            excludeFromBackup()
        } catch {
            Log.storage.error("Queue disk write failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Default Path

    /// Application Support/appactor, where the SDK keeps its protected files.
    static var defaultDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("appactor", isDirectory: true)
    }

    private func excludeFromBackup() {
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do { try url.setResourceValues(values) }
        catch { Log.storage.warn("Could not exclude the payment queue from backup") }
    }

    /// Called after the owning processor and watcher have stopped.
    func deletePersistedFile() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
