import Foundation

/// Protocol for receiving native screen bridge events encoded as JSON strings.
@objc public protocol AppActorUIPluginDelegate: AnyObject {
    /// Called when the screen bridge emits an event.
    /// - Parameters:
    ///   - plugin: The UI bridge plugin instance.
    ///   - eventName: Event identifier such as `screen_event` or `screen_action_requested`.
    ///   - jsonString: Event payload encoded as a JSON string.
    @objc func appActorUIPlugin(
        _ plugin: AppActorUIPlugin,
        didReceiveEvent eventName: String,
        withJson jsonString: String
    )
}
