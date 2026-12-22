import Foundation
import CryptoKit

/// Identifies a cacheable resource in the centralized ETag cache.
enum AppActorCacheResource: Hashable, Sendable {
    case offerings
    case experimentCatalog
    case offlineProductCatalog
    case customer(appUserId: String)
    case remoteConfigMode(appVersion: String?, country: String?)
    case remoteConfigs(appUserId: String?)
    case remoteConfigsContext(appUserId: String?, appVersion: String?, country: String?)
    case experiments(appUserId: String)
    case experimentsContext(appUserId: String, appVersion: String?, country: String?)
    case experimentSticky(apiKeyHash: String, appUserId: String)

    /// Filename-safe key used for disk persistence.
    var cacheKey: String {
        switch self {
        case .experimentCatalog: return "experiment_catalog"
        case .offerings:
            return "offerings"
        case .offlineProductCatalog:
            return "offline_product_catalog"
        case .customer(let appUserId):
            // SHA-256 truncated to 16 hex chars — collision-safe and filesystem-safe
            let digest = SHA256.hash(data: Data(appUserId.utf8))
            let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            return "customer_\(hex)"
        case .remoteConfigMode(let version, let country):
            return "\(Self.remoteConfigsPrefix(appUserId: nil))_mode_\(Self.contextHash(appVersion: version, country: country))"
        case .remoteConfigs(let appUserId):
            return Self.remoteConfigsPrefix(appUserId: appUserId)
        case .remoteConfigsContext(let appUserId, let appVersion, let country):
            return "\(Self.remoteConfigsPrefix(appUserId: appUserId))_\(Self.contextHash(appVersion: appVersion, country: country))"
        case .experiments(let appUserId):
            return Self.experimentsPrefix(appUserId: appUserId)
        case .experimentsContext(let appUserId, let appVersion, let country):
            return "\(Self.experimentsPrefix(appUserId: appUserId))_\(Self.contextHash(appVersion: appVersion, country: country))"
        case .experimentSticky(let apiKeyHash, let appUserId):
            return "exp_sticky_\(apiKeyHash)_\(Self.hash(appUserId))"
        }
    }

    /// Common prefix of every remote-config cache key.
    static let remoteConfigsKeyPrefix = "remote_configs_"

    static func remoteConfigsPrefix(appUserId: String?) -> String {
        guard let appUserId, !appUserId.isEmpty else {
            return "\(remoteConfigsKeyPrefix)anon"
        }
        return "\(remoteConfigsKeyPrefix)\(hash(appUserId))"
    }

    static func experimentsPrefix(appUserId: String) -> String {
        "experiments_\(hash(appUserId))"
    }

    /// Collision-safe, filesystem-safe 16-hex-char SHA-256 scope hash for an API key.
    /// Never embeds raw key material in cache filenames.
    static func apiKeyHash(_ apiKey: String) -> String {
        hash(apiKey)
    }

    private static func contextHash(appVersion: String?, country: String?) -> String {
        hash("v=\(appVersion ?? "")|c=\(country ?? "")")
    }

    private static func hash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Disk-serializable cache entry: raw response data + ETag + timestamps.
struct AppActorCacheEntry: Codable, Sendable {
    static let currentFormatVersion = 2

    let data: Data
    let eTag: String?
    let cachedAt: Date
    /// Timestamp when the server last confirmed this snapshot via 200 or 304.
    /// Unlike `cachedAt`, this is preserved across `resetFreshness()` and bounds offline grace.
    let verifiedAt: Date?
    /// Whether the response was stored after passing Ed25519 signature verification.
    let responseVerified: Bool
    /// Richer verification status. Optional for backward compat with older cache files on disk.
    let verificationResult: AppActorVerificationResult?
    /// Cache envelope format version.
    let formatVersion: Int?
    var metadata: ResponseMetadata?

    init(
        data: Data,
        eTag: String?,
        cachedAt: Date,
        verifiedAt: Date? = nil,
        responseVerified: Bool,
        verificationResult: AppActorVerificationResult?,
        formatVersion: Int? = AppActorCacheEntry.currentFormatVersion
    ) {
        self.data = data
        self.eTag = eTag
        self.cachedAt = cachedAt
        self.verifiedAt = verifiedAt
        self.responseVerified = responseVerified
        self.verificationResult = verificationResult
        self.formatVersion = formatVersion
    }

    /// Resolves the verification status, preferring the richer enum when available,
    /// falling back to the legacy bool for old cache entries.
    var resolvedVerification: AppActorVerificationResult {
        if let verificationResult { return verificationResult }
        return responseVerified ? .verified : .failed
    }

    /// Resolves the timestamp when the entry was last server-verified.
    var resolvedVerifiedAt: Date {
        verifiedAt ?? cachedAt
    }

    /// Returns a copy with updated timestamps and optional ETag rotation.
    func refreshed(
        cachedAt: Date = AppActorClock.calibratedNow(),
        eTag: String? = nil,
        verifiedAt: Date? = nil,
        metadata update: ResponseMetadata? = nil
    ) -> AppActorCacheEntry {
        var copy = AppActorCacheEntry(
            data: data,
            eTag: eTag ?? self.eTag,
            cachedAt: cachedAt,
            verifiedAt: verifiedAt ?? self.verifiedAt ?? self.cachedAt,
            responseVerified: responseVerified,
            verificationResult: verificationResult,
            formatVersion: Self.currentFormatVersion
        )
        copy.metadata = metadata
        if let update {
            var merged = metadata ?? ResponseMetadata()
            merged.pollTTL = update.pollTTL ?? merged.pollTTL
            merged.requiresUserContext = update.requiresUserContext ?? merged.requiresUserContext
            merged.experiments = update.experiments ?? merged.experiments
            copy.metadata = merged
        }
        return copy
    }
}
