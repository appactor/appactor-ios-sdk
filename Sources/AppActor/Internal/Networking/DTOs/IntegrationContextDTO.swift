import Foundation

// MARK: - Session & Logout DTOs

struct IntegrationSessionCreateRequest: Encodable, Sendable {
    let installId: String
    let environment: String
}

struct IntegrationSessionResponseDTO: Decodable, Sendable {
    let sessionId: String
    let installId: String
    let environment: String
    let status: String
    let installProof: String
    let createdAt: String?
}

struct IntegrationLogoutRequest: Encodable, Sendable {
    let appUserId: String
    let installId: String
    let sessionId: String
}

// MARK: - Command DTOs

enum IntegrationContextCommandDTO: Codable, Sendable, Equatable {
    case setConsent(
        operationId: String,
        purpose: String,
        decision: String,
        policyVersion: String,
        expectedVersion: Int
    )
    case setIdentifier(
        operationId: String,
        scopeKind: String,
        scopeId: String?,
        key: String,
        value: String,
        clientSeq: Int64,
        expectedConsentVersion: Int,
        expectedServerVersion: Int?,
        observedAt: String
    )
    case clearIdentifier(
        operationId: String,
        scopeKind: String,
        scopeId: String?,
        key: String,
        clientSeq: Int64,
        observedAt: String?
    )

    var operationId: String {
        switch self {
        case .setConsent(let operationId, _, _, _, _),
             .setIdentifier(let operationId, _, _, _, _, _, _, _, _),
             .clearIdentifier(let operationId, _, _, _, _, _):
            return operationId
        }
    }

    var isNarrowingAllowed: Bool {
        switch self {
        case .clearIdentifier:
            return true
        case .setConsent(_, _, let decision, _, _):
            return decision == AppActorIntegrationConsentDecision.denied.rawValue
        case .setIdentifier:
            return false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case operationId
        case kind
        case purpose
        case decision
        case policyVersion
        case expectedVersion
        case scopeKind
        case scopeId
        case key
        case value
        case clientSeq
        case expectedConsentVersion
        case expectedServerVersion
        case observedAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .setConsent(operationId, purpose, decision, policyVersion, expectedVersion):
            try container.encode(operationId, forKey: .operationId)
            try container.encode("set_consent", forKey: .kind)
            try container.encode(purpose, forKey: .purpose)
            try container.encode(decision, forKey: .decision)
            try container.encode(policyVersion, forKey: .policyVersion)
            try container.encode(expectedVersion, forKey: .expectedVersion)

        case let .setIdentifier(operationId, scopeKind, scopeId, key, value, clientSeq, expectedConsentVersion, expectedServerVersion, observedAt):
            try container.encode(operationId, forKey: .operationId)
            try container.encode("set_identifier", forKey: .kind)
            try container.encode(scopeKind, forKey: .scopeKind)
            try container.encodeIfPresent(scopeId, forKey: .scopeId)
            try container.encode(key, forKey: .key)
            try container.encode(value, forKey: .value)
            try container.encode(clientSeq, forKey: .clientSeq)
            try container.encode(expectedConsentVersion, forKey: .expectedConsentVersion)
            try container.encodeIfPresent(expectedServerVersion, forKey: .expectedServerVersion)
            try container.encode(observedAt, forKey: .observedAt)

        case let .clearIdentifier(operationId, scopeKind, scopeId, key, clientSeq, observedAt):
            try container.encode(operationId, forKey: .operationId)
            try container.encode("clear_identifier", forKey: .kind)
            try container.encode(scopeKind, forKey: .scopeKind)
            try container.encodeIfPresent(scopeId, forKey: .scopeId)
            try container.encode(key, forKey: .key)
            try container.encode(clientSeq, forKey: .clientSeq)
            try container.encodeIfPresent(observedAt, forKey: .observedAt)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let operationId = try container.decode(String.self, forKey: .operationId)
        switch kind {
        case "set_consent":
            self = .setConsent(
                operationId: operationId,
                purpose: try container.decode(String.self, forKey: .purpose),
                decision: try container.decode(String.self, forKey: .decision),
                policyVersion: try container.decode(String.self, forKey: .policyVersion),
                expectedVersion: try container.decode(Int.self, forKey: .expectedVersion)
            )
        case "set_identifier":
            self = .setIdentifier(
                operationId: operationId,
                scopeKind: try container.decode(String.self, forKey: .scopeKind),
                scopeId: try container.decodeIfPresent(String.self, forKey: .scopeId),
                key: try container.decode(String.self, forKey: .key),
                value: try container.decode(String.self, forKey: .value),
                clientSeq: try container.decode(Int64.self, forKey: .clientSeq),
                expectedConsentVersion: try container.decode(Int.self, forKey: .expectedConsentVersion),
                expectedServerVersion: try container.decodeIfPresent(Int.self, forKey: .expectedServerVersion),
                observedAt: try container.decode(String.self, forKey: .observedAt)
            )
        case "clear_identifier":
            self = .clearIdentifier(
                operationId: operationId,
                scopeKind: try container.decode(String.self, forKey: .scopeKind),
                scopeId: try container.decodeIfPresent(String.self, forKey: .scopeId),
                key: try container.decode(String.self, forKey: .key),
                clientSeq: try container.decode(Int64.self, forKey: .clientSeq),
                observedAt: try container.decodeIfPresent(String.self, forKey: .observedAt)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown integration context command kind: \(kind)"
            )
        }
    }
}

struct IntegrationContextWriteRequest: Encodable, Sendable {
    let schemaVersion: Int
    let installId: String
    let commands: [IntegrationContextCommandDTO]

    init(installId: String, commands: [IntegrationContextCommandDTO]) {
        self.schemaVersion = 1
        self.installId = installId
        self.commands = commands
    }
}

// MARK: - Response DTOs

struct IntegrationConsentSnapshotDTO: Codable, Sendable, Equatable {
    let purpose: String?
    let decision: String
    let policyVersion: String?
    let version: Int

    init(purpose: String? = nil, decision: String, policyVersion: String?, version: Int) {
        self.purpose = purpose
        self.decision = decision
        self.policyVersion = policyVersion
        self.version = version
    }
}

struct IntegrationContextItemResultDTO: Decodable, Sendable, Equatable {
    let operationId: String
    let kind: String
    let scopeKind: String
    let scopeId: String
    let key: String?
    let purpose: String?
    let clientSeq: Int64?
    let version: Int?
    let currentServerVersion: Int?
    let currentConsentVersion: Int?
    let status: String
    let reason: String?
    let currentConsent: IntegrationConsentSnapshotDTO?
}

struct IntegrationContextWriteResponseDTO: Decodable, Sendable {
    let schemaVersion: Int
    let installId: String
    let sessionMode: String
    let results: [IntegrationContextItemResultDTO]
}

struct IntegrationIdentifierMetadataDTO: Decodable, Sendable, Equatable {
    let scopeKind: String
    let scopeId: String
    let key: String
    let purpose: String
    let state: String
    let source: String?
    let trustLevel: String?
    let clientSeq: Int64?
    let serverVersion: Int
    let lastOperationId: String?
    let observedAt: String?
    let updatedBy: String?
    let createdAt: String?
    let updatedAt: String?
    let deletedAt: String?
}

struct IntegrationContextStateResponseDTO: Decodable, Sendable {
    let schemaVersion: Int
    let installId: String
    let consents: [String: IntegrationConsentSnapshotDTO]
    let identifiers: [IntegrationIdentifierMetadataDTO]
}
