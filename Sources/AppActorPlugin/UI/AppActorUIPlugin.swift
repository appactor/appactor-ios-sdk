import Foundation

/// Cross-platform modal screen bridge entry point for host platform channels.
///
/// All commands and responses are exchanged as JSON strings using the shared
/// bridge envelope (`{"success": ...}` or `{"error": {...}}`).
@objc public final class AppActorUIPlugin: NSObject, Sendable {

    /// Shared singleton instance.
    @objc public static let shared = AppActorUIPlugin()

    private final class DelegateStorage: @unchecked Sendable {
        let lock = NSLock()
        weak var value: AppActorUIPluginDelegate?
    }

    private let delegateStorage = DelegateStorage()
    private let router = UIPluginRouter()

    private override init() {
        super.init()
    }

    /// Weak event delegate. Bridges may attach or detach outside the main actor.
    @objc public var delegate: AppActorUIPluginDelegate? {
        get { delegateStorage.lock.withLock { delegateStorage.value } }
        set {
            delegateStorage.lock.withLock { delegateStorage.value = newValue }
            if newValue == nil {
                router.cancelAllPendingCalls()
            }
        }
    }

    /// Async entry point executing a screen bridge method with a JSON parameter string.
    @MainActor
    public func execute(method: String, withJson json: String) async -> String {
        await router.route(method: method, jsonData: Data(json.utf8), emitter: self)
    }

    /// Callback-based entry point for Objective-C platform channels.
    @objc public func execute(
        method: String,
        withJsonString json: String,
        completion: @escaping @Sendable (String) -> Void
    ) {
        Task { @MainActor in
            let result = await execute(method: method, withJson: json)
            completion(result)
        }
    }

    var hasDelegate: Bool {
        delegateStorage.lock.withLock { delegateStorage.value != nil }
    }

    @discardableResult
    func emitEvent(name: String, jsonString: String) -> Bool {
        let currentDelegate = delegateStorage.lock.withLock { delegateStorage.value }
        guard let currentDelegate else { return false }
        currentDelegate.appActorUIPlugin(self, didReceiveEvent: name, withJson: jsonString)
        return true
    }

    var internalRouter: UIPluginRouter { router }
}
