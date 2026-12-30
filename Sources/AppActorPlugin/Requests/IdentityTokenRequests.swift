import Foundation
import AppActor

struct SetIdentityTokenProviderEnabledRequest: AppActorPluginRequest {
    static let method = "set_identity_token_provider_enabled"

    let enabled: Bool

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        PluginIdentityTokenBridge.shared.setEnabled(enabled)
        return .successVoid
    }
}

struct CompleteIdentityTokenResponse: Encodable, Sendable {
    let completed: Bool
}

struct CompleteIdentityTokenRequest: AppActorPluginRequest {
    static let method = "complete_identity_token_request"

    let callId: String
    let token: String?
    let error: String?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        let trimmedCallId = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCallId.isEmpty else {
            return .error(AppActorPluginError(
                code: AppActorPluginError.decodingFailed,
                message: "Failed to decode params for '\(Self.method)'",
                detail: "call_id must not be empty"
            ))
        }
        let completed = PluginIdentityTokenBridge.shared.complete(
            callId: trimmedCallId,
            token: token,
            error: error
        )
        return .encoding(CompleteIdentityTokenResponse(completed: completed))
    }
}

struct LogInWithIdentityTokenRequest: AppActorPluginRequest {
    static let method = "log_in_with_identity_token"

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        let info = try await AppActor.shared.logInWithIdentityToken()
        return .encoding(PluginCustomerInfo(from: info))
    }
}
