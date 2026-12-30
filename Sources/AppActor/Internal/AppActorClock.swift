import Foundation
import os

/// Maintains a thread-safe, bounded offset between device wall time and verified server time.
///
/// Server time is updated only from cryptographically verified responses (or validated server
/// timestamps) so local clock skew does not permanently lock out signature verification or
/// offline entitlement expiration checks.
@_spi(AppActorScreens)
public enum AppActorClock {
    /// Minimum plausible Unix timestamp (2023-11-14T22:13:20Z).
    public static let minimumPlausibleTimestamp: TimeInterval = 1_700_000_000
    /// Maximum plausible Unix timestamp (2100-01-01T00:00:00Z).
    public static let maximumPlausibleTimestamp: TimeInterval = 4_102_444_800
    /// Maximum tolerated offset magnitude (10 years).
    public static let maxOffsetMagnitude: TimeInterval = 10 * 365 * 24 * 60 * 60

    private struct ClockState: Sendable {
        var offsetSeconds: TimeInterval = 0
        var anchorServerTimestamp: TimeInterval?
        var anchorUptime: TimeInterval?
        var calibrated: Bool = false
    }

    private static let stateLock = OSAllocatedUnfairLock(initialState: ClockState())
    private static let continuousOrigin = ContinuousClock().now

    /// Returns elapsed monotonic seconds including device sleep time via `ContinuousClock`,
    /// avoiding boot-time privacy API usage and sleep pauses.
    public static func monotonicSeconds() -> TimeInterval {
        let elapsed = continuousOrigin.duration(to: ContinuousClock().now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000.0
    }

    private static let httpDateFormatters: [DateFormatter] = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        return formats.map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
    }()

    /// Returns the calibrated current `Date`, anchored to the monotonic continuous clock once calibrated.
    public static func calibratedNow(
        deviceNow: Date = Date(),
        uptime: TimeInterval = AppActorClock.monotonicSeconds()
    ) -> Date {
        stateLock.withLock { state in
            guard state.calibrated,
                  let anchorServer = state.anchorServerTimestamp,
                  let anchorUptime = state.anchorUptime else {
                return deviceNow
            }
            let elapsed = uptime.isFinite ? max(0, uptime - anchorUptime) : 0
            return Date(timeIntervalSince1970: anchorServer + elapsed)
        }
    }

    /// Returns the calibrated Unix timestamp in seconds, anchored to the monotonic continuous clock once calibrated.
    public static func calibratedTimestamp(
        deviceNow: TimeInterval = Date().timeIntervalSince1970,
        uptime: TimeInterval = AppActorClock.monotonicSeconds()
    ) -> TimeInterval {
        stateLock.withLock { state in
            guard state.calibrated,
                  let anchorServer = state.anchorServerTimestamp,
                  let anchorUptime = state.anchorUptime else {
                return deviceNow
            }
            let elapsed = uptime.isFinite ? max(0, uptime - anchorUptime) : 0
            return anchorServer + elapsed
        }
    }

    /// Current server-minus-device offset in seconds captured at the last calibration.
    public static func currentOffset() -> TimeInterval {
        stateLock.withLock { $0.offsetSeconds }
    }

    /// Whether the clock has been calibrated from at least one verified server timestamp.
    public static func hasCalibrated() -> Bool {
        stateLock.withLock { $0.calibrated }
    }

    /// Updates the monotonic server clock anchor when `serverTimestamp` passes sanity bounds.
    ///
    /// Returns `true` if calibration was applied, `false` if rejected.
    @discardableResult
    public static func calibrate(
        serverTimestamp: TimeInterval,
        deviceNow: TimeInterval = Date().timeIntervalSince1970,
        uptime: TimeInterval = AppActorClock.monotonicSeconds()
    ) -> Bool {
        guard serverTimestamp.isFinite,
              deviceNow.isFinite,
              uptime.isFinite,
              uptime >= 0,
              serverTimestamp >= minimumPlausibleTimestamp,
              serverTimestamp <= maximumPlausibleTimestamp else {
            return false
        }
        let candidateOffset = serverTimestamp - deviceNow
        guard abs(candidateOffset) <= maxOffsetMagnitude else {
            return false
        }
        stateLock.withLock { state in
            state.offsetSeconds = candidateOffset
            state.anchorServerTimestamp = serverTimestamp
            state.anchorUptime = uptime
            state.calibrated = true
        }
        return true
    }

    /// Parses an HTTP `Date` header into a Unix timestamp in seconds.
    public static func parseHTTPDate(_ value: String?) -> TimeInterval? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return stateLock.withLock { _ in
            for formatter in httpDateFormatters {
                if let date = formatter.date(from: trimmed) {
                    return date.timeIntervalSince1970
                }
            }
            return nil
        }
    }

    /// Resets any calibrated offset and monotonic anchor (primarily for unit tests and SDK reset).
    public static func reset() {
        stateLock.withLock { state in
            state.offsetSeconds = 0
            state.anchorServerTimestamp = nil
            state.anchorUptime = nil
            state.calibrated = false
        }
    }
}
