import XCTest
@testable import AppActor
@testable import AppActorPlugin

private final class PluginASATestStorage: AppActorPaymentStorage, @unchecked Sendable {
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
}

private struct PluginASATestTokenProvider: AppActorASATokenProviderProtocol {
    func attributionToken() async -> AppActorASATokenResult { .unavailable }
}

private struct PluginASATestClient: AppActorPaymentClientProtocol {
    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult { fatalError("unused in PluginASATests") }
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult { fatalError("unused in PluginASATests") }
    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult { fatalError("unused in PluginASATests") }
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult { fatalError("unused in PluginASATests") }
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse { fatalError("unused in PluginASATests") }
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult { fatalError("unused in PluginASATests") }
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse { fatalError("unused in PluginASATests") }
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult { fatalError("unused in PluginASATests") }
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult { fatalError("unused in PluginASATests") }
    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult { fatalError("unused in PluginASATests") }
    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool { fatalError("unused in PluginASATests") }
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO {
        AppActorASAAttributionResponseDTO(
            status: "ok",
            attribution: AppActorASAAttributionResultDTO(
                attributionStatus: "organic",
                appleOrgId: nil,
                campaignId: nil,
                campaignName: nil,
                adGroupId: nil,
                adGroupName: nil,
                keywordId: nil,
                keywordName: nil,
                creativeSetId: nil,
                conversionType: nil,
                claimType: nil,
                region: nil,
                supplyPlacement: nil
            )
        )
    }
}

@MainActor
final class PluginASATests: XCTestCase {

    func testEnableASATrackingRequestDecodesOptions() throws {
        let json = """
        {
          "auto_track_purchases": false,
          "track_in_sandbox": true,
          "debug_mode": true
        }
        """

        let request = try AppActorPluginCoder.decoder.decode(
            EnableAppleSearchAdsTrackingRequest.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(request.autoTrackPurchases, false)
        XCTAssertEqual(request.trackInSandbox, true)
        XCTAssertEqual(request.debugMode, true)
    }

    func testEnableASATrackingThroughPluginPreservesDiagnosticsSchema() async throws {
        let appActor = AppActor.shared
        let storage = PluginASATestStorage()
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_plugin_asa")
        appActor.configureForTesting(config: config, client: PluginASATestClient(), storage: storage)
        defer {
            appActor.asaTask?.cancel()
            appActor.asaTask = nil
            appActor.asaManager = nil
            appActor.paymentConfig = nil
            appActor.paymentStorage = nil
            appActor.paymentClient = nil
            appActor.paymentETagManager = nil
            appActor.offeringsManager = nil
            appActor.customerManager = nil
            appActor.remoteConfigManager = nil
            appActor.experimentManager = nil
            appActor.paymentProcessor = nil
            appActor.transactionWatcher = nil
            appActor.paymentQueueStore = nil
            appActor.isBootstrapComplete = false
            appActor.paymentLifecycle = .idle
        }

        let enableJson = await AppActorPlugin.shared.execute(
            method: "enable_apple_search_ads_tracking",
            withJson: #"{"auto_track_purchases":false,"track_in_sandbox":true,"debug_mode":true}"#
        )
        let enableEnvelope = try parseEnvelope(enableJson)
        XCTAssertNotNil(enableEnvelope["success"])

        await appActor.asaTask?.value

        let diagJson = await AppActorPlugin.shared.execute(method: "get_asa_diagnostics", withJson: "{}")
        let diagEnvelope = try parseEnvelope(diagJson)
        let success = try XCTUnwrap(diagEnvelope["success"] as? [String: Any])

        XCTAssertEqual(success["attribution_completed"] as? Bool, true)
        XCTAssertEqual(success["pending_purchase_event_count"] as? Int, 0)
        XCTAssertEqual(success["debug_mode"] as? Bool, true)
        XCTAssertEqual(success["auto_track_purchases"] as? Bool, true)
        XCTAssertEqual(success["track_in_sandbox"] as? Bool, false)
    }

    func testGetASADiagnosticsReturnsNullWhenNotConfigured() async throws {
        let appActor = AppActor.shared
        let originalManager = appActor.asaManager

        defer {
            appActor.asaManager = originalManager
        }

        appActor.asaManager = nil

        let json = await AppActorPlugin.shared.execute(method: "get_asa_diagnostics", withJson: "{}")
        let envelope = try parseEnvelope(json)

        XCTAssertTrue(envelope["success"] is NSNull)
    }

    func testGetASADiagnosticsReturnsSnapshot() async throws {
        let appActor = AppActor.shared
        let originalManager = appActor.asaManager

        defer {
            appActor.asaManager = originalManager
        }

        appActor.asaManager = makeASAManager(
            options: AppActorASAOptions(
                debugMode: true
            ),
            attributionCompleted: true
        )

        let json = await AppActorPlugin.shared.execute(method: "get_asa_diagnostics", withJson: "{}")
        let envelope = try parseEnvelope(json)
        let success = try XCTUnwrap(envelope["success"] as? [String: Any])

        XCTAssertEqual(success["attribution_completed"] as? Bool, true)
        XCTAssertEqual(success["pending_purchase_event_count"] as? Int, 0)
        XCTAssertEqual(success["debug_mode"] as? Bool, true)
        XCTAssertEqual(success["auto_track_purchases"] as? Bool, true)
        XCTAssertEqual(success["track_in_sandbox"] as? Bool, false)
    }

    func testGetPendingASAPurchaseEventCountReturnsZero() async throws {
        let appActor = AppActor.shared
        let originalManager = appActor.asaManager

        defer {
            appActor.asaManager = originalManager
        }

        appActor.asaManager = makeASAManager()

        let json = await AppActorPlugin.shared.execute(
            method: "get_pending_asa_purchase_event_count",
            withJson: "{}"
        )
        let envelope = try parseEnvelope(json)

        XCTAssertEqual(envelope["success"] as? Int, 0)
    }

    func testASAInstallStateRequestsReturnBooleans() async throws {
        let deviceJson = await AppActorPlugin.shared.execute(
            method: "get_asa_first_install_on_device",
            withJson: "{}"
        )
        let accountJson = await AppActorPlugin.shared.execute(
            method: "get_asa_first_install_on_account",
            withJson: "{}"
        )

        let deviceEnvelope = try parseEnvelope(deviceJson)
        let accountEnvelope = try parseEnvelope(accountJson)

        XCTAssertEqual(deviceEnvelope["success"] as? Bool, AppActor.shared.asaFirstInstallOnDevice)
        XCTAssertEqual(accountEnvelope["success"] as? Bool, AppActor.shared.asaFirstInstallOnAccount)
    }

    private func makeASAManager(
        options: AppActorASAOptions = AppActorASAOptions(),
        attributionCompleted: Bool = false
    ) -> AppActorASAManager {
        let storage = PluginASATestStorage()
        storage.set("user_123", forKey: AppActorPaymentStorageKey.appUserId)
        storage.setAsaAttributionCompleted(attributionCompleted)

        return AppActorASAManager(
            client: PluginASATestClient(),
            storage: storage,
            tokenProvider: PluginASATestTokenProvider(),
            options: options,
            sdkVersion: "1.0.0"
        )
    }

    private func parseEnvelope(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
