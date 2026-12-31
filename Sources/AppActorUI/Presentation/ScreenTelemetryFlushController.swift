import Foundation
import os
import AppActorScreens
#if canImport(Network)
import Network
#endif
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

/// Flushes queued screen telemetry on startup, backgrounding, and reconnect.
final class ScreenTelemetryFlushController: Sendable {
    enum FlushMode: Equatable, Sendable {
        case respectBackoff
        case force
        case networkRecovered
    }

    private struct State {
        var isStarted = false
        var isStopped = false
        var wasUnsatisfied = false
        var observer: NSObjectProtocol?
        #if canImport(Network)
        var monitor: NWPathMonitor?
        #endif
        var startupTask: Task<Void, Never>?
        var backgroundTask: Task<Void, Never>?
        var networkTask: Task<Void, Never>?
    }

    private let flushHandler: @Sendable (FlushMode) async -> Void
    // The opaque notification token is installed and detached only under this lock.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    #if canImport(Network)
    private let monitorQueue = DispatchQueue(label: "com.appactor.screens.telemetry.path-monitor")
    #endif

    convenience init(queue: ScreenTelemetryQueue) {
        self.init { mode in
            switch mode {
            case .respectBackoff:
                await queue.flush(respectBackoff: true)
            case .force:
                await queue.flush(respectBackoff: false)
            case .networkRecovered:
                await queue.handleNetworkRecovered()
            }
        }
    }

    init(flushHandler: @escaping @Sendable (FlushMode) async -> Void) {
        self.flushHandler = flushHandler
    }

    deinit {
        stop()
    }

    /// Starts lifecycle observation and runs an initial flush.
    func start() {
        let shouldStart = state.withLock { s -> Bool in
            guard !s.isStarted, !s.isStopped else { return false }
            s.isStarted = true
            return true
        }
        guard shouldStart else { return }

        let startupTask = Task { [flushHandler] in
            await flushHandler(.respectBackoff)
        }
        state.withLock { s in
            if s.isStopped {
                startupTask.cancel()
            } else {
                s.startupTask = startupTask
            }
        }

        #if os(iOS) && canImport(UIKit)
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDidEnterBackground()
        }
        let keepObserver = state.withLockUnchecked { s -> Bool in
            guard !s.isStopped else { return false }
            s.observer = observer
            return true
        }
        if !keepObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        #endif

        #if canImport(Network)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handleNetworkPathSatisfied(path.status == .satisfied)
        }
        let keepMonitor = state.withLock { s -> Bool in
            guard !s.isStopped else { return false }
            s.monitor = monitor
            return true
        }
        if keepMonitor {
            monitor.start(queue: monitorQueue)
        } else {
            monitor.cancel()
        }
        #endif
    }

    /// Stops observers and cancels pending flush tasks.
    func stop() {
        let resources = state.withLockUnchecked { s -> (
            observer: NSObjectProtocol?,
            monitor: AnyObject?,
            tasks: [Task<Void, Never>]
        ) in
            s.isStopped = true
            let observer = s.observer
            s.observer = nil
            #if canImport(Network)
            let monitor: AnyObject? = s.monitor
            s.monitor = nil
            #else
            let monitor: AnyObject? = nil
            #endif
            var tasks: [Task<Void, Never>] = []
            if let t = s.startupTask { tasks.append(t); s.startupTask = nil }
            if let t = s.backgroundTask { tasks.append(t); s.backgroundTask = nil }
            if let t = s.networkTask { tasks.append(t); s.networkTask = nil }
            return (observer, monitor, tasks)
        }

        if let observer = resources.observer {
            NotificationCenter.default.removeObserver(observer)
        }
        #if canImport(Network)
        if let monitor = resources.monitor as? NWPathMonitor {
            monitor.cancel()
        }
        #endif
        for task in resources.tasks {
            task.cancel()
        }
    }

    /// Flushes queued telemetry when the app enters the background.
    @discardableResult
    func handleDidEnterBackground() -> Task<Void, Never>? {
        let isActive = state.withLock { !$0.isStopped }
        guard isActive else { return nil }

        #if os(iOS) && canImport(UIKit)
        let taskIdLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
        let endOnce: @Sendable () -> Void = {
            let id = taskIdLock.withLock { current -> UIBackgroundTaskIdentifier in
                let captured = current
                current = .invalid
                return captured
            }
            guard id != .invalid else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(id)
                }
            } else {
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        }
        let taskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let beginTask: @Sendable () -> UIBackgroundTaskIdentifier = {
            MainActor.assumeIsolated {
                UIApplication.shared.beginBackgroundTask(withName: "AppActorScreenTelemetryFlush") {
                    taskBox.withLock { $0?.cancel() }
                    endOnce()
                }
            }
        }
        let acquiredId: UIBackgroundTaskIdentifier = Thread.isMainThread
            ? beginTask()
            : DispatchQueue.main.sync(execute: beginTask)
        taskIdLock.withLock { $0 = acquiredId }
        let task = Task { [flushHandler] in
            defer { endOnce() }
            await flushHandler(.force)
        }
        taskBox.withLock { $0 = task }
        #else
        let task = Task { [flushHandler] in
            await flushHandler(.force)
        }
        #endif

        let keepTask = state.withLock { s -> Bool in
            guard !s.isStopped else { return false }
            s.backgroundTask = task
            return true
        }
        if !keepTask {
            task.cancel()
            return nil
        }
        return task
    }

    /// Flushes when connectivity recovers after being offline.
    @discardableResult
    func handleNetworkPathSatisfied(_ isSatisfied: Bool) -> Task<Void, Never>? {
        let shouldFlush = state.withLock { s -> Bool in
            guard !s.isStopped else { return false }
            if !isSatisfied {
                s.wasUnsatisfied = true
                return false
            }
            guard s.wasUnsatisfied else {
                return false
            }
            s.wasUnsatisfied = false
            return true
        }
        guard shouldFlush else { return nil }

        let task = Task { [flushHandler] in
            await flushHandler(.networkRecovered)
        }
        let keepTask = state.withLock { s -> Bool in
            guard !s.isStopped else { return false }
            s.networkTask = task
            return true
        }
        if !keepTask {
            task.cancel()
            return nil
        }
        return task
    }
}
