import Foundation
import os

extension AppActorIntegrationContextManager {
    static func versionKey(scopeKind: String, key: String) -> String {
        "\(scopeKind):\(key)"
    }

    static func purpose(forKey key: String) -> String? {
        if key == AppActorIntegrationValidation.idfaSpec.key {
            return AppActorIntegrationValidation.idfaSpec.purpose.rawValue
        }
        if key == AppActorIntegrationValidation.idfvSpec.key {
            return AppActorIntegrationValidation.idfvSpec.purpose.rawValue
        }
        guard let identifier = AppActorIntegrationIdentifier(rawValue: key) else { return nil }
        return AppActorIntegrationValidation.spec(for: identifier).purpose.rawValue
    }

    static func isSetIdentifier(_ command: IntegrationContextCommandDTO) -> Bool {
        if case .setIdentifier = command { return true }
        return false
    }

    static func isSetConsentGranted(_ command: IntegrationContextCommandDTO) -> Bool {
        if case let .setConsent(_, _, decision, _, _) = command {
            return decision == AppActorIntegrationConsentDecision.granted.rawValue
        }
        return false
    }

    static func isLiveOnlyAdvertisingDeviceId(_ command: IntegrationContextCommandDTO) -> Bool {
        guard case let .setIdentifier(_, _, _, key, _, _, _, _, _) = command else {
            return false
        }
        return key == AppActorIntegrationValidation.idfaSpec.key
    }

    static func commandPurpose(_ command: IntegrationContextCommandDTO) -> String? {
        switch command {
        case let .setConsent(_, purpose, _, _, _):
            return purpose
        case let .setIdentifier(_, _, _, key, _, _, _, _, _),
             let .clearIdentifier(_, _, _, key, _, _):
            return purpose(forKey: key)
        }
    }

    static func coalesceClearCommands(
        _ queue: [PendingIntegrationCommand]
    ) -> (commands: [PendingIntegrationCommand], removedOperationIds: Set<String>) {
        var winners: [ClearCoalesceKey: (index: Int, clientSeq: Int64)] = [:]
        for (index, entry) in queue.enumerated() {
            guard case let .clearIdentifier(_, scopeKind, _, key, clientSeq, _) = entry.command else {
                continue
            }
            let coalesceKey = ClearCoalesceKey(
                userId: entry.userId,
                installId: entry.installId,
                isNarrowing: entry.isNarrowing,
                scopeKind: scopeKind,
                key: key
            )
            if let existing = winners[coalesceKey] {
                if clientSeq >= existing.clientSeq {
                    winners[coalesceKey] = (index: index, clientSeq: clientSeq)
                }
            } else {
                winners[coalesceKey] = (index: index, clientSeq: clientSeq)
            }
        }

        var commands: [PendingIntegrationCommand] = []
        commands.reserveCapacity(queue.count)
        var removedOperationIds = Set<String>()
        for (index, entry) in queue.enumerated() {
            if case let .clearIdentifier(operationId, scopeKind, _, key, _, _) = entry.command {
                let coalesceKey = ClearCoalesceKey(
                    userId: entry.userId,
                    installId: entry.installId,
                    isNarrowing: entry.isNarrowing,
                    scopeKind: scopeKind,
                    key: key
                )
                if winners[coalesceKey]?.index != index {
                    removedOperationIds.insert(operationId)
                    continue
                }
            }
            commands.append(entry)
        }
        return (commands: commands, removedOperationIds: removedOperationIds)
    }

    static func chunkCommandsRespectingUniqueKeys(
        _ commands: [PendingIntegrationCommand],
        maxBatchSize: Int = AppActorIntegrationValidation.maxBatchSize
    ) -> [[PendingIntegrationCommand]] {
        var chunks: [[PendingIntegrationCommand]] = []
        var current: [PendingIntegrationCommand] = []
        var currentKeys = Set<String>()

        for entry in commands {
            let batchKey: String
            switch entry.command {
            case let .setConsent(_, purpose, _, _, _):
                batchKey = "consent:\(purpose)"
            case let .setIdentifier(_, scopeKind, scopeId, key, _, _, _, _, _),
                 let .clearIdentifier(_, scopeKind, scopeId, key, _, _):
                batchKey = "\(scopeKind):\(scopeId ?? entry.userId):\(key)"
            }
            if !current.isEmpty && (current.count >= maxBatchSize || currentKeys.contains(batchKey)) {
                chunks.append(current)
                current = []
                currentKeys = []
            }
            current.append(entry)
            currentKeys.insert(batchKey)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    // MARK: - Persistence

    static func loadMetadata(from storage: any AppActorPaymentStorage) -> IntegrationContextMetadata {
        guard let raw = storage.string(forKey: AppActorPaymentStorageKey.integrationMetadata),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(IntegrationContextMetadata.self, from: data) else {
            return IntegrationContextMetadata()
        }
        return decoded
    }

    func persistMetadata() {
        guard let data = try? JSONEncoder().encode(metadata),
              let raw = String(data: data, encoding: .utf8) else {
            return
        }
        storage.set(raw, forKey: AppActorPaymentStorageKey.integrationMetadata)
    }

    func loadQueue() throws -> [PendingIntegrationCommand] {
        guard let ciphertext = queueBlobStore.read(), !ciphertext.isEmpty else {
            return []
        }
        switch queueCrypto.openResult(ciphertext, cacheKey: queueCacheKey) {
        case .opened(let plaintext):
            guard let decoded = try? JSONDecoder().decode([PendingIntegrationCommand].self, from: plaintext) else {
                queueBlobStore.delete()
                return []
            }
            return decoded
        case .corruptedOrTampered:
            Log.sdk.warn("Encrypted integration queue was corrupted or tampered; discarding queue.")
            queueBlobStore.delete()
            return []
        case .keyUnavailable:
            throw AppActorError.clientError(
                kind: .notAvailable,
                code: "KEYCHAIN_UNAVAILABLE",
                message: "Secure Keychain key is unavailable to decrypt pending integration commands."
            )
        }
    }

    func saveQueue(_ commands: [PendingIntegrationCommand]) throws {
        // Defense in depth: advertising device IDs (`idfa`) are never persisted to disk.
        let persistable = commands.filter { !Self.isLiveOnlyAdvertisingDeviceId($0.command) }
        if persistable.isEmpty {
            queueBlobStore.delete()
            return
        }
        let plaintext = try JSONEncoder().encode(persistable)
        guard let sealed = queueCrypto.seal(plaintext, cacheKey: queueCacheKey) else {
            throw AppActorError.clientError(
                kind: .notAvailable,
                code: "KEYCHAIN_UNAVAILABLE",
                message: "Secure Keychain key is unavailable to encrypt pending integration commands."
            )
        }
        try queueBlobStore.write(sealed)
    }

    func enqueueAndPersist(_ items: [PendingIntegrationCommand]) throws {
        var queue = try loadQueue()
        queue.append(contentsOf: items)
        let coalesced = Self.coalesceClearCommands(queue).commands
        try saveQueue(coalesced)
    }

    func removeCommands(operationIds: Set<String>) {
        removeCommandsAndInvalidatedWrites(operationIds: operationIds, userId: nil, invalidatedPurposes: [])
    }

    func removeCommandsAndInvalidatedWrites(
        operationIds: Set<String>,
        userId: String?,
        invalidatedPurposes: Set<String>,
        alsoDropQueuedGrants: Bool = false
    ) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { entry in
                if operationIds.contains(entry.command.operationId) {
                    return true
                }
                if let userId,
                   !invalidatedPurposes.isEmpty,
                   entry.userId == userId,
                   !entry.isNarrowing,
                   let purpose = entry.purpose ?? Self.commandPurpose(entry.command),
                   invalidatedPurposes.contains(purpose) {
                    if Self.isSetIdentifier(entry.command) {
                        return true
                    }
                    if alsoDropQueuedGrants, Self.isSetConsentGranted(entry.command) {
                        return true
                    }
                }
                return false
            }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not prune integration queue (preserving ciphertext): \(error.localizedDescription)")
        }
    }

    func removeSupersededCommandsForDenial(forUserId userId: String, purpose: String) {
        removeCommandsAndInvalidatedWrites(
            operationIds: [],
            userId: userId,
            invalidatedPurposes: [purpose],
            alsoDropQueuedGrants: true
        )
    }

    func removeQueuedSetIdentifiers(
        forUserId userId: String,
        installId: String,
        scopeKind: String,
        key: String
    ) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { entry in
                guard !entry.isNarrowing,
                      entry.userId == userId,
                      entry.installId == installId,
                      case let .setIdentifier(_, entryScopeKind, _, entryKey, _, _, _, _, _) = entry.command else {
                    return false
                }
                return entryScopeKind == scopeKind && entryKey == key
            }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not prune superseded set_identifier commands (preserving ciphertext): \(error.localizedDescription)")
        }
    }

    func dropNonNarrowingCommands(forUserId userId: String) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { $0.userId == userId && !$0.isNarrowing }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not drop non-narrowing integration commands (preserving ciphertext): \(error.localizedDescription)")
        }
    }

    func removeNarrowingCommands(matching narrowing: IntegrationNarrowingSessionMeta? = nil) {
        do {
            var queue = try loadQueue()
            let before = queue.count
            queue.removeAll { entry in
                if let narrowing {
                    return Self.isNarrowingCandidate(entry, for: narrowing)
                }
                return entry.isNarrowing
            }
            if queue.count != before {
                try saveQueue(queue)
            }
        } catch {
            Log.sdk.warn("Could not remove narrowing integration commands (preserving ciphertext): \(error.localizedDescription)")
        }
    }
}
