import Foundation
import os

/// Thread-safe single-completion coordinator for host-bridged async callbacks.
final class UIPluginPendingCalls<Value: Sendable>: Sendable {

    private enum SlotState: Sendable {
        case awaitingContinuation
        case waiting(CheckedContinuation<Value, Never>)
    }

    private struct Entry: Sendable {
        let actionId: String?
        let presentationId: String?
        let group: String?
        var state: SlotState
    }

    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    init() {}

    /// Registers a slot, attaches task cancellation cleanup, invokes `onRegistered`
    /// only after the continuation is safely installed, and awaits a single completion.
    /// Returning `false` from `onRegistered` immediately resolves with `defaultValue`.
    func awaitResult(
        callId: String,
        actionId: String? = nil,
        presentationId: String? = nil,
        group: String? = nil,
        defaultValue: Value,
        onRegistered: @Sendable () -> Bool
    ) async -> Value {
        entries.withLock { map in
            map[callId] = Entry(
                actionId: actionId,
                presentationId: presentationId,
                group: group,
                state: .awaitingContinuation
            )
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldEmit = entries.withLock { map -> Bool in
                    guard var entry = map[callId] else {
                        return false
                    }
                    entry.state = .waiting(continuation)
                    map[callId] = entry
                    return true
                }

                guard shouldEmit else {
                    continuation.resume(returning: defaultValue)
                    return
                }

                if !onRegistered() {
                    _ = complete(callId: callId, actionId: actionId, result: defaultValue)
                }
            }
        } onCancel: {
            _ = cancel(callId: callId, defaultValue: defaultValue)
        }
    }

    /// Completes the pending call matching `callId` (and `actionId`, if supplied).
    /// Returns `true` only for the first matching completion on a live waiting slot.
    @discardableResult
    func complete(callId: String, actionId: String? = nil, result: Value) -> Bool {
        let continuation = entries.withLock { map -> CheckedContinuation<Value, Never>? in
            guard let entry = map[callId] else {
                return nil
            }
            if let expected = entry.actionId, let provided = actionId, expected != provided {
                return nil
            }
            guard case .waiting(let continuation) = entry.state else {
                return nil
            }
            map.removeValue(forKey: callId)
            return continuation
        }
        guard let continuation else { return false }
        continuation.resume(returning: result)
        return true
    }

    /// Cancels a single pending call and removes its slot immediately.
    @discardableResult
    func cancel(callId: String, defaultValue: Value) -> Bool {
        let removed = entries.withLock { map -> Entry? in
            map.removeValue(forKey: callId)
        }
        guard let removed else { return false }
        if case .waiting(let continuation) = removed.state {
            continuation.resume(returning: defaultValue)
        }
        return true
    }

    /// Cancels all pending calls associated with a presentation identifier.
    func cancel(presentationId: String, defaultValue: Value) {
        let waiting = entries.withLock { map -> [CheckedContinuation<Value, Never>] in
            let matchingKeys = map.compactMap { key, entry in
                entry.presentationId == presentationId ? key : nil
            }
            var continuations: [CheckedContinuation<Value, Never>] = []
            for key in matchingKeys {
                if let entry = map.removeValue(forKey: key), case .waiting(let continuation) = entry.state {
                    continuations.append(continuation)
                }
            }
            return continuations
        }
        for continuation in waiting {
            continuation.resume(returning: defaultValue)
        }
    }

    /// Cancels all pending calls belonging to a named group (such as an unregistered action).
    func cancel(group: String, defaultValue: Value) {
        let waiting = entries.withLock { map -> [CheckedContinuation<Value, Never>] in
            let matchingKeys = map.compactMap { key, entry in
                entry.group == group ? key : nil
            }
            var continuations: [CheckedContinuation<Value, Never>] = []
            for key in matchingKeys {
                if let entry = map.removeValue(forKey: key), case .waiting(let continuation) = entry.state {
                    continuations.append(continuation)
                }
            }
            return continuations
        }
        for continuation in waiting {
            continuation.resume(returning: defaultValue)
        }
    }

    /// Cancels and removes every pending call.
    func cancelAll(defaultValue: Value) {
        let waiting = entries.withLock { map -> [CheckedContinuation<Value, Never>] in
            let all = Array(map.values)
            map.removeAll()
            return all.compactMap { entry in
                if case .waiting(let continuation) = entry.state {
                    return continuation
                }
                return nil
            }
        }
        for continuation in waiting {
            continuation.resume(returning: defaultValue)
        }
    }

    var pendingCount: Int {
        entries.withLock { $0.count }
    }
}
