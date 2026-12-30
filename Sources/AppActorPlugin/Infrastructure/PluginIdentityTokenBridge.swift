import Foundation
import os
import AppActor

enum PluginIdentityTokenBridgeError: LocalizedError, Sendable, Equatable {
    case noListener
    case timedOut
    case cancelled
    case providerError(String)

    var errorDescription: String? {
        switch self {
        case .noListener:
            return "No AppActorPluginDelegate is attached to handle identity_token_requested"
        case .timedOut:
            return "Timed out waiting for identity token response from host"
        case .cancelled:
            return "Identity token request was cancelled"
        case .providerError(let message):
            return message
        }
    }
}

private struct IdentityTokenRequestedEvent: Encodable, Sendable {
    let callId: String
    let forceRefresh: Bool
}

/// Thread-safe coordinator bridging `AppActorIdentityTokenProvider` callbacks to
/// the host via `identity_token_requested` events and `complete_identity_token_request`.
///
/// Guarantees single completion per `call_id`, enforces a request timeout (15s by default),
/// supports cooperative task cancellation, and never logs token values.
final class PluginIdentityTokenBridge: Sendable {

    static let eventName = "identity_token_requested"
    static let defaultTimeout: Duration = .seconds(15)
    static let shared = PluginIdentityTokenBridge()

    private enum SlotState: Sendable {
        case awaitingContinuation
        case waiting(CheckedContinuation<String?, Error>)
    }

    private struct Entry: Sendable {
        var state: SlotState
        var timeoutTask: Task<Void, Never>?
    }

    private struct State: Sendable {
        var isEnabled = false
        var timeout: Duration
        var pending: [String: Entry] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>

    init(timeout: Duration = defaultTimeout) {
        self.state = OSAllocatedUnfairLock(initialState: State(timeout: timeout))
    }

    /// Enables or disables the bridged identity token provider on `AppActor.shared`.
    @MainActor
    func setEnabled(_ enabled: Bool) {
        if enabled {
            state.withLock { $0.isEnabled = true }
            AppActor.shared.setIdentityTokenProvider { [weak self] forceRefresh in
                guard let self else {
                    throw PluginIdentityTokenBridgeError.cancelled
                }
                return try await self.requestToken(forceRefresh: forceRefresh)
            }
        } else {
            state.withLock { $0.isEnabled = false }
            AppActor.shared.setIdentityTokenProvider(nil)
            cancelAll()
        }
    }

    /// Clears the provider if this bridge installed it, and cancels all pending calls.
    @MainActor
    func disableIfEnabled() {
        let wasEnabled = state.withLock { state in
            defer { state.isEnabled = false }
            return state.isEnabled
        }
        if wasEnabled {
            AppActor.shared.setIdentityTokenProvider(nil)
        }
        cancelAll()
    }

    /// Requests a provider JWT from the attached `AppActorPluginDelegate`.
    func requestToken(forceRefresh: Bool) async throws -> String? {
        guard AppActorPlugin.shared.delegate != nil else {
            throw PluginIdentityTokenBridgeError.noListener
        }
        try Task.checkCancellation()

        let callId = UUID().uuidString.lowercased()
        let eventData = try AppActorPluginCoder.encoder.encode(
            IdentityTokenRequestedEvent(callId: callId, forceRefresh: forceRefresh)
        )
        let json = String(data: eventData, encoding: .utf8) ?? "{}"

        let timeout = state.withLock { state -> Duration in
            state.pending[callId] = Entry(state: .awaitingContinuation, timeoutTask: nil)
            return state.timeout
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldEmit = state.withLock { state -> Bool in
                    guard var entry = state.pending[callId] else {
                        return false
                    }
                    entry.state = .waiting(continuation)
                    state.pending[callId] = entry
                    return true
                }

                guard shouldEmit else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                guard let delegate = AppActorPlugin.shared.delegate else {
                    fail(callId: callId, error: PluginIdentityTokenBridgeError.noListener)
                    return
                }

                delegate.appActorPlugin(
                    AppActorPlugin.shared,
                    didReceiveEvent: Self.eventName,
                    withJson: json
                )

                // Avoid spawning a timer if the delegate completed synchronously.
                let stillPending = state.withLock { $0.pending[callId] != nil }
                guard stillPending else { return }

                let timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    self?.fail(callId: callId, error: PluginIdentityTokenBridgeError.timedOut)
                }

                let attached = state.withLock { state -> Bool in
                    guard var entry = state.pending[callId] else {
                        return false
                    }
                    entry.timeoutTask = timeoutTask
                    state.pending[callId] = entry
                    return true
                }
                if !attached {
                    timeoutTask.cancel()
                }
            }
        } onCancel: {
            fail(callId: callId, error: CancellationError())
        }
    }

    /// Resolves a pending identity token request at most once.
    /// Returns `true` if the call was still pending and resumed, `false` otherwise.
    /// Never logs `token`.
    @discardableResult
    func complete(callId: String, token: String?, error: String?) -> Bool {
        let result: Result<String?, Error>
        if let trimmedError = error?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedError.isEmpty {
            result = .failure(PluginIdentityTokenBridgeError.providerError(trimmedError))
        } else if let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedToken.isEmpty {
            result = .success(trimmedToken)
        } else {
            result = .success(nil)
        }
        return resolve(callId: callId, with: result)
    }

    /// Cancels all pending identity token requests with ``PluginIdentityTokenBridgeError/cancelled``.
    func cancelAll() {
        let removed = state.withLock { state -> [Entry] in
            let entries = Array(state.pending.values)
            state.pending.removeAll()
            return entries
        }
        for entry in removed {
            entry.timeoutTask?.cancel()
            if case .waiting(let continuation) = entry.state {
                continuation.resume(throwing: PluginIdentityTokenBridgeError.cancelled)
            }
        }
    }

    var pendingCount: Int {
        state.withLock { $0.pending.count }
    }

    func setTimeoutForTesting(_ timeout: Duration) {
        state.withLock { $0.timeout = timeout }
    }

    private func fail(callId: String, error: Error) {
        _ = resolve(callId: callId, with: .failure(error))
    }

    private func resolve(callId: String, with result: Result<String?, Error>) -> Bool {
        let removed = state.withLock { state -> Entry? in
            state.pending.removeValue(forKey: callId)
        }
        guard let removed else { return false }
        removed.timeoutTask?.cancel()
        guard case .waiting(let continuation) = removed.state else {
            return false
        }
        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
        return true
    }
}
