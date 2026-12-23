import Foundation
import CryptoKit

// MARK: - Storage Protocol

/// Abstraction for payment identity persistence.
protocol AppActorPaymentStorage: Sendable {
    func string(forKey key: String) -> String?
    func set(_ value: String?, forKey key: String)
    func remove(forKey key: String)
    func allKeys() -> [String]
}

extension AppActorPaymentStorage {
    func allKeys() -> [String] { [] }
}

// MARK: - Keys

enum AppActorPaymentStorageKey {
    static let appUserId = "appactor_billing_app_user_id"
    static let lastRequestId = "appactor_billing_last_request_id"
    static let customerAttributesQueue = "appactor_customer_attributes_queue_v1"
    static let pendingPurchaseContexts = "appactor_pending_purchase_contexts_v1"
    static let foldedAnonymousAppUser = "appactor_folded_anonymous_app_user_v1"
    static let lastExperimentContext = "appactor_last_experiment_context_v1"
    static let pendingExperimentExposures = "appactor_pending_experiment_exposures_v1"
    static let reportedExperimentExposures = "appactor_reported_experiment_exposures_v1"
    static let integrationInstallId = "appactor_integration_install_id_v1"
    static let integrationMetadata = "appactor_integration_metadata_v1"
    /// Legacy key prefix retained only for first-launch cleanup of older SDK versions.
    static let legacyDeviceIdentifiersFingerprintPrefix = "appactor_device_ids_fp_v1_"
    static let automaticProfileContextFingerprintPrefix = "appactor_profile_context_fp_v1_"

    /// Set once the one-time purge of unverified salt-route cache entries has run.
    static let unverifiedSaltRouteCachePurged = "appactor_unverified_salt_route_cache_purged_v1"

    // App Account Token (for StoreKit purchase → Apple transaction binding)
    static let tokenHistory = "appactor_token_history_v1"
    static let appAccountToken = "appactor_app_account_token"

    // ASA (Apple Search Ads) keys
    static let asaAttributionCompleted = "appactor_asa_attribution_completed"
    /// Legacy key retained only so `reset()` can clean up upgrades from older SDK versions.
    static let asaSentOriginalTransactionIds = "appactor_asa_sent_original_tx_ids"
    /// ISO 8601 timestamp of first SDK initialization for this install.
    static let asaInstallDate = "appactor_asa_install_date"
    /// Legacy key retained only so `reset()` can clean up upgrades from older SDK versions.
    static let asaTokenOnlyAttempts = "appactor_asa_token_only_attempts"

    /// Legacy readiness key from pre-RC-style identity. Cleared on configure/reset.
    static let legacyServerUserId = "appactor_billing_server_user_id"
    /// Legacy readiness key from pre-RC-style identity. Cleared on configure/reset.
    static let legacyNeedsReidentify = "appactor_needs_reidentify"

    /// Strips `"appactor_<16 lowercase hex chars>_"` when present and returns the remaining UTF-8 bytes.
    private static func stripProjectScopePrefix(from key: String) -> Substring.UTF8View? {
        let prefix = "appactor_"
        let utf8 = key.utf8
        guard utf8.starts(with: prefix.utf8) else { return nil }
        let scopeStart = utf8.index(utf8.startIndex, offsetBy: prefix.utf8.count)
        guard let scopeEnd = utf8.index(scopeStart, offsetBy: 16, limitedBy: utf8.endIndex),
              scopeEnd < utf8.endIndex,
              utf8[scopeEnd] == UInt8(ascii: "_") else {
            return nil
        }
        for byte in utf8[scopeStart..<scopeEnd] {
            let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            let isLowerHex = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f")
            guard isDigit || isLowerHex else { return nil }
        }
        let remainderStart = utf8.index(after: scopeEnd)
        return utf8[remainderStart...]
    }

    /// True only for exact SDK-owned legacy device-ID fingerprint keys:
    /// `"appactor_device_ids_fp_v1_<user>"` or `"appactor_<16 lowercase hex>_appactor_device_ids_fp_v1_<user>"`.
    static func isOwnedLegacyDeviceFingerprintKey(_ key: String) -> Bool {
        if key.utf8.starts(with: legacyDeviceIdentifiersFingerprintPrefix.utf8) {
            return true
        }
        guard let remainder = stripProjectScopePrefix(from: key) else { return false }
        return remainder.starts(with: legacyDeviceIdentifiersFingerprintPrefix.utf8)
    }

    /// True only for exact SDK-owned project-scoped attribute queue keys:
    /// `"appactor_<16 lowercase hex>_appactor_customer_attributes_queue_v1"`.
    static func isOwnedScopedAttributesQueueKey(_ key: String) -> Bool {
        guard let remainder = stripProjectScopePrefix(from: key) else { return false }
        return remainder.elementsEqual(customerAttributesQueue.utf8)
    }
}

// MARK: - UserDefaults Implementation

/// Default `PaymentStorage` backed by `UserDefaults`.
final class AppActorUserDefaultsPaymentStorage: AppActorPaymentStorage, @unchecked Sendable {

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func string(forKey key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return defaults.string(forKey: key)
    }

    func set(_ value: String?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func remove(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }

    func allKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(defaults.dictionaryRepresentation().keys)
    }
}

/// The first key owns the old paths in place. The owner never changes, even on
/// reset. Subsequent keys have independent defaults, receipt files and cache trees.
/// Keep the already-scoped 0.3.7 attribute keys for every project.
struct AppActorProjectStorage: AppActorPaymentStorage {
    private static let claimLock = NSLock()
    private static let ownerKey = "appactor_legacy_scope_v1"
    private static let lastKey = "appactor_last_configured_scope"
    let rawBase: any AppActorPaymentStorage
    private let scope: String
    private let ownsLegacy: Bool

    /// Resolving the cache path before an await must not claim a cancelled startup.
    init(base: any AppActorPaymentStorage, apiKey: String) {
        self.rawBase = base
        scope = AppActorCacheResource.apiKeyHash(apiKey)
        let owner = base.string(forKey: Self.ownerKey) ?? base.string(forKey: Self.lastKey)
        ownsLegacy = owner == nil || owner == scope
    }

    /// Resolve again under the lock only when configuration has won the lifecycle check.
    static func open(base: any AppActorPaymentStorage, apiKey: String) -> Self {
        claimLock.withLock {
            let project = Self(base: base, apiKey: apiKey)
            if base.string(forKey: ownerKey) == nil {
                base.set(base.string(forKey: lastKey) ?? project.scope, forKey: ownerKey)
            }
            base.set(project.scope, forKey: lastKey)
            // Remove legacy unscoped pre-0.3.7 attribute queue and scrub all scoped legacy queues/device fingerprints.
            base.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
            AppActorCustomerAttributesManager.scrubLegacyStorage(base: base)
            return project
        }
    }

    static func hasConfiguredProject(_ base: any AppActorPaymentStorage) -> Bool {
        base.string(forKey: ownerKey) != nil || base.string(forKey: lastKey) != nil
    }

    /// Before configure, stage only against the last known identity. Do not claim
    /// a scope or modify another project's identity for a preconfigure write.
    static func lastIdentityStorage(_ base: any AppActorPaymentStorage) -> any AppActorPaymentStorage {
        guard let scope = base.string(forKey: lastKey), scope != base.string(forKey: ownerKey) else { return base }
        return AppActorProjectStorage(base: base, scope: scope)
    }

    private init(base: any AppActorPaymentStorage, scope: String) {
        self.rawBase = base
        self.scope = scope
        ownsLegacy = false
    }

    func projectDirectory(root: URL?) -> URL? {
        if ownsLegacy { return root }
        return (root ?? AppActorAtomicJSONQueueStore.defaultDirectory)
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(scope, isDirectory: true)
    }

    private func scoped(_ key: String) -> String {
        if !ownsLegacy || key == AppActorPaymentStorageKey.customerAttributesQueue ||
            key.hasPrefix(AppActorPaymentStorageKey.automaticProfileContextFingerprintPrefix) ||
            key.hasPrefix(AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix) {
            return "appactor_\(scope)_\(key)"
        }
        return key
    }

    func string(forKey key: String) -> String? { rawBase.string(forKey: scoped(key)) }
    func set(_ value: String?, forKey key: String) { rawBase.set(value, forKey: scoped(key)) }
    func remove(forKey key: String) { rawBase.remove(forKey: scoped(key)) }
}

// MARK: - Convenience Helpers

extension AppActorPaymentStorage {

    /// Returns the stored `app_user_id`, or `nil` if none exists.
    var currentAppUserId: String? {
        string(forKey: AppActorPaymentStorageKey.appUserId)
    }

    /// Returns the last `request_id` received from the server.
    var lastRequestId: String? {
        get { string(forKey: AppActorPaymentStorageKey.lastRequestId) }
    }

    /// Whether the stored ID is one `generateAnonymousAppUserId` minted.
    var isCurrentAppUserIdAnonymous: Bool {
        currentAppUserId?.hasPrefix(Self.anonymousAppUserIdPrefix) == true
    }

    private static var anonymousAppUserIdPrefix: String { "appactor-anon-" }

    /// Generates and stores a new anonymous `app_user_id`.
    @discardableResult
    func generateAnonymousAppUserId() -> String {
        let id = Self.anonymousAppUserIdPrefix + UUID().uuidString.lowercased()
        set(id, forKey: AppActorPaymentStorageKey.appUserId)
        return id
    }

    /// Ensures an `app_user_id` exists, generating an anonymous one if needed.
    /// A stored ID the server rejects (stored by an older SDK) is replaced the same way, with
    /// a new `appAccountToken`: the server never had that user.
    @discardableResult
    func ensureAppUserId() -> String {
        ensureAppUserIdWithOrigin().appUserId
    }

    /// Ensures an `app_user_id` exists and reports whether the SDK minted a brand-new anonymous UUID.
    @discardableResult
    func ensureAppUserIdWithOrigin() -> (appUserId: String, didMintAnonymous: Bool) {
        guard let existing = currentAppUserId else {
            return (generateAnonymousAppUserId(), true)
        }
        guard AppActorPaymentValidation.isValidAppUserId(existing) else {
            clearAppAccountToken()
            return (generateAnonymousAppUserId(), true)
        }
        return (existing, false)
    }

    /// Resolves the canonical local app user ID for the session.
    /// Priority: explicit non-blank ID -> cached ID -> new anonymous ID.
    /// A different explicit ID drops the stored `appAccountToken`, so the new identity gets
    /// its own token, as it does after `logIn` or `logOut`.
    /// A placeholder such as "null" (`"\(user?.id)"` while signed out) means nobody is signed
    /// in: the stored anonymous ID or a new one, never the last signed-in user's.
    @discardableResult
    func resolveAppUserId(explicit explicitAppUserId: String?) -> String {
        resolveAppUserIdWithOrigin(explicit: explicitAppUserId).appUserId
    }

    /// Resolves the canonical local app user ID and reports whether the SDK itself minted a new anonymous UUID.
    /// Caller-supplied IDs are never marked as freshly minted even if prefixed with `appactor-anon-`.
    @discardableResult
    func resolveAppUserIdWithOrigin(explicit explicitAppUserId: String?) -> (appUserId: String, didMintAnonymous: Bool) {
        if let explicitAppUserId, AppActorPaymentValidation.isPlaceholderAppUserId(explicitAppUserId) {
            Log.identity.warn("appUserId '\(explicitAppUserId)' is a placeholder the server rejects; using an anonymous ID")
            if isCurrentAppUserIdAnonymous, let current = currentAppUserId {
                return (current, false)
            }
            clearAppAccountToken()
            return (generateAnonymousAppUserId(), true)
        }
        if let explicitAppUserId, !AppActorPaymentValidation.isBlank(explicitAppUserId) {
            if currentAppUserId != explicitAppUserId {
                clearAppAccountToken()
            }
            setAppUserId(explicitAppUserId)
            return (explicitAppUserId, false)
        }
        return ensureAppUserIdWithOrigin()
    }

    /// Overwrites the stored `app_user_id`.
    func setAppUserId(_ id: String) {
        set(id, forKey: AppActorPaymentStorageKey.appUserId)
    }

    /// Stores the last request_id.
    func setLastRequestId(_ id: String?) {
        set(id, forKey: AppActorPaymentStorageKey.lastRequestId)
    }

    /// Clears all payment identity data.
    /// Note: customer/offerings cache is managed by `AppActorETagManager`, not here.
    func clearAll() {
        // Defensive: also drop the current user's device-attribute fingerprint.
        // (reset()/logOut() clear it directly on the real identity-transition paths.)
        if let userId = currentAppUserId {
            setAutomaticProfileContextFingerprint(nil, appUserId: userId)
        }
        remove(forKey: AppActorPaymentStorageKey.appUserId)
        clearAppAccountToken()
        remove(forKey: AppActorPaymentStorageKey.pendingPurchaseContexts)
        remove(forKey: AppActorPaymentStorageKey.foldedAnonymousAppUser)
        clearLegacyIdentityState()
        // Note: lastRequestId is kept for debugging.
    }

    // MARK: - Folded Anonymous User

    /// The anonymous ID the last logIn folded into the ID it logged in to: the server renames or
    /// merges an anonymous user into the login target and keeps its ID as an alias, so a receipt
    /// posted under it later (a pending purchase approved after the login) is that user's. Kept
    /// through later logIns, as the alias is; logOut, reset() and `clearAll` clear it.
    var foldedAnonymousAppUser: (anonymousId: String, into: String)? {
        guard let raw = string(forKey: AppActorPaymentStorageKey.foldedAnonymousAppUser),
              let pair = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)),
              pair.count == 2 else { return nil }
        return (anonymousId: pair[0], into: pair[1])
    }

    func setFoldedAnonymousAppUser(_ fold: (anonymousId: String, into: String)?) {
        guard let fold, let data = try? JSONEncoder().encode([fold.anonymousId, fold.into]) else {
            remove(forKey: AppActorPaymentStorageKey.foldedAnonymousAppUser)
            return
        }
        set(String(data: data, encoding: .utf8), forKey: AppActorPaymentStorageKey.foldedAnonymousAppUser)
    }

    // MARK: - Automatic Device-Attribute Fingerprint

    /// Returns the fingerprint of the last successfully delivered automatic device-attribute
    /// bucket for `appUserId`, or `nil` if none has been recorded.
    func automaticProfileContextFingerprint(appUserId: String) -> String? {
        string(forKey: AppActorPaymentStorageKey.automaticProfileContextFingerprintPrefix + appUserId)
    }

    /// Records the fingerprint of the automatic device-attribute bucket most recently
    /// confirmed delivered for `appUserId`.
    func setAutomaticProfileContextFingerprint(_ fingerprint: String?, appUserId: String) {
        if fingerprint == nil {
            remove(forKey: AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix + appUserId)
        }
        set(fingerprint, forKey: AppActorPaymentStorageKey.automaticProfileContextFingerprintPrefix + appUserId)
    }

    /// Clears legacy readiness keys from the pre-RC-style identity model.
    func clearLegacyIdentityState() {
        remove(forKey: AppActorPaymentStorageKey.legacyServerUserId)
        remove(forKey: AppActorPaymentStorageKey.legacyNeedsReidentify)
    }

    // MARK: - App Account Token

    /// Derives a deterministic UUID for `appUserId` so purchases on the same account always
    /// share the same `appAccountToken` across reinstalls and user switches without leaking
    /// offline entitlements across distinct accounts on the same device.
    static func deterministicAppAccountToken(for appUserId: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("appactor:app-account-token:v1:\(appUserId)".utf8)))
        var bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        bytes.6 = (bytes.6 & 0x0F) | 0x40
        bytes.8 = (bytes.8 & 0x3F) | 0x80
        return UUID(uuid: bytes)
    }

    /// Returns the stored `appAccountToken` UUID, or `nil` if none exists.
    var appAccountToken: UUID? {
        guard let raw = string(forKey: AppActorPaymentStorageKey.appAccountToken) else { return nil }
        return UUID(uuidString: raw)
    }

    /// Stores an `appAccountToken` UUID.
    func setAppAccountToken(_ token: UUID) {
        set(token.uuidString.lowercased(), forKey: AppActorPaymentStorageKey.appAccountToken)
    }

    // Store the owning token first, so an interrupted identity change cannot grant
    // its history to an unrelated account after relaunch.
    func previousTokens(for owner: UUID?) -> Set<UUID> {
        // Earlier builds could include unrelated identified accounts in this list.
        // Only the anonymous alias actually folded into this owner may grant access.
        guard let owner, let fold = foldedAnonymousAppUser,
              fold.anonymousId.hasPrefix(Self.anonymousAppUserIdPrefix),
              Self.deterministicAppAccountToken(for: fold.into) == owner,
              let raw = string(forKey: AppActorPaymentStorageKey.tokenHistory) else { return [] }
        let fields = raw.split(separator: ",")
        let anonymous = Self.deterministicAppAccountToken(for: fold.anonymousId)
        guard fields.first == Substring(owner.uuidString),
              fields.dropFirst().contains(Substring(anonymous.uuidString)) else { return [] }
        return [anonymous]
    }

    func bindLoginToken(from previousId: String, to userId: String) {
        let owner = Self.deterministicAppAccountToken(for: userId)
        // Use the identity in the login request, even if another login completed meanwhile.
        let previous = Self.deterministicAppAccountToken(for: previousId)
        var history = previousTokens(for: previous)
        history.insert(previous)
        history.remove(owner)
        set(([owner.uuidString] + history.map(\.uuidString)).joined(separator: ","),
            forKey: AppActorPaymentStorageKey.tokenHistory)
        setAppAccountToken(owner)
    }

    /// Clears the stored `appAccountToken`.
    func clearAppAccountToken() {
        remove(forKey: AppActorPaymentStorageKey.tokenHistory)
        remove(forKey: AppActorPaymentStorageKey.appAccountToken)
    }

    /// Ensures the deterministic `appAccountToken` exists for the active `appUserId`.
    @discardableResult
    func ensureAppAccountToken() -> UUID {
        let userId = currentAppUserId ?? ensureAppUserId()
        let expected = Self.deterministicAppAccountToken(for: userId)
        if appAccountToken == expected {
            return expected
        }
        setAppAccountToken(expected)
        Log.identity.debug("Ensured deterministic appAccountToken: \(String(expected.uuidString.lowercased().prefix(8)))…")
        return expected
    }

    // MARK: - Cache Hygiene

    /// Whether the one-time purge of unverified salt-route cache entries has run.
    var unverifiedSaltRouteCachePurged: Bool {
        string(forKey: AppActorPaymentStorageKey.unverifiedSaltRouteCachePurged) == "true"
    }

    func setUnverifiedSaltRouteCachePurged() {
        set("true", forKey: AppActorPaymentStorageKey.unverifiedSaltRouteCachePurged)
    }

    // MARK: - ASA Helpers

    /// Whether ASA attribution has been completed for this install.
    var asaAttributionCompleted: Bool {
        string(forKey: AppActorPaymentStorageKey.asaAttributionCompleted) == "true"
    }

    func setAsaAttributionCompleted(_ completed: Bool) {
        set(completed ? "true" : nil, forKey: AppActorPaymentStorageKey.asaAttributionCompleted)
    }

    /// Returns the stored install date as ISO 8601 with internet date-time format,
    /// generating and persisting one if missing.
    /// Seeded synchronously at configuration, before ASA or purchases can start.
    /// The formatter uses `.withInternetDateTime` for a stable format contract.
    var asaInstallDate: String {
        if let existing = string(forKey: AppActorPaymentStorageKey.asaInstallDate) {
            return existing
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let date = formatter.string(from: Date())
        set(date, forKey: AppActorPaymentStorageKey.asaInstallDate)
        return date
    }

}
