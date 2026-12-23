import Foundation
import AppActor

struct ConfigureRequest: AppActorPluginRequest {
    static let method = "configure"

    let apiKey: String
    let appUserId: String?
    let options: OptionsPayload?
    let logLevel: String?
    let platformFlavor: String?
    let platformVersion: String?
    let platformInfo: PlatformInfo?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.configure(apiKey: apiKey, appUserId: appUserId, options: resolvedOptions())
        return .successVoid
    }

    func resolvedOptions() -> AppActorOptions {
        var resolved = AppActorOptions()
        let resolvedLogLevel = options?.logLevel ?? logLevel
        if let resolvedLogLevel {
            resolved.logLevel = AppActorLogLevel(stringLiteral: resolvedLogLevel)
        }
        resolved.platformInfo = resolvedPlatformInfo()
        resolved.integrationEnvironment = options?.integrationEnvironment
        return resolved
    }

    private func resolvedPlatformInfo() -> AppActorPlatformInfo? {
        let canonicalFlavor = options?.platformInfo?.flavor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nestedFlavor = platformInfo?.flavor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyFlavor = platformFlavor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFlavor = [canonicalFlavor, nestedFlavor, legacyFlavor]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .first
        let resolvedVersion = options?.platformInfo?.version ?? platformInfo?.version ?? platformVersion

        if let resolvedFlavor {
            return AppActorPlatformInfo(flavor: resolvedFlavor, version: resolvedVersion)
        }
        if let resolvedVersion {
            return AppActorPlatformInfo(flavor: "flutter", version: resolvedVersion)
        }
        return nil
    }

    struct PlatformInfo: Codable {
        let flavor: String?
        let version: String?
    }

    struct OptionsPayload: Codable {
        let logLevel: String?
        let platformInfo: PlatformInfo?
        let integrationEnvironment: AppActorIntegrationEnvironment?

        init(
            logLevel: String? = nil,
            platformInfo: PlatformInfo? = nil,
            integrationEnvironment: AppActorIntegrationEnvironment? = nil
        ) {
            self.logLevel = logLevel
            self.platformInfo = platformInfo
            self.integrationEnvironment = integrationEnvironment
        }
    }
}
