import Foundation
@_spi(AppActorScreens) import AppActor

/// Handle representing an in-flight frequency-cap slot guarded by a monotonic lease.
public struct FrequencyReservation: Sendable, Equatable {
    public let reservationId: UUID
    public let campaignId: String
    public let leaseExpiresMonotonic: TimeInterval

    public init(reservationId: UUID, campaignId: String, leaseExpiresMonotonic: TimeInterval) {
        self.reservationId = reservationId
        self.campaignId = campaignId
        self.leaseExpiresMonotonic = leaseExpiresMonotonic
    }
}

/// Atomic rolling-window frequency-cap store persisted per `(apiKeySha256, environment)` in `frequency.json`.
///
/// Active in-memory reservations use a monotonic lease (default `30.0s` via `AppActorClock.monotonicSeconds()`)
/// so a crash or forgotten release never permanently burns a frequency-cap slot.
public actor PlacementFrequencyStore {
    public static let defaultLeaseDuration: TimeInterval = 30.0

    private struct PersistedFrequencyRecord: Codable, Sendable {
        let apiKeySha256: String
        let environment: ScreenEnvironment
        /// `campaignId -> wall timestamps (epoch seconds)`
        let impressions: [String: [TimeInterval]]
    }

    private struct ActiveReservation {
        let reservation: FrequencyReservation
        let windowSeconds: Int?
    }

    private let namespace: ScreenStorageNamespace
    private let leaseDuration: TimeInterval
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var loaded = false
    private var impressions: [String: [TimeInterval]] = [:]
    private var activeReservations: [UUID: ActiveReservation] = [:]
    private let resetRegistration = ScreensResetRegistration()

    public init(
        namespace: ScreenStorageNamespace,
        leaseDuration: TimeInterval = PlacementFrequencyStore.defaultLeaseDuration
    ) {
        self.namespace = namespace
        self.leaseDuration = max(0.001, leaseDuration)
        resetRegistration.register { [weak self] apiKeySha256 in
            await self?.handleReset(apiKeySha256: apiKeySha256)
        }
    }

    func handleReset(apiKeySha256: String?) {
        guard apiKeySha256 == nil || apiKeySha256 == namespace.apiKeySha256 else { return }
        impressions.removeAll()
        activeReservations.removeAll()
        loaded = false
        try? FileManager.default.removeItem(at: namespace.frequencyFileURL)
    }

    /// Returns effective impression counts (committed within `[now - windowSeconds, now]` plus unexpired
    /// in-memory reservations) for every capped campaign without creating a reservation.
    public func activeImpressions(
        for campaigns: [PublicScreenManifestCampaign],
        now: TimeInterval? = nil,
        monotonicNow: TimeInterval? = nil
    ) -> [String: Int] {
        let effectiveNow = now ?? AppActorClock.calibratedTimestamp()
        let effectiveMonotonic = monotonicNow ?? AppActorClock.monotonicSeconds()
        loadIfNeeded()
        pruneExpiredReservations(monotonicNow: effectiveMonotonic)

        var counts: [String: Int] = [:]
        for campaign in campaigns {
            guard let cap = campaign.frequencyCap else { continue }
            guard cap.maxImpressions > 0, cap.windowSeconds > 0 else {
                counts[campaign.id] = 0
                continue
            }
            counts[campaign.id] = effectiveCount(
                campaignId: campaign.id,
                windowSeconds: cap.windowSeconds,
                now: effectiveNow
            )
        }
        return counts
    }

    /// Atomically attempts to reserve one impression slot for `campaign`.
    /// Returns `nil` when a capped campaign has non-positive cap parameters or has reached `maxImpressions`.
    public func reserve(
        campaign: PublicScreenManifestCampaign,
        now: TimeInterval? = nil,
        monotonicNow: TimeInterval? = nil
    ) -> FrequencyReservation? {
        let effectiveNow = now ?? AppActorClock.calibratedTimestamp()
        let effectiveMonotonic = monotonicNow ?? AppActorClock.monotonicSeconds()
        loadIfNeeded()
        pruneExpiredReservations(monotonicNow: effectiveMonotonic)

        let windowSeconds: Int?
        if let cap = campaign.frequencyCap {
            guard cap.maxImpressions > 0, cap.windowSeconds > 0 else {
                return nil
            }
            let current = effectiveCount(
                campaignId: campaign.id,
                windowSeconds: cap.windowSeconds,
                now: effectiveNow
            )
            guard current < cap.maxImpressions else {
                return nil
            }
            windowSeconds = cap.windowSeconds
        } else {
            windowSeconds = nil
        }

        let reservation = FrequencyReservation(
            reservationId: UUID(),
            campaignId: campaign.id,
            leaseExpiresMonotonic: effectiveMonotonic + leaseDuration
        )
        activeReservations[reservation.reservationId] = ActiveReservation(
            reservation: reservation,
            windowSeconds: windowSeconds
        )
        return reservation
    }

    /// Returns `true` when `reservationId` is still present and unexpired at `monotonicNow`.
    public func hasActiveReservation(
        id reservationId: UUID,
        monotonicNow: TimeInterval? = nil
    ) -> Bool {
        pruneExpiredReservations(monotonicNow: monotonicNow ?? AppActorClock.monotonicSeconds())
        return activeReservations[reservationId] != nil
    }

    /// Idempotently commits an active, unexpired reservation, appending `now` once and pruning expired timestamps.
    /// Returns `false` if the reservation was already committed, released, or expired.
    @discardableResult
    public func commit(
        reservationId: UUID,
        now: TimeInterval? = nil,
        monotonicNow: TimeInterval? = nil
    ) throws -> Bool {
        let effectiveNow = now ?? AppActorClock.calibratedTimestamp()
        let effectiveMonotonic = monotonicNow ?? AppActorClock.monotonicSeconds()
        loadIfNeeded()
        pruneExpiredReservations(monotonicNow: effectiveMonotonic)

        guard let active = activeReservations.removeValue(forKey: reservationId) else {
            return false
        }
        guard let windowSeconds = active.windowSeconds else {
            return true
        }
        guard effectiveNow.isFinite else {
            return false
        }

        let campaignId = active.reservation.campaignId
        let cutoff = effectiveNow - Double(windowSeconds)
        var updated = impressions
        var timestamps = (updated[campaignId] ?? []).filter { $0.isFinite && $0 >= cutoff }
        timestamps.append(effectiveNow)
        timestamps.sort()
        updated[campaignId] = timestamps

        let record = PersistedFrequencyRecord(
            apiKeySha256: namespace.apiKeySha256,
            environment: namespace.environment,
            impressions: updated
        )
        let data = try encoder.encode(record)
        try ScreenStorageNamespace.writeAtomically(
            data,
            to: namespace.frequencyFileURL,
            in: namespace.rootDirectory,
            tempPrefix: ".frequency-tmp-"
        )
        impressions = updated
        return true
    }

    /// Idempotently releases an active reservation without recording an impression.
    public func release(reservationId: UUID) {
        activeReservations.removeValue(forKey: reservationId)
    }

    /// Removes one committed impression matching `timestamp` to roll back a failed sticky persistence.
    public func rollbackImpression(campaignId: String, timestamp: TimeInterval) {
        loadIfNeeded()
        guard var timestamps = impressions[campaignId],
              let idx = timestamps.firstIndex(of: timestamp) else {
            return
        }
        timestamps.remove(at: idx)
        var updated = impressions
        if timestamps.isEmpty {
            updated.removeValue(forKey: campaignId)
        } else {
            updated[campaignId] = timestamps
        }
        let record = PersistedFrequencyRecord(
            apiKeySha256: namespace.apiKeySha256,
            environment: namespace.environment,
            impressions: updated
        )
        guard let data = try? encoder.encode(record) else { return }
        if (try? ScreenStorageNamespace.writeAtomically(
            data,
            to: namespace.frequencyFileURL,
            in: namespace.rootDirectory,
            tempPrefix: ".frequency-tmp-"
        )) != nil {
            impressions = updated
        }
    }

    /// Returns persisted committed timestamps for `campaignId` (primarily for diagnostics/tests).
    public func committedTimestamps(campaignId: String) -> [TimeInterval] {
        loadIfNeeded()
        return impressions[campaignId] ?? []
    }

    private func effectiveCount(campaignId: String, windowSeconds: Int, now: TimeInterval) -> Int {
        let lowerBound = now - Double(windowSeconds)
        let committedCount = (impressions[campaignId] ?? []).reduce(0) { count, ts in
            (ts.isFinite && ts >= lowerBound && ts <= now) ? count + 1 : count
        }
        let reservedCount = activeReservations.values.reduce(0) { count, entry in
            entry.reservation.campaignId == campaignId ? count + 1 : count
        }
        return committedCount + reservedCount
    }

    private func pruneExpiredReservations(monotonicNow: TimeInterval) {
        activeReservations = activeReservations.filter { _, entry in
            monotonicNow < entry.reservation.leaseExpiresMonotonic
        }
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true

        let url = namespace.frequencyFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        guard let data = try? Data(contentsOf: url),
              let record = try? decoder.decode(PersistedFrequencyRecord.self, from: data),
              record.apiKeySha256 == namespace.apiKeySha256,
              record.environment == namespace.environment else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        impressions = record.impressions.mapValues { list in
            list.filter(\.isFinite).sorted()
        }
    }
}
