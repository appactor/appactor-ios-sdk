import XCTest
@testable import AppActor
@testable import AppActorPlugin

private final class PluginIntTestStorage: AppActorPaymentStorage, @unchecked Sendable {
    private var store: [String: String] = [:]
    private let lock = NSLock()
    func string(forKey key: String) -> String? { lock.withLock { store[key] } }
    func set(_ value: String?, forKey key: String) { lock.withLock { store[key] = value } }
    func remove(forKey key: String) { lock.withLock { _ = store.removeValue(forKey: key) } }
    func allKeys() -> [String] { lock.withLock { Array(store.keys) } }
}

private final class PluginIntTestProofStore: AppActorIntegrationProofStore, @unchecked Sendable {
    private let lock = NSLock()
    private var proofs: [String: String] = [:]
    func readProof(account: String) throws -> String? { lock.withLock { proofs[account] } }
    func writeProof(_ proof: String, account: String) throws { lock.withLock { proofs[account] = proof } }
    func deleteProof(account: String) { lock.withLock { _ = proofs.removeValue(forKey: account) } }
}

private final class PluginIntTestClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult {
        AppActorLoginResult(appUserId: request.newAppUserId, customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId), customerETag: nil, requestId: nil, signatureVerified: false)
    }
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult {
        .fresh(AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []), eTag: nil, requestId: nil, signatureVerified: false)
    }
    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        .fresh(AppActorCustomerInfo(appUserId: appUserId), eTag: nil, requestId: nil, signatureVerified: false)
    }
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult {
        .fresh([], eTag: nil, requestId: nil, signatureVerified: false)
    }
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse {
        AppActorReceiptPostResponse(status: "ok", requestId: nil)
    }
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult { fatalError("unused") }
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse { fatalError("unused") }
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult { AppActorMutationResult(requestId: nil) }
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult { AppActorMutationResult(requestId: nil) }
    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult { fatalError("unused") }
    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool { fatalError("unused") }
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO { fatalError("unused") }

    func createIntegrationSession(appUserId: String, request: IntegrationSessionCreateRequest) async throws -> IntegrationSessionResponseDTO {
        IntegrationSessionResponseDTO(
            sessionId: "sess_plugin", installId: request.installId, environment: request.environment,
            status: "active", installProof: "proof_plugin_1234567890", createdAt: nil
        )
    }

    func getIntegrationContext(appUserId: String, installId: String, installProof: String) async throws -> IntegrationContextStateResponseDTO {
        IntegrationContextStateResponseDTO(schemaVersion: 1, installId: installId, consents: [:], identifiers: [])
    }

    func postIntegrationContext(appUserId: String, request: IntegrationContextWriteRequest, installProof: String) async throws -> IntegrationContextWriteResponseDTO {
        IntegrationContextWriteResponseDTO(
            schemaVersion: 1, installId: request.installId, sessionMode: "active",
            results: request.commands.map { cmd in
                switch cmd {
                case let .setConsent(opId, purpose, decision, policyVersion, expectedVersion):
                    let next = expectedVersion + 1
                    return IntegrationContextItemResultDTO(
                        operationId: opId, kind: "set_consent", scopeKind: "user", scopeId: appUserId,
                        key: nil, purpose: purpose, clientSeq: nil, version: next,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil,
                        currentConsent: IntegrationConsentSnapshotDTO(purpose: purpose, decision: decision, policyVersion: policyVersion, version: next)
                    )
                case let .setIdentifier(opId, scopeKind, scopeId, key, _, clientSeq, _, _, _):
                    return IntegrationContextItemResultDTO(
                        operationId: opId, kind: "set_identifier", scopeKind: scopeKind, scopeId: scopeId ?? appUserId,
                        key: key, purpose: nil, clientSeq: clientSeq, version: 1,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil, currentConsent: nil
                    )
                case let .clearIdentifier(opId, scopeKind, scopeId, key, clientSeq, _):
                    return IntegrationContextItemResultDTO(
                        operationId: opId, kind: "clear_identifier", scopeKind: scopeKind, scopeId: scopeId ?? appUserId,
                        key: key, purpose: nil, clientSeq: clientSeq, version: 2,
                        currentServerVersion: nil, currentConsentVersion: nil,
                        status: "applied", reason: nil, currentConsent: nil
                    )
                }
            }
        )
    }

    func postLogout(_ request: IntegrationLogoutRequest, installProof: String) async throws -> AppActorMutationResult {
        AppActorMutationResult(requestId: nil)
    }
}

@MainActor
final class PluginIntegrationTests: XCTestCase {

    override func setUp() {
        super.setUp()
        AppActor.shared.configureForTesting(
            config: AppActorPaymentConfiguration(apiKey: "pk_test_plugin_int", appUserId: "plugin_user"),
            client: PluginIntTestClient(),
            storage: PluginIntTestStorage(),
            integrationProofStore: PluginIntTestProofStore(),
            integrationQueueStore: InMemoryIntegrationQueueBlobStore()
        )
    }

    override func tearDown() async throws {
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    func testConfigureDecodesIntegrationEnvironmentOptionAndRejectsInvalidValue() throws {
        let valid = try AppActorPluginCoder.decoder.decode(
            ConfigureRequest.self,
            from: Data(#"{"api_key":"pk_test_1","options":{"integration_environment":"sandbox"}}"#.utf8)
        )
        XCTAssertEqual(valid.resolvedOptions().integrationEnvironment, .sandbox)

        XCTAssertThrowsError(
            try AppActorPluginCoder.decoder.decode(
                ConfigureRequest.self,
                from: Data(#"{"api_key":"pk_test_1","options":{"integration_environment":"staging"}}"#.utf8)
            )
        )
    }

    func testIntegrationPluginRejectsRestrictedAndInvalidKeys() async throws {
        let restrictedPayloads = [
            ("set_integration_identifier", #"{"identifier":"idfa","value":"11111111-2222-4333-8444-555555555555"}"#),
            ("set_integration_identifier", #"{"identifier":"idfv","value":"11111111-2222-4333-8444-555555555555"}"#),
            ("set_integration_identifier", #"{"identifier":"gps_adid","value":"11111111-2222-4333-8444-555555555555"}"#),
            ("set_integration_identifier", #"{"identifier":"meta_external_id","value":"ext_1"}"#),
            ("set_integration_identifiers", #"{"identifiers":{"meta_external_id":"ext_1"}}"#),
            ("set_integration_consent", #"{"purpose":"analytics_identity","decision":"unknown"}"#),
        ]

        for (method, payload) in restrictedPayloads {
            let envelope = try parseEnvelope(await AppActorPlugin.shared.execute(method: method, withJson: payload))
            let error = try XCTUnwrap(envelope["error"] as? [String: Any], "\(method) should reject \(payload)")
            XCTAssertEqual(error["code"] as? Int, AppActorPluginError.decodingFailed)
        }

        // Empty identifiers map reaches SDK validation (2003)
        let emptyEnvelope = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "set_integration_identifiers",
            withJson: #"{"identifiers":{}}"#
        ))
        let emptyError = try XCTUnwrap(emptyEnvelope["error"] as? [String: Any])
        XCTAssertEqual(emptyError["code"] as? Int, AppActorPluginError.sdkValidation)
    }

    func testIntegrationPluginHappyPath() async throws {
        let consent = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "set_integration_consent",
            withJson: #"{"purpose":"analytics_identity","decision":"granted"}"#
        ))
        XCTAssertEqual(consent["success"] as? Bool, true)

        let multi = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "set_integration_identifiers",
            withJson: #"{"identifiers":{"ga4_app_instance_id":"ga4_123","posthog_distinct_id":"ph_456"}}"#
        ))
        XCTAssertEqual(multi["success"] as? Bool, true)

        let cleared = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "clear_integration_identifier",
            withJson: #"{"identifier":"ga4_app_instance_id"}"#
        ))
        XCTAssertEqual(cleared["success"] as? Bool, true)
    }

    func testCollectDeviceIdentifiersPluginAcceptsEmptyAndOptionalStringIDFA() async throws {
        let empty = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "collect_device_identifiers",
            withJson: "{}"
        ))
        XCTAssertEqual(empty["success"] as? Bool, true)

        let valid = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "collect_device_identifiers",
            withJson: #"{"idfa":"11111111-2222-4333-8444-555555555555"}"#
        ))
        XCTAssertEqual(valid["success"] as? Bool, true)

        let zero = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "collect_device_identifiers",
            withJson: #"{"idfa":"00000000-0000-0000-0000-000000000000"}"#
        ))
        XCTAssertEqual(zero["success"] as? Bool, true)

        let malformed = try parseEnvelope(await AppActorPlugin.shared.execute(
            method: "collect_device_identifiers",
            withJson: #"{"idfa":"not-a-uuid"}"#
        ))
        let malformedError = try XCTUnwrap(malformed["error"] as? [String: Any])
        XCTAssertEqual(malformedError["code"] as? Int, AppActorPluginError.sdkValidation)

        for invalidPayload in [#"{"idfa":123}"#, #"{"idfa":true}"#, #"{"idfa":[]}"#, #"{"idfa":{}}"#] {
            let envelope = try parseEnvelope(await AppActorPlugin.shared.execute(
                method: "collect_device_identifiers",
                withJson: invalidPayload
            ))
            let error = try XCTUnwrap(envelope["error"] as? [String: Any], "should reject \(invalidPayload)")
            XCTAssertEqual(error["code"] as? Int, AppActorPluginError.decodingFailed)
        }
    }

    private func parseEnvelope(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
}
