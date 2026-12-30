import Foundation
import AppActor

struct LogOutRequest: AppActorPluginRequest {
    static let method = "log_out"

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.logOut()
        return .encoding(LogOutResponse(value: true))
    }
}

private struct LogOutResponse: Encodable {
    let value: Bool
}
