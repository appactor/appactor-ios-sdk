import Foundation
import AppActor

struct EnableAppleSearchAdsTrackingRequest: AppActorPluginRequest {
    static let method = "enable_apple_search_ads_tracking"

    let autoTrackPurchases: Bool?
    let trackInSandbox: Bool?
    let debugMode: Bool?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        // Legacy purchase flags are decoded for wrappers. Attribution runs server-side.
        let options = AppActorASAOptions(debugMode: debugMode ?? false)
        try AppActor.shared.enableAppleSearchAdsTracking(options: options)
        return .successVoid
    }
}
