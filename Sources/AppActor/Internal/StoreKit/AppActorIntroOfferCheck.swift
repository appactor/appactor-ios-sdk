import Foundation
import os

/// Packages in the same subscription group share a single, transient check.
/// The lock also covers synchronous reads of packages already handed to the app.
final class AppActorIntroOfferCheck: Sendable {
    private let eligible = OSAllocatedUnfairLock(initialState: false)
    private let task: Task<Void, Never>

    init(priority: TaskPriority, check: @escaping @Sendable () async -> Bool) {
        let eligible = self.eligible
        task = Task(priority: priority) {
            guard !Task.isCancelled else { return }
            let start = CFAbsoluteTimeGetCurrent()
            let result = await check()
            eligible.withLock { value in
                if !Task.isCancelled { value = result }
            }
            guard !Task.isCancelled else { return }
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            Log.offerings.debug("  ⏱ offerings/introEligibility: \(elapsed) ms (background, one group)")
        }
    }

    var isEligible: Bool { eligible.withLock { $0 } }

    func wait() async { await task.value }

    func invalidate() {
        task.cancel()
        eligible.withLock { $0 = false }
    }
}
