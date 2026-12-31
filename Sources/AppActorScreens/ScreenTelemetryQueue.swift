import Foundation
@_spi(AppActorScreens) import AppActor

package enum ScreenDismissReason: String, Sendable {
    case userDismissed = "user_dismissed"
    case purchased
    case restored
    case hostDismissed = "host_dismissed"
}

struct ScreenStepVisit: Sendable {
    let stepId: String
    let visitId = UUID().uuidString.lowercased()
}

/// Flat screen funnel event with attribution fixed at the first visible frame.
///
/// Only non-`nil` optional fields are encoded. Never carries nested `screenContext`,
/// `TextField` values, or `FlowStateStore` data.
public struct ScreenTelemetryEvent: Codable, Sendable, Equatable {
    public private(set) var eventId: String
    public private(set) var eventType: String
    public let environment: String
    public private(set) var occurredAt: String
    public let screenId: String?
    public let revisionId: String?
    public let buildId: String?
    public let placementId: String?
    public let campaignId: String?
    public let variantId: String?
    public let splitVersion: Int?
    public let presentationId: String?
    public let appUserId: String?
    public private(set) var presentationDay: String?
    public private(set) var stepId: String?
    public private(set) var visitId: String?
    public private(set) var dismissReason: String?

    public init(
        eventId: String = UUID().uuidString.lowercased(),
        environment: ScreenEnvironment,
        occurredAt: String,
        screenId: String? = nil,
        revisionId: String? = nil,
        buildId: String? = nil,
        placementId: String? = nil,
        campaignId: String? = nil,
        variantId: String? = nil,
        splitVersion: Int? = nil,
        presentationId: String? = nil,
        appUserId: String? = nil
    ) {
        self.eventId = eventId
        self.eventType = "screen_shown"
        self.environment = environment.rawValue
        self.occurredAt = occurredAt
        self.presentationDay = String(occurredAt.prefix(10))
        self.screenId = screenId
        self.revisionId = revisionId
        self.buildId = buildId
        self.placementId = placementId
        self.campaignId = campaignId
        self.variantId = variantId
        self.splitVersion = splitVersion
        self.presentationId = presentationId
        self.appUserId = appUserId
    }

    init?(exposure: ScreenShownExposure, eventId: String = UUID().uuidString.lowercased()) {
        guard exposure.environment == .production, !exposure.presentationId.isEmpty,
              exposure.occurredAt.isFinite else {
            return nil
        }
        self.init(
            eventId: eventId,
            environment: exposure.environment,
            occurredAt: ScreenTelemetryQueue.formatISO8601UTC(exposure.occurredAt),
            screenId: exposure.screenId,
            revisionId: exposure.revisionId,
            buildId: exposure.buildId,
            placementId: exposure.placementId,
            campaignId: exposure.campaignId,
            variantId: exposure.variantId,
            splitVersion: exposure.splitVersion,
            presentationId: exposure.presentationId,
            appUserId: exposure.appUserId
        )
    }

    enum Action {
        case viewed(ScreenStepVisit)
        case completed(ScreenStepVisit)
        case dismissed(ScreenDismissReason, stepId: String?)
    }

    /// Only the original exposure can supply attribution for subsequent events.
    func followUp(_ action: Action, at timestamp: TimeInterval) -> Self {
        var event = self
        event.eventId = UUID().uuidString.lowercased()
        event.occurredAt = ScreenTelemetryQueue.formatISO8601UTC(timestamp)
        switch action {
        case .viewed(let visit):
            event.eventType = "step_viewed"
            event.stepId = visit.stepId
            event.visitId = visit.visitId
        case .completed(let visit):
            event.eventType = "step_completed"
            event.stepId = visit.stepId
            event.visitId = visit.visitId
        case .dismissed(let reason, let stepId):
            event.eventType = "flow_dismissed"
            event.stepId = stepId
            event.dismissReason = reason.rawValue
        }
        return event
    }

    /// Pre-0.1.16 queues contained only screen_shown, whose UTC timestamp fixes the day.
    fileprivate func restoredForDelivery() -> Self? {
        guard environment == ScreenEnvironment.production.rawValue,
              presentationId?.isEmpty == false, UUID(uuidString: eventId) != nil else { return nil }
        var event = self
        switch eventType {
        case "screen_shown":
            guard stepId == nil, visitId == nil, dismissReason == nil else { return nil }
            event.presentationDay = String(occurredAt.prefix(10))
        case "step_viewed", "step_completed":
            guard stepId?.isEmpty == false, let visitId, UUID(uuidString: visitId) != nil,
                  dismissReason == nil else { return nil }
        case "flow_dismissed":
            guard visitId == nil, let dismissReason, ScreenDismissReason(rawValue: dismissReason) != nil else { return nil }
        default:
            return nil
        }
        guard event.presentationDay?.count == 10 else { return nil }
        return event
    }
}

/// Request body sent to `POST /v1/telemetry/batch`.
public struct ScreenTelemetryBatchRequest: Codable, Sendable, Equatable {
    public let batchId: String
    public let events: [ScreenTelemetryEvent]

    public init(batchId: String, events: [ScreenTelemetryEvent]) {
        self.batchId = batchId
        self.events = events
    }
}

/// Bounded, disk-backed telemetry queue for production screen events.
/// Delivers events in small batches with automatic retry and backoff.
public actor ScreenTelemetryQueue {
    public static let batchPath = "/v1/telemetry/batch"
    public static let defaultDebounceInterval: TimeInterval = 3.0
    public static let defaultMaxQueueBytes = 512 * 1024
    public static let defaultMaxBatchEvents = 25
    public static let defaultMaxBatchBytes = 32 * 1024
    public static let defaultBaseBackoffSeconds: TimeInterval = 1.0
    public static let defaultMaxBackoffSeconds: TimeInterval = 60.0
    static let maxResponseBodyBytes = 64 * 1024
    private static let maxRetryAfterSeconds: TimeInterval = 300.0

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private struct PendingBatchMetadata: Codable, Sendable, Equatable {
        let batchId: String
        let eventIds: [String]
    }

    private struct PersistedQueue: Codable, Sendable {
        let apiKeySha256: String
        let environment: ScreenEnvironment
        var pendingBatch: PendingBatchMetadata?
        var events: [ScreenTelemetryEvent]
        let consecutiveFailures: Int
        let nextRetryAtEpochSeconds: TimeInterval?

        init(queue: isolated ScreenTelemetryQueue) {
            apiKeySha256 = queue.namespace.apiKeySha256
            environment = queue.environment
            pendingBatch = queue.pendingBatch
            events = queue.events
            consecutiveFailures = queue.consecutiveFailures
            nextRetryAtEpochSeconds = queue.nextRetryAt
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            apiKeySha256 = try values.decode(String.self, forKey: .apiKeySha256)
            environment = try values.decode(ScreenEnvironment.self, forKey: .environment)
            pendingBatch = try values.decodeIfPresent(PendingBatchMetadata.self, forKey: .pendingBatch)
            events = try values.decode([ScreenTelemetryEvent].self, forKey: .events)
            consecutiveFailures = try values.decodeIfPresent(Int.self, forKey: .consecutiveFailures) ?? 0
            nextRetryAtEpochSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .nextRetryAtEpochSeconds)
        }
    }

    private enum SendOutcome {
        case accepted
        case permanentReject
        case retryLater
        case cancelled
    }

    private let baseURL: URL
    private let apiKey: String
    private let environment: ScreenEnvironment
    private let namespace: ScreenStorageNamespace
    private let transport: Transport
    private let debounceInterval: TimeInterval
    private let maxQueueBytes: Int
    private let maxBatchEvents: Int
    private let maxBatchBytes: Int
    private let baseBackoffSeconds: TimeInterval
    private let maxBackoffSeconds: TimeInterval
    private let nowProvider: @Sendable () -> TimeInterval
    private let jitterProvider: @Sendable () -> Double
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let autoFlushEnabled: Bool

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    @TaskLocal private static var currentTimerTaskId: UUID?

    private var loaded = false
    private var events: [ScreenTelemetryEvent] = []
    private var pendingBatch: PendingBatchMetadata?
    private var debounceTask: (id: UUID, task: Task<Void, Never>)?
    private var backoffTask: (id: UUID, task: Task<Void, Never>)?
    private var immediateFlushTask: Task<Void, Never>?
    private var isFlushing = false
    private var flushRequestedWhileRunning = false
    private var bypassBackoffOnFollowUp = false
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    private var resetGeneration: UInt64 = 0
    private let resetRegistration = ScreensResetRegistration()

    public private(set) var consecutiveFailures = 0
    public private(set) var nextRetryAt: TimeInterval?
    var hasPendingForcedFlush: Bool { flushRequestedWhileRunning && bypassBackoffOnFollowUp }

    public init(
        baseURL: URL,
        apiKey: String,
        environment: ScreenEnvironment,
        storageBaseDirectory: URL = ScreenStorageNamespace.defaultBaseDirectory,
        session: URLSession? = nil,
        debounceInterval: TimeInterval = ScreenTelemetryQueue.defaultDebounceInterval,
        maxQueueBytes: Int = ScreenTelemetryQueue.defaultMaxQueueBytes,
        maxBatchEvents: Int = ScreenTelemetryQueue.defaultMaxBatchEvents,
        maxBatchBytes: Int = ScreenTelemetryQueue.defaultMaxBatchBytes,
        baseBackoffSeconds: TimeInterval = ScreenTelemetryQueue.defaultBaseBackoffSeconds,
        maxBackoffSeconds: TimeInterval = ScreenTelemetryQueue.defaultMaxBackoffSeconds,
        nowProvider: (@Sendable () -> TimeInterval)? = nil,
        jitterProvider: @escaping @Sendable () -> Double = { Double.random(in: -0.25...0.25) },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            let clamped = max(0, seconds)
            let nanos = UInt64((clamped * 1_000_000_000).rounded(.up))
            try await Task.sleep(nanoseconds: nanos)
        },
        autoFlushEnabled: Bool = true
    ) {
        let sessionConfig: URLSessionConfiguration
        if let session {
            sessionConfig = (session.configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.httpShouldSetCookies = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 30
            sessionConfig = config
        }
        self.init(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: environment,
            storageBaseDirectory: storageBaseDirectory,
            transport: { request in
                try await BoundedHTTPDownloader.fetch(
                    request: request,
                    configuration: sessionConfig,
                    maxBytes: Self.maxResponseBodyBytes,
                    allowedStatusCodes: Set(100...599),
                    resourceName: "telemetry batch"
                )
            },
            debounceInterval: debounceInterval,
            maxQueueBytes: maxQueueBytes,
            maxBatchEvents: maxBatchEvents,
            maxBatchBytes: maxBatchBytes,
            baseBackoffSeconds: baseBackoffSeconds,
            maxBackoffSeconds: maxBackoffSeconds,
            nowProvider: nowProvider ?? { AppActorClock.calibratedTimestamp() },
            jitterProvider: jitterProvider,
            sleep: sleep,
            autoFlushEnabled: autoFlushEnabled
        )
    }

    init(
        baseURL: URL,
        apiKey: String,
        environment: ScreenEnvironment,
        storageBaseDirectory: URL = ScreenStorageNamespace.defaultBaseDirectory,
        transport: @escaping Transport,
        debounceInterval: TimeInterval = ScreenTelemetryQueue.defaultDebounceInterval,
        maxQueueBytes: Int = ScreenTelemetryQueue.defaultMaxQueueBytes,
        maxBatchEvents: Int = ScreenTelemetryQueue.defaultMaxBatchEvents,
        maxBatchBytes: Int = ScreenTelemetryQueue.defaultMaxBatchBytes,
        baseBackoffSeconds: TimeInterval = ScreenTelemetryQueue.defaultBaseBackoffSeconds,
        maxBackoffSeconds: TimeInterval = ScreenTelemetryQueue.defaultMaxBackoffSeconds,
        nowProvider: (@Sendable () -> TimeInterval)? = nil,
        jitterProvider: @escaping @Sendable () -> Double = { Double.random(in: -0.25...0.25) },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            let clamped = max(0, seconds)
            let nanos = UInt64((clamped * 1_000_000_000).rounded(.up))
            try await Task.sleep(nanoseconds: nanos)
        },
        autoFlushEnabled: Bool = true
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.environment = environment
        self.namespace = ScreenStorageNamespace(
            baseDirectory: storageBaseDirectory,
            apiKey: apiKey,
            environment: environment
        )
        self.transport = transport
        self.debounceInterval = max(0, debounceInterval)
        self.maxQueueBytes = max(1, maxQueueBytes)
        self.maxBatchEvents = max(1, min(Self.defaultMaxBatchEvents, maxBatchEvents))
        self.maxBatchBytes = max(1, min(Self.defaultMaxBatchBytes, maxBatchBytes))
        self.baseBackoffSeconds = max(0.001, baseBackoffSeconds)
        self.maxBackoffSeconds = max(self.baseBackoffSeconds, maxBackoffSeconds)
        self.nowProvider = nowProvider ?? { AppActorClock.calibratedTimestamp() }
        self.jitterProvider = jitterProvider
        self.sleep = sleep
        self.autoFlushEnabled = autoFlushEnabled
        self.encoder.keyEncodingStrategy = .useDefaultKeys
        self.decoder.keyDecodingStrategy = .useDefaultKeys
        resetRegistration.register { [weak self] apiKeySha256 in
            await self?.handleReset(apiKeySha256: apiKeySha256)
        }
    }

    func handleReset(apiKeySha256: String?) {
        guard apiKeySha256 == nil || apiKeySha256 == namespace.apiKeySha256 else { return }
        resetGeneration &+= 1
        cancelScheduledTasks()
        events.removeAll()
        pendingBatch = nil
        consecutiveFailures = 0
        nextRetryAt = nil
        loaded = false
        flushRequestedWhileRunning = false
        bypassBackoffOnFollowUp = false
        try? FileManager.default.removeItem(at: namespace.telemetryQueueFileURL)
    }

    // MARK: - Public API

    /// Enqueues a single committed `screen_shown` exposure.
    @discardableResult
    public func enqueue(_ exposure: ScreenShownExposure) -> Bool {
        guard let event = ScreenTelemetryEvent(exposure: exposure) else { return false }
        return enqueue([event])
    }

    /// Persist a transition together so completion always precedes the next view.
    @discardableResult
    func enqueue(_ transition: [ScreenTelemetryEvent]) -> Bool {
        guard environment == .production, !transition.isEmpty else { return false }
        for event in transition {
            guard event.environment == environment.rawValue,
                  let body = encodeBatch(batchId: UUID().uuidString.lowercased(), events: [event]),
                  body.count <= maxBatchBytes else { return false }
        }
        loadIfNeeded()
        events.append(contentsOf: transition)
        persist()

        guard autoFlushEnabled else { return true }
        if shouldFlushImmediately() {
            cancelDebounceTimer()
            triggerImmediateFlush()
        } else {
            scheduleDebounceFlush()
        }
        return true
    }

    /// Number of queued (unacknowledged) events currently persisted.
    public func queuedEventCount() -> Int {
        guard environment == .production else { return 0 }
        loadIfNeeded()
        return events.count
    }

    /// Snapshot of currently queued events (oldest first).
    public func queuedEvents() -> [ScreenTelemetryEvent] {
        guard environment == .production else { return [] }
        loadIfNeeded()
        return events
    }

    /// Flushes queued telemetry batches to `POST /v1/telemetry/batch`.
    /// Set `respectBackoff: true` for background/automatic triggers so active retry backoff is honored.
    public func flush(respectBackoff: Bool = false) async {
        guard environment == .production else { return }
        loadIfNeeded()

        if isFlushing {
            flushRequestedWhileRunning = true
            if !respectBackoff {
                bypassBackoffOnFollowUp = true
            }
            await withCheckedContinuation { continuation in
                flushWaiters.append(continuation)
            }
            return
        }

        if respectBackoff, let retryAt = nextRetryAt, nowProvider() < retryAt {
            return
        }
        if !respectBackoff {
            clearBackoffTimer()
            nextRetryAt = nil
        }

        cancelDebounceTimer()
        isFlushing = true
        defer {
            isFlushing = false
            flushRequestedWhileRunning = false
            bypassBackoffOnFollowUp = false
            let waiters = flushWaiters
            flushWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        let flushGeneration = resetGeneration
        var honorBackoff = respectBackoff
        while !Task.isCancelled && resetGeneration == flushGeneration {
            loadIfNeeded()
            if events.isEmpty {
                if pendingBatch != nil {
                    pendingBatch = nil
                    persist()
                }
                break
            }

            if honorBackoff, let retryAt = nextRetryAt, nowProvider() < retryAt {
                break
            }

            guard let batch = nextBatchToSend() else {
                break
            }

            let outcome = await sendAndHandleBatch(batchId: batch.batchId, batchEvents: batch.events)
            switch outcome {
            case .accepted, .permanentReject:
                continue
            case .retryLater, .cancelled:
                if flushRequestedWhileRunning && bypassBackoffOnFollowUp && !Task.isCancelled {
                    flushRequestedWhileRunning = false
                    bypassBackoffOnFollowUp = false
                    clearBackoffTimer()
                    nextRetryAt = nil
                    honorBackoff = false
                    continue
                }
                return
            }
        }
    }

    /// Lifecycle hook invoked after a committed screen dismisses.
    public func handleScreenDismissed() async {
        cancelDebounceTimer()
        await flush(respectBackoff: true)
    }

    /// Lifecycle hook invoked when the host app transitions to background.
    public func handleAppBackgrounded() async {
        cancelDebounceTimer()
        await flush(respectBackoff: true)
    }

    /// Lifecycle hook invoked when connectivity returns; clears active backoff and retries immediately.
    public func handleNetworkRecovered() async {
        cancelDebounceTimer()
        clearBackoffTimer()
        nextRetryAt = nil
        await flush(respectBackoff: false)
    }

    /// Cancels scheduled debounce, immediate flush, and backoff timers without discarding queued events.
    public func cancelScheduledTasks() {
        cancelDebounceTimer()
        immediateFlushTask?.cancel()
        immediateFlushTask = nil
        clearBackoffTimer()
    }

    // MARK: - Request Building (Unsigned Policy)

    static func makeRequest(
        baseURL: URL,
        apiKey: String,
        body: Data,
        timeoutInterval: TimeInterval = 30
    ) throws -> URLRequest {
        guard EndpointSigningPolicy.forPath(batchPath) == .unsigned else {
            throw ScreenError.failed("Telemetry endpoint signing policy must be .unsigned.")
        }
        var request = URLRequest(url: baseURL.appendingPathComponent(batchPath))
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutInterval
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    static func formatISO8601UTC(_ timestamp: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    // MARK: - Batch Selection & Delivery

    private func nextBatchToSend() -> (batchId: String, events: [ScreenTelemetryEvent])? {
        if let pending = pendingBatch {
            let byId = Dictionary(uniqueKeysWithValues: events.map { ($0.eventId, $0) })
            let matched = pending.eventIds.compactMap { byId[$0] }
            if matched.count == pending.eventIds.count,
               !matched.isEmpty,
               matched.count <= maxBatchEvents,
               let body = encodeBatch(batchId: pending.batchId, events: matched),
               body.count <= maxBatchBytes {
                return (pending.batchId, matched)
            }
            pendingBatch = nil
            persist()
        }

        while !events.isEmpty {
            let batchId = UUID().uuidString.lowercased()
            var selected: [ScreenTelemetryEvent] = []
            selected.reserveCapacity(min(events.count, maxBatchEvents))

            for event in events {
                if selected.count >= maxBatchEvents {
                    break
                }
                let candidate = selected + [event]
                guard let encoded = encodeBatch(batchId: batchId, events: candidate) else {
                    break
                }
                if encoded.count <= maxBatchBytes {
                    selected = candidate
                } else {
                    break
                }
            }

            if selected.isEmpty {
                // Single oversized event cannot fit in the 32 KiB wire cap; drop to avoid stalling.
                events.removeFirst()
                persist()
                continue
            }

            pendingBatch = PendingBatchMetadata(
                batchId: batchId,
                eventIds: selected.map(\.eventId)
            )
            persist()
            return (batchId, selected)
        }
        return nil
    }

    private func sendAndHandleBatch(
        batchId: String,
        batchEvents: [ScreenTelemetryEvent]
    ) async -> SendOutcome {
        guard let body = encodeBatch(batchId: batchId, events: batchEvents),
              body.count <= maxBatchBytes else {
            if batchEvents.count > 1 {
                pendingBatch = nil
                persist()
                return await isolateInvalidEvents(in: batchEvents)
            }
            removeEvents(withIds: Set(batchEvents.map(\.eventId)))
            pendingBatch = nil
            persist()
            return .permanentReject
        }

        let gen = resetGeneration
        let responseResult = await performPOST(body: body)
        guard resetGeneration == gen else { return .cancelled }
        switch responseResult {
        case .cancelled:
            return .cancelled

        case .networkFailure:
            applyBackoff(retryAfterSeconds: nil)
            return .retryLater

        case .http(let statusCode, let retryAfterSeconds):
            if statusCode == 202 {
                removeEvents(withIds: Set(batchEvents.map(\.eventId)))
                if pendingBatch?.batchId == batchId {
                    pendingBatch = nil
                }
                consecutiveFailures = 0
                nextRetryAt = nil
                clearBackoffTimer()
                persist()
                return .accepted
            }

            if statusCode == 400 || statusCode == 422 || statusCode == 413 {
                if batchEvents.count > 1 {
                    pendingBatch = nil
                    persist()
                    return await isolateInvalidEvents(in: batchEvents)
                }
                removeEvents(withIds: Set(batchEvents.map(\.eventId)))
                if pendingBatch?.batchId == batchId {
                    pendingBatch = nil
                }
                persist()
                return .permanentReject
            }

            // Never delete events on non-202 (429, 5xx, 200, 401, 403, etc.).
            // Retain `pendingBatch` so retrying the unchanged batch reuses the same `batchId`.
            applyBackoff(retryAfterSeconds: retryAfterSeconds)
            return .retryLater
        }
    }

    private func isolateInvalidEvents(in batchEvents: [ScreenTelemetryEvent]) async -> SendOutcome {
        var sawOutcome = false
        for event in batchEvents {
            guard !Task.isCancelled else { return .cancelled }
            guard events.contains(where: { $0.eventId == event.eventId }) else {
                continue
            }

            let singleBatchId = UUID().uuidString.lowercased()
            guard let body = encodeBatch(batchId: singleBatchId, events: [event]),
                  body.count <= maxBatchBytes else {
                removeEvents(withIds: [event.eventId])
                pendingBatch = nil
                persist()
                sawOutcome = true
                continue
            }

            pendingBatch = PendingBatchMetadata(batchId: singleBatchId, eventIds: [event.eventId])
            persist()

            let gen = resetGeneration
            let responseResult = await performPOST(body: body)
            guard resetGeneration == gen else { return .cancelled }
            switch responseResult {
            case .cancelled:
                return .cancelled

            case .networkFailure:
                applyBackoff(retryAfterSeconds: nil)
                return .retryLater

            case .http(let statusCode, let retryAfterSeconds):
                if statusCode == 202 {
                    removeEvents(withIds: [event.eventId])
                    pendingBatch = nil
                    consecutiveFailures = 0
                    nextRetryAt = nil
                    clearBackoffTimer()
                    persist()
                    sawOutcome = true
                } else if statusCode == 400 || statusCode == 422 || statusCode == 413 {
                    removeEvents(withIds: [event.eventId])
                    pendingBatch = nil
                    persist()
                    sawOutcome = true
                } else {
                    applyBackoff(retryAfterSeconds: retryAfterSeconds)
                    return .retryLater
                }
            }
        }
        return sawOutcome ? .permanentReject : .accepted
    }

    private enum TransportOutcome {
        case http(statusCode: Int, retryAfterSeconds: TimeInterval?)
        case networkFailure
        case cancelled
    }

    private func performPOST(body: Data) async -> TransportOutcome {
        let request: URLRequest
        do {
            request = try Self.makeRequest(baseURL: baseURL, apiKey: apiKey, body: body)
        } catch {
            return .networkFailure
        }

        do {
            let (_, response) = try await transport(request)
            let retryAfter = Self.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
            return .http(statusCode: response.statusCode, retryAfterSeconds: retryAfter)
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch {
            return .networkFailure
        }
    }

    // MARK: - Scheduling & Backoff

    private func shouldFlushImmediately() -> Bool {
        if events.count >= maxBatchEvents {
            return true
        }
        let sampleBatchId = UUID().uuidString.lowercased()
        guard let encoded = encodeBatch(batchId: sampleBatchId, events: Array(events.prefix(maxBatchEvents))) else {
            return false
        }
        return encoded.count >= maxBatchBytes
    }

    private func scheduleDebounceFlush() {
        cancelDebounceTimer()
        let taskId = UUID()
        let interval = debounceInterval
        let sleepFn = sleep
        let task = Task { [weak self] in
            do {
                if interval > 0 {
                    try await sleepFn(interval)
                }
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await Self.$currentTimerTaskId.withValue(taskId) {
                await self.flush(respectBackoff: true)
            }
        }
        debounceTask = (id: taskId, task: task)
    }

    private func triggerImmediateFlush() {
        if isFlushing {
            flushRequestedWhileRunning = true
            return
        }
        immediateFlushTask?.cancel()
        immediateFlushTask = Task { [weak self] in
            guard let self else { return }
            await self.flush(respectBackoff: true)
        }
    }

    private func applyBackoff(retryAfterSeconds: TimeInterval?) {
        if consecutiveFailures < Int.max { consecutiveFailures += 1 }
        let exponent = Double(max(0, consecutiveFailures - 1))
        let rawBackoff = min(maxBackoffSeconds, baseBackoffSeconds * pow(2.0, exponent))
        let jitter = max(-0.25, min(0.25, jitterProvider()))
        var delay = max(0.001, rawBackoff * (1.0 + jitter))
        if let retryAfterSeconds, retryAfterSeconds.isFinite, retryAfterSeconds > 0 {
            delay = max(delay, min(Self.maxRetryAfterSeconds, retryAfterSeconds))
        }
        nextRetryAt = nowProvider() + delay
        persist()
        scheduleBackoffTimer(delay: delay)
    }

    private func scheduleBackoffTimer(delay: TimeInterval) {
        guard autoFlushEnabled else { return }
        clearBackoffTimer()
        let taskId = UUID()
        let sleepFn = sleep
        let task = Task { [weak self] in
            do {
                try await sleepFn(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await Self.$currentTimerTaskId.withValue(taskId) {
                await self.flush(respectBackoff: true)
            }
        }
        backoffTask = (id: taskId, task: task)
    }

    private func cancelDebounceTimer() {
        if let current = debounceTask, current.id != Self.currentTimerTaskId {
            current.task.cancel()
        }
        debounceTask = nil
    }

    private func clearBackoffTimer() {
        if let current = backoffTask, current.id != Self.currentTimerTaskId {
            current.task.cancel()
        }
        backoffTask = nil
    }

    private static func parseRetryAfter(_ header: String?) -> TimeInterval? {
        guard let trimmed = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let seconds = TimeInterval(trimmed),
              seconds.isFinite,
              seconds > 0 else {
            return nil
        }
        return seconds
    }

    // MARK: - Persistence & Eviction

    private func removeEvents(withIds ids: Set<String>) {
        events.removeAll { ids.contains($0.eventId) }
    }

    private func encodeBatch(batchId: String, events batchEvents: [ScreenTelemetryEvent]) -> Data? {
        try? encoder.encode(ScreenTelemetryBatchRequest(batchId: batchId, events: batchEvents))
    }

    private func encodePersistedWithinByteCap() -> Data? {
        let pendingIds = Set(pendingBatch?.eventIds ?? [])
        var droppedPending = false

        while let data = try? encoder.encode(PersistedQueue(queue: self)) {
            if data.count <= maxQueueBytes {
                if droppedPending {
                    pendingBatch = nil
                    return try? encoder.encode(PersistedQueue(queue: self))
                }
                return data
            }
            if events.isEmpty {
                if pendingBatch != nil {
                    pendingBatch = nil
                    droppedPending = false
                    continue
                }
                return nil
            }
            if let nonPendingIndex = events.firstIndex(where: { !pendingIds.contains($0.eventId) }) {
                events.remove(at: nonPendingIndex)
            } else {
                events.removeFirst()
                droppedPending = true
            }
        }
        return nil
    }

    private func loadIfNeeded() {
        guard !loaded else { return }

        let url = namespace.telemetryQueueFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            loaded = true
            return
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            loaded = true
            try? FileManager.default.removeItem(at: url)
            return
        } catch {
            // Preserve the persisted file and keep `loaded = false` on transient or permission-related read errors.
            return
        }

        var record: PersistedQueue
        do {
            record = try decoder.decode(PersistedQueue.self, from: data)
        } catch is DecodingError {
            loaded = true
            try? FileManager.default.removeItem(at: url)
            return
        } catch {
            return
        }

        loaded = true
        guard record.apiKeySha256 == namespace.apiKeySha256,
              record.environment == environment else {
            try? FileManager.default.removeItem(at: url)
            return
        }

        record.events = record.events.compactMap { $0.restoredForDelivery() }
        let hadBufferedEvents = !events.isEmpty
        if hadBufferedEvents {
            var seen = Set<String>()
            var merged: [ScreenTelemetryEvent] = []
            merged.reserveCapacity(record.events.count + events.count)
            for event in record.events where seen.insert(event.eventId).inserted {
                merged.append(event)
            }
            for event in events where seen.insert(event.eventId).inserted {
                merged.append(event)
            }
            events = merged
        } else {
            events = record.events
        }
        pendingBatch = record.pendingBatch ?? pendingBatch
        if !events.isEmpty {
            consecutiveFailures = max(0, record.consecutiveFailures)
            if let retryAt = record.nextRetryAtEpochSeconds {
                let now = nowProvider()
                let remaining = retryAt - now
                // Bound restored delays just like fresh ones, including after a device clock rollback.
                if remaining > 0 {
                    let delay = min(remaining, max(Self.maxRetryAfterSeconds, maxBackoffSeconds * 1.25))
                    nextRetryAt = now + delay
                    scheduleBackoffTimer(delay: delay)
                }
            }
        }
        if hadBufferedEvents {
            persist()
        }
    }

    private func persist() {
        guard environment == .production, loaded else { return }
        guard let data = encodePersistedWithinByteCap() else { return }
        try? ScreenStorageNamespace.writeAtomically(
            data,
            to: namespace.telemetryQueueFileURL,
            in: namespace.rootDirectory,
            tempPrefix: ".telemetry-tmp-"
        )
    }
}
