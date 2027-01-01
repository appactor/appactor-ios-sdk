import Foundation

final class AppActorCustomerAttributesManager: @unchecked Sendable {
    fileprivate static let maxQueuedUsers = 10
    fileprivate static let maxQueuedAttributesPerUser = 100

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var flushes: [String: Task<Void, Error>] = [:]
    // Writes made before configure belong to this launch only. Never import an
    // ownerless queue from an earlier launch into the first configured project.
    private var staged: PendingState?
    private var stagedKnown: KnownAttributesState?
    private var firstInstallAnonymousID: String?
    private var storage: any AppActorPaymentStorage
    private var client: (any AppActorPaymentClientProtocol)?

    init(
        storage: (any AppActorPaymentStorage)? = nil,
        client: (any AppActorPaymentClientProtocol)? = nil,
        stagingStorage: (any AppActorPaymentStorage)? = nil
    ) {
        self.storage = storage ?? stagingStorage ?? AppActorUserDefaultsPaymentStorage()
        staged = storage == nil ? PendingState() : nil
        stagedKnown = storage == nil ? KnownAttributesState() : nil
        self.client = client
        if let storage {
            Self.scrubLegacyStorage(base: storage)
            Self.scrubLegacyQueue(in: storage, key: AppActorPaymentStorageKey.customerAttributesQueue)
            Self.scrubLegacyKnownAttributes(in: storage, key: AppActorPaymentStorageKey.knownCustomerAttributes)
        }
    }

    func updateDependencies(
        storage: any AppActorPaymentStorage,
        client: (any AppActorPaymentClientProtocol)?,
        previousAppUserId: String? = nil
    ) {
        let (tasks, updatedSnapshot): ([Task<Void, Error>], [String: [String: AppActorAttributeValue]]?) = lock.withLock {
            let tasks = invalidateFlushesLocked()
            self.storage = storage
            self.client = client
            // Configuration has now resolved the current identity. Never send preconfigure
            // writes for a different, previously stored account in this project.
            let pending = staged
            let pendingKnown = stagedKnown
            staged = nil
            stagedKnown = nil
            Self.scrubLegacyStorage(base: storage)
            Self.scrubLegacyQueue(in: storage, key: AppActorPaymentStorageKey.customerAttributesQueue)
            Self.scrubLegacyKnownAttributes(in: storage, key: AppActorPaymentStorageKey.knownCustomerAttributes)
            // Only an identity minted by this manager on an unconfigured install can
            // follow the first explicit user. A stored anonymous ID is also an account.
            let fresh = firstInstallAnonymousID
            firstInstallAnonymousID = nil
            let transferable = fresh.flatMap { $0 == previousAppUserId ? pending?.buckets[$0] : nil }
            let transferableKnown = fresh.flatMap { $0 == previousAppUserId ? pendingKnown?.users[$0] : nil }
            var snapshot: [String: [String: AppActorAttributeValue]]?
            if let user = storage.currentAppUserId {
                let writes = pending?.buckets[user] ?? transferable
                let knownWrites = pendingKnown?.users[user] ?? transferableKnown
                if writes != nil || knownWrites != nil {
                    var state = loadState(from: storage)
                    if let writes {
                        var bucket = state.buckets[user] ?? PendingBucket()
                        bucket.applyStaged(writes)
                        state.update(bucket, for: user)
                        trimQueuedUsers(&state, preserving: user)
                        saveState(state, to: storage)
                    }
                    var known = loadKnownState(from: storage)
                    let previousKnown = known
                    var knownBucket = known.users[user] ?? KnownAttributesBucket()
                    if let knownWrites {
                        knownBucket.apply(attributes: knownWrites.attributes, unsetKeys: [])
                        knownBucket.updatedAt = knownWrites.updatedAt
                    }
                    if let writes {
                        knownBucket.apply(attributes: writes.attributes, unsetKeys: writes.unsetAttributeKeys)
                        knownBucket.updatedAt = knownWrites.map { max($0.updatedAt, writes.updatedAt) } ?? writes.updatedAt
                    }
                    known.update(knownBucket, for: user)
                    trimKnownUsers(&known, preserving: user)
                    if known != previousKnown {
                        saveKnownState(known, to: storage)
                    }
                    snapshot = Self.effectiveAttributesByUser(known: known, pending: state)
                }
            }
            return (tasks, snapshot)
        }
        tasks.forEach { $0.cancel() }
        if let updatedSnapshot {
            AppActorScreensSnapshotCache.shared.updatePendingAttributes(from: updatedSnapshot)
        }
    }

    /// Removes legacy device-fingerprint and deprecated attribute keys from local storage before flushing.
    static func scrubLegacyStorage(base: any AppActorPaymentStorage) {
        let rawStorage: any AppActorPaymentStorage = (base as? AppActorProjectStorage)?.rawBase ?? base

        for key in rawStorage.allKeys() {
            if AppActorPaymentStorageKey.isOwnedLegacyDeviceFingerprintKey(key) {
                rawStorage.remove(forKey: key)
            } else if AppActorPaymentStorageKey.isOwnedScopedAttributesQueueKey(key) {
                scrubLegacyQueue(in: rawStorage, key: key)
            } else if AppActorPaymentStorageKey.isOwnedScopedKnownAttributesKey(key) {
                scrubLegacyKnownAttributes(in: rawStorage, key: key)
            }
        }
    }

    static func scrubLegacyQueue(in storage: any AppActorPaymentStorage, key: String) {
        guard let raw = storage.string(forKey: key) else { return }
        guard let data = raw.data(using: .utf8),
              let state = try? makeDecoder().decode(PendingState.self, from: data) else {
            storage.remove(forKey: key)
            return
        }
        guard !state.isEmpty else {
            storage.remove(forKey: key)
            return
        }
        guard let encoded = try? makeEncoder().encode(state),
              let cleanedRaw = String(data: encoded, encoding: .utf8) else {
            return
        }
        if cleanedRaw != raw {
            storage.set(cleanedRaw, forKey: key)
        }
    }

    static func scrubLegacyKnownAttributes(in storage: any AppActorPaymentStorage, key: String) {
        guard let raw = storage.string(forKey: key) else { return }
        guard let data = raw.data(using: .utf8),
              let state = try? makeDecoder().decode(KnownAttributesState.self, from: data) else {
            storage.remove(forKey: key)
            return
        }
        guard !state.isEmpty else {
            storage.remove(forKey: key)
            return
        }
        guard let encoded = try? makeEncoder().encode(state),
              let cleanedRaw = String(data: encoded, encoding: .utf8) else {
            return
        }
        if cleanedRaw != raw {
            storage.set(cleanedRaw, forKey: key)
        }
    }

    func cancelInFlight() {
        let tasks = lock.withLock { invalidateFlushesLocked() }
        // Cancellation handlers may call back into the manager.
        tasks.forEach { $0.cancel() }
    }

    private func invalidateFlushesLocked() -> [Task<Void, Error>] {
        generation &+= 1
        let tasks = Array(flushes.values)
        flushes.removeAll()
        return tasks
    }

    func resetToDefaultStorage(clearQueue: Bool) {
        let defaultStorage = AppActorUserDefaultsPaymentStorage()
        let tasks = lock.withLock {
            let tasks = invalidateFlushesLocked()
            if clearQueue {
                storage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
                storage.remove(forKey: AppActorPaymentStorageKey.knownCustomerAttributes)
                defaultStorage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
                defaultStorage.remove(forKey: AppActorPaymentStorageKey.knownCustomerAttributes)
            }
            storage = defaultStorage
            staged = PendingState()
            stagedKnown = KnownAttributesState()
            firstInstallAnonymousID = nil
            client = nil
            return tasks
        }
        tasks.forEach { $0.cancel() }
    }

    var currentAppUserId: String? {
        lock.withLock { identityStorageLocked().currentAppUserId }
    }

    @discardableResult
    func ensureAppUserId() -> String {
        lock.withLock {
            let identity = identityStorageLocked()
            if staged != nil, identity.currentAppUserId == nil, !AppActorProjectStorage.hasConfiguredProject(storage) {
                let id = identity.generateAnonymousAppUserId()
                firstInstallAnonymousID = id
                return id
            }
            return identity.ensureAppUserId()
        }
    }

    func enqueueAttributes(
        appUserId: String,
        attributes: [String: AppActorAttributeValue],
        unsetKeys: [String] = []
    ) throws {
        try mutateState { state, known in
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            bucket.queue(attributes: attributes, unsetKeys: unsetKeys)
            try enforceCaps(bucket)
            let now = Date()
            bucket.updatedAt = now
            state.buckets[appUserId] = bucket
            trimQueuedUsers(&state, preserving: appUserId)

            var knownBucket = known.users[appUserId] ?? KnownAttributesBucket()
            knownBucket.apply(attributes: attributes, unsetKeys: unsetKeys)
            knownBucket.updatedAt = now
            known.update(knownBucket, for: appUserId)
            trimKnownUsers(&known, preserving: appUserId)
            return true
        }
    }

    /// Moves queued and local attributes from `appUserId` to `newAppUserId`.
    func moveQueuedMutations(from appUserId: String, to newAppUserId: String) {
        let updatedSnapshot: [String: [String: AppActorAttributeValue]]? = lock.withLock {
            guard appUserId != newAppUserId else { return nil }
            var state = loadState(from: storage)
            var known = loadKnownState(from: storage)
            let movedPending = state.buckets.removeValue(forKey: appUserId)
            let movedKnown = known.users.removeValue(forKey: appUserId)
            guard movedPending != nil || movedKnown != nil else { return nil }

            let now = Date()
            if let movedPending {
                var bucket = state.buckets[newAppUserId] ?? PendingBucket()
                bucket.applyStaged(movedPending)
                bucket.updatedAt = now
                state.update(bucket, for: newAppUserId)
                trimQueuedUsers(&state, preserving: newAppUserId)
                saveState(state, to: storage)
            } else {
                saveState(state, to: storage)
            }

            var targetKnown = known.users[newAppUserId] ?? KnownAttributesBucket()
            if let movedKnown {
                let pendingUnsets = Set(state.buckets[newAppUserId]?.unsetAttributeKeys ?? [])
                var missingFromTarget: [String: AppActorAttributeValue] = [:]
                for (key, value) in movedKnown.attributes where targetKnown.attributes[key] == nil && !pendingUnsets.contains(key) {
                    missingFromTarget[key] = value
                }
                if !missingFromTarget.isEmpty {
                    targetKnown.apply(attributes: missingFromTarget, unsetKeys: [])
                }
            }
            if let movedPending {
                targetKnown.apply(attributes: movedPending.attributes, unsetKeys: movedPending.unsetAttributeKeys)
            }
            if let pending = state.buckets[newAppUserId], !pending.unsetAttributeKeys.isEmpty {
                targetKnown.apply(attributes: [:], unsetKeys: pending.unsetAttributeKeys)
            }
            targetKnown.updatedAt = now
            known.update(targetKnown, for: newAppUserId)
            trimKnownUsers(&known, preserving: newAppUserId)
            saveKnownState(known, to: storage)

            return staged == nil ? Self.effectiveAttributesByUser(known: known, pending: state) : nil
        }
        if let updatedSnapshot {
            AppActorScreensSnapshotCache.shared.updatePendingAttributes(from: updatedSnapshot)
        }
    }

    /// Flushes queued attribute mutations, isolating permanently rejected keys via binary splitting.
    func flush(appUserId: String) async throws {
        let task = try lock.withLock {
            try Task.checkCancellation()
            if let existing = flushes[appUserId] { return existing }
            let task = Task { [generation] in try await drain(appUserId: appUserId, generation: generation) }
            flushes[appUserId] = task
            return task
        }
        try await task.value
    }

    private func drain(appUserId: String, generation: UInt64) async throws {
        while true {
            // Retire under the queue lock so a racing enqueue never joins an empty drain.
            let next = try lock.withLock { () throws -> (any AppActorPaymentClientProtocol, PendingBucket)? in
                guard generation == self.generation else { throw CancellationError() }
                guard let client, let bucket = loadState(from: storage).buckets[appUserId], !bucket.isEmpty else {
                    flushes[appUserId] = nil
                    return nil
                }
                return (client, bucket)
            }
            guard let (client, bucket) = next else { return }
            do {
                if !bucket.attributes.isEmpty {
                    try await deliverIsolatingRejections(bucket.attributes) { attributes in
                        guard !attributes.isEmpty else { return }
                        _ = try await client.patchAttributes(
                            appUserId: appUserId,
                            request: AppActorSetAttributesRequest(attributes: attributes)
                        )
                    } remove: { attributes, rejected in
                        self.removeFlushedAttributes(
                            appUserId: appUserId,
                            attributes: attributes,
                            rejected: rejected,
                            generation: generation
                        )
                    }
                }

                for key in bucket.unsetAttributeKeys {
                    try await deliverDeletion {
                        _ = try await client.deleteAttribute(appUserId: appUserId, key: key)
                    }
                    removeFlushedUnset(appUserId: appUserId, key: key, generation: generation)
                }
            } catch {
                lock.withLock {
                    if generation == self.generation { flushes[appUserId] = nil }
                }
                guard (error as? AppActorError)?.isTransient == true else { throw error }
                Log.customer.debug("Customer attribute flush deferred: \(error.localizedDescription)")
                return
            }
        }
    }

    // A signed 404 or signed permanent payload rejection ends this deletion.
    // Unverified responses, merge conflicts, and transient failures stay queued.
    private func deliverDeletion(send: () async throws -> Void) async throws {
        try Task.checkCancellation()
        do {
            try await send()
        } catch let error as AppActorError where error.httpStatus == 404 && error.isSignatureVerified {
            return
        } catch let error as AppActorError where error.isPermanentClientError {
            Log.customer.warn("Customer attribute deletion rejected by the server")
        }
    }

    /// Runs one request. Returns `true` when it was delivered and `false` when the server
    /// rejected its payload for good; anything else is rethrown.
    @discardableResult
    private func deliver(_ send: () async throws -> Void) async throws -> Bool {
        try Task.checkCancellation()
        do {
            try await send()
            return true
        } catch let error as AppActorError where error.isPermanentClientError {
            Log.customer.warn("Customer attribute mutation rejected by the server; dropping it: \(error.localizedDescription)")
            return false
        }
    }

    /// Sends `values` in one request. If the server rejects it, the keys are split in halves and
    /// each half is sent again, so a single bad key among n costs about 2·log2(n) requests and
    /// only the keys the server rejects on their own are dropped.
    private func deliverIsolatingRejections<Value>(
        _ values: [String: Value],
        send: ([String: Value]) async throws -> Void,
        remove: ([String: Value], Bool) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard values.count > 1 else {
            let delivered = try await deliver { try await send(values) }
            remove(values, !delivered)
            return
        }
        do {
            try await send(values)
            remove(values, false)
        } catch let error as AppActorError where error.isPermanentClientError {
            let keys = values.keys.sorted()
            for half in [keys[..<(keys.count / 2)], keys[(keys.count / 2)...]] {
                let subset = Dictionary(uniqueKeysWithValues: half.map { ($0, values[$0]!) })
                try await deliverIsolatingRejections(subset, send: send, remove: remove)
            }
        }
    }

    func effectiveAttributes(appUserId: String) -> [String: AppActorAttributeValue] {
        lock.withLock {
            let state = loadState(from: storage)
            let known = loadKnownState(from: storage)
            return Self.mergeAttributes(known: known.users[appUserId], pending: state.buckets[appUserId])
        }
    }

    func pendingBucket(appUserId: String) -> PendingBucket? {
        lock.withLock {
            loadState(from: storage).buckets[appUserId]
        }
    }

    func pendingUserIds() -> [String] {
        lock.withLock {
            loadState(from: storage).buckets.keys.sorted()
        }
    }

    /// Read and requeue in one lock. A newer value or an unset always wins over the launch snapshot.
    func requeueLaunchFields(appUserId: String, keys: Set<String>) throws {
        try mutateState { state, known in
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            let fields = Self.mergeAttributes(known: known.users[appUserId], pending: bucket)
                .filter { keys.contains($0.key) }
            guard !fields.isEmpty else { return false }
            bucket.queue(attributes: fields, unsetKeys: [])
            try enforceCaps(bucket)
            bucket.updatedAt = Date()
            state.update(bucket, for: appUserId)
            trimQueuedUsers(&state, preserving: appUserId)
            return false // Only the pending queue changed.
        }
    }

    func acknowledgeLaunchProfile(_ request: AppActorLaunchRequest) {
        // removeFlushedAttributes matches both key and value, preserving concurrently queued edits.
        let epoch = lock.withLock { generation }
        removeFlushedAttributes(appUserId: request.appUserId, attributes: request.profile,
                                rejected: false, generation: epoch)
    }

    private func removeFlushedAttributes(
        appUserId: String,
        attributes: [String: AppActorAttributeValue],
        rejected: Bool,
        generation: UInt64
    ) {
        try? mutateState(generation: generation) { state, known in
            guard var bucket = state.buckets[appUserId] else { return false }
            var knownChanged = false
            var knownBucket = known.users[appUserId] ?? KnownAttributesBucket()
            for (key, value) in attributes where bucket.attributes[key] == value {
                bucket.attributes.removeValue(forKey: key)
                if rejected {
                    if knownBucket.attributes[key] == value {
                        knownBucket.remove(keys: [key])
                        knownChanged = true
                    }
                } else if knownBucket.attributes[key] == nil {
                    knownBucket.apply(attributes: [key: value], unsetKeys: [])
                    knownChanged = true
                }
            }
            state.update(bucket, for: appUserId)
            if knownChanged {
                knownBucket.updatedAt = Date()
                known.update(knownBucket, for: appUserId)
                trimKnownUsers(&known, preserving: appUserId)
            }
            return knownChanged
        }
    }

    private func removeFlushedUnset(appUserId: String, key: String, generation: UInt64) {
        try? mutateState(generation: generation) { state, known in
            guard var bucket = state.buckets[appUserId] else { return false }
            bucket.unsetAttributeKeys.removeAll { $0 == key }
            state.update(bucket, for: appUserId)
            guard bucket.attributes[key] == nil,
                  var knownBucket = known.users[appUserId],
                  knownBucket.attributes[key] != nil else {
                return false
            }
            knownBucket.remove(keys: [key])
            knownBucket.updatedAt = Date()
            known.update(knownBucket, for: appUserId)
            trimKnownUsers(&known, preserving: appUserId)
            return true
        }
    }

    private func mutateState(
        generation: UInt64? = nil,
        _ mutate: (inout PendingState, inout KnownAttributesState) throws -> Bool
    ) throws {
        let updatedSnapshot: [String: [String: AppActorAttributeValue]]? = try lock.withLock {
            if let generation, generation != self.generation { throw CancellationError() }
            var state = loadState(from: storage)
            var known = loadKnownState(from: storage)
            let saveKnown = try mutate(&state, &known)
            saveState(state, to: storage)
            if saveKnown {
                saveKnownState(known, to: storage)
            }
            return staged == nil ? Self.effectiveAttributesByUser(known: known, pending: state) : nil
        }
        if let updatedSnapshot {
            AppActorScreensSnapshotCache.shared.updatePendingAttributes(from: updatedSnapshot)
        }
    }

    private static func mergeAttributes(
        known: KnownAttributesBucket?,
        pending: PendingBucket?
    ) -> [String: AppActorAttributeValue] {
        var merged = known?.attributes ?? [:]
        if let pending {
            for (key, value) in pending.attributes {
                merged[key] = value
            }
            for key in pending.unsetAttributeKeys {
                merged.removeValue(forKey: key)
            }
        }
        return merged
    }

    private static func effectiveAttributesByUser(
        known: KnownAttributesState,
        pending: PendingState
    ) -> [String: [String: AppActorAttributeValue]] {
        let userIds = Set(known.users.keys).union(pending.buckets.keys)
        var result: [String: [String: AppActorAttributeValue]] = [:]
        for userId in userIds {
            let merged = mergeAttributes(known: known.users[userId], pending: pending.buckets[userId])
            if !merged.isEmpty {
                result[userId] = merged
            }
        }
        return result
    }

    private func identityStorageLocked() -> any AppActorPaymentStorage {
        staged == nil ? storage : AppActorProjectStorage.lastIdentityStorage(storage)
    }

    private func loadState(from storage: any AppActorPaymentStorage) -> PendingState {
        if let staged { return staged }
        return persistedState(from: storage)
    }

    private func loadKnownState(from storage: any AppActorPaymentStorage) -> KnownAttributesState {
        if let stagedKnown { return stagedKnown }
        return persistedKnownState(from: storage)
    }

    private func persistedState(from storage: any AppActorPaymentStorage) -> PendingState {
        guard let raw = storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue),
              let data = raw.data(using: .utf8),
              let state = try? Self.makeDecoder().decode(PendingState.self, from: data) else {
            return PendingState()
        }
        return state
    }

    private func persistedKnownState(from storage: any AppActorPaymentStorage) -> KnownAttributesState {
        guard let raw = storage.string(forKey: AppActorPaymentStorageKey.knownCustomerAttributes),
              let data = raw.data(using: .utf8),
              let state = try? Self.makeDecoder().decode(KnownAttributesState.self, from: data) else {
            return KnownAttributesState()
        }
        return state
    }

    private func saveState(_ state: PendingState, to storage: any AppActorPaymentStorage) {
        if staged != nil {
            staged = state
            return
        }
        guard !state.isEmpty else {
            storage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
            return
        }
        if let data = try? Self.makeEncoder().encode(state),
           let raw = String(data: data, encoding: .utf8) {
            storage.set(raw, forKey: AppActorPaymentStorageKey.customerAttributesQueue)
        }
    }

    private func saveKnownState(_ state: KnownAttributesState, to storage: any AppActorPaymentStorage) {
        if stagedKnown != nil {
            stagedKnown = state
            return
        }
        guard !state.isEmpty else {
            storage.remove(forKey: AppActorPaymentStorageKey.knownCustomerAttributes)
            return
        }
        if let data = try? Self.makeEncoder().encode(state),
           let raw = String(data: data, encoding: .utf8) {
            storage.set(raw, forKey: AppActorPaymentStorageKey.knownCustomerAttributes)
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

private func enforceCaps(_ bucket: AppActorCustomerAttributesManager.PendingBucket) throws {
    guard bucket.attributes.count + bucket.unsetAttributeKeys.count <= AppActorCustomerAttributesManager.maxQueuedAttributesPerUser else {
        throw AppActorError.validationError("Too many queued customer attribute mutations")
    }
}

private func trimQueuedUsers(
    _ state: inout AppActorCustomerAttributesManager.PendingState,
    preserving appUserId: String
) {
    let overflow = state.buckets.count - AppActorCustomerAttributesManager.maxQueuedUsers
    guard overflow > 0 else { return }
    let removable = state.buckets
        .filter { $0.key != appUserId }
        .sorted { $0.value.updatedAt < $1.value.updatedAt }
    for (user, _) in removable.prefix(overflow) {
        state.buckets.removeValue(forKey: user)
    }
}

private func trimKnownUsers(
    _ state: inout AppActorCustomerAttributesManager.KnownAttributesState,
    preserving appUserId: String
) {
    let overflow = state.users.count - AppActorCustomerAttributesManager.maxQueuedUsers
    guard overflow > 0 else { return }
    let removable = state.users
        .filter { $0.key != appUserId }
        .sorted { $0.value.updatedAt < $1.value.updatedAt }
    for (user, _) in removable.prefix(overflow) {
        state.users.removeValue(forKey: user)
    }
}

private struct DynamicQueueCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}

extension AppActorCustomerAttributesManager {
    struct PendingState: Codable, Sendable, Equatable {
        var buckets: [String: PendingBucket] = [:]

        init() {}

        private enum CodingKeys: String, CodingKey {
            case buckets
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var decoded: [String: PendingBucket] = [:]
            if container.contains(.buckets),
               let bucketsContainer = try? container.nestedContainer(keyedBy: DynamicQueueCodingKey.self, forKey: .buckets) {
                for userKey in bucketsContainer.allKeys {
                    if let bucket = try? bucketsContainer.decode(PendingBucket.self, forKey: userKey), !bucket.isEmpty {
                        decoded[userKey.stringValue] = bucket
                    }
                }
            }
            buckets = decoded
        }

        var isEmpty: Bool {
            buckets.isEmpty
        }

        mutating func update(_ bucket: PendingBucket, for appUserId: String) {
            if bucket.isEmpty {
                buckets.removeValue(forKey: appUserId)
            } else {
                buckets[appUserId] = bucket
            }
        }
    }

    struct PendingBucket: Codable, Sendable, Equatable {
        var attributes: [String: AppActorAttributeValue] = [:]
        var unsetAttributeKeys: [String] = []
        var updatedAt: Date = Date()
        // Old queues have no per-key timestamps. Use stable ordering until the next write.
        private var attributeOrder: [String] = []

        init(
            attributes: [String: AppActorAttributeValue] = [:],
            unsetAttributeKeys: [String] = [],
            updatedAt: Date = Date()
        ) {
            self.attributes = attributes
            self.unsetAttributeKeys = unsetAttributeKeys
            self.updatedAt = updatedAt
        }

        private enum CodingKeys: String, CodingKey {
            case attributes
            case unsetAttributeKeys
            case updatedAt
            case attributeOrder
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var decodedAttributes: [String: AppActorAttributeValue] = [:]
            if container.contains(.attributes),
               let attrsContainer = try? container.nestedContainer(keyedBy: DynamicQueueCodingKey.self, forKey: .attributes) {
                for attrKey in attrsContainer.allKeys {
                    let key = attrKey.stringValue
                    guard !AppActorAttributeKey.isRemovedLegacyQueueKey(key) else { continue }
                    if let value = try? attrsContainer.decode(AppActorAttributeValue.self, forKey: attrKey) {
                        decodedAttributes[key] = value
                    }
                }
            }
            attributes = decodedAttributes

            let rawUnsets = (try? container.decodeIfPresent([String].self, forKey: .unsetAttributeKeys)) ?? []
            var seenUnsets = Set<String>()
            unsetAttributeKeys = rawUnsets.filter { key in
                !AppActorAttributeKey.isRemovedLegacyQueueKey(key) && seenUnsets.insert(key).inserted
            }

            updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()

            let currentKeys = Set(attributes.keys).union(unsetAttributeKeys)
            let rawOrder = (try? container.decodeIfPresent([String].self, forKey: .attributeOrder)) ?? []
            attributeOrder = rawOrder.filter { currentKeys.contains($0) }

            if attributes.count + unsetAttributeKeys.count > AppActorCustomerAttributesManager.maxQueuedAttributesPerUser {
                limitAttributes()
            }
        }

        mutating func applyStaged(_ newer: PendingBucket) {
            queue(attributes: newer.attributes, unsetKeys: newer.unsetAttributeKeys)
            updatedAt = newer.updatedAt
            limitAttributes()
        }

        private mutating func limitAttributes() {
            let excess = attributes.count + unsetAttributeKeys.count - AppActorCustomerAttributesManager.maxQueuedAttributesPerUser
            guard excess > 0 else { return }
            let current = Set(attributes.keys).union(unsetAttributeKeys)
            let oldestFirst = current.subtracting(attributeOrder).sorted() + attributeOrder.filter(current.contains)
            let dropped = Set(oldestFirst.prefix(excess))
            unsetAttributeKeys.removeAll { dropped.contains($0) }
            attributes = attributes.filter { !dropped.contains($0.key) }
            attributeOrder = oldestFirst.filter { !dropped.contains($0) }
        }

        mutating func queue(attributes sets: [String: AppActorAttributeValue], unsetKeys unsets: [String]) {
            let current = Set(attributes.keys).union(unsetAttributeKeys)
            let incoming = Set(sets.keys).union(unsets)
            attributeOrder = current.subtracting(attributeOrder).sorted() + attributeOrder.filter(current.contains)
            attributeOrder.removeAll { incoming.contains($0) }
            attributeOrder.append(contentsOf: incoming.sorted())
            for (key, value) in sets {
                attributes[key] = value
                unsetAttributeKeys.removeAll { $0 == key }
            }
            for key in unsets {
                attributes.removeValue(forKey: key)
                if !unsetAttributeKeys.contains(key) {
                    unsetAttributeKeys.append(key)
                }
            }
        }

        var isEmpty: Bool {
            attributes.isEmpty && unsetAttributeKeys.isEmpty
        }
    }

    struct KnownAttributesState: Codable, Sendable, Equatable {
        var users: [String: KnownAttributesBucket] = [:]

        init() {}

        private enum CodingKeys: String, CodingKey {
            case users
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var decoded: [String: KnownAttributesBucket] = [:]
            if container.contains(.users),
               let usersContainer = try? container.nestedContainer(keyedBy: DynamicQueueCodingKey.self, forKey: .users) {
                for userKey in usersContainer.allKeys {
                    if let bucket = try? usersContainer.decode(KnownAttributesBucket.self, forKey: userKey), !bucket.isEmpty {
                        decoded[userKey.stringValue] = bucket
                    }
                }
            }
            users = decoded
        }

        var isEmpty: Bool {
            users.isEmpty
        }

        mutating func update(_ bucket: KnownAttributesBucket, for appUserId: String) {
            if bucket.isEmpty {
                users.removeValue(forKey: appUserId)
            } else {
                users[appUserId] = bucket
            }
        }
    }

    struct KnownAttributesBucket: Codable, Sendable, Equatable {
        var attributes: [String: AppActorAttributeValue] = [:]
        var updatedAt: Date = Date()
        private var attributeOrder: [String] = []

        init(
            attributes: [String: AppActorAttributeValue] = [:],
            updatedAt: Date = Date()
        ) {
            self.attributes = attributes
            self.updatedAt = updatedAt
        }

        private enum CodingKeys: String, CodingKey {
            case attributes
            case updatedAt
            case attributeOrder
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var decodedAttributes: [String: AppActorAttributeValue] = [:]
            if container.contains(.attributes),
               let attrsContainer = try? container.nestedContainer(keyedBy: DynamicQueueCodingKey.self, forKey: .attributes) {
                for attrKey in attrsContainer.allKeys {
                    let key = attrKey.stringValue
                    guard !AppActorAttributeKey.isRemovedLegacyQueueKey(key) else { continue }
                    if let value = try? attrsContainer.decode(AppActorAttributeValue.self, forKey: attrKey) {
                        decodedAttributes[key] = value
                    }
                }
            }
            attributes = decodedAttributes
            updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()

            let currentKeys = Set(attributes.keys)
            let rawOrder = (try? container.decodeIfPresent([String].self, forKey: .attributeOrder)) ?? []
            attributeOrder = rawOrder.filter { currentKeys.contains($0) }

            limitAttributes()
        }

        mutating func apply(attributes sets: [String: AppActorAttributeValue], unsetKeys unsets: [String]) {
            let current = Set(attributes.keys)
            let incoming = Set(sets.keys)
            attributeOrder = current.subtracting(attributeOrder).sorted() + attributeOrder.filter(current.contains)
            attributeOrder.removeAll { incoming.contains($0) || unsets.contains($0) }
            attributeOrder.append(contentsOf: incoming.sorted())
            for (key, value) in sets {
                attributes[key] = value
            }
            for key in unsets {
                attributes.removeValue(forKey: key)
            }
            limitAttributes()
        }

        mutating func remove(keys: [String]) {
            let removed = Set(keys)
            attributeOrder.removeAll { removed.contains($0) }
            for key in removed {
                attributes.removeValue(forKey: key)
            }
        }

        private mutating func limitAttributes() {
            let excess = attributes.count - AppActorCustomerAttributesManager.maxQueuedAttributesPerUser
            guard excess > 0 else { return }
            let current = Set(attributes.keys)
            let oldestFirst = current.subtracting(attributeOrder).sorted() + attributeOrder.filter(current.contains)
            let dropped = Set(oldestFirst.prefix(excess))
            attributes = attributes.filter { !dropped.contains($0.key) }
            attributeOrder = oldestFirst.filter { !dropped.contains($0) }
        }

        var isEmpty: Bool {
            attributes.isEmpty
        }
    }
}
