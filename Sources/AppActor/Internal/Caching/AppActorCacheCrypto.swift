import Foundation
import CryptoKit
import Security
import os

enum AppActorCacheCryptoOpenResult: Sendable, Equatable {
    case opened(Data)
    case corruptedOrTampered
    case keyUnavailable
}

enum AppActorCacheKeyReadResult: Sendable {
    case found(SymmetricKey)
    case notFound
    case corrupt
    case unavailable(OSStatus)
}

enum AppActorCacheKeyWriteResult: Sendable, Equatable {
    case success
    case duplicateItem
    case unavailable(OSStatus)
}

protocol AppActorCacheKeychainStore: Sendable {
    func readKey() -> AppActorCacheKeyReadResult
    func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult
    func deleteKey()
}

/// Provides hardware/keychain-backed AES-GCM authenticated encryption for disk cache entries.
///
/// Every persisted cache file is encrypted and authenticated with `AES-GCM-256` and bound to its
/// logical `cacheKey` via AAD so plaintext JSON tampering, truncated files, and cross-resource file
/// swaps are rejected cleanly.
final class AppActorCacheCryptoEngine: Sendable {

    private static let magic = Data("AAC2".utf8)
    private let keychain: any AppActorCacheKeychainStore
    private let cachedKeyLock = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    init(keychain: any AppActorCacheKeychainStore = SystemCacheKeychainStore()) {
        self.keychain = keychain
    }

    /// Encrypts and authenticates `plaintext`, binding it to `cacheKey`.
    /// Returns `nil` without overwriting disk caches if Keychain is temporarily unavailable.
    func seal(_ plaintext: Data, cacheKey: String) -> Data? {
        guard let key = resolveSymmetricKey() else {
            return nil
        }
        guard let box = try? AES.GCM.seal(
            plaintext,
            using: key,
            authenticating: Self.aad(for: cacheKey)
        ),
        let combined = box.combined else {
            return nil
        }
        var output = Data(capacity: Self.magic.count + combined.count)
        output.append(Self.magic)
        output.append(combined)
        return output
    }

    /// Decrypts and authenticates `ciphertext`, distinguishing Keychain unavailability from
    /// unauthenticated, corrupted, or tampered payloads so locked Keychains never wipe disk cache.
    func openResult(_ ciphertext: Data, cacheKey: String) -> AppActorCacheCryptoOpenResult {
        guard ciphertext.count > Self.magic.count,
              ciphertext.starts(with: Self.magic) else {
            return .corruptedOrTampered
        }
        let payload = ciphertext.dropFirst(Self.magic.count)
        guard let box = try? AES.GCM.SealedBox(combined: payload) else {
            return .corruptedOrTampered
        }
        guard let key = resolveSymmetricKey() else {
            return .keyUnavailable
        }
        guard let plaintext = try? AES.GCM.open(box, using: key, authenticating: Self.aad(for: cacheKey)) else {
            return .corruptedOrTampered
        }
        return .opened(plaintext)
    }

    func open(_ ciphertext: Data, cacheKey: String) -> Data? {
        guard case .opened(let plaintext) = openResult(ciphertext, cacheKey: cacheKey) else {
            return nil
        }
        return plaintext
    }

    private static func aad(for cacheKey: String) -> Data {
        Data("appactor-cache-v2:\(cacheKey)".utf8)
    }

    private func resolveSymmetricKey() -> SymmetricKey? {
        cachedKeyLock.withLock { cachedKey in
            if let existing = cachedKey {
                return existing
            }
            switch keychain.readKey() {
            case .found(let stored):
                cachedKey = stored
                return stored
            case .corrupt:
                keychain.deleteKey()
            case .notFound:
                break
            case .unavailable:
                return nil
            }

            let generated = SymmetricKey(size: .bits256)
            switch keychain.writeKey(generated) {
            case .success:
                if case .found(let persisted) = keychain.readKey() {
                    cachedKey = persisted
                    return persisted
                }
                cachedKey = generated
                return generated
            case .duplicateItem:
                switch keychain.readKey() {
                case .found(let persisted):
                    cachedKey = persisted
                    return persisted
                case .corrupt:
                    keychain.deleteKey()
                    if keychain.writeKey(generated) == .success {
                        cachedKey = generated
                        return generated
                    }
                    return nil
                case .notFound, .unavailable:
                    return nil
                }
            case .unavailable:
                return nil
            }
        }
    }
}

private struct SystemCacheKeychainStore: AppActorCacheKeychainStore {
    private static let keyByteCount = 32
    private static let keychainService = "com.appactor.sdk.cache.key"
    private static var keychainAccount: String {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.appactor.sdk"
        return "\(bundleId).cache.v2"
    }

    func readKey() -> AppActorCacheKeyReadResult {
        var query = baseKeychainQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == Self.keyByteCount else {
                return .corrupt
            }
            return .found(SymmetricKey(data: data))
        case errSecItemNotFound:
            return .notFound
        default:
            return .unavailable(status)
        }
    }

    func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult {
        let keyData = key.withUnsafeBytes { Data($0) }
        var query = baseKeychainQuery()
        query[kSecValueData as String] = keyData as AnyObject
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as AnyObject

        let status = SecItemAdd(query as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return .success
        case errSecDuplicateItem:
            return .duplicateItem
        default:
            return .unavailable(status)
        }
    }

    func deleteKey() {
        _ = SecItemDelete(baseKeychainQuery() as CFDictionary)
    }

    private func baseKeychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount
        ]
    }
}

enum AppActorCacheCrypto {
    #if DEBUG && targetEnvironment(simulator) && APPACTOR_SIMULATOR_TESTS
    // Hostless SwiftPM simulator tests have no Keychain entitlement. Use one random
    // key per test process and exercise the same encrypted disk format and AAD.
    private struct TestKeychain: AppActorCacheKeychainStore {
        private let key = SymmetricKey(size: .bits256)
        func readKey() -> AppActorCacheKeyReadResult { .found(key) }
        func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult { .duplicateItem }
        func deleteKey() {}
    }

    private static let shared = AppActorCacheCryptoEngine(keychain: TestKeychain())
    #else
    private static let shared = AppActorCacheCryptoEngine()
    #endif

    /// Encrypts and authenticates `plaintext`, binding it to `cacheKey`.
    static func seal(_ plaintext: Data, cacheKey: String) -> Data? {
        shared.seal(plaintext, cacheKey: cacheKey)
    }

    /// Decrypts and authenticates `ciphertext`, returning explicit failure semantics.
    static func openResult(_ ciphertext: Data, cacheKey: String) -> AppActorCacheCryptoOpenResult {
        shared.openResult(ciphertext, cacheKey: cacheKey)
    }

    /// Decrypts and authenticates `ciphertext`, verifying binding to `cacheKey`.
    static func open(_ ciphertext: Data, cacheKey: String) -> Data? {
        shared.open(ciphertext, cacheKey: cacheKey)
    }
}
