import CryptoKit
import Foundation
import XCTest
import os
@testable import AppActor

// MARK: - Test Doubles

private final class InMemoryProofStore: AppActorIntegrationProofStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]
    var failWrites = false
    var failWriteAccounts: Set<String> = []
    var failReads = false

    func readProof(account: String) throws -> String? {
        try lock.withLock {
            if failReads {
                throw AppActorError.clientError(kind: .notAvailable, code: "KEYCHAIN_UNAVAILABLE", message: "Keychain locked")
            }
            return entries[account]
        }
    }

    func writeProof(_ proof: String, account: String) throws {
        try lock.withLock {
            if failWrites || failWriteAccounts.contains(account) {
                throw AppActorError.clientError(kind: .notAvailable, code: "KEYCHAIN_UNAVAILABLE", message: "Keychain locked")
            }
            entries[account] = proof
        }
    }

    func deleteProof(account: String) {
        lock.withLock { _ = entries.removeValue(forKey: account) }
    }

    var allValues: [String] {
        lock.withLock { Array(entries.values) }
    }

    var isEmpty: Bool {
        lock.withLock { entries.isEmpty }
    }
}

private final class TestQueueCrypto: AppActorIntegrationQueueCrypto, @unchecked Sendable {
    private let key = SymmetricKey(size: .bits256)
    var simulateKeyUnavailable = false

    func seal(_ plaintext: Data, cacheKey: String) -> Data? {
        guard !simulateKeyUnavailable,
              let box = try? AES.GCM.seal(plaintext, using: key, authenticating: Data(cacheKey.utf8)),
              let combined = box.combined else {
            return nil
        }
        return Data("TENC".utf8) + combined
    }

    func openResult(_ ciphertext: Data, cacheKey: String) -> AppActorCacheCryptoOpenResult {
        guard !simulateKeyUnavailable else { return .keyUnavailable }
        let magic = Data("TENC".utf8)
        guard ciphertext.starts(with: magic),
              let box = try? AES.GCM.SealedBox(combined: ciphertext.dropFirst(magic.count)),
              let opened = try? AES.GCM.open(box, using: key, authenticating: Data(cacheKey.utf8)) else {
            return .corruptedOrTampered
        }
        return .opened(opened)
    }
}

private struct MockDeviceIdentifierProvider: AppActorDeviceIdentifierProvider {
    let idfv: String?

    func vendorIDFV() async -> String? { idfv }
}

private final class IntegrationURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var capturedRequests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.lock.withLock { () -> ((URLRequest) throws -> (HTTPURLResponse, Data))? in
            Self.capturedRequests.append(request)
            return Self.handler
        }
        do {
            guard let handler else { throw URLError(.badServerResponse) }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func reset() {
        lock.withLock {
            handler = nil
            capturedRequests = []
        }
    }
}

// MARK: - Tests

@MainActor
final class IntegrationContextTests: XCTestCase {

    override func tearDown() async throws {
        IntegrationURLProtocol.reset()
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    // MARK: 1. Validation

    func testIdentifierEnumContainsExact16DeveloperSettableKeys() {
        let keys = Set(AppActorIntegrationIdentifier.allCases.map(\.rawValue))
        XCTAssertEqual(keys.count, 16)
        XCTAssertFalse(keys.contains("idfa"))
        XCTAssertFalse(keys.contains("idfv"))
        XCTAssertFalse(keys.contains("gps_adid"))
        XCTAssertFalse(keys.contains("meta_external_id"))
        XCTAssertTrue(keys.contains("appsflyer_id"))
        XCTAssertTrue(keys.contains("meta_fbc"))
        XCTAssertTrue(keys.contains("posthog_distinct_id"))
        XCTAssertTrue(keys.contains("amplitude_user_id"))
    }

    func testValidationEnforcesCapsUtf8BytesBannedValuesAndControlChars() {
        // Caps
        XCTAssertNoThrow(try AppActorIntegrationValidation.validateValue(String(repeating: "a", count: 128), for: .appsFlyerId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue(String(repeating: "a", count: 129), for: .appsFlyerId))
        XCTAssertNoThrow(try AppActorIntegrationValidation.validateValue(String(repeating: "a", count: 512), for: .metaFbc))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue(String(repeating: "a", count: 513), for: .metaFbc))
        XCTAssertNoThrow(try AppActorIntegrationValidation.validateValue(String(repeating: "a", count: 256), for: .mixpanelDistinctId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue(String(repeating: "a", count: 257), for: .mixpanelDistinctId))

        // PostHog 200 UTF-8 bytes limit (51 * 4 = 204 UTF-8 bytes, 102 UTF-16 code units)
        let emoji51 = String(repeating: "😀", count: 51)
        XCTAssertLessThanOrEqual(emoji51.utf16.count, 200)
        XCTAssertGreaterThan(emoji51.utf8.count, 200)
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue(emoji51, for: .postHogDistinctId))
        XCTAssertNoThrow(try AppActorIntegrationValidation.validateValue(String(repeating: "😀", count: 50), for: .postHogDistinctId))

        // Banned placeholders (case-insensitive)
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("Anonymous", for: .postHogDistinctId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("[Object Object]", for: .postHogDistinctId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("00000000-0000-0000-0000-000000000000", for: .mixpanelDistinctId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("<NIL>", for: .mixpanelDistinctId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("N/A", for: .amplitudeDeviceId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("-1", for: .amplitudeUserId))

        // Empty, whitespace, control & format chars
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("", for: .appsFlyerId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("a b", for: .appsFlyerId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("a\nb", for: .appsFlyerId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("a\u{200B}b", for: .appsFlyerId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("\u{FEFF}abc", for: .appsFlyerId))
        XCTAssertThrowsError(try AppActorIntegrationValidation.validateValue("a\u{00A0}b", for: .appsFlyerId))

        // Device UUID validation
        XCTAssertNil(AppActorIntegrationValidation.validatedDeviceUUID("00000000-0000-0000-0000-000000000000"))
        XCTAssertNil(AppActorIntegrationValidation.validatedDeviceUUID("not-a-uuid"))
        XCTAssertEqual(
            AppActorIntegrationValidation.validatedDeviceUUID("ABCDEF01-2345-6789-ABCD-EF0123456789"),
            "abcdef01-2345-6789-abcd-ef0123456789"
        )
    }

    // MARK: 2. Consent Gating & Keychain Secrecy

    func testSetIdentifierRequiresGrantedConsentAndFailsClosedWithoutKeychain() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_int_consent", appUserId: "user_1")
        AppActor.shared.configureForTesting(
            config: config, client: client, storage: storage,
            integrationProofStore: proofStore, integrationQueueStore: queueStore
        )

        // Unknown consent throws without auto-granting or sending set_identifier
        do {
            try await AppActor.shared.setIntegrationIdentifier(.appsFlyerId, value: "af_123")
            XCTFail("Expected CONSENT_UNKNOWN")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_UNKNOWN")
        }
        XCTAssertEqual(client.postIntegrationContextCalls.count, 0)

        // Empty map rejected before network call
        do {
            try await AppActor.shared.setIntegrationIdentifiers([:])
            XCTFail("Expected validation error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
        }

        // Granted consent stores proof only in proofStore, never in UserDefaults metadata
        try await AppActor.shared.setIntegrationConsent(.attribution, decision: .granted)
        let metadataRaw = storage.allKeys().compactMap { storage.string(forKey: $0) }.joined(separator: " ")
        XCTAssertFalse(metadataRaw.contains("mock_install_proof_secret_1234567890"))
        XCTAssertTrue(proofStore.allValues.contains("mock_install_proof_secret_1234567890"))

        // Denied consent blocks future identifier writes
        try await AppActor.shared.setIntegrationConsent(.attribution, decision: .denied)
        do {
            try await AppActor.shared.setIntegrationIdentifier(.appsFlyerId, value: "af_456")
            XCTFail("Expected CONSENT_DENIED")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_DENIED")
        }

        // Keychain failure fails closed
        await AppActor.shared.reset()
        proofStore.failWrites = true
        AppActor.shared.configureForTesting(
            config: config, client: client, storage: storage,
            integrationProofStore: proofStore, integrationQueueStore: queueStore
        )
        do {
            try await AppActor.shared.setIntegrationConsent(.attribution, decision: .granted)
            XCTFail("Expected KEYCHAIN_UNAVAILABLE")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "KEYCHAIN_UNAVAILABLE")
        }
    }

    // MARK: 3. responseLogger Redaction & Nonce Signing Enforcement

    func testPaymentClientRedactsSessionResponseFromLoggerAndEnforcesSigning() async throws {
        let secretProof = "super_secret_install_proof_NEVER_LOG"
        let loggedBodies = OSAllocatedUnfairLock<[String]>(initialState: [])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IntegrationURLProtocol.self]
        let session = URLSession(configuration: config)

        let client = AppActorPaymentClient(
            baseURL: URL(string: "https://api.test.appactor.com")!,
            apiKey: "pk_test_redact",
            session: session,
            maxRetries: 1,
            verifySignatures: true,
            requireSignatures: true,
            responseLogger: { path, _, body in
                loggedBodies.withLock { $0.append("\(path):\(String(decoding: body, as: UTF8.self))") }
            }
        )

        // Unsigned 201 on /sessions must be rejected (nonce-required, zero exemptions)
        IntegrationURLProtocol.handler = { request in
            XCTAssertNotNil(request.value(forHTTPHeaderField: "X-AppActor-Nonce"))
            let body = """
            {"data":{"sessionId":"s1","installId":"inst_1","environment":"production","status":"active","installProof":"\(secretProof)","createdAt":"2026-12-23T00:00:00.000Z"},"requestId":"r1"}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(body.utf8))
        }

        do {
            _ = try await client.createIntegrationSession(
                appUserId: "user_1",
                request: IntegrationSessionCreateRequest(installId: "inst_1", environment: "production")
            )
            XCTFail("Expected signatureMissing on unsigned /sessions response")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .signatureMissing)
        }
        XCTAssertTrue(loggedBodies.withLock { $0.isEmpty })
        XCTAssertTrue(AppActorPaymentClient.shouldRedactResponseLogger(path: "/v1/payment/users/u1/integration-context/sessions"))
        XCTAssertFalse(AppActorPaymentClient.shouldRedactResponseLogger(path: "/v1/payment/users/u1/integration-context"))
    }

    // MARK: 4. First-time Anonymous 404, 409, and 503 Retry Semantics

    func testFirstTimeAnonymous404BootstrapsCustomerAndRetriesOnce() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        let proofStore = InMemoryProofStore()
        var sessionAttempts = 0
        client.createIntegrationSessionHandler = { userId, req in
            sessionAttempts += 1
            if sessionAttempts == 1 {
                throw AppActorError.serverError(
                    httpStatus: 404, code: "NOT_FOUND", message: "User not found",
                    details: nil, requestId: "r1", isSignatureVerified: true
                )
            }
            return IntegrationSessionResponseDTO(
                sessionId: "sess_1", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_1234567890abcdef", createdAt: nil
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_anon404",
            environmentOverride: .production,
            storage: storage,
            client: client,
            proofStore: proofStore,
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            freshlyMintedAnonymousAppUserId: "appactor-anon-abc",
            sleepProvider: { _ in }
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "appactor-anon-abc", isAnonymous: true, isCurrent: { true }
        )
        XCTAssertEqual(sessionAttempts, 2)
        XCTAssertEqual(client.getCustomerCalls.count, 1)
        XCTAssertNil(client.getCustomerCalls[0].eTag)

        // Identified user 404 must NOT trigger GET /v1/customers
        await manager.handleIdentityChanged(previousUserId: "appactor-anon-abc", newUserId: "real_user_1")
        client.createIntegrationSessionHandler = { _, _ in
            throw AppActorError.serverError(
                httpStatus: 404, code: "NOT_FOUND", message: "User not found",
                details: nil, requestId: "r2", isSignatureVerified: true
            )
        }
        do {
            try await manager.setConsent(
                purpose: .attribution, decision: .granted,
                appUserId: "real_user_1", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected 404")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 404)
        }
        XCTAssertEqual(client.getCustomerCalls.count, 1)
    }

    func testAliasNotCanonical409AndBusy503RetryAfter() async throws {
        let client = MockPaymentClient()
        let sleepDelays = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        var busyCount = 0

        client.createIntegrationSessionHandler = { _, req in
            busyCount += 1
            if busyCount == 1 {
                throw AppActorError.serverError(
                    httpStatus: 503, code: "INTEGRATION_CONTEXT_BUSY", message: "Busy",
                    details: nil, requestId: "r_busy", retryAfterSeconds: 2.0, isSignatureVerified: false
                )
            }
            if busyCount == 2 {
                throw AppActorError.serverError(
                    httpStatus: 409, code: "CONFLICT", message: "Raced",
                    details: nil, requestId: "r_race", isSignatureVerified: true
                )
            }
            return IntegrationSessionResponseDTO(
                sessionId: "sess_ok", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_retry_1234567890", createdAt: nil
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_retries",
            environmentOverride: .sandbox,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            sleepProvider: { seconds in sleepDelays.withLock { $0.append(seconds) } },
            jitterProvider: { 0.0 }
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "user_retry", isAnonymous: false, isCurrent: { true }
        )
        XCTAssertEqual(busyCount, 3)
        XCTAssertEqual(sleepDelays.withLock { $0 }, [2.0])

        // 409 ALIAS_NOT_CANONICAL throws clearly without retry
        await manager.handleIdentityChanged(previousUserId: "user_retry", newUserId: "alias_user")
        var aliasCalls = 0
        client.createIntegrationSessionHandler = { _, _ in
            aliasCalls += 1
            throw AppActorError.serverError(
                httpStatus: 409, code: "ALIAS_NOT_CANONICAL", message: "Alias",
                details: nil, requestId: "r_alias", isSignatureVerified: true
            )
        }
        do {
            try await manager.setConsent(
                purpose: .attribution, decision: .granted,
                appUserId: "alias_user", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected ALIAS_NOT_CANONICAL")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "ALIAS_NOT_CANONICAL")
        }
        XCTAssertEqual(aliasCalls, 1)
    }

    // MARK: 5. Conflicts, Terminal Results & Clear

    func testConsentAndIdentifierConflictsAndTerminalErrors() async throws {
        let client = MockPaymentClient()
        let queueCrypto = TestQueueCrypto()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_conflicts",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: queueCrypto,
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            sleepProvider: { _ in }
        )

        // 1. consent_version_conflict adopts authoritative state (denied v5) and does NOT replay
        client.postIntegrationContextHandler = { userId, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_consent", scopeKind: "user", scopeId: userId,
                    key: nil, purpose: "attribution", clientSeq: nil, version: 5,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "conflict", reason: "consent_version_conflict",
                    currentConsent: IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "denied", policyVersion: "id-p1", version: 5)
                )]
            )
        }
        do {
            try await manager.setConsent(
                purpose: .attribution, decision: .granted,
                appUserId: "u_conflict", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected CONSENT_VERSION_CONFLICT")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_VERSION_CONFLICT")
        }
        let metaAfterConsentConflict = await manager.currentMetadataSnapshot()
        XCTAssertEqual(metaAfterConsentConflict.consents["attribution"]?.decision, "denied")
        XCTAssertEqual(metaAfterConsentConflict.consents["attribution"]?.version, 5)
        let queueAfterConsentConflict = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterConsentConflict.isEmpty)

        // 2. Grant attribution so we can test identifier conflicts
        client.postIntegrationContextHandler = nil
        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_conflict", isAnonymous: false, isCurrent: { true }
        )

        // 3. consent_version_mismatch refreshes via GET without replaying
        let getsBefore = client.getIntegrationContextCalls.count
        client.getIntegrationContextHandler = { _, installId, _ in
            IntegrationContextStateResponseDTO(
                schemaVersion: 1, installId: installId,
                consents: [
                    "attribution": IntegrationConsentSnapshotDTO(
                        purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 9
                    )
                ],
                identifiers: []
            )
        }
        client.postIntegrationContextHandler = { userId, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_identifier", scopeKind: "install", scopeId: req.installId,
                    key: "appsflyer_id", purpose: nil, clientSeq: 1, version: nil,
                    currentServerVersion: nil, currentConsentVersion: 9,
                    status: "conflict", reason: "consent_version_mismatch", currentConsent: nil
                )]
            )
        }
        do {
            try await manager.setIdentifiers(
                [.appsFlyerId: "af_1"], appUserId: "u_conflict", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected CONSENT_VERSION_MISMATCH")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_VERSION_MISMATCH")
        }
        XCTAssertEqual(client.getIntegrationContextCalls.count, getsBefore + 1)
        let queueAfterMismatch = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterMismatch.isEmpty)

        // 4. version_conflict adopts currentServerVersion
        client.postIntegrationContextHandler = { userId, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_identifier", scopeKind: "user", scopeId: userId,
                    key: "appmetrica_profile_id", purpose: nil, clientSeq: 2, version: 7,
                    currentServerVersion: 7, currentConsentVersion: nil,
                    status: "conflict", reason: "version_conflict", currentConsent: nil
                )]
            )
        }
        do {
            try await manager.setIdentifiers(
                [.appMetricaProfileId: "prof_1"], appUserId: "u_conflict", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected IDENTIFIER_VERSION_CONFLICT")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "IDENTIFIER_VERSION_CONFLICT")
        }
        let metaAfterVerConflict = await manager.currentMetadataSnapshot()
        XCTAssertEqual(metaAfterVerConflict.identifierServerVersions["user:appmetrica_profile_id"], 7)

        // 5. Terminal rejected item (server_trusted_locked) drops from queue and throws
        client.postIntegrationContextHandler = { _, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_identifier", scopeKind: "install", scopeId: req.installId,
                    key: "appsflyer_id", purpose: nil, clientSeq: 3, version: nil,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "rejected", reason: "server_trusted_locked", currentConsent: nil
                )]
            )
        }
        do {
            try await manager.setIdentifiers(
                [.appsFlyerId: "af_locked"], appUserId: "u_conflict", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected SERVER_TRUSTED_LOCKED")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "SERVER_TRUSTED_LOCKED")
        }
        let queueAfterLocked = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterLocked.isEmpty)
    }

    // MARK: 6. Logout Narrowing, Login Invalidation & Reset

    func testLogoutWithoutSessionSendsZeroRequestsAndOfflineLogoutNarrowingPreservesClearOnly() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_lifecycle", appUserId: "user_a")
        AppActor.shared.configureForTesting(
            config: config, client: client, storage: storage,
            integrationProofStore: proofStore, integrationQueueStore: queueStore
        )

        // Logout with NO active integration session sends ZERO logout HTTP calls
        try await AppActor.shared.logOut()
        XCTAssertEqual(client.postLogoutCalls.count, 0)

        // Log in as user_b and establish an active session
        _ = try await AppActor.shared.logIn(newAppUserId: "user_b")
        try await AppActor.shared.setIntegrationConsent(.attribution, decision: .granted)
        let installId = try XCTUnwrap(AppActor.shared.currentIntegrationInstallId())

        // Stage a set_identifier (must be dropped) AND a clear_identifier (must survive for narrowing)
        let manager = try XCTUnwrap(AppActor.shared.integrationContextManager)
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "user_b", installId: installId, isNarrowing: false, purpose: "attribution",
            command: .setIdentifier(
                operationId: "op_drop", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", value: "secret_af", clientSeq: 10,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "user_b", installId: installId, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_keep_clear", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 11, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        // Offline logout still succeeds locally and moves old proof to narrowing slot
        client.postLogoutHandler = { _, _ in throw AppActorError.networkError(URLError(.notConnectedToInternet)) }
        try await AppActor.shared.logOut()
        XCTAssertEqual(client.postLogoutCalls.count, 1)
        XCTAssertEqual(client.postLogoutCalls[0].request.appUserId, "user_b")
        XCTAssertEqual(client.postLogoutCalls[0].request.installId, installId)

        let queuedAfterLogout = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(queuedAfterLogout.map(\.command.operationId), ["op_keep_clear"])
        XCTAssertTrue(queuedAfterLogout[0].isNarrowing)

        // Flushing narrowing queue sends clear_identifier with old proof and wipes narrowing proof
        await manager.flushNarrowingQueue()
        let flushed = try XCTUnwrap(client.postIntegrationContextCalls.last)
        XCTAssertEqual(flushed.appUserId, "user_b")
        XCTAssertEqual(flushed.request.commands.map(\.operationId), ["op_keep_clear"])
        XCTAssertTrue(proofStore.isEmpty)

        // Reset wipes installId, proofs, metadata, and queue
        await AppActor.shared.reset()
        XCTAssertNil(AppActor.shared.currentIntegrationInstallId())
        XCTAssertTrue(proofStore.isEmpty)
        XCTAssertNil(queueStore.read())
    }

    // MARK: 7. Non-blocking integrationInstallId on Receipt Paths

    func testReceiptRequestAndSilentSyncAttachCachedInstallIdNonBlockingly() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        let txFlag = OSAllocatedUnfairLock<AppActorSilentSyncTransaction?>(
            initialState: AppActorSilentSyncTransaction(
                transactionId: "tx_1", originalTransactionId: "tx_1",
                productId: "pro_monthly", bundleId: "com.test.app",
                environment: "sandbox", storefront: "USA", jwsRepresentation: "jws_tx"
            )
        )
        var fetcher = MockStoreKitSilentSyncFetcher()
        fetcher.firstVerifiedTransactionHandler = { txFlag.withLock { $0 } }
        fetcher.appTransactionHandler = {
            AppActorSilentSyncAppTransaction(
                bundleId: "com.test.app", environment: "sandbox", jwsRepresentation: "jws_app"
            )
        }

        let config = AppActorPaymentConfiguration(apiKey: "pk_test_receipt_inst", appUserId: "user_sync")
        AppActor.shared.configureForTesting(
            config: config, client: client, storage: storage,
            silentSyncFetcher: fetcher,
            integrationProofStore: InMemoryProofStore(),
            integrationQueueStore: InMemoryIntegrationQueueBlobStore()
        )
        let installId = try XCTUnwrap(AppActor.shared.currentIntegrationInstallId())
        XCTAssertTrue(installId.hasPrefix("inst_"))

        // Silent sync path 1: transaction receipt
        _ = try await AppActor.shared.syncPurchases()
        XCTAssertEqual(client.postReceiptCalls.last?.integrationInstallId, installId)
        XCTAssertEqual(client.createIntegrationSessionCalls.count, 0)

        // Silent sync path 2: AppTransaction fallback receipt
        txFlag.withLock { $0 = nil }
        _ = try await AppActor.shared.syncPurchases()
        XCTAssertEqual(client.postReceiptCalls.last?.integrationInstallId, installId)
        XCTAssertEqual(client.createIntegrationSessionCalls.count, 0)

        // Invalid installId degrades silently to nil in DTO
        let sanitized = AppActorReceiptPostRequest(
            appUserId: "u", appId: "a", environment: "sandbox", bundleId: "b", storefront: nil,
            sourceIntent: "purchase", signedTransactionInfo: nil, signedAppTransactionInfo: nil,
            transactionId: nil, productId: nil, idempotencyKey: nil, originalTransactionId: nil,
            offeringId: nil, packageId: nil, integrationInstallId: "bad value 😀"
        )
        XCTAssertNil(sanitized.integrationInstallId)
    }

    // MARK: 8. Device Identifier Collector Gating

    func testCollectDeviceIdentifiersRespectsConsentAndExplicitIDFA() async throws {
        let client = MockPaymentClient()
        let validIDFA = "11111111-2222-4333-8444-555555555555"
        let validIDFV = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"

        // Case 1: unconsented -> no-op even when valid idfa is provided
        let unconsented = AppActorIntegrationContextManager(
            apiKey: "pk_test_dev_1", environmentOverride: .production,
            storage: InMemoryPaymentStorage(), client: client,
            proofStore: InMemoryProofStore(), queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )
        try await unconsented.collectDeviceIdentifiers(
            appUserId: "u1", isAnonymous: false, idfa: validIDFA, isCurrent: { true }
        )
        XCTAssertEqual(client.postIntegrationContextCalls.count, 0)

        // Malformed or blank non-nil idfa throws validation error (2003 in plugin bridge)
        for badIDFA in ["not-a-uuid", "", "   "] {
            do {
                try await unconsented.collectDeviceIdentifiers(
                    appUserId: "u1", isAnonymous: false, idfa: badIDFA, isCurrent: { true }
                )
                XCTFail("Expected validation error for idfa='\(badIDFA)'")
            } catch let error as AppActorError {
                XCTAssertEqual(error.kind, .validation)
            }
        }

        // Case 2: advertising granted with all-zero idfa -> ineligible no-op (does not throw or send)
        let zeroOnlyManager = AppActorIntegrationContextManager(
            apiKey: "pk_test_dev_zero", environmentOverride: .production,
            storage: InMemoryPaymentStorage(), client: client,
            proofStore: InMemoryProofStore(), queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )
        try await zeroOnlyManager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u_zero", isAnonymous: false, isCurrent: { true })
        let callsBeforeZero = client.postIntegrationContextCalls.count
        try await zeroOnlyManager.collectDeviceIdentifiers(
            appUserId: "u_zero", isAnonymous: false, idfa: "  00000000-0000-0000-0000-000000000000  ", isCurrent: { true }
        )
        XCTAssertEqual(client.postIntegrationContextCalls.count, callsBeforeZero)

        // Case 3: advertising + attribution granted, idfa: nil -> idfv only
        let idfvOnlyManager = AppActorIntegrationContextManager(
            apiKey: "pk_test_dev_2", environmentOverride: .production,
            storage: InMemoryPaymentStorage(), client: client,
            proofStore: InMemoryProofStore(), queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )
        try await idfvOnlyManager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u2", isAnonymous: false, isCurrent: { true })
        try await idfvOnlyManager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u2", isAnonymous: false, isCurrent: { true })
        let callsBeforeIDFV = client.postIntegrationContextCalls.count
        try await idfvOnlyManager.collectDeviceIdentifiers(appUserId: "u2", isAnonymous: false, isCurrent: { true })
        XCTAssertEqual(client.postIntegrationContextCalls.count, callsBeforeIDFV + 1)
        let cmds = client.postIntegrationContextCalls.last?.request.commands ?? []
        XCTAssertEqual(cmds.count, 1)
        guard case let .setIdentifier(_, scopeKind, _, key, value, _, _, _, _) = cmds[0] else {
            return XCTFail("Expected set_identifier")
        }
        XCTAssertEqual(scopeKind, "install")
        XCTAssertEqual(key, "idfv")
        XCTAssertEqual(value, validIDFV.lowercased())

        // Case 4: attribution granted, advertising NOT granted -> valid idfa skipped cleanly, idfv sent
        let attrOnlyManager = AppActorIntegrationContextManager(
            apiKey: "pk_test_dev_attr", environmentOverride: .production,
            storage: InMemoryPaymentStorage(), client: client,
            proofStore: InMemoryProofStore(), queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )
        try await attrOnlyManager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_attr", isAnonymous: false, isCurrent: { true })
        try await attrOnlyManager.collectDeviceIdentifiers(
            appUserId: "u_attr", isAnonymous: false, idfa: validIDFA, isCurrent: { true }
        )
        let attrOnlyKeys = Set((client.postIntegrationContextCalls.last?.request.commands ?? []).compactMap { cmd -> String? in
            if case let .setIdentifier(_, _, _, key, _, _, _, _, _) = cmd { return key }
            return nil
        })
        XCTAssertEqual(attrOnlyKeys, ["idfv"])

        // Case 5: both granted + explicit idfa (trimmed/lowercased) -> collects both idfa and idfv
        let bothManager = AppActorIntegrationContextManager(
            apiKey: "pk_test_dev_3", environmentOverride: .production,
            storage: InMemoryPaymentStorage(), client: client,
            proofStore: InMemoryProofStore(), queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )
        try await bothManager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u3", isAnonymous: false, isCurrent: { true })
        try await bothManager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u3", isAnonymous: false, isCurrent: { true })
        try await bothManager.collectDeviceIdentifiers(
            appUserId: "u3", isAnonymous: false, idfa: "  \(validIDFA.uppercased())  ", isCurrent: { true }
        )
        let bothPairs = Dictionary(uniqueKeysWithValues: (client.postIntegrationContextCalls.last?.request.commands ?? []).compactMap { cmd -> (String, String)? in
            if case let .setIdentifier(_, _, _, key, value, _, _, _, _) = cmd { return (key, value) }
            return nil
        })
        XCTAssertEqual(bothPairs, ["idfa": validIDFA.lowercased(), "idfv": validIDFV.lowercased()])
    }

    // MARK: 9. Consent Rejection & Pruning

    func testConsentDeniedAndUnknownRejectionsInvalidateLocalConsentAndPruneSetIdentifiers() async throws {
        let client = MockPaymentClient()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_consent_inv",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: queueStore,
            deviceIdentifierProvider: MockDeviceIdentifierProvider(
                idfv: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"
            )
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_inv", isAnonymous: false, isCurrent: { true }
        )
        let meta0 = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta0.installId)
        let sessionId = try XCTUnwrap(meta0.activeSession?.sessionId)

        // Stage a queued set_identifier and a queued clear_identifier for attribution.
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_inv", installId: installId, sessionId: "other_session", environment: .production,
            isNarrowing: false, purpose: "attribution",
            command: .setIdentifier(
                operationId: "op_queued_set", scopeKind: "install", scopeId: installId,
                key: "adjust_adid", value: "adj_old", clientSeq: 50,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_inv", installId: installId, sessionId: "other_session", environment: .production,
            isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_queued_clear", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 51, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        // Server rejects set_identifier with consent_denied.
        client.postIntegrationContextHandler = { _, req, _ in
            IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: "set_identifier", scopeKind: "install",
                        scopeId: req.installId, key: "appsflyer_id", purpose: nil, clientSeq: 1,
                        version: nil, currentServerVersion: nil, currentConsentVersion: 2,
                        status: "rejected", reason: "consent_denied", currentConsent: nil
                    )
                }
            )
        }
        do {
            try await manager.setIdentifiers(
                [.appsFlyerId: "af_1"], appUserId: "u_inv", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected CONSENT_DENIED")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_DENIED")
            XCTAssertEqual(error.kind, .server)
        }

        let afterDenied = await manager.currentMetadataSnapshot()
        XCTAssertEqual(afterDenied.consents["attribution"]?.decision, "denied")
        XCTAssertTrue(afterDenied.locallyDeniedPurposes.contains("attribution"))
        let remainingAfterDenied = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(remainingAfterDenied.map(\.command.operationId), ["op_queued_clear"])

        // collectDeviceIdentifiers must NOT send idfv while consent is invalidated.
        let postsBeforeCollect = client.postIntegrationContextCalls.count
        try await manager.collectDeviceIdentifiers(appUserId: "u_inv", isAnonymous: false, isCurrent: { true })
        XCTAssertEqual(client.postIntegrationContextCalls.count, postsBeforeCollect)

        // Grant advertising, then reject with consent_unknown -> clears granted state.
        client.postIntegrationContextHandler = nil
        try await manager.setConsent(
            purpose: .advertising, decision: .granted,
            appUserId: "u_inv", isAnonymous: false, isCurrent: { true }
        )
        client.postIntegrationContextHandler = { userId, req, _ in
            IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: "set_identifier", scopeKind: "user",
                        scopeId: userId, key: "meta_fbc", purpose: nil, clientSeq: 2,
                        version: nil, currentServerVersion: nil, currentConsentVersion: 1,
                        status: "rejected", reason: "consent_unknown", currentConsent: nil
                    )
                }
            )
        }
        do {
            try await manager.setIdentifiers(
                [.metaFbc: "fbc_1"], appUserId: "u_inv", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected CONSENT_UNKNOWN")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_UNKNOWN")
        }
        let afterUnknown = await manager.currentMetadataSnapshot()
        XCTAssertEqual(afterUnknown.consents["advertising"]?.decision, "unknown")
        XCTAssertFalse(afterUnknown.locallyDeniedPurposes.contains("advertising"))
        let postsBeforeCollect2 = client.postIntegrationContextCalls.count
        try await manager.collectDeviceIdentifiers(
            appUserId: "u_inv",
            isAnonymous: false,
            idfa: "11111111-2222-4333-8444-555555555555",
            isCurrent: { true }
        )
        XCTAssertEqual(client.postIntegrationContextCalls.count, postsBeforeCollect2)
        XCTAssertEqual(sessionId, afterUnknown.activeSession?.sessionId)
    }

    func testPreExistingAnonymous404DoesNotBootstrapCustomer() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId("appactor-anon-preexisting")
        client.createIntegrationSessionHandler = { _, _ in
            throw AppActorError.serverError(
                httpStatus: 404, code: "NOT_FOUND", message: "Not found",
                details: nil, requestId: "r_pre", isSignatureVerified: true
            )
        }
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_pre_anon", appUserId: nil)
        AppActor.shared.configureForTesting(
            config: config, client: client, storage: storage,
            integrationProofStore: InMemoryProofStore(),
            integrationQueueStore: InMemoryIntegrationQueueBlobStore()
        )
        do {
            try await AppActor.shared.setIntegrationConsent(.attribution, decision: .granted)
            XCTFail("Expected 404")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 404)
        }
        XCTAssertEqual(client.getCustomerCalls.count, 0)
    }

    func testActiveQueueFlushesMatchingSessionWithOriginalOperationIdAndIsolates403OldSession() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_flush_active",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_flush", isAnonymous: false, isCurrent: { true }
        )
        let meta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta.installId)
        let sessionId = try XCTUnwrap(meta.activeSession?.sessionId)

        // Matching command must flush with original operationId, clientSeq, expectedConsentVersion.
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_flush", installId: installId, sessionId: sessionId, environment: .production,
            isNarrowing: false, purpose: "attribution",
            command: .setIdentifier(
                operationId: "op_persisted_active", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", value: "af_persisted", clientSeq: 42,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))
        // Mismatched sessionId command must NOT flush into this session.
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_flush", installId: installId, sessionId: "sess_old_dead", environment: .production,
            isNarrowing: false, purpose: "attribution",
            command: .setIdentifier(
                operationId: "op_wrong_session", scopeKind: "install", scopeId: installId,
                key: "adjust_adid", value: "adj_wrong", clientSeq: 43,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        let callsBefore = client.postIntegrationContextCalls.count
        try await manager.clearIdentifier(.singularDeviceId, appUserId: "u_flush", isAnonymous: false, isCurrent: { true })
        let newCalls = client.postIntegrationContextCalls.dropFirst(callsBefore)
        let flushedIds = newCalls.flatMap { $0.request.commands.map(\.operationId) }
        XCTAssertTrue(flushedIds.contains("op_persisted_active"))
        XCTAssertFalse(flushedIds.contains("op_wrong_session"))
        if case let .setIdentifier(opId, _, _, _, _, seq, expConsent, _, _) = newCalls.first?.request.commands.first {
            XCTAssertEqual(opId, "op_persisted_active")
            XCTAssertEqual(seq, 42)
            XCTAssertEqual(expConsent, 1)
        } else {
            XCTFail("Expected op_persisted_active to flush first")
        }

        // Verified 403 drops old-session queued commands instead of moving them to a new session.
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.serverError(
                httpStatus: 403, code: "FORBIDDEN", message: "Revoked",
                details: nil, requestId: "r_403", isSignatureVerified: true
            )
        }
        do {
            try await manager.setIdentifiers(
                [.appsFlyerId: "af_after"], appUserId: "u_flush", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected 403")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 403)
        }
        let after403Queue = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(after403Queue.isEmpty)
    }

    func testUserScopedExpectedServerVersionRoundTripWithCanonicalServerScopeId() async throws {
        let client = MockPaymentClient()
        client.getIntegrationContextHandler = { _, installId, _ in
            IntegrationContextStateResponseDTO(
                schemaVersion: 1, installId: installId,
                consents: [
                    "attribution": IntegrationConsentSnapshotDTO(
                        purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 1
                    )
                ],
                identifiers: [
                    IntegrationIdentifierMetadataDTO(
                        scopeKind: "user", scopeId: "srv-canonical-uuid-999", key: "appmetrica_profile_id",
                        purpose: "attribution", state: "active", source: "sdk", trustLevel: "client_asserted",
                        clientSeq: 1, serverVersion: 4, lastOperationId: "op_seed",
                        observedAt: nil, updatedBy: nil, createdAt: nil, updatedAt: nil, deletedAt: nil
                    )
                ]
            )
        }
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_ver_key",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setIdentifiers(
            [.appMetricaProfileId: "prof_v5"], appUserId: "local_user_1", isAnonymous: false, isCurrent: { true }
        )
        guard case let .setIdentifier(_, _, _, _, _, _, _, expVer1, _) = client.postIntegrationContextCalls.last?.request.commands.first else {
            return XCTFail("Expected set_identifier")
        }
        XCTAssertEqual(expVer1, 4)

        // version_conflict with canonical server scopeId updates expectedServerVersion to 8.
        client.postIntegrationContextHandler = { _, req, _ in
            IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: req.commands[0].operationId, kind: "set_identifier",
                    scopeKind: "user", scopeId: "srv-canonical-uuid-999", key: "appmetrica_profile_id",
                    purpose: nil, clientSeq: 2, version: 8, currentServerVersion: 8,
                    currentConsentVersion: nil, status: "conflict", reason: "version_conflict", currentConsent: nil
                )]
            )
        }
        do {
            try await manager.setIdentifiers(
                [.appMetricaProfileId: "prof_stale"], appUserId: "local_user_1", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected IDENTIFIER_VERSION_CONFLICT")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "IDENTIFIER_VERSION_CONFLICT")
        }

        client.postIntegrationContextHandler = nil
        try await manager.setIdentifiers(
            [.appMetricaProfileId: "prof_v9"], appUserId: "local_user_1", isAnonymous: false, isCurrent: { true }
        )
        guard case let .setIdentifier(_, _, _, _, _, _, _, expVer2, _) = client.postIntegrationContextCalls.last?.request.commands.first else {
            return XCTFail("Expected set_identifier")
        }
        XCTAssertEqual(expVer2, 8)
    }

    func testEnvironmentChangeInvalidatesOldSessionAndQueue() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let queueCrypto = TestQueueCrypto()
        let envBox = OSAllocatedUnfairLock<String>(initialState: "sandboxReceipt")
        var sessionCounter = 0
        client.createIntegrationSessionHandler = { _, req in
            sessionCounter += 1
            return IntegrationSessionResponseDTO(
                sessionId: "sess_\(sessionCounter)", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_\(sessionCounter)_1234567890", createdAt: nil
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_env_change",
            environmentOverride: nil,
            storage: storage,
            client: client,
            proofStore: proofStore,
            queueCrypto: queueCrypto,
            queueBlobStore: queueStore,
            receiptFileNameProvider: { envBox.withLock { $0 } }
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_env", isAnonymous: false, isCurrent: { true }
        )
        let sandboxMeta = await manager.currentMetadataSnapshot()
        XCTAssertEqual(sandboxMeta.activeSession?.environment, .sandbox)
        let installId = try XCTUnwrap(sandboxMeta.installId)

        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_env", installId: installId, sessionId: sandboxMeta.activeSession?.sessionId,
            environment: .sandbox, isNarrowing: false, purpose: "attribution",
            command: .setIdentifier(
                operationId: "op_sandbox_only", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", value: "af_sandbox", clientSeq: 1,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))

        envBox.withLock { $0 = "receipt" }
        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_env", isAnonymous: false, isCurrent: { true }
        )
        let prodMeta = await manager.currentMetadataSnapshot()
        XCTAssertEqual(prodMeta.activeSession?.environment, .production)
        XCTAssertEqual(prodMeta.activeSession?.sessionId, "sess_2")
        let allSentOpIds = client.postIntegrationContextCalls.flatMap { $0.request.commands.map(\.operationId) }
        XCTAssertFalse(allSentOpIds.contains("op_sandbox_only"))
    }

    func testDuplicateOfflineClearsCoalesceAndVerified400DropsNarrowingBatch() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_clear_coalesce",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_clear", isAnonymous: false, isCurrent: { true }
        )
        let meta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta.installId)
        let sessionId = try XCTUnwrap(meta.activeSession?.sessionId)

        // Two offline clears for the same key coalesce to the latest (clientSeq 2).
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        try? await manager.clearIdentifier(.appsFlyerId, appUserId: "u_clear", isAnonymous: false, isCurrent: { true })
        try? await manager.clearIdentifier(.appsFlyerId, appUserId: "u_clear", isAnonymous: false, isCurrent: { true })
        let queuedClears = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(queuedClears.count, 1)

        // Stage a second distinct narrowing clear so we confirm verified 400 drops only the bad batch.
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_clear", installId: installId, sessionId: sessionId, environment: .production,
            isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_good_clear", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 99, observedAt: "2026-12-23T00:00:09.000Z"
            )
        ))
        // Put another clear for a different key in the queue (co-located -> same batch), and logout.
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_clear", installId: installId, sessionId: sessionId, environment: .production,
            isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_bad_clear", scopeKind: "install", scopeId: installId,
                key: "adjust_adid", clientSeq: 100, observedAt: "2026-12-23T00:00:10.000Z"
            )
        ))
        await manager.handleLogout(appUserId: "u_clear")

        // Verified 400 VALIDATION_ERROR drops the narrowing batch instead of retrying forever.
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.serverError(
                httpStatus: 400, code: "VALIDATION_ERROR", message: "Bad payload",
                details: nil, requestId: "r_400", isSignatureVerified: true
            )
        }
        await manager.flushNarrowingQueue()
        let remainingNarrowing = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(remainingNarrowing.isEmpty)
        let afterDropMeta = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterDropMeta.narrowingSession)
    }

    func testTransientKeychainErrorsPreserveCiphertextAndNarrowingState() async throws {
        let client = MockPaymentClient()
        let proofStore = InMemoryProofStore()
        let queueCrypto = TestQueueCrypto()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_keychain_preserve",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: proofStore,
            queueCrypto: queueCrypto,
            queueBlobStore: queueStore
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_kc", isAnonymous: false, isCurrent: { true }
        )
        let meta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta.installId)
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_kc", installId: installId, sessionId: meta.activeSession?.sessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_narrow_keep", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 5, observedAt: "2026-12-23T00:00:04.000Z"
            )
        ))
        await manager.handleLogout(appUserId: "u_kc")

        let ciphertextBefore = try XCTUnwrap(queueStore.read())
        let snapshotBefore = await manager.currentMetadataSnapshot()
        let narrowingBefore = try XCTUnwrap(snapshotBefore.narrowingSession)

        // 1. Transient proofStore read error during flushNarrowingQueue preserves everything.
        proofStore.failReads = true
        await manager.flushNarrowingQueue()
        let snapshotAfterProofFail = await manager.currentMetadataSnapshot()
        XCTAssertEqual(queueStore.read(), ciphertextBefore)
        XCTAssertEqual(snapshotAfterProofFail.narrowingSession, narrowingBefore)
        proofStore.failReads = false

        // 2. Transient queue decrypt (keyUnavailable) during flushNarrowingQueue preserves everything.
        queueCrypto.simulateKeyUnavailable = true
        await manager.flushNarrowingQueue()
        let snapshotAfterCryptoFail = await manager.currentMetadataSnapshot()
        XCTAssertEqual(queueStore.read(), ciphertextBefore)
        XCTAssertEqual(snapshotAfterCryptoFail.narrowingSession, narrowingBefore)
        queueCrypto.simulateKeyUnavailable = false

        // 3. Transient proofStore read error during handleLogout preserves narrowing state and ciphertext.
        // Keep the existing narrowing command pending while establishing a second user's active session.
        let defaultPostHandler = client.postIntegrationContextHandler
        client.postIntegrationContextHandler = { userId, req, proof in
            if req.commands.contains(where: { $0.operationId == "op_narrow_keep" }) {
                throw AppActorError.networkError(URLError(.notConnectedToInternet))
            }
            if let defaultPostHandler {
                return try await defaultPostHandler(userId, req, proof)
            }
            let results = req.commands.map { cmd -> IntegrationContextItemResultDTO in
                switch cmd {
                case let .setConsent(opId, purpose, decision, policyVersion, expectedVersion):
                    let next = expectedVersion + 1
                    return IntegrationContextItemResultDTO(
                        operationId: opId, kind: "set_consent", scopeKind: "user", scopeId: userId,
                        key: nil, purpose: purpose, clientSeq: nil, version: next,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: IntegrationConsentSnapshotDTO(
                            purpose: purpose, decision: decision, policyVersion: policyVersion, version: next
                        )
                    )
                case let .setIdentifier(opId, scopeKind, scopeId, key, _, clientSeq, _, expectedServerVersion, _):
                    return IntegrationContextItemResultDTO(
                        operationId: opId, kind: "set_identifier", scopeKind: scopeKind, scopeId: scopeId ?? userId,
                        key: key, purpose: nil, clientSeq: clientSeq, version: (expectedServerVersion ?? 0) + 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil, currentConsent: nil
                    )
                case let .clearIdentifier(opId, scopeKind, scopeId, key, clientSeq, _):
                    return IntegrationContextItemResultDTO(
                        operationId: opId, kind: "clear_identifier", scopeKind: scopeKind, scopeId: scopeId ?? userId,
                        key: key, purpose: nil, clientSeq: clientSeq, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil, currentConsent: nil
                    )
                }
            }
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active", results: results
            )
        }
        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_kc_2", isAnonymous: false, isCurrent: { true }
        )
        let ciphertextBeforeLogoutFail = try XCTUnwrap(queueStore.read())
        proofStore.failReads = true
        await manager.handleLogout(appUserId: "u_kc_2")
        let snapshotAfterLogoutFail = await manager.currentMetadataSnapshot()
        XCTAssertEqual(queueStore.read(), ciphertextBeforeLogoutFail)
        XCTAssertEqual(snapshotAfterLogoutFail.narrowingSession, narrowingBefore)
        proofStore.failReads = false
        let remainingAfterLogoutFail = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(remainingAfterLogoutFail.map(\.command.operationId), ["op_narrow_keep"])
    }

    // MARK: 10. Offline Denial Precedence

    func testOfflineDenySupersedesQueuedGrantAndKeepsDenialOnGrantConflict() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w2_deny_supersedes",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        // Seed an active session (server starts with unknown v0).
        try await manager.setConsent(
            purpose: .advertising, decision: .granted,
            appUserId: "u_deny", isAnonymous: false, isCurrent: { true }
        )
        let meta0 = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta0.installId)
        let sessionId = try XCTUnwrap(meta0.activeSession?.sessionId)
        let serverVersion = meta0.consents["advertising"]?.version ?? 0

        // Offline setConsent(.granted) fails with network error and stays queued.
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        try? await manager.setConsent(
            purpose: .advertising, decision: .granted,
            appUserId: "u_deny", isAnonymous: false, isCurrent: { true }
        )
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_deny", installId: installId, sessionId: sessionId, environment: .production,
            isNarrowing: false, purpose: "advertising",
            command: .setIdentifier(
                operationId: "op_queued_ad_id", scopeKind: "user", scopeId: nil,
                key: "meta_fbc", value: "fbc_stale", clientSeq: 9,
                expectedConsentVersion: serverVersion, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))
        let initialQueued = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(initialQueued.count, 2)

        // Subsequent setConsent(.denied) removes the queued grant AND queued set_identifier,
        // and sends denied using the authoritative server version.
        client.postIntegrationContextHandler = { userId, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_consent", scopeKind: "user", scopeId: userId,
                    key: nil, purpose: "advertising", clientSeq: nil, version: serverVersion + 1,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "conflict", reason: "consent_version_conflict",
                    currentConsent: IntegrationConsentSnapshotDTO(
                        purpose: "advertising", decision: "granted", policyVersion: "id-p1", version: serverVersion + 1
                    )
                )]
            )
        }
        let callsBeforeDeny = client.postIntegrationContextCalls.count
        do {
            try await manager.setConsent(
                purpose: .advertising, decision: .denied,
                appUserId: "u_deny", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected CONSENT_VERSION_CONFLICT")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_VERSION_CONFLICT")
        }

        let sentAfterDeny = client.postIntegrationContextCalls.dropFirst(callsBeforeDeny)
        XCTAssertEqual(sentAfterDeny.count, 1)
        guard case let .setConsent(_, purpose, decision, _, expectedVersion) = sentAfterDeny[sentAfterDeny.startIndex].request.commands[0] else {
            return XCTFail("Expected set_consent command")
        }
        XCTAssertEqual(purpose, "advertising")
        XCTAssertEqual(decision, "denied")
        XCTAssertEqual(expectedVersion, serverVersion)
        let queueAfterDeny = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterDeny.isEmpty)

        // Local denial remains enforced even though conflict returned currentConsent.decision == "granted".
        let metaAfterConflict = await manager.currentMetadataSnapshot()
        XCTAssertTrue(metaAfterConflict.locallyDeniedPurposes.contains("advertising"))
        do {
            try await manager.setIdentifiers(
                [.metaFbc: "fbc_blocked"], appUserId: "u_deny", isAnonymous: false, isCurrent: { true }
            )
            XCTFail("Expected CONSENT_DENIED")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_DENIED")
        }
    }

    func testOfflineClearSupersedesQueuedSetIdentifierForSameKey() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w2_clear_supersedes",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setConsent(
            purpose: .attribution, decision: .granted,
            appUserId: "u_clr", isAnonymous: false, isCurrent: { true }
        )

        // Queue set_identifier offline.
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        try? await manager.setIdentifiers(
            [.appsFlyerId: "af_old_never_upload"], appUserId: "u_clr", isAnonymous: false, isCurrent: { true }
        )
        let queuedAfterSet = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(queuedAfterSet.count, 1)

        // Call clearIdentifier while offline; queued set_identifier must be removed immediately.
        try? await manager.clearIdentifier(.appsFlyerId, appUserId: "u_clr", isAnonymous: false, isCurrent: { true })
        let queued = try await manager.pendingQueueSnapshot()
        XCTAssertEqual(queued.count, 1)
        if case .clearIdentifier = queued[0].command {
            // expected
        } else {
            return XCTFail("Expected clear_identifier only in queue")
        }

        // Come back online and trigger another clearIdentifier: old value must never be uploaded.
        let callsBeforeOnline = client.postIntegrationContextCalls.count
        client.postIntegrationContextHandler = nil
        try await manager.clearIdentifier(.appsFlyerId, appUserId: "u_clr", isAnonymous: false, isCurrent: { true })
        let sentCommands = client.postIntegrationContextCalls.dropFirst(callsBeforeOnline).flatMap(\.request.commands)
        XCTAssertFalse(sentCommands.contains {
            if case let .setIdentifier(_, _, _, key, value, _, _, _, _) = $0 {
                return key == "appsflyer_id" && value == "af_old_never_upload"
            }
            return false
        })
        XCTAssertTrue(sentCommands.contains {
            if case let .clearIdentifier(_, _, _, key, _, _) = $0 {
                return key == "appsflyer_id"
            }
            return false
        })
    }

    func testCollectDeviceIdentifiersNeverPersistsIDFAAndDropsLegacyQueuedIDFAWhenIneligible() async throws {
        let client = MockPaymentClient()
        let queueCrypto = TestQueueCrypto()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let validIDFA = "11111111-2222-4333-8444-555555555555"
        let validIDFV = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w2_idfa_live",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: queueCrypto,
            queueBlobStore: queueStore,
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )

        try await manager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u_idfa", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_idfa", isAnonymous: false, isCurrent: { true })

        // Fail live send with network error: idfa must NOT be persisted in the encrypted queue.
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        do {
            try await manager.collectDeviceIdentifiers(
                appUserId: "u_idfa", isAnonymous: false, idfa: validIDFA, isCurrent: { true }
            )
            XCTFail("Expected network error")
        } catch let error as AppActorError {
            XCTAssertTrue(error.isTransient)
        }

        let queuedAfterFailure = try await manager.pendingQueueSnapshot()
        XCTAssertFalse(queuedAfterFailure.contains {
            if case let .setIdentifier(_, _, _, key, _, _, _, _, _) = $0.command { return key == "idfa" }
            return false
        })
        XCTAssertTrue(queuedAfterFailure.contains {
            if case let .setIdentifier(_, _, _, key, _, _, _, _, _) = $0.command { return key == "idfv" }
            return false
        })

        // Simulate a legacy queued idfa written directly into queueBlobStore; flush must drop it.
        let meta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta.installId)
        let sessionId = try XCTUnwrap(meta.activeSession?.sessionId)
        let legacyEntry = PendingIntegrationCommand(
            userId: "u_idfa", installId: installId, sessionId: sessionId, environment: .production,
            isNarrowing: false, purpose: "advertising",
            command: .setIdentifier(
                operationId: "op_legacy_idfa", scopeKind: "install", scopeId: installId,
                key: "idfa", value: validIDFA, clientSeq: 99,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        )
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_w2_idfa_live")
        let sealedLegacy = try XCTUnwrap(queueCrypto.seal(JSONEncoder().encode([legacyEntry]), cacheKey: "integration-queue-v1:\(projectScope)"))
        try queueStore.write(sealedLegacy)

        client.postIntegrationContextHandler = nil
        let callsBeforeFlush = client.postIntegrationContextCalls.count
        try await manager.collectDeviceIdentifiers(appUserId: "u_idfa", isAnonymous: false, idfa: nil, isCurrent: { true })
        let sentDuringFlush = client.postIntegrationContextCalls.dropFirst(callsBeforeFlush).flatMap(\.request.commands)
        XCTAssertFalse(sentDuringFlush.contains { $0.operationId == "op_legacy_idfa" })
        let queueAfterFlush = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterFlush.isEmpty)
    }

    func testCallerSuppliedAnonPrefixedIdInConfigureDoesNotBootstrapCustomerOn404() async throws {
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        client.createIntegrationSessionHandler = { _, _ in
            throw AppActorError.serverError(
                httpStatus: 404, code: "NOT_FOUND", message: "Not found",
                details: nil, requestId: "r_caller_anon", isSignatureVerified: true
            )
        }

        let config = AppActorPaymentConfiguration(apiKey: "pk_test_w2_caller_anon", appUserId: "appactor-anon-custom")
        AppActor.shared.configureForTesting(
            config: config, client: client, storage: storage,
            integrationProofStore: InMemoryProofStore(),
            integrationQueueStore: InMemoryIntegrationQueueBlobStore()
        )
        do {
            try await AppActor.shared.setIntegrationConsent(.attribution, decision: .granted)
            XCTFail("Expected 404")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 404)
        }
        XCTAssertEqual(client.getCustomerCalls.count, 0)
    }

    func testLogoutKeychainWriteAndQueueDecryptFailuresPreserveNarrowingStateAndCiphertext() async throws {
        let client = MockPaymentClient()
        let proofStore = InMemoryProofStore()
        let queueCrypto = TestQueueCrypto()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w2_logout_preserve",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: proofStore,
            queueCrypto: queueCrypto,
            queueBlobStore: queueStore
        )

        // Establish user_1 narrowing session + queued clear.
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_log_1", isAnonymous: false, isCurrent: { true })
        let meta1 = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta1.installId)
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_log_1", installId: installId, sessionId: meta1.activeSession?.sessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_narrow_u1", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 10, observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))
        await manager.handleLogout(appUserId: "u_log_1")
        let logoutMeta1 = await manager.currentMetadataSnapshot()
        let narrowingMeta1 = try XCTUnwrap(logoutMeta1.narrowingSession)
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_w2_logout_preserve")
        let narrowingAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "narrowing")
        let activeAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")
        let narrowingProof1 = try XCTUnwrap(try proofStore.readProof(account: narrowingAccount))

        // Keep u_log_1 narrowing command failing transiently while u_log_2 gets an active session.
        let origPost = client.postIntegrationContextHandler
        client.postIntegrationContextHandler = { userId, req, proof in
            if req.commands.contains(where: { $0.operationId == "op_narrow_u1" }) {
                throw AppActorError.networkError(URLError(.notConnectedToInternet))
            }
            if let origPost { return try await origPost(userId, req, proof) }
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: "set_consent", scopeKind: "user", scopeId: userId,
                        key: nil, purpose: "attribution", clientSeq: nil, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: IntegrationConsentSnapshotDTO(
                            purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 1
                        )
                    )
                }
            )
        }
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_log_2", isAnonymous: false, isCurrent: { true })
        let meta2 = await manager.currentMetadataSnapshot()
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_log_2", installId: installId, sessionId: meta2.activeSession?.sessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_narrow_u2", scopeKind: "install", scopeId: installId,
                key: "adjust_adid", clientSeq: 11, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        // 1. Keychain write error on narrowing proof during logout preserves existing narrowing proof/session/commands AND active proof.
        proofStore.failWrites = true
        await manager.handleLogout(appUserId: "u_log_2")
        proofStore.failWrites = false
        let afterWriteFail = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterWriteFail.activeSession)
        XCTAssertEqual(afterWriteFail.narrowingSession, narrowingMeta1)
        XCTAssertEqual(try proofStore.readProof(account: narrowingAccount), narrowingProof1)
        XCTAssertNotNil(try proofStore.readProof(account: activeAccount))
        let queuedAfterWriteFail = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queuedAfterWriteFail.contains { $0.command.operationId == "op_narrow_u1" })

        // 2. Queue decrypt failure (keyUnavailable) during logout preserves ciphertext, active proof, and narrowing state.
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_log_3", isAnonymous: false, isCurrent: { true })
        let activeProof3 = try XCTUnwrap(try proofStore.readProof(account: activeAccount))
        let ciphertextBefore = try XCTUnwrap(queueStore.read())
        queueCrypto.simulateKeyUnavailable = true
        await manager.handleLogout(appUserId: "u_log_3")
        queueCrypto.simulateKeyUnavailable = false
        let afterDecryptFail = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterDecryptFail.activeSession)
        XCTAssertEqual(afterDecryptFail.narrowingSession, narrowingMeta1)
        XCTAssertEqual(queueStore.read(), ciphertextBefore)
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), activeProof3)
        XCTAssertEqual(try proofStore.readProof(account: narrowingAccount), narrowingProof1)
    }

    func testClearFreshlyMintedAnonymousDoesNotWaitOnInFlightIntegrationRequest() async throws {
        let client = MockPaymentClient()
        let requestEntered = AsyncSignal()
        let releaseRequest = AsyncSignal()
        let enteredOnce = OSAllocatedUnfairLock(initialState: false)
        var sessionAttempts = 0

        client.createIntegrationSessionHandler = { _, req in
            sessionAttempts += 1
            if sessionAttempts == 1 {
                enteredOnce.withLock { $0 = true }
                await requestEntered.signal()
                await releaseRequest.wait()
                throw AppActorError.serverError(
                    httpStatus: 404, code: "NOT_FOUND", message: "Not found",
                    details: nil, requestId: "r_block", isSignatureVerified: true
                )
            }
            return IntegrationSessionResponseDTO(
                sessionId: "sess_after", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_after_1234567890", createdAt: nil
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w2_lock_free_clear",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore(),
            freshlyMintedAnonymousAppUserId: "appactor-anon-fresh-lockfree"
        )

        let inFlightTask = Task {
            try await manager.setConsent(
                purpose: .attribution, decision: .granted,
                appUserId: "appactor-anon-fresh-lockfree", isAnonymous: true, isCurrent: { true }
            )
        }

        await requestEntered.wait()
        XCTAssertTrue(enteredOnce.withLock { $0 })

        // Synchronous lock-free clear returns immediately while manager actor is blocked in HTTP call.
        manager.clearFreshlyMintedAnonymousAppUserId(matching: "appactor-anon-fresh-lockfree")

        await releaseRequest.signal()
        do {
            try await inFlightTask.value
            XCTFail("Expected 404 without anonymous bootstrap because freshly minted ID was already cleared")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 404)
        }
        XCTAssertEqual(client.getCustomerCalls.count, 0)
    }

    // MARK: 11. Consent Version Conflict Handling

    func testConsentVersionConflictFollowedByContextRefreshKeepsLocalDenialEnforced() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w3_local_deny_refresh",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u_w3_deny", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_w3_deny", isAnonymous: false, isCurrent: { true })

        // Denial conflicts with server returning advertising=granted.
        client.postIntegrationContextHandler = { userId, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_consent", scopeKind: "user", scopeId: userId,
                    key: nil, purpose: "advertising", clientSeq: nil, version: 5,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "conflict", reason: "consent_version_conflict",
                    currentConsent: IntegrationConsentSnapshotDTO(
                        purpose: "advertising", decision: "granted", policyVersion: "id-p1", version: 5
                    )
                )]
            )
        }
        do {
            try await manager.setConsent(purpose: .advertising, decision: .denied, appUserId: "u_w3_deny", isAnonymous: false, isCurrent: { true })
            XCTFail("Expected CONSENT_VERSION_CONFLICT")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_VERSION_CONFLICT")
        }

        // Context refresh GET triggered by consent_version_mismatch on another purpose returns granted for both.
        let getsBefore = client.getIntegrationContextCalls.count
        client.getIntegrationContextHandler = { _, installId, _ in
            IntegrationContextStateResponseDTO(
                schemaVersion: 1, installId: installId,
                consents: [
                    "advertising": IntegrationConsentSnapshotDTO(purpose: "advertising", decision: "granted", policyVersion: "id-p1", version: 5),
                    "attribution": IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 6)
                ],
                identifiers: []
            )
        }
        client.postIntegrationContextHandler = { _, req, _ in
            let cmd = req.commands[0]
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: [IntegrationContextItemResultDTO(
                    operationId: cmd.operationId, kind: "set_identifier", scopeKind: "install", scopeId: req.installId,
                    key: "appsflyer_id", purpose: nil, clientSeq: 1, version: nil,
                    currentServerVersion: nil, currentConsentVersion: 6,
                    status: "conflict", reason: "consent_version_mismatch", currentConsent: nil
                )]
            )
        }
        do {
            try await manager.setIdentifiers([.appsFlyerId: "af_w3"], appUserId: "u_w3_deny", isAnonymous: false, isCurrent: { true })
            XCTFail("Expected CONSENT_VERSION_MISMATCH")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_VERSION_MISMATCH")
        }

        XCTAssertEqual(client.getIntegrationContextCalls.count, getsBefore + 1)
        let meta = await manager.currentMetadataSnapshot()
        XCTAssertTrue(meta.locallyDeniedPurposes.contains("advertising"))
        do {
            try await manager.setIdentifiers([.metaFbc: "fbc_blocked"], appUserId: "u_w3_deny", isAnonymous: false, isCurrent: { true })
            XCTFail("Expected CONSENT_DENIED")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_DENIED")
        }
    }

    func testLegacyQueuedIDFADroppedUnconditionallyWhenAdvertisingGranted() async throws {
        let client = MockPaymentClient()
        let queueCrypto = TestQueueCrypto()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let validIDFA = "11111111-2222-4333-8444-555555555555"
        let validIDFV = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w3_drop_idfa",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: queueCrypto,
            queueBlobStore: queueStore,
            deviceIdentifierProvider: MockDeviceIdentifierProvider(idfv: validIDFV)
        )

        try await manager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u_w3_idfa", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_w3_idfa", isAnonymous: false, isCurrent: { true })

        let meta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta.installId)
        let sessionId = try XCTUnwrap(meta.activeSession?.sessionId)
        let legacyEntry = PendingIntegrationCommand(
            userId: "u_w3_idfa", installId: installId, sessionId: sessionId, environment: .production,
            isNarrowing: false, purpose: "advertising",
            command: .setIdentifier(
                operationId: "op_legacy_idfa_auth", scopeKind: "install", scopeId: installId,
                key: "idfa", value: validIDFA, clientSeq: 99,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        )
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_w3_drop_idfa")
        let sealedLegacy = try XCTUnwrap(queueCrypto.seal(JSONEncoder().encode([legacyEntry]), cacheKey: "integration-queue-v1:\(projectScope)"))
        try queueStore.write(sealedLegacy)

        let callsBeforeFlush = client.postIntegrationContextCalls.count
        try await manager.setIdentifiers([.appsFlyerId: "af_flush_trigger"], appUserId: "u_w3_idfa", isAnonymous: false, isCurrent: { true })

        let sentCommands = client.postIntegrationContextCalls.dropFirst(callsBeforeFlush).flatMap(\.request.commands)
        XCTAssertFalse(sentCommands.contains {
            if case let .setIdentifier(_, _, _, key, _, _, _, _, _) = $0 { return key == "idfa" }
            return false
        })
        let remainingQueue = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(remainingQueue.isEmpty)
    }

    func testPrivacyManifestMatchesZeroTrackingPosture() throws {
        let manifestURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AppActor/Resources/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: manifestURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertNil(plist["NSPrivacyTrackingDomains"])

        let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        XCTAssertEqual(collected.count, 1)
        XCTAssertEqual(collected[0]["NSPrivacyCollectedDataType"] as? String, "NSPrivacyCollectedDataTypePurchaseHistory")
        XCTAssertEqual(collected[0]["NSPrivacyCollectedDataTypeLinked"] as? Bool, false)
        XCTAssertEqual(collected[0]["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertEqual(
            collected[0]["NSPrivacyCollectedDataTypePurposes"] as? [String],
            ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
        )

        let accessed = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        XCTAssertEqual(accessed.count, 1)
        XCTAssertEqual(accessed[0]["NSPrivacyAccessedAPIType"] as? String, "NSPrivacyAccessedAPICategoryUserDefaults")
        XCTAssertEqual(accessed[0]["NSPrivacyAccessedAPITypeReasons"] as? [String], ["CA92.1"])
    }

    func testLogoutNarrowingProofWriteFailureFlushesViaActiveProofSlotBeforeNextSession() async throws {
        let client = MockPaymentClient()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_w3_active_fallback")
        let activeAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")
        let narrowingAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "narrowing")

        client.createIntegrationSessionHandler = { userId, req in
            if userId == "u_w3_next" {
                let activeBeforeNext = try? proofStore.readProof(account: activeAccount)
                events.withLock { $0.append("createSession:\(userId):activeNil=\(activeBeforeNext == nil)") }
            }
            return IntegrationSessionResponseDTO(
                sessionId: "sess_\(userId)", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_\(userId)_1234567890", createdAt: nil
            )
        }
        client.postIntegrationContextHandler = { userId, req, proof in
            let opIds = req.commands.map(\.operationId).joined(separator: ",")
            events.withLock { $0.append("post:\(userId):\(proof):\(opIds)") }
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    let isConsent: Bool
                    if case .setConsent = cmd { isConsent = true } else { isConsent = false }
                    return IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: isConsent ? "set_consent" : "clear_identifier",
                        scopeKind: isConsent ? "user" : "install", scopeId: isConsent ? userId : req.installId,
                        key: isConsent ? nil : "appsflyer_id", purpose: isConsent ? "attribution" : nil,
                        clientSeq: isConsent ? nil : 10, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: isConsent
                            ? IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 1)
                            : nil
                    )
                }
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_w3_active_fallback",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: proofStore,
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: queueStore
        )

        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_w3_out", isAnonymous: false, isCurrent: { true })
        let outMeta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(outMeta.installId)
        let outSessionId = try XCTUnwrap(outMeta.activeSession?.sessionId)

        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_w3_out", installId: installId, sessionId: outSessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .setIdentifier(
                operationId: "op_drop_set", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", value: "af_secret", clientSeq: 9,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_w3_out", installId: installId, sessionId: outSessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_narrow_fallback", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 10, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        // Transient Keychain write failure on narrowingProofAccount during logout with no prior narrowingSession.
        proofStore.failWrites = true
        await manager.handleLogout(appUserId: "u_w3_out")
        proofStore.failWrites = false

        let afterLogout = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterLogout.activeSession)
        XCTAssertEqual(afterLogout.narrowingSession?.userId, "u_w3_out")
        XCTAssertEqual(afterLogout.narrowingSession?.sessionId, outSessionId)
        XCTAssertEqual(afterLogout.narrowingSession?.usesActiveProofSlot, true)
        XCTAssertNil(try proofStore.readProof(account: narrowingAccount))
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_w3_out_1234567890")
        let queuedAfterLogout = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queuedAfterLogout.contains { $0.command.operationId == "op_narrow_fallback" && !$0.isNarrowing })

        // Next user session trigger flushes outgoing narrowing clear via active slot BEFORE creating u_w3_next session.
        events.withLock { $0.removeAll() }
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_w3_next", isAnonymous: false, isCurrent: { true })

        let observedEvents = events.withLock { $0 }
        XCTAssertEqual(observedEvents.first, "post:u_w3_out:proof_u_w3_out_1234567890:op_narrow_fallback")
        XCTAssertTrue(observedEvents.contains("createSession:u_w3_next:activeNil=true"))
        XCTAssertFalse(observedEvents.contains { $0.contains("op_drop_set") })
        let afterNext = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterNext.narrowingSession)
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_w3_next_1234567890")
    }

    // MARK: 11. Surgical Follow-Up Fixes

    func testVerified403PreservesLocallyDeniedPurposesForSameUserAcrossReseed() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_fix1_403_deny",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u_fix1", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_fix1", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .advertising, decision: .denied, appUserId: "u_fix1", isAnonymous: false, isCurrent: { true })

        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.serverError(
                httpStatus: 403, code: "FORBIDDEN", message: "Invalid session",
                details: nil, requestId: "r_fix1_403", isSignatureVerified: true
            )
        }
        do {
            try await manager.setIdentifiers([.appsFlyerId: "af_403"], appUserId: "u_fix1", isAnonymous: false, isCurrent: { true })
            XCTFail("Expected 403")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 403)
        }

        let after403 = await manager.currentMetadataSnapshot()
        XCTAssertNil(after403.activeSession)
        XCTAssertTrue(after403.locallyDeniedPurposes.contains("advertising"))

        // Re-seed a new session for the same user where server reports advertising=granted.
        let sessionsBefore = client.createIntegrationSessionCalls.count
        client.getIntegrationContextHandler = { _, installId, _ in
            IntegrationContextStateResponseDTO(
                schemaVersion: 1, installId: installId,
                consents: [
                    "advertising": IntegrationConsentSnapshotDTO(purpose: "advertising", decision: "granted", policyVersion: "id-p1", version: 5),
                    "attribution": IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 2)
                ],
                identifiers: []
            )
        }
        client.postIntegrationContextHandler = nil
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_fix1", isAnonymous: false, isCurrent: { true })
        XCTAssertEqual(client.createIntegrationSessionCalls.count, sessionsBefore + 1)

        let afterReseed = await manager.currentMetadataSnapshot()
        XCTAssertTrue(afterReseed.locallyDeniedPurposes.contains("advertising"))
        do {
            try await manager.setIdentifiers([.metaFbc: "fbc_blocked_after_403"], appUserId: "u_fix1", isAnonymous: false, isCurrent: { true })
            XCTFail("Expected CONSENT_DENIED")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "CONSENT_DENIED")
        }
    }

    func testLogoutProofWriteFailureFollowedByLoginPreservesActiveProofAndFlushesNarrowing() async throws {
        let client = MockPaymentClient()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_fix2_logout_login")
        let activeAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")

        client.createIntegrationSessionHandler = { userId, req in
            if userId == "u_fix2_next" {
                let activeBeforeNext = try? proofStore.readProof(account: activeAccount)
                events.withLock { $0.append("createSession:\(userId):activeNil=\(activeBeforeNext == nil)") }
            }
            return IntegrationSessionResponseDTO(
                sessionId: "sess_\(userId)", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_\(userId)_1234567890", createdAt: nil
            )
        }
        client.postIntegrationContextHandler = { userId, req, proof in
            let opIds = req.commands.map(\.operationId).joined(separator: ",")
            events.withLock { $0.append("post:\(userId):\(proof):\(opIds)") }
            return IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    let isConsent: Bool
                    if case .setConsent = cmd { isConsent = true } else { isConsent = false }
                    return IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: isConsent ? "set_consent" : "clear_identifier",
                        scopeKind: isConsent ? "user" : "install", scopeId: isConsent ? userId : req.installId,
                        key: isConsent ? nil : "appsflyer_id", purpose: isConsent ? "attribution" : nil,
                        clientSeq: isConsent ? nil : 10, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: isConsent
                            ? IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 1)
                            : nil
                    )
                }
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_fix2_logout_login",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: proofStore,
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: queueStore
        )

        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_fix2_out", isAnonymous: false, isCurrent: { true })
        let outMeta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(outMeta.installId)
        let outSessionId = try XCTUnwrap(outMeta.activeSession?.sessionId)

        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_fix2_out", installId: installId, sessionId: outSessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_fix2_narrow", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 10, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        proofStore.failWrites = true
        await manager.handleLogout(appUserId: "u_fix2_out")
        proofStore.failWrites = false

        // Simulate subsequent logIn (previousId is the anonymous ID minted on logout).
        await manager.handleIdentityChanged(previousUserId: "appactor-anon-after-logout", newUserId: "u_fix2_next")
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_fix2_out_1234567890")

        events.withLock { $0.removeAll() }
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_fix2_next", isAnonymous: false, isCurrent: { true })

        let observedEvents = events.withLock { $0 }
        XCTAssertEqual(observedEvents.first, "post:u_fix2_out:proof_u_fix2_out_1234567890:op_fix2_narrow")
        XCTAssertTrue(observedEvents.contains("createSession:u_fix2_next:activeNil=true"))
        let afterNext = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterNext.narrowingSession)
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_fix2_next_1234567890")
    }

    func testQueuedSetIdentifierForLocallyDeniedPurposeIsDroppedDuringFlush() async throws {
        let client = MockPaymentClient()
        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_fix3_flush_drop",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: InMemoryProofStore(),
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: InMemoryIntegrationQueueBlobStore()
        )

        try await manager.setConsent(purpose: .advertising, decision: .granted, appUserId: "u_fix3", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_fix3", isAnonymous: false, isCurrent: { true })
        try await manager.setConsent(purpose: .advertising, decision: .denied, appUserId: "u_fix3", isAnonymous: false, isCurrent: { true })

        let meta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(meta.installId)
        let sessionId = try XCTUnwrap(meta.activeSession?.sessionId)
        XCTAssertTrue(meta.locallyDeniedPurposes.contains("advertising"))

        // Simulate a queued set_identifier surviving an interrupted cleanup after local denial.
        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_fix3", installId: installId, sessionId: sessionId,
            environment: .production, isNarrowing: false, purpose: "advertising",
            command: .setIdentifier(
                operationId: "op_denied_set_id", scopeKind: "install", scopeId: installId,
                key: "meta_fbc", value: "fb.1.1234567890", clientSeq: 50,
                expectedConsentVersion: 1, expectedServerVersion: nil,
                observedAt: "2026-12-23T00:00:00.000Z"
            )
        ))

        let callsBeforeFlush = client.postIntegrationContextCalls.count
        try await manager.setIdentifiers([.appsFlyerId: "af_flush_trigger"], appUserId: "u_fix3", isAnonymous: false, isCurrent: { true })

        let sentCommands = client.postIntegrationContextCalls.dropFirst(callsBeforeFlush).flatMap(\.request.commands)
        XCTAssertFalse(sentCommands.contains { $0.operationId == "op_denied_set_id" })
        let remainingQueue = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(remainingQueue.isEmpty)
    }

    func testNarrowingFallbackProofNotOverwrittenWhenFlushFailsAndNarrowingSlotUnwritable() async throws {
        let client = MockPaymentClient()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_guard_fallback")
        let activeAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")
        let narrowingAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "narrowing")

        client.createIntegrationSessionHandler = { userId, req in
            IntegrationSessionResponseDTO(
                sessionId: "sess_\(userId)", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_\(userId)_1234567890", createdAt: nil
            )
        }
        client.postIntegrationContextHandler = { userId, req, _ in
            IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    let isConsent: Bool
                    if case .setConsent = cmd { isConsent = true } else { isConsent = false }
                    return IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: isConsent ? "set_consent" : "clear_identifier",
                        scopeKind: isConsent ? "user" : "install", scopeId: isConsent ? userId : req.installId,
                        key: isConsent ? nil : "appsflyer_id", purpose: isConsent ? "attribution" : nil,
                        clientSeq: isConsent ? nil : 10, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: isConsent
                            ? IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 1)
                            : nil
                    )
                }
            )
        }

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_guard_fallback",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: proofStore,
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: queueStore
        )

        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_guard_out", isAnonymous: false, isCurrent: { true })
        let outMeta = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(outMeta.installId)
        let outSessionId = try XCTUnwrap(outMeta.activeSession?.sessionId)

        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_guard_out", installId: installId, sessionId: outSessionId,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_guard_narrow", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 10, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        // Fail writes only on narrowingProofAccount so activeProofAccount would be overwritten if unguarded.
        proofStore.failWriteAccounts = [narrowingAccount]
        await manager.handleLogout(appUserId: "u_guard_out")

        let afterLogout = await manager.currentMetadataSnapshot()
        XCTAssertEqual(afterLogout.narrowingSession?.usesActiveProofSlot, true)
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_guard_out_1234567890")
        XCTAssertNil(try proofStore.readProof(account: narrowingAccount))

        // Narrowing flush hits transient network error while narrowingProofAccount is still unwritable.
        let savedHandler = client.postIntegrationContextHandler
        client.postIntegrationContextHandler = { _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        do {
            try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_guard_next", isAnonymous: false, isCurrent: { true })
            XCTFail("Expected KEYCHAIN_UNAVAILABLE when narrowing fallback proof cannot be migrated")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "KEYCHAIN_UNAVAILABLE")
        }

        // Original proof in activeProofAccount is untouched and no new session was issued.
        XCTAssertFalse(client.createIntegrationSessionCalls.contains { $0.appUserId == "u_guard_next" })
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_guard_out_1234567890")
        let afterFailedNext = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterFailedNext.activeSession)
        XCTAssertEqual(afterFailedNext.narrowingSession?.usesActiveProofSlot, true)

        // Once connectivity recovers, narrowing queue still flushes with outgoing user's original proof and clears cleanly.
        client.postIntegrationContextHandler = savedHandler
        await manager.flushNarrowingQueue()

        let flushed = try XCTUnwrap(client.postIntegrationContextCalls.last)
        XCTAssertEqual(flushed.appUserId, "u_guard_out")
        XCTAssertEqual(flushed.installProof, "proof_u_guard_out_1234567890")
        XCTAssertEqual(flushed.request.commands.map(\.operationId), ["op_guard_narrow"])
        let afterFlush = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterFlush.narrowingSession)
        XCTAssertNil(try proofStore.readProof(account: activeAccount))
        XCTAssertNil(try proofStore.readProof(account: narrowingAccount))
        let remainingQueue = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(remainingQueue.isEmpty)
    }

    func testMigratedNarrowingProofPreservedAcrossSubsequentUserLogoutWithoutNewNarrowing() async throws {
        let client = MockPaymentClient()
        let proofStore = InMemoryProofStore()
        let queueStore = InMemoryIntegrationQueueBlobStore()
        let projectScope = AppActorCacheResource.apiKeyHash("pk_test_migrated_logout")
        let activeAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "active")
        let narrowingAccount = AppActorIntegrationProofKeychain.account(projectScope: projectScope, slot: "narrowing")

        client.createIntegrationSessionHandler = { userId, req in
            IntegrationSessionResponseDTO(
                sessionId: "sess_\(userId)", installId: req.installId, environment: req.environment,
                status: "active", installProof: "proof_\(userId)_1234567890", createdAt: nil
            )
        }
        let makeAppliedHandler: @Sendable (String, IntegrationContextWriteRequest, String) async throws -> IntegrationContextWriteResponseDTO = { userId, req, _ in
            IntegrationContextWriteResponseDTO(
                schemaVersion: 1, installId: req.installId, sessionMode: "active",
                results: req.commands.map { cmd in
                    let isConsent: Bool
                    if case .setConsent = cmd { isConsent = true } else { isConsent = false }
                    return IntegrationContextItemResultDTO(
                        operationId: cmd.operationId, kind: isConsent ? "set_consent" : "clear_identifier",
                        scopeKind: isConsent ? "user" : "install", scopeId: isConsent ? userId : req.installId,
                        key: isConsent ? nil : "appsflyer_id", purpose: isConsent ? "attribution" : nil,
                        clientSeq: isConsent ? nil : 10, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: isConsent
                            ? IntegrationConsentSnapshotDTO(purpose: "attribution", decision: "granted", policyVersion: "id-p1", version: 1)
                            : nil
                    )
                }
            )
        }
        client.postIntegrationContextHandler = makeAppliedHandler

        let manager = AppActorIntegrationContextManager(
            apiKey: "pk_test_migrated_logout",
            environmentOverride: .production,
            storage: InMemoryPaymentStorage(),
            client: client,
            proofStore: proofStore,
            queueCrypto: TestQueueCrypto(),
            queueBlobStore: queueStore
        )

        // User A creates a session and queues a narrowing-eligible command.
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_mig_a", isAnonymous: false, isCurrent: { true })
        let metaA = await manager.currentMetadataSnapshot()
        let installId = try XCTUnwrap(metaA.installId)
        let sessionIdA = try XCTUnwrap(metaA.activeSession?.sessionId)

        try await manager.enqueuePendingCommandForTesting(PendingIntegrationCommand(
            userId: "u_mig_a", installId: installId, sessionId: sessionIdA,
            environment: .production, isNarrowing: false, purpose: "attribution",
            command: .clearIdentifier(
                operationId: "op_mig_a_narrow", scopeKind: "install", scopeId: installId,
                key: "appsflyer_id", clientSeq: 10, observedAt: "2026-12-23T00:00:01.000Z"
            )
        ))

        // User A logs out with Keychain write failure on narrowingProofAccount.
        proofStore.failWriteAccounts = [narrowingAccount]
        await manager.handleLogout(appUserId: "u_mig_a")
        proofStore.failWriteAccounts = []

        let afterLogoutA = await manager.currentMetadataSnapshot()
        XCTAssertEqual(afterLogoutA.narrowingSession?.usesActiveProofSlot, true)
        XCTAssertNil(try proofStore.readProof(account: narrowingAccount))
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_mig_a_1234567890")
        let queueAfterLogoutA = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterLogoutA.contains { $0.command.operationId == "op_mig_a_narrow" && !$0.isNarrowing })

        // Narrowing flush hits transient network error for User A while narrowingProofAccount succeeds on migration;
        // User B creates and seeds its session cleanly.
        client.postIntegrationContextHandler = { userId, req, proof in
            if userId == "u_mig_a" {
                throw AppActorError.networkError(URLError(.notConnectedToInternet))
            }
            return try await makeAppliedHandler(userId, req, proof)
        }
        try await manager.setConsent(purpose: .attribution, decision: .granted, appUserId: "u_mig_b", isAnonymous: false, isCurrent: { true })

        let afterSessionB = await manager.currentMetadataSnapshot()
        XCTAssertEqual(afterSessionB.activeSession?.userId, "u_mig_b")
        XCTAssertEqual(afterSessionB.narrowingSession?.userId, "u_mig_a")
        XCTAssertEqual(afterSessionB.narrowingSession?.usesActiveProofSlot, false)
        XCTAssertEqual(try proofStore.readProof(account: narrowingAccount), "proof_u_mig_a_1234567890")
        XCTAssertEqual(try proofStore.readProof(account: activeAccount), "proof_u_mig_b_1234567890")
        let queueAfterSessionB = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterSessionB.contains { $0.command.operationId == "op_mig_a_narrow" && !$0.isNarrowing })

        // User B logs out with no new narrowing commands; User A's migrated narrowing state must survive.
        await manager.handleLogout(appUserId: "u_mig_b")

        let afterLogoutB = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterLogoutB.activeSession)
        XCTAssertEqual(afterLogoutB.narrowingSession?.userId, "u_mig_a")
        XCTAssertEqual(afterLogoutB.narrowingSession?.usesActiveProofSlot, false)
        XCTAssertEqual(try proofStore.readProof(account: narrowingAccount), "proof_u_mig_a_1234567890")
        XCTAssertNil(try proofStore.readProof(account: activeAccount))
        let queueAfterLogoutB = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(queueAfterLogoutB.contains { $0.command.operationId == "op_mig_a_narrow" && !$0.isNarrowing })

        // Once network recovers, User A's preserved command flushes cleanly with User A's proof.
        client.postIntegrationContextHandler = makeAppliedHandler
        await manager.flushNarrowingQueue()

        let flushed = try XCTUnwrap(client.postIntegrationContextCalls.last)
        XCTAssertEqual(flushed.appUserId, "u_mig_a")
        XCTAssertEqual(flushed.installProof, "proof_u_mig_a_1234567890")
        XCTAssertEqual(flushed.request.commands.map(\.operationId), ["op_mig_a_narrow"])
        let afterFlush = await manager.currentMetadataSnapshot()
        XCTAssertNil(afterFlush.narrowingSession)
        XCTAssertNil(try proofStore.readProof(account: narrowingAccount))
        XCTAssertNil(try proofStore.readProof(account: activeAccount))
        let finalQueue = try await manager.pendingQueueSnapshot()
        XCTAssertTrue(finalQueue.isEmpty)
    }
}
