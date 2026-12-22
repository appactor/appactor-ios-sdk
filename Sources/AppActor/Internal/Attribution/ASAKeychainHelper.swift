import Foundation
import Security

/// Lightweight Keychain helper for ASA install-state flags.
///
/// Stores two boolean flags in the Keychain:
/// - `firstInstallOnDevice` — local-only, persists across uninstall/reinstall on the same device.
/// - `firstInstallOnAccount` — synced via iCloud Keychain, persists across devices on the same Apple account.
///
/// On first launch (no Keychain entry), both return `true`.
/// After successful attribution, both are set to `false` — so reinstalls and new devices
/// see `false`, matching Apple Search Ads attribution semantics (re-download vs. download).
///
/// Conforms to `Sendable` — all methods are stateless, operating directly on the system Keychain.
enum AppActorASAKeychainHelper: Sendable {

    // MARK: - Keys

    private static let servicePrefix = "com.appactor.asa."

    /// Persists on device only (not synced to iCloud).
    /// `true` on first ever install on this device, `false` after attribution completes.
    private static let firstInstallOnDeviceKey = "first_install_on_device"

    /// Synced via iCloud Keychain across devices on the same Apple account.
    /// `true` on first ever install on this account, `false` after attribution completes.
    private static let firstInstallOnAccountKey = "first_install_on_account"

    // MARK: - Public API

    /// Whether this is the first install on this physical device.
    /// Returns `true` if no Keychain entry exists (first launch after fresh install).
    static var firstInstallOnDevice: Bool {
        get { boolValue(forKey: firstInstallOnDeviceKey, syncable: false) ?? true }
        set { storeBool(newValue, forKey: firstInstallOnDeviceKey, syncable: false) }
    }

    /// Whether this is the first install on this Apple account (iCloud Keychain synced).
    /// Returns `true` if no Keychain entry exists.
    static var firstInstallOnAccount: Bool {
        get { boolValue(forKey: firstInstallOnAccountKey, syncable: true) ?? true }
        set { storeBool(newValue, forKey: firstInstallOnAccountKey, syncable: true) }
    }

    /// Marks both flags as `false` after successful attribution.
    /// Called once after the first attribution completes (attributed or organic).
    static func markAttributionCompleted() {
        firstInstallOnDevice = false
        firstInstallOnAccount = false
    }

    // MARK: - Keychain Operations

    // SwiftPM's hostless iOS test runner has no keychain access group.
    struct Keychain {
        typealias Query = [String: AnyObject]
        var add: (Query) -> OSStatus = { SecItemAdd($0 as CFDictionary, nil) }
        var update: (Query, Query) -> OSStatus = { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) }
        var read: (Query) -> [String: Any]? = { query in
            var result: AnyObject?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
            return result as? [String: Any]
        }
    }

    private static func accessibility(syncable: Bool) -> CFString {
        syncable ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    static func storeBool(_ value: Bool, forKey key: String, syncable: Bool, keychain: Keychain = .init()) {
        let query = baseQuery(forKey: key, syncable: syncable)
        let attributes: [String: AnyObject] = [
            kSecValueData as String: Data((value ? "true" : "false").utf8) as AnyObject,
            kSecAttrAccessible as String: accessibility(syncable: syncable)
        ]
        let item = query.merging(attributes) { _, new in new }
        let status = keychain.add(item)
        if status == errSecDuplicateItem {
            // Match legacy items regardless of accessibility. Update in place so a
            // failed migration cannot erase an existing first-install flag.
            let updated = keychain.update(query, attributes)
            if updated != errSecSuccess {
                Log.attribution.warn("Keychain update failed for \(key): \(updated)")
            }
        } else if status != errSecSuccess {
            Log.attribution.warn("Keychain add failed for \(key): \(status)")
        }
    }

    static func boolValue(forKey key: String, syncable: Bool, keychain: Keychain = .init()) -> Bool? {
        let match = baseQuery(forKey: key, syncable: syncable)
        var query = match
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        guard let item = keychain.read(query),
              let data = item[kSecValueData as String] as? Data else { return nil }
        if !syncable, item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlock as String {
            let change = [kSecAttrAccessible as String: accessibility(syncable: false)]
            let updated = keychain.update(match, change)
            if updated != errSecSuccess {
                Log.attribution.warn("Keychain accessibility update failed for \(key): \(updated)")
            }
        }

        switch String(decoding: data, as: UTF8.self) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private static func baseQuery(forKey key: String, syncable: Bool) -> [String: AnyObject] {
        let service = servicePrefix + (Bundle.main.bundleIdentifier ?? "unknown")
        var query: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service as AnyObject,
            kSecAttrAccount as String: key as AnyObject,
        ]

        if syncable {
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        }

        return query
    }
}
