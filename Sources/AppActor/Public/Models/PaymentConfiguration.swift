import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Public Type Aliases

/// Shorthand for payment configuration options.
public typealias AppActorOptions = AppActorPaymentConfiguration.Options

/// Returns a provider ID token (JWT) for the currently signed-in user (e.g. Firebase, Supabase, Clerk),
/// or `nil` when no user is signed in.
/// - Parameter forceRefresh: `true` when the SDK retries once after a `401` response.
public typealias AppActorIdentityTokenProvider = @Sendable (_ forceRefresh: Bool) async throws -> String?

// MARK: - Configuration

/// Canonical wrapper-platform metadata used by bridge/plugin consumers.
public struct AppActorPlatformInfo: Sendable, Equatable, Codable {

    public var flavor: String
    public var version: String?

    public init(flavor: String, version: String? = nil) {
        self.flavor = flavor
        self.version = version
    }
}

/// Configuration for the AppActor Payment identity module.
public struct AppActorPaymentConfiguration: Sendable {

    /// Default payment API base URL.
    public static let defaultBaseURL = URL(string: "https://api.appactor.com")!

    /// How the API key is sent in requests.
    public enum HeaderMode: Sendable {
        /// `Authorization: Bearer pk_...` (default)
        case bearer
        /// `X-API-Key: pk_...`
        case apiKey
    }

    /// Public API key (e.g. `pk_...`).
    public let apiKey: String

    /// Base URL for the payment API.
    public let baseURL: URL

    /// How the API key is sent. Default `.bearer`.
    public let headerMode: HeaderMode

    /// Optional overrides.
    public let options: Options

    /// Optional explicit public app user ID. When omitted, the SDK reuses a cached
    /// ID or generates a new anonymous ID locally. Empty / whitespace-only values
    /// are treated as omitted.
    public let appUserId: String?

    public init(
        apiKey: String,
        baseURL: URL = AppActorPaymentConfiguration.defaultBaseURL,
        headerMode: HeaderMode = .bearer,
        appUserId: String? = nil,
        options: Options = .init()
    ) {
        // The server trims the key it authenticates and signs responses with, so a padded key
        // would authenticate but fail every salt-signed response.
        self.apiKey = apiKey.trimmingCharacters(in: AppActorPaymentValidation.serverTrimmedCharacters)
        self.baseURL = baseURL
        self.headerMode = headerMode
        self.appUserId = AppActorPaymentValidation.nonBlankAppUserId(appUserId)
        self.options = options
    }

    @_spi(AppActorPluginSupport)
    public var validationError: AppActorError? {
        Self.validationError(apiKey: apiKey, appUserId: appUserId)
    }

    @_spi(AppActorPluginSupport)
    public static func validationError(apiKey: String, appUserId: String? = nil) -> AppActorError? {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return AppActorError.validationError("apiKey must not be blank.")
        }
        // A placeholder such as "null" means nobody is signed in; configure resolves it to an
        // anonymous ID.
        if let appUserId = AppActorPaymentValidation.nonBlankAppUserId(appUserId),
           !AppActorPaymentValidation.isPlaceholderAppUserId(appUserId) {
            do {
                try AppActorPaymentValidation.validateAppUserId(appUserId)
            } catch let error as AppActorError {
                return error
            } catch {
                return AppActorError.validationError("appUserId is invalid.")
            }
        }
        return nil
    }

    /// Optional settings for the payment module.
    public struct Options: Sendable {

        /// Override the SDK log level. Default `nil` (no override — uses the global `AppActor.logLevel`).
        /// Set to a specific level (e.g. `.debug`) to escalate logging for payment mode.
        public var logLevel: AppActorLogLevel?

        /// Optional explicit environment override for integration context sessions.
        /// When `nil`, the SDK resolves from verified `AppTransaction.shared`, then
        /// receipt filename, falling back to `.production`.
        public var integrationEnvironment: AppActorIntegrationEnvironment?

        /// Optional provider callback returning a third-party identity JWT (e.g. Firebase, Supabase, Clerk)
        /// for authenticated requests and JWT-based `logInWithIdentityToken()`.
        public var identityTokenProvider: AppActorIdentityTokenProvider?

        /// Canonical wrapper-platform metadata for bridge/plugin consumers.
        public var platformInfo: AppActorPlatformInfo?

        /// Flat wrapper-platform flavor forwarded to `platformInfo`.
        public var platformFlavor: String? {
            get { platformInfo?.flavor }
            set {
                if let flavor = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !flavor.isEmpty {
                    platformInfo = AppActorPlatformInfo(flavor: flavor, version: platformInfo?.version)
                } else if platformInfo?.version == nil {
                    platformInfo = nil
                }
            }
        }

        /// Flat wrapper-platform version forwarded to `platformInfo`.
        public var platformVersion: String? {
            get { platformInfo?.version }
            set {
                if let existingFlavor = platformInfo?.flavor {
                    platformInfo = AppActorPlatformInfo(flavor: existingFlavor, version: newValue)
                } else if let newValue {
                    platformInfo = AppActorPlatformInfo(flavor: "flutter", version: newValue)
                }
            }
        }

        public init(
            logLevel: AppActorLogLevel? = nil,
            platformInfo: AppActorPlatformInfo? = nil,
            platformFlavor: String? = nil,
            platformVersion: String? = nil,
            integrationEnvironment: AppActorIntegrationEnvironment? = nil,
            identityTokenProvider: AppActorIdentityTokenProvider? = nil
        ) {
            self.logLevel = logLevel
            self.integrationEnvironment = integrationEnvironment
            self.identityTokenProvider = identityTokenProvider
            if let platformInfo {
                self.platformInfo = platformInfo
            } else if let platformFlavor, !platformFlavor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.platformInfo = AppActorPlatformInfo(flavor: platformFlavor, version: platformVersion)
            } else if let platformVersion {
                self.platformInfo = AppActorPlatformInfo(flavor: "flutter", version: platformVersion)
            } else {
                self.platformInfo = nil
            }
        }
    }

    /// Last 4 chars of the API key for safe logging.
    var apiKeyHint: String {
        guard apiKey.count >= 4 else { return "****" }
        return "...\(apiKey.suffix(4))"
    }
}

// MARK: - ASA Options

/// Configuration for Apple Search Ads attribution tracking.
public struct AppActorASAOptions: Sendable {

    /// Enable verbose ASA-specific debug logging. Default `false`.
    public var debugMode: Bool

    public init(debugMode: Bool = false) {
        self.debugMode = debugMode
    }
}

// MARK: - Auto Device Info Helpers

enum AppActorAutoDeviceInfo {

    static var platform: String { "ios" }

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static var appVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    static var deviceLocale: String? {
        let locale = Locale.current.identifier
        return String(locale.prefix(20))
    }

    static var deviceModel: String? {
        #if canImport(UIKit) && !os(watchOS)
        return UIDevice.current.model
        #else
        var size: Int = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(cString: model)
        #endif
    }
}
