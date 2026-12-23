import XCTest
@_spi(AppActorPlugin) @testable import AppActor
@testable import AppActorPlugin

private final class PluginAttributesTestStorage: AppActorPaymentStorage, @unchecked Sendable {
    private var store: [String: String] = [:]
    private let lock = NSLock()

    func string(forKey key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return store[key]
    }

    func set(_ value: String?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value {
            store[key] = value
        } else {
            store.removeValue(forKey: key)
        }
    }

    func remove(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        store.removeValue(forKey: key)
    }

    func allKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(store.keys)
    }
}

private final class PluginInMemoryProofStore: AppActorIntegrationProofStore, @unchecked Sendable {
    private let lock = NSLock()
    private var proofs: [String: String] = [:]

    func readProof(account: String) throws -> String? {
        lock.withLock { proofs[account] }
    }

    func writeProof(_ proof: String, account: String) throws {
        lock.withLock { proofs[account] = proof }
    }

    func deleteProof(account: String) {
        lock.withLock { _ = proofs.removeValue(forKey: account) }
    }
}

private final class PluginAttributesTestClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "plugin.attributes.client")

    private var _attributeCalls: [(String, AppActorSetAttributesRequest)] = []
    var attributeCalls: [(String, AppActorSetAttributesRequest)] { queue.sync { _attributeCalls } }

    private var _deleteAttributeCalls: [(String, String)] = []
    var deleteAttributeCalls: [(String, String)] { queue.sync { _deleteAttributeCalls } }

    private var _integrationCommands: [IntegrationContextCommandDTO] = []
    var integrationCommands: [IntegrationContextCommandDTO] { queue.sync { _integrationCommands } }

    private var _consentState: [String: IntegrationConsentSnapshotDTO] = [:]
    private var _logoutCalls = 0
    var logoutCalls: Int { queue.sync { _logoutCalls } }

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

    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult {
        AppActorRestoreResult(customerInfo: AppActorCustomerInfo(appUserId: request.appUserId), restoredCount: 0, transferred: false, recordedTransactionIds: [], requestId: nil, customerETag: nil, signatureVerified: false)
    }

    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse {
        fatalError("unused")
    }

    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult {
        queue.sync { _attributeCalls.append((appUserId, request)) }
        return AppActorMutationResult(requestId: nil)
    }

    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult {
        queue.sync { _deleteAttributeCalls.append((appUserId, key)) }
        return AppActorMutationResult(requestId: nil)
    }

    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult {
        fatalError("unused")
    }

    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool {
        fatalError("unused")
    }

    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO {
        fatalError("unused")
    }

    func createIntegrationSession(appUserId: String, request: IntegrationSessionCreateRequest) async throws -> IntegrationSessionResponseDTO {
        IntegrationSessionResponseDTO(
            sessionId: "00000000-0000-4000-8000-000000000001",
            installId: request.installId,
            environment: request.environment,
            status: "active",
            installProof: "proof_plugin_test_secret_1234567890",
            createdAt: "2026-12-23T00:00:00.000Z"
        )
    }

    func getIntegrationContext(appUserId: String, installId: String, installProof: String) async throws -> IntegrationContextStateResponseDTO {
        let consents = queue.sync { _consentState }
        return IntegrationContextStateResponseDTO(
            schemaVersion: 1,
            installId: installId,
            consents: consents,
            identifiers: []
        )
    }

    func postIntegrationContext(appUserId: String, request: IntegrationContextWriteRequest, installProof: String) async throws -> IntegrationContextWriteResponseDTO {
        let results: [IntegrationContextItemResultDTO] = queue.sync {
            _integrationCommands.append(contentsOf: request.commands)
            return request.commands.map { cmd in
                switch cmd {
                case let .setConsent(opId, purpose, decision, policyVersion, expectedVersion):
                    let nextVersion = expectedVersion + 1
                    let snapshot = IntegrationConsentSnapshotDTO(
                        purpose: purpose,
                        decision: decision,
                        policyVersion: policyVersion,
                        version: nextVersion
                    )
                    _consentState[purpose] = snapshot
                    return IntegrationContextItemResultDTO(
                        operationId: opId,
                        kind: "set_consent",
                        scopeKind: "user",
                        scopeId: appUserId,
                        key: nil,
                        purpose: purpose,
                        clientSeq: nil,
                        version: nextVersion,
                        currentServerVersion: nil,
                        currentConsentVersion: nil,
                        status: "applied",
                        reason: nil,
                        currentConsent: snapshot
                    )
                case let .setIdentifier(opId, scopeKind, scopeId, key, _, clientSeq, _, expectedServerVersion, _):
                    return IntegrationContextItemResultDTO(
                        operationId: opId,
                        kind: "set_identifier",
                        scopeKind: scopeKind,
                        scopeId: scopeId ?? appUserId,
                        key: key,
                        purpose: nil,
                        clientSeq: clientSeq,
                        version: (expectedServerVersion ?? 0) + 1,
                        currentServerVersion: nil,
                        currentConsentVersion: nil,
                        status: "applied",
                        reason: nil,
                        currentConsent: nil
                    )
                case let .clearIdentifier(opId, scopeKind, scopeId, key, clientSeq, _):
                    return IntegrationContextItemResultDTO(
                        operationId: opId,
                        kind: "clear_identifier",
                        scopeKind: scopeKind,
                        scopeId: scopeId ?? appUserId,
                        key: key,
                        purpose: nil,
                        clientSeq: clientSeq,
                        version: 2,
                        currentServerVersion: nil,
                        currentConsentVersion: nil,
                        status: "applied",
                        reason: nil,
                        currentConsent: nil
                    )
                }
            }
        }
        return IntegrationContextWriteResponseDTO(
            schemaVersion: 1,
            installId: request.installId,
            sessionMode: "active",
            results: results
        )
    }

    func postLogout(_ request: IntegrationLogoutRequest, installProof: String) async throws -> AppActorMutationResult {
        queue.sync { _logoutCalls += 1 }
        return AppActorMutationResult(requestId: "req_logout")
    }
}

@MainActor
final class PluginCustomerAttributesTests: XCTestCase {
    private var client: PluginAttributesTestClient!
    private var storage: PluginAttributesTestStorage!

    override func setUp() {
        super.setUp()
        client = PluginAttributesTestClient()
        storage = PluginAttributesTestStorage()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_plugin_attrs",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        AppActor.shared.configureForTesting(
            config: config,
            client: client,
            storage: storage,
            integrationProofStore: PluginInMemoryProofStore(),
            integrationQueueStore: InMemoryIntegrationQueueBlobStore()
        )
    }

    override func tearDown() async throws {
        await AppActor.shared.reset()
        client = nil
        storage = nil
        try await super.tearDown()
    }

    func testLogoutPreservesBooleanAcknowledgement() async throws {
        storage.setAppUserId("user")
        let json = await AppActorPlugin.shared.execute(method: "log_out", withJson: "{}")
        let envelope = try parseEnvelope(json)
        let success = try XCTUnwrap(envelope["success"] as? [String: Any])
        XCTAssertEqual(success["value"] as? Bool, true)
        XCTAssertTrue(AppActor.shared.isAnonymous)
    }

    func testLegacyCustomerDatesSurviveCacheAndPluginEncoding() throws {
        let json = """
        {
            "requestDate":"2026-01-01T00:00:00.125Z",
            "firstSeen":"2026-01-01T00:00:00Z",
            "subscriptions":{"premium":{"expiresDate":"2026-01-01T00:00:00.125Z"}},
            "nonSubscriptions":{"coins":[{"purchaseDate":"2026-01-01T00:00:00Z"}]}
        }
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: Data(json.utf8))
        let cached = try JSONDecoder().decode(AppActorCustomerInfo.self, from: JSONEncoder().encode(info))
        XCTAssertEqual(info, cached)
        let data = try AppActorPluginCoder.encoder.encode(PluginCustomerInfo(from: cached))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["request_date"] as? String, "2026-01-01T00:00:00.125Z")
        XCTAssertEqual(payload["first_seen"] as? String, "2026-01-01T00:00:00.000Z")
        let subscriptions = try XCTUnwrap(payload["subscriptions"] as? [String: [String: Any]])
        XCTAssertEqual(subscriptions["premium"]?["expires_date"] as? String, "2026-01-01T00:00:00.125Z")
        let purchases = try XCTUnwrap(payload["non_subscriptions"] as? [String: [[String: Any]]])
        XCTAssertEqual(purchases["coins"]?.first?["purchase_date"] as? String, "2026-01-01T00:00:00.000Z")
    }

    func testSetAttributeRequestRoutesToNativeSDK() async throws {
        let json = await AppActorPlugin.shared.execute(
            method: "set_attribute",
            withJson: #"{"key":"tier","value":"gold"}"#
        )
        let envelope = try parseEnvelope(json)

        XCTAssertEqual(envelope["success"] as? Bool, true)
        XCTAssertEqual(client.attributeCalls.last?.1.attributes["tier"], .string("gold"))
    }

    private func bridgeContract() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("contract/bridge.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testHybridWireRequestsReachNativeAndPreservePluginErrors() async throws {
        let contract = try bridgeContract()
        XCTAssertNil(contract["identifierMethod"])
        XCTAssertNil(contract["identifiers"])
        XCTAssertNil(contract["urls"])

        for group in ["calls", "errors"] {
            for call in try XCTUnwrap(contract[group] as? [[String: Any]]) {
                let method = try XCTUnwrap(call["method"] as? String)
                let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(call["payload"]))
                let response = await AppActorPlugin.shared.execute(method: method, withJson: String(decoding: data, as: UTF8.self))
                let envelope = try parseEnvelope(response)
                if group == "errors" {
                    let error = try XCTUnwrap(envelope["error"] as? [String: Any])
                    XCTAssertEqual(error["code"] as? Int, call["code"] as? Int, method)
                } else {
                    XCTAssertEqual(envelope["success"] as? Bool, true, method)
                }
            }
        }
        XCTAssertEqual(
            client.deleteAttributeCalls.map(\.1),
            [AppActorAttributeKey.email, AppActorAttributeKey.displayName, AppActorAttributeKey.phoneNumber]
        )
    }

    func testReservedProfileHelpersRequireValueFieldButAllowNullClear() async throws {
        let cases = [
            ("set_email", #"{"unexpected":"x"}"#, #"{"email":null}"#),
            ("set_display_name", #"{}"#, #"{"display_name":null}"#),
            ("set_phone_number", #"{}"#, #"{"phone_number":null}"#),
        ]

        for (method, missingPayload, nullPayload) in cases {
            let missing = await AppActorPlugin.shared.execute(method: method, withJson: missingPayload)
            let missingEnvelope = try parseEnvelope(missing)
            XCTAssertNotEqual(missingEnvelope["success"] as? Bool, true, "\(method) should reject missing value")

            let explicitNull = await AppActorPlugin.shared.execute(method: method, withJson: nullPayload)
            let nullEnvelope = try parseEnvelope(explicitNull)
            XCTAssertEqual(nullEnvelope["success"] as? Bool, true, "\(method) should allow explicit null clear")
        }
    }

    func testRemovedIntegrationAttributionConsentAndPushMethodsReturnUnknownMethod() async throws {
        let removedMethods = [
            "set_push_token",
            "set_ad_consent",
            "collect_iab_tcf_consent",
            "collect_attribution_from_url",
            "update_attribution",
            "set_media_source",
            "set_campaign",
            "set_ad_group",
            "set_ad",
            "set_keyword",
            "set_creative",
        ]

        for method in removedMethods {
            XCTAssertFalse(
                AppActorPlugin.shared.registeredMethods.contains(method),
                "\(method) must not remain registered"
            )
            let json = await AppActorPlugin.shared.execute(
                method: method,
                withJson: #"{}"#
            )
            let envelope = try parseEnvelope(json)
            XCTAssertNil(envelope["success"], "\(method) must not succeed")
            let error = try XCTUnwrap(envelope["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, AppActorPluginError.unknownMethod, "\(method) must return unknownMethod")
        }
    }

    private func parseEnvelope(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }
}
