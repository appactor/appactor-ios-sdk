import XCTest
@_spi(AppActorScreens) @testable import AppActor

private actor RestoreSyncRecorder {
    private var recordedEvents: [String] = []

    func record(_ event: String) {
        recordedEvents.append(event)
    }

    func events() -> [String] {
        recordedEvents
    }
}

@MainActor
final class RestorePurchasesTests: XCTestCase {

    private var appactor: AppActor!
    private var mockClient: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        mockClient = MockPaymentClient()
        storage = InMemoryPaymentStorage()
    }

    override func tearDown() {
        appactor.onCustomerInfoChanged = nil
        appactor.asaTask?.cancel()
        appactor.asaTask = nil
        appactor.foregroundTask?.cancel()
        appactor.foregroundTask = nil
        appactor.paymentConfig = nil
        appactor.paymentStorage = nil
        appactor.paymentClient = nil
        appactor.paymentETagManager = nil
        appactor.offeringsManager = nil
        appactor.customerManager = nil
        appactor.remoteConfigManager = nil
        appactor.paymentProcessor = nil
        appactor.transactionWatcher = nil
        appactor.paymentQueueStore = nil
        appactor.paymentContext.appStoreSync = AppActorPaymentContext.defaultAppStoreSync
        appactor.paymentLifecycle = .idle
        super.tearDown()
    }

    // MARK: - Not Configured

    func testRestorePurchasesThrowsWhenNotConfigured() async {
        // AppActor is idle — restorePurchases should throw notConfigured
        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Expected AppActorError.notConfigured")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notConfigured)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRestorePurchasesSyncWithAppStoreThrowsWhenNotConfiguredBeforeSync() async {
        let recorder = RestoreSyncRecorder()
        appactor.paymentContext.appStoreSync = {
            await recorder.record("sync")
        }

        do {
            _ = try await appactor.restorePurchases(syncWithAppStore: true)
            XCTFail("Expected AppActorError.notConfigured")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notConfigured)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let events = await recorder.events()
        XCTAssertEqual(events, [],
                       "restorePurchases must validate configuration before AppStore.sync()")
    }

    // MARK: - Empty Transactions

    func testRestorePurchasesSyncWithAppStoreInvokesSyncBeforeRestoreLogic() async throws {
        let recorder = RestoreSyncRecorder()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_sync",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: nil,
            appTransactionHandler: nil
        )
        mockClient.getCustomerHandler = { _, _ in
            await recorder.record("customer")
            return .fresh(
                AppActorCustomerInfo(appUserId: "sync_restore_user"),
                eTag: nil,
                requestId: "req_sync_restore",
                signatureVerified: false
            )
        }
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            silentSyncFetcher: fetcher
        )
        appactor.paymentContext.appStoreSync = {
            await recorder.record("sync")
        }

        _ = try await appactor.restorePurchases(syncWithAppStore: true)

        let events = await recorder.events()
        XCTAssertEqual(events, ["sync", "customer"])
    }

    func testRestorePurchasesWithNoTransactionsSkipsBulkRestore() async throws {
        // In a unit test environment, Transaction.currentEntitlements is empty,
        // so collectCurrentEntitlements returns []. The method should skip
        // the bulk restore call and just fetch customer info.
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        let info = try await appactor.restorePurchases()

        // No postRestore call should have been made
        XCTAssertEqual(mockClient.postRestoreCalls.count, 0,
                       "Should not call postRestore when there are no transactions")

        // getCustomer should have been called (via getCustomerInfo)
        XCTAssertEqual(mockClient.getCustomerCalls.count, 1,
                       "Should fetch fresh customer info")

        XCTAssertNotNil(info.appUserId)
    }

    func testRestorePurchasesWithNoTransactionsPostsAppTransactionFallback() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_app_transaction",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: nil,
            appTransactionHandler: {
                AppActorSilentSyncAppTransaction(
                    bundleId: "com.test.app",
                    environment: "sandbox",
                    jwsRepresentation: "app-transaction-jws"
                )
            }
        )
        let expected = AppActorCustomerInfo(appUserId: storage.ensureAppUserId())
        mockClient.postRestoreHandler = { request in
            XCTAssertEqual(request.transactions.count, 0)
            XCTAssertEqual(request.signedAppTransactionInfo, "app-transaction-jws")
            return AppActorRestoreResult(
                customerInfo: expected,
                restoredCount: 0,
                transferred: false,
                recordedTransactionIds: [],
                requestId: "req_restore_app_transaction",
                customerETag: nil,
                signatureVerified: true
            )
        }
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            silentSyncFetcher: fetcher
        )

        let info = try await appactor.restorePurchases()

        XCTAssertEqual(info.appUserId, expected.appUserId)
        XCTAssertEqual(info.verification, .verified)
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
        XCTAssertEqual(appactor.customerInfo.verification, .verified)
    }

    func testOnCustomerInfoChangedFiresWhenCustomerInfoRefreshes() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_callback",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        let expected = AppActorCustomerInfo(
            appUserId: "callback_user",
            requestDate: AppActorCustomerDateParser.date(from: "2026-03-15T00:00:00Z")
        )
        mockClient.getCustomerHandler = { _, _ in
            .fresh(expected, eTag: "etag_callback", requestId: "req_callback", signatureVerified: false)
        }
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        let callbackExpectation = expectation(description: "onCustomerInfoChanged fired")
        var captured: AppActorCustomerInfo?
        appactor.onCustomerInfoChanged = { info in
            captured = info
            callbackExpectation.fulfill()
        }

        let info = try await appactor.getCustomerInfo()

        await fulfillment(of: [callbackExpectation], timeout: 1.0)
        XCTAssertEqual(info, expected)
        XCTAssertEqual(captured, expected)
    }

    func testResolveRestoreCustomerInfoForceRefreshesWhenOverflowExists() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_overflow",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        let stale = AppActorCustomerInfo(
            appUserId: "restore_user",
            requestDate: Date(timeIntervalSince1970: 1)
        )
        let fresh = AppActorCustomerInfo(
            appUserId: "restore_user",
            requestDate: Date(timeIntervalSince1970: 2)
        )
        mockClient.getCustomerHandler = { appUserId, eTag in
            XCTAssertEqual(appUserId, "restore_user")
            XCTAssertNil(eTag, "Overflow reconciliation should force a fresh fetch")
            return .fresh(fresh, eTag: "etag_fresh", requestId: "req_fresh", signatureVerified: false)
        }
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        guard let customerManager = appactor.customerManager else {
            return XCTFail("Customer manager should be configured for testing")
        }

        let bulkResult = AppActorRestoreResult(
            customerInfo: stale,
            restoredCount: 500,
            transferred: false,
            recordedTransactionIds: [],
            requestId: "req_bulk",
            customerETag: "etag_bulk",
            signatureVerified: false
        )

        let resolved = try await appactor.resolveRestoreCustomerInfo(
            from: bulkResult,
            appUserId: "restore_user",
            hasOverflow: true,
            customerManager: customerManager
        )

        XCTAssertEqual(resolved, fresh)
        XCTAssertEqual(mockClient.getCustomerCalls.count, 1)
    }

    func testRestoreBulkPartitionHonorsBackendTransactionLimit() {
        let entries = Array(0..<101)

        let partition = AppActor.restoreBulkPartition(entries)

        XCTAssertEqual(partition.bulk.count, 100)
        XCTAssertEqual(partition.overflow, [100])
        XCTAssertLessThanOrEqual(partition.bulk.count, AppActor.restoreBulkTransactionLimit)
    }

    // MARK: - Published State Update

    func testRestorePurchasesUpdatesPublishedCustomerInfo() async throws {
        let expected = AppActorCustomerInfo(
            appUserId: "restore_published",
            requestDate: AppActorCustomerDateParser.date(from: "2026-04-01T00:00:00Z")
        )
        mockClient.getCustomerHandler = { _, _ in
            .fresh(expected, eTag: "etag_pub", requestId: "req_pub", signatureVerified: false)
        }
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_publish",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        let info = try await appactor.restorePurchases()

        XCTAssertEqual(info, expected)
        XCTAssertEqual(appactor.customerInfo, expected,
                       "restorePurchases must update the @Published customerInfo property")
    }

    // MARK: - Error Propagation

    func testRestorePurchasesPropagatesNetworkError() async {
        mockClient.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_error",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Expected network error to propagate")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network,
                           "Network errors during restore must propagate to the caller")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - Resolve Restore (No Overflow)

    func testResolveRestoreCustomerInfoReturnsBulkResultWhenNoOverflow() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_no_overflow",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        guard let customerManager = appactor.customerManager else {
            return XCTFail("Customer manager should be configured for testing")
        }

        let bulkInfo = AppActorCustomerInfo(
            appUserId: "no_overflow_user",
            requestDate: Date(timeIntervalSince1970: 3)
        )
        let bulkResult = AppActorRestoreResult(
            customerInfo: bulkInfo,
            restoredCount: 3,
            transferred: false,
            recordedTransactionIds: [],
            requestId: "req_no_overflow",
            customerETag: "etag_no_overflow",
            signatureVerified: false
        )

        let resolved = try await appactor.resolveRestoreCustomerInfo(
            from: bulkResult,
            appUserId: "no_overflow_user",
            hasOverflow: false,
            customerManager: customerManager
        )

        XCTAssertEqual(resolved, bulkInfo,
                       "No overflow should return the bulk result directly without an extra fetch")
        XCTAssertEqual(mockClient.getCustomerCalls.count, 0,
                       "No overflow should skip the extra getCustomer call")
    }

    // MARK: - Bulk Restore DTO Encoding

    func testRestoreRequestEncoding() throws {
        let request = AppActorRestoreRequest(
            appUserId: "user_123",
            sourceIntent: "restore",
            transactions: [
                AppActorRestoreTransactionItem(transactionId: "100", jwsRepresentation: "jws_a"),
                AppActorRestoreTransactionItem(transactionId: "200", jwsRepresentation: "jws_b"),
            ],
            signedAppTransactionInfo: "app-transaction-jws",
            clientObservedAt: "2023-11-14T22:13:20Z",
            clientDeliverySource: "restore_flow",
            sdkOriginated: true,
            sdkVersion: "9.9.9"
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(request)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        XCTAssertEqual(json["appUserId"] as? String, "user_123")
        XCTAssertEqual(json["sourceIntent"] as? String, "restore")
        XCTAssertEqual(json["signedAppTransactionInfo"] as? String, "app-transaction-jws")
        XCTAssertEqual(json["clientObservedAt"] as? String, "2023-11-14T22:13:20Z")
        XCTAssertEqual(json["clientDeliverySource"] as? String, "restore_flow")
        XCTAssertEqual(json["sdkOriginated"] as? Bool, true)
        XCTAssertEqual(json["sdkVersion"] as? String, "9.9.9")
        let txns = json["transactions"] as? [[String: Any]]
        XCTAssertEqual(txns?.count, 2)
        XCTAssertEqual(txns?[0]["transactionId"] as? String, "100")
        XCTAssertEqual(txns?[0]["jwsRepresentation"] as? String, "jws_a")
        XCTAssertEqual(txns?[1]["transactionId"] as? String, "200")
    }

    // MARK: - Restore Response Decoding

    func testRestoreResponseDecoding() throws {
        let json = """
        {
            "data": {
                "customer": {
                    "entitlements": {
                        "premium": {
                            "isActive": true,
                            "productId": "com.app.premium.monthly"
                        }
                    },
                    "subscriptions": {},
                    "nonSubscriptions": {}
                },
                "restoredCount": 2,
                "transferred": false,
                "hasFailures": false,
                "items": [
                    {"transactionId": "2000000001", "status": "restored", "replayedCount": 0, "didMutate": true, "userId": "u1"},
                    {"transactionId": "2000000002", "status": "restored", "replayedCount": 0, "didMutate": true, "userId": "u1"}
                ]
            },
            "requestId": "req_abc"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let envelope = try decoder.decode(
            AppActorPaymentResponse<AppActorRestoreResponseData>.self,
            from: json
        )

        XCTAssertEqual(envelope.data.restoredCount, 2)
        XCTAssertFalse(envelope.data.transferred)
        XCTAssertEqual(envelope.data.items.map(\.transactionId), ["2000000001", "2000000002"])
        XCTAssertTrue(envelope.data.items.allSatisfy(\.isRecorded))
        XCTAssertEqual(envelope.requestId, "req_abc")
        XCTAssertNotNil(envelope.data.customer.entitlements?["premium"])
        XCTAssertEqual(envelope.data.customer.entitlements?["premium"]?.isActive, true)
    }

    // MARK: - Mock Default Behavior

    func testMockPostRestoreDefaultReturnsCorrectCount() async throws {
        let request = AppActorRestoreRequest(
            appUserId: "user_456",
            sourceIntent: "restore",
            transactions: [
                AppActorRestoreTransactionItem(transactionId: "1", jwsRepresentation: "jws1"),
                AppActorRestoreTransactionItem(transactionId: "2", jwsRepresentation: "jws2"),
                AppActorRestoreTransactionItem(transactionId: "3", jwsRepresentation: "jws3"),
            ],
            signedAppTransactionInfo: "app-transaction-jws"
        )

        let result = try await mockClient.postRestore(request)

        XCTAssertEqual(result.restoredCount, 3)
        XCTAssertFalse(result.transferred)
        XCTAssertEqual(result.customerInfo.appUserId, "user_456")
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
        XCTAssertEqual(mockClient.postRestoreCalls[0].transactions.count, 3)
        XCTAssertEqual(mockClient.postRestoreCalls[0].signedAppTransactionInfo, "app-transaction-jws")
    }

    // MARK: - Mock Handler Override

    func testMockPostRestoreHandlerOverride() async throws {
        let expectedInfo = AppActorCustomerInfo(appUserId: "restored_user")
        mockClient.postRestoreHandler = { request in
            return AppActorRestoreResult(
                customerInfo: expectedInfo,
                restoredCount: 5,
                transferred: true,
                recordedTransactionIds: [],
                requestId: "req_custom",
                customerETag: "etag_custom",
                signatureVerified: true
            )
        }

        let request = AppActorRestoreRequest(
            appUserId: "user_789",
            sourceIntent: "restore",
            transactions: [
                AppActorRestoreTransactionItem(transactionId: "1", jwsRepresentation: "jws")
            ],
            signedAppTransactionInfo: "app-transaction-jws"
        )
        let result = try await mockClient.postRestore(request)

        XCTAssertEqual(result.restoredCount, 5)
        XCTAssertTrue(result.transferred)
        XCTAssertEqual(result.customerInfo.appUserId, "restored_user")
        XCTAssertEqual(result.requestId, "req_custom")
    }

    // MARK: - Fallback Drain Failure Propagation

    func testRestorePurchasesFallbackPropagatesErrorWhenDrainFails() async throws {
        let queueStore = InMemoryPaymentQueueStore()
        let revoked = AppActorSilentSyncTransaction(
            transactionId: "tx_restore_fail",
            originalTransactionId: "orig_restore_fail",
            productId: "com.test.monthly",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_restore_fail"
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: { [revoked] }
        )
        mockClient.postRestoreHandler = { _ in
            throw AppActorError.networkError(URLError(.cannotConnectToHost))
        }
        mockClient.postReceiptHandler = { _ in
            throw AppActorError.serverError(
                httpStatus: 503,
                code: "UNAVAILABLE",
                message: "Backend down",
                details: nil,
                requestId: "req_drain_fail",
                retryAfterSeconds: nil
            )
        }
        mockClient.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req_stale", signatureVerified: false)
        }
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_drain_fail",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )
        let userId = storage.ensureAppUserId()
        queueStore.upsert(.fixture(key: "apple:pending_1", transactionId: "pending_1", appUserId: userId))

        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Expected fallback restore to throw when receipt drain fails")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(mockClient.getCustomerCalls.count, 0)
    }

    func testRestorePurchasesFallbackThrowsWhenRevocationRemainsUnresolved() async throws {
        let queueStore = InMemoryPaymentQueueStore()
        let revoked = AppActorSilentSyncTransaction(
            transactionId: "tx_unresolved_revoked",
            originalTransactionId: "orig_unresolved_revoked",
            productId: "com.test.monthly",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_unresolved_revoked"
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: { [revoked] }
        )
        mockClient.postRestoreHandler = { _ in
            throw AppActorError.networkError(URLError(.cannotConnectToHost))
        }
        mockClient.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req_stale", signatureVerified: false)
        }
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_restore_unresolved_revoked",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )

        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Expected fallback restore to throw when revoked candidate remains unresolved in ledger")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(mockClient.getCustomerCalls.count, 0)
    }

    func testEmptyRestorePreservesIntroOfferEligibility() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_empty_restore_intro",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: nil,
            appTransactionHandler: nil
        )
        mockClient.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req_empty", signatureVerified: false)
        }
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            silentSyncFetcher: fetcher
        )
        let beforeGen = appactor.paymentContext.introEligibilityInvalidationGeneration

        let info = try await appactor.restorePurchases()

        XCTAssertTrue(info.activeEntitlementKeys.isEmpty)
        XCTAssertEqual(appactor.paymentContext.introEligibilityInvalidationGeneration, beforeGen)
    }

    func testRestorePurchasesDrainsBackedOffAttributedReceiptImmediately() async throws {
        let queueStore = InMemoryPaymentQueueStore()
        storage.setAppUserId("user_attr_backoff")
        let screenContext = AppActorScreenContext(
            placementId: "paywall",
            campaignId: "camp_1",
            variantId: "var_1",
            splitVersion: 1,
            presentationId: "pres_1",
            screenId: "scr_1",
            revisionId: "rev_1",
            buildId: "bld_1",
            environment: "production",
            packageKey: "annual"
        )
        let candidate = AppActorSilentSyncTransaction(
            transactionId: "9001",
            originalTransactionId: "9001",
            productId: "com.test.annual",
            bundleId: "com.test.app",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_attr_9001"
        )
        var queued = AppActorPaymentQueueItem.fixture(
            key: "apple:9001",
            transactionId: "9001",
            appUserId: "user_attr_backoff",
            source: .purchase
        )
        queued.nextRetryAt = Date().addingTimeInterval(3600)
        queued.jws = candidate.jwsRepresentation
        queued.screenContext = screenContext
        queued.clientPurchaseContext = AppActorClientPurchaseContext.purchaseAttempt(screenContext: screenContext)
        queueStore.upsert(queued)

        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_attr_ok")
        }
        mockClient.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req_attr_cust", signatureVerified: false)
        }
        let fetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: { [candidate] }
        )
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_restore_attr_backoff_ok",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )

        _ = try await appactor.restorePurchases()

        XCTAssertTrue(mockClient.postRestoreCalls.isEmpty)
        XCTAssertEqual(mockClient.postReceiptCalls.map(\.transactionId), ["9001"])
        XCTAssertEqual(mockClient.postReceiptCalls.first?.screenContext, screenContext)
    }

    func testRestorePurchasesThrowsWhenAttributedReceiptDrainFailsAndPreservesOfflineAccess() async throws {
        let queueStore = InMemoryPaymentQueueStore()
        storage.setAppUserId("user_attr_fail")
        let screenContext = AppActorScreenContext(
            placementId: "paywall",
            campaignId: "camp_1",
            variantId: "var_1",
            splitVersion: 1,
            presentationId: "pres_1",
            screenId: "scr_1",
            revisionId: "rev_1",
            buildId: "bld_1",
            environment: "production",
            packageKey: "annual"
        )
        let candidate = AppActorSilentSyncTransaction(
            transactionId: "9002",
            originalTransactionId: "9002",
            productId: "com.test.annual",
            bundleId: "com.test.app",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_attr_9002"
        )
        var queued = AppActorPaymentQueueItem.fixture(
            key: "apple:9002",
            transactionId: "9002",
            appUserId: "user_attr_fail",
            source: .purchase
        )
        queued.nextRetryAt = Date().addingTimeInterval(3600)
        queued.jws = candidate.jwsRepresentation
        queued.screenContext = screenContext
        queued.clientPurchaseContext = AppActorClientPurchaseContext.purchaseAttempt(screenContext: screenContext)
        queueStore.upsert(queued)

        mockClient.postReceiptHandler = { _ in
            throw AppActorError.serverError(httpStatus: 500, code: "INTERNAL", message: "boom", details: nil, requestId: "req_err")
        }
        mockClient.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req_should_not_run", signatureVerified: false)
        }
        let fetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: { [candidate] }
        )
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_restore_attr_backoff_fail",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )
        let offlineInfo = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(id: "pro", isActive: true, productID: "com.test.annual", store: .appStore)
            ],
            appUserId: "user_attr_fail",
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        appactor.customerInfo = offlineInfo

        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Expected restorePurchases to throw when attributed receipt drain fails")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .receiptPostFailed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockClient.postReceiptCalls.map(\.transactionId), ["9002"])
        XCTAssertEqual(mockClient.getCustomerCalls.count, 0)
        XCTAssertEqual(appactor.customerInfo.verification, .verifiedOnDevice)
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))
    }

    func testRestorePurchasesIgnoresUnrelatedBackedOffReceiptWhenDrainingAttributedReceipt() async throws {
        actor CandidateBox {
            var items: [AppActorSilentSyncTransaction] = []
            func set(_ items: [AppActorSilentSyncTransaction]) { self.items = items }
            func get() -> [AppActorSilentSyncTransaction] { items }
        }

        let queueStore = InMemoryPaymentQueueStore()
        let userId = "user_attr_unrelated_backoff"
        storage.setAppUserId(userId)

        var unrelated = AppActorPaymentQueueItem.fixture(
            key: "apple:9999",
            transactionId: "9999",
            appUserId: userId,
            source: .purchase
        )
        unrelated.isConsumable = true
        unrelated.nextRetryAt = Date().addingTimeInterval(3600)
        unrelated.jws = "jws_unrelated_9999"
        queueStore.upsert(unrelated)

        let screenContext = AppActorScreenContext(
            placementId: "paywall",
            campaignId: "camp_1",
            variantId: "var_1",
            splitVersion: 1,
            presentationId: "pres_1",
            screenId: "scr_1",
            revisionId: "rev_1",
            buildId: "bld_1",
            environment: "production",
            packageKey: "annual"
        )
        let succeedingCandidate = AppActorSilentSyncTransaction(
            transactionId: "9003",
            originalTransactionId: "9003",
            productId: "com.test.annual",
            bundleId: "com.test.app",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_attr_9003"
        )
        var succeedingItem = AppActorPaymentQueueItem.fixture(
            key: "apple:9003",
            transactionId: "9003",
            appUserId: userId,
            source: .purchase
        )
        succeedingItem.isConsumable = false
        succeedingItem.nextRetryAt = Date().addingTimeInterval(3600)
        succeedingItem.jws = succeedingCandidate.jwsRepresentation
        succeedingItem.screenContext = screenContext
        succeedingItem.clientPurchaseContext = AppActorClientPurchaseContext.purchaseAttempt(screenContext: screenContext)
        queueStore.upsert(succeedingItem)

        let candidateBox = CandidateBox()
        await candidateBox.set([succeedingCandidate])

        mockClient.postReceiptHandler = { request in
            XCTAssertNotEqual(request.transactionId, "9999", "Unrelated backed-off consumable must not block or drain")
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_attr_9003")
        }
        mockClient.getCustomerHandler = { id, _ in
            .fresh(AppActorCustomerInfo(appUserId: id), eTag: nil, requestId: "req_attr_cust", signatureVerified: false)
        }
        let fetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: { await candidateBox.get() }
        )
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_restore_unrelated_backoff",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )

        _ = try await appactor.restorePurchases()

        XCTAssertEqual(mockClient.postReceiptCalls.map(\.transactionId), ["9003"])
        XCTAssertEqual(mockClient.getCustomerCalls.count, 1)
        XCTAssertTrue(queueStore.isPosted(key: "\(userId):apple:9003"))
        XCTAssertEqual(queueStore.snapshot().map(\.transactionId), ["9999"])

        let failingCandidate = AppActorSilentSyncTransaction(
            transactionId: "9004",
            originalTransactionId: "9004",
            productId: "com.test.annual",
            bundleId: "com.test.app",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_attr_9004"
        )
        var failingItem = AppActorPaymentQueueItem.fixture(
            key: "apple:9004",
            transactionId: "9004",
            appUserId: userId,
            source: .purchase
        )
        failingItem.isConsumable = false
        failingItem.nextRetryAt = Date().addingTimeInterval(3600)
        failingItem.jws = failingCandidate.jwsRepresentation
        failingItem.screenContext = screenContext
        failingItem.clientPurchaseContext = AppActorClientPurchaseContext.purchaseAttempt(screenContext: screenContext)
        queueStore.upsert(failingItem)
        await candidateBox.set([failingCandidate])

        mockClient.postReceiptHandler = { _ in
            throw AppActorError.serverError(httpStatus: 500, code: "INTERNAL", message: "boom", details: nil, requestId: "req_err_9004")
        }

        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Expected restorePurchases to throw when its attributed receipt fails")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .receiptPostFailed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockClient.postReceiptCalls.map(\.transactionId), ["9003", "9004"])
        XCTAssertEqual(mockClient.getCustomerCalls.count, 1)
        XCTAssertEqual(Set(queueStore.snapshot().map(\.transactionId)), ["9999", "9004"])
    }
}
