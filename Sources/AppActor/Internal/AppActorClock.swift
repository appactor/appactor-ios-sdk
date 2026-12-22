import Foundation
import os

/// Maintains a thread-safe, bounded offset between device wall time and verified server time.
///
/// Server time is updated only from cryptographically verified responses (or validated server
/// timestamps) so local clock skew does not permanently lock out signature verification or
/// offline entitlement expiration checks.
enum AppActorClock {
    /// Minimum plausible Unix timestamp (2023-11-14T22:13:20Z).
    static let minimumPlausibleTimestamp: TimeInterval = 1_700_000_000
    /// Maximum plausible Unix timestamp (2100-01-01T00:00:00Z).
    static let maximumPlausibleTimestamp: TimeInterval = 4_102_444_800
    /// Maximum tolerated offset magnitude (10 years).
    static let maxOffsetMagnitude: TimeInterval = 10 * 365 * 24 * 60 * 60

    private struct ClockState: Sendable {
        var offsetSeconds: TimeInterval = 0
        var calibrated: Bool = false
    }

    private static let stateLock = OSAllocatedUnfairLock(initialState: ClockState())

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

    /// Returns the calibrated current `Date`.
    static func calibratedNow(deviceNow: Date = Date()) -> Date {
        let offset = currentOffset()
        return deviceNow.addingTimeInterval(offset)
    }

    /// Returns the calibrated Unix timestamp in seconds.
    static func calibratedTimestamp(deviceNow: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval {
        deviceNow + currentOffset()
    }

    /// Current server-minus-device offset in seconds.
    static func currentOffset() -> TimeInterval {
        stateLock.withLock { $0.offsetSeconds }
    }

    /// Whether the clock has been calibrated from at least one verified server timestamp.
    static func hasCalibrated() -> Bool {
        stateLock.withLock { $0.calibrated }
    }

    /// Updates clock offset when `serverTimestamp` passes sanity bounds.
    ///
    /// Returns `true` if calibration was applied, `false` if rejected.
    @discardableResult
    static func calibrate(
        serverTimestamp: TimeInterval,
        deviceNow: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        guard serverTimestamp.isFinite,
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
            state.calibrated = true
        }
        return true
    }

    /// Parses an HTTP `Date` header into a Unix timestamp in seconds.
    static func parseHTTPDate(_ value: String?) -> TimeInterval? {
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

    /// Resets any calibrated offset (primarily for unit tests and SDK reset).
    static func reset() {
        stateLock.withLock { state in
            state.offsetSeconds = 0
            state.calibrated = false
        }
    }
}
