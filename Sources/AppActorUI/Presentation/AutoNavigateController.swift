import Foundation
import AppActorScreens

/// Monotonic, pause/resume-aware timer controller for `<AutoNavigate>`.
@MainActor
final class AutoNavigateController {
    typealias ClockMsProvider = @Sendable () -> Double
    typealias SleepMs = @Sendable (UInt64) async throws -> Void

    private let clockMs: ClockMsProvider
    private let sleepMs: SleepMs

    private var timerTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var startedAtMs: Double?
    private var onFire: (@MainActor ([String: JSONValue]) -> Void)?
    private var shouldDeferFire: (@MainActor () -> Bool)?
    private var action: [String: JSONValue] = [:]

    private(set) var screenId: String?
    private(set) var remainingMs: Double = 0
    private(set) var isPaused: Bool = false
    private(set) var hasFired: Bool = false
    private(set) var isActive: Bool = false

    init(
        clockMs: ClockMsProvider? = nil,
        sleepMs: @escaping SleepMs = { ms in
            try await Task.sleep(nanoseconds: ms * 1_000_000)
        }
    ) {
        if let clockMs {
            self.clockMs = clockMs
        } else {
            let origin = ContinuousClock.now
            self.clockMs = {
                let elapsed = origin.duration(to: ContinuousClock.now)
                let (seconds, attoseconds) = elapsed.components
                return (Double(seconds) * 1_000.0) + (Double(attoseconds) / 1_000_000_000_000_000.0)
            }
        }
        self.sleepMs = sleepMs
    }

    /// Convenience factory using a shared `ContinuousClock` origin.
    static func makeDefault() -> AutoNavigateController {
        AutoNavigateController()
    }

    /// Extracts delay in milliseconds from `ResolvedAutoNavigate` (`afterMs` preferred, else `after * 1000`).
    static func resolveDelayMs(from autoNavigate: ResolvedAutoNavigate) -> Double? {
        if let afterMs = autoNavigate.raw["afterMs"]?.doubleValue, afterMs.isFinite, afterMs >= 0 {
            return afterMs
        }
        if let afterSeconds = autoNavigate.after, afterSeconds.isFinite, afterSeconds >= 0 {
            return afterSeconds * 1_000.0
        }
        return nil
    }

    /// Starts (or replaces) the timer for `screen`. No-op if the screen has no valid `autoNavigate`.
    func start(
        for screen: ResolvedScreen,
        pausedInitially: Bool = false,
        shouldDeferFire: (@MainActor () -> Bool)? = nil,
        onFire: @escaping @MainActor ([String: JSONValue]) -> Void
    ) {
        cancel()
        guard let autoNav = screen.autoNavigate,
              let delayMs = Self.resolveDelayMs(from: autoNav) else {
            return
        }

        generation &+= 1
        self.screenId = screen.id
        self.action = autoNav.action
        self.shouldDeferFire = shouldDeferFire
        self.onFire = onFire
        self.remainingMs = delayMs
        self.hasFired = false
        self.isActive = true
        self.isPaused = pausedInitially

        if !pausedInitially {
            scheduleRun(generation: generation)
        }
    }

    /// Pauses the active timer, preserving remaining duration.
    func pause() {
        guard isActive, !hasFired, !isPaused else { return }
        if let startedAtMs {
            let elapsed = max(0, clockMs() - startedAtMs)
            remainingMs = max(0, remainingMs - elapsed)
        }
        startedAtMs = nil
        isPaused = true
        timerTask?.cancel()
        timerTask = nil
    }

    /// Resumes a paused timer for its remaining duration.
    func resume() {
        guard isActive, !hasFired, isPaused else { return }
        isPaused = false
        scheduleRun(generation: generation)
    }

    /// Cancels and invalidates the timer so it can never fire for the exited screen.
    func cancel() {
        generation &+= 1
        timerTask?.cancel()
        timerTask = nil
        startedAtMs = nil
        onFire = nil
        shouldDeferFire = nil
        action = [:]
        screenId = nil
        remainingMs = 0
        isPaused = false
        isActive = false
    }

    private func scheduleRun(generation expectedGen: UInt64) {
        timerTask?.cancel()
        let waitMs = max(0, remainingMs)
        let sleepFn = sleepMs
        startedAtMs = clockMs()

        timerTask = Task { @MainActor [weak self] in
            if waitMs > 0 {
                let rounded = UInt64(waitMs.rounded(.up))
                do {
                    try await sleepFn(rounded)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.generation == expectedGen,
                  self.isActive,
                  !self.isPaused,
                  !self.hasFired else {
                return
            }
            if self.shouldDeferFire?() == true {
                self.remainingMs = 0
                self.startedAtMs = nil
                self.isPaused = true
                self.timerTask = nil
                return
            }
            self.hasFired = true
            self.isActive = false
            self.startedAtMs = nil
            self.remainingMs = 0
            let actionToRun = self.action
            let callback = self.onFire
            self.onFire = nil
            self.shouldDeferFire = nil
            self.timerTask = nil
            callback?(actionToRun)
        }
    }
}
