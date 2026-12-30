import Foundation
import AppActor

/// Cross-platform bridge entry point for Flutter/React Native plugins.
///
/// All communication happens via JSON strings:
/// ```swift
/// let json = await AppActorPlugin.shared.execute(method: "get_customer_info", withJson: "{}")
/// // → {"success": {"app_user_id": "...", "entitlements": {...}}}
/// ```
@objc public final class AppActorPlugin: NSObject, Sendable {

    @objc public static let shared = AppActorPlugin()

    private override init() {
        super.init()
    }

    private final class DelegateStorage: @unchecked Sendable {
        let lock = NSLock()
        weak var value: AppActorPluginDelegate?
    }

    private let delegateStorage = DelegateStorage()

    /// Weak delegate. Bridges may attach or detach outside the main actor.
    @objc public var delegate: AppActorPluginDelegate? {
        get { delegateStorage.lock.withLock { delegateStorage.value } }
        set { delegateStorage.lock.withLock { delegateStorage.value = newValue } }
    }

    /// Call after setting `delegate` to wire up SDK event streaming.
    @MainActor
    @objc public func startEventListening() {
        AppActorPluginEventBridge.shared.startListening()
    }

    /// Call to tear down SDK event streaming.
    @MainActor
    @objc public func stopEventListening() {
        PluginIdentityTokenBridge.shared.disableIfEnabled()
        AppActorPluginEventBridge.shared.stopListening()
    }
}
