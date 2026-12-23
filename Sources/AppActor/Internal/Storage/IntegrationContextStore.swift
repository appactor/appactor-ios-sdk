import Foundation
import Security
import os

// MARK: - Metadata Models (Non-Secret)

struct IntegrationActiveSessionMeta: Codable, Sendable, Equatable {
    let userId: String
    let sessionId: String
    let environment: AppActorIntegrationEnvironment
    var isContextSeeded: Bool
}

struct IntegrationNarrowingSessionMeta: Codable, Sendable, Equatable {
    let userId: String
    let installId: String
    let sessionId: String
    let environment: AppActorIntegrationEnvironment
    let usesActiveProofSlot: Bool?

    init(
        userId: String,
        installId: String,
        sessionId: String,
        environment: AppActorIntegrationEnvironment,
        usesActiveProofSlot: Bool? = nil
    ) {
        self.userId = userId
        self.installId = installId
        self.sessionId = sessionId
        self.environment = environment
        self.usesActiveProofSlot = usesActiveProofSlot
    }
}

struct IntegrationStoredConsent: Codable, Sendable, Equatable {
    var decision: String // "granted" | "denied" | "unknown"
    var policyVersion: String?
    var version: Int
}

struct IntegrationContextMetadata: Codable, Sendable, Equatable {
    var installId: String?
    var stateUserId: String?
    var activeSession: IntegrationActiveSessionMeta?
    var usersWithSessionHistory: Set<String> = []
    var consents: [String: IntegrationStoredConsent] = [:]
    var locallyDeniedPurposes: Set<String> = []
    var identifierServerVersions: [String: Int] = [:]
    var clientSeq: Int64 = 0
    var narrowingSession: IntegrationNarrowingSessionMeta?
}

struct PendingIntegrationCommand: Codable, Sendable, Equatable {
    let userId: String
    let installId: String
    let sessionId: String?
    let environment: AppActorIntegrationEnvironment?
    var isNarrowing: Bool
    let purpose: String?
    let command: IntegrationContextCommandDTO

    init(
        userId: String,
        installId: String,
        sessionId: String? = nil,
        environment: AppActorIntegrationEnvironment? = nil,
        isNarrowing: Bool,
        purpose: String? = nil,
        command: IntegrationContextCommandDTO
    ) {
        self.userId = userId
        self.installId = installId
        self.sessionId = sessionId
        self.environment = environment
        self.isNarrowing = isNarrowing
        self.purpose = purpose
        self.command = command
    }
}

// MARK: - Proof Keychain Store

protocol AppActorIntegrationProofStore: Sendable {
    func readProof(account: String) throws -> String?
    func writeProof(_ proof: String, account: String) throws
    func deleteProof(account: String)
}

enum AppActorIntegrationProofKeychain {
    static let service = "com.appactor.sdk.integration.proof"

    static func account(projectScope: String, slot: String) -> String {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.appactor.sdk"
        return "\(bundleId).\(projectScope).\(slot)"
    }

    static var `default`: any AppActorIntegrationProofStore {
        #if DEBUG && targetEnvironment(simulator) && APPACTOR_SIMULATOR_TESTS
        return SimulatorIntegrationProofStore.shared
        #else
        return SystemIntegrationProofStore()
        #endif
    }
}

struct SystemIntegrationProofStore: AppActorIntegrationProofStore {
    func readProof(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let proof = String(data: data, encoding: .utf8),
                  !proof.isEmpty else {
                deleteProof(account: account)
                return nil
            }
            return proof
        case errSecItemNotFound:
            return nil
        default:
            throw AppActorError.clientError(
                kind: .notAvailable,
                code: "KEYCHAIN_UNAVAILABLE",
                message: "Secure Keychain storage is unavailable (OSStatus \(status))."
            )
        }
    }

    func writeProof(_ proof: String, account: String) throws {
        let data = Data(proof.utf8)
        let query = baseQuery(account: account)
        var attributes = query
        attributes[kSecValueData as String] = data as AnyObject
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as AnyObject

        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecDuplicateItem {
            let updateAttributes: [String: Any] = [
                kSecValueData as String: data as AnyObject,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as AnyObject
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if updateStatus == errSecSuccess {
                return
            }
            throw AppActorError.clientError(
                kind: .notAvailable,
                code: "KEYCHAIN_UNAVAILABLE",
                message: "Secure Keychain update failed (OSStatus \(updateStatus))."
            )
        }
        throw AppActorError.clientError(
            kind: .notAvailable,
            code: "KEYCHAIN_UNAVAILABLE",
            message: "Secure Keychain write failed (OSStatus \(addStatus))."
        )
    }

    func deleteProof(account: String) {
        _ = SecItemDelete(baseQuery(account: account) as CFDictionary)
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AppActorIntegrationProofKeychain.service,
            kSecAttrAccount as String: account
        ]
    }
}

#if DEBUG && targetEnvironment(simulator) && APPACTOR_SIMULATOR_TESTS
final class SimulatorIntegrationProofStore: AppActorIntegrationProofStore, Sendable {
    static let shared = SimulatorIntegrationProofStore()
    private let values = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    func readProof(account: String) throws -> String? {
        values.withLock { $0[account] }
    }

    func writeProof(_ proof: String, account: String) throws {
        values.withLock { $0[account] = proof }
    }

    func deleteProof(account: String) {
        values.withLock { _ = $0.removeValue(forKey: account) }
    }
}
#endif

// MARK: - Encrypted Pending Queue Storage

protocol AppActorIntegrationQueueCrypto: Sendable {
    func seal(_ plaintext: Data, cacheKey: String) -> Data?
    func openResult(_ ciphertext: Data, cacheKey: String) -> AppActorCacheCryptoOpenResult
}

struct SystemIntegrationQueueCrypto: AppActorIntegrationQueueCrypto {
    func seal(_ plaintext: Data, cacheKey: String) -> Data? {
        AppActorCacheCrypto.seal(plaintext, cacheKey: cacheKey)
    }

    func openResult(_ ciphertext: Data, cacheKey: String) -> AppActorCacheCryptoOpenResult {
        AppActorCacheCrypto.openResult(ciphertext, cacheKey: cacheKey)
    }
}

protocol AppActorIntegrationQueueBlobStore: Sendable {
    func read() -> Data?
    func write(_ data: Data) throws
    func delete()
}

struct FileIntegrationQueueBlobStore: AppActorIntegrationQueueBlobStore {
    let fileURL: URL

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("integration_queue_v1.enc")
    }

    func read() -> Data? {
        try? Data(contentsOf: fileURL)
    }

    func write(_ data: Data) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: [.atomic])
        #endif
    }

    func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

final class InMemoryIntegrationQueueBlobStore: AppActorIntegrationQueueBlobStore, Sendable {
    private let blob = OSAllocatedUnfairLock<Data?>(initialState: nil)

    func read() -> Data? {
        blob.withLock { $0 }
    }

    func write(_ data: Data) throws {
        blob.withLock { $0 = data }
    }

    func delete() {
        blob.withLock { $0 = nil }
    }
}
