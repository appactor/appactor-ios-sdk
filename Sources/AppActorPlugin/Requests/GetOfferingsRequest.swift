import Foundation
import AppActor

struct GetOfferingsRequest: AppActorPluginRequest {
    static let method = "get_offerings"

    /// Ignored legacy wire field kept for plugin request decoding tolerance.
    let fetchPolicy: String?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        let offerings = try await AppActor.shared.offerings()
        return .encoding(PluginOfferings(from: offerings))
    }
}
