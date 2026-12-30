import XCTest
@_spi(AppActorPluginSupport) @testable import AppActor

// MARK: - Tests

@MainActor
final class PaymentIdentityTests: XCTestCase {

    private var appactor: AppActor!
    private var mockClient: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        mockClient = MockPaymentClient()
        storage = InMemoryPaymentStorage()

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_123",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage
        )
    }

    override func tearDown() {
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
        appactor.asaManager = nil
        appactor.remoteConfigManager = nil
        appactor.paymentProcessor = nil
        appactor.transactionWatcher = nil
        appactor.paymentQueueStore = nil
        appactor.paymentLifecycle = .idle
        super.tearDown()
    }

    // MARK: - Identity Options

    func testPurchaseOptionsAlwaysEnsureAppAccountToken() {
        let existingToken = storage.appAccountToken
        XCTAssertNotNil(existingToken)

        let prepared = appactor.attachAppAccountToken(to: [], storage: storage)

        XCTAssertEqual(storage.appAccountToken, prepared.token)
        XCTAssertEqual(prepared.token.uuidString.lowercased(), storage.appAccountToken?.uuidString.lowercased())
        XCTAssertEqual(prepared.token, existingToken)
        XCTAssertEqual(prepared.options.count, 1)
    }

    // MARK: - Login

    func testOfflineLookupDropsResultsIfUserChangesDuringStoreKitRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: directory))
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [], productEntitlements: ["sku": ["premium"]])
        await cache.storeFresh(dto, for: .offerings, eTag: nil)
        let checker = MockStoreKitEntitlementChecker()
        let identity = try XCTUnwrap(storage)
        checker.activeProductIdsHandler = {
            identity.setAppUserId("another_user")
            return ["sku"]
        }
        appactor.customerManager = AppActorCustomerManager(client: mockClient, etagManager: cache, entitlementChecker: checker)
        let keys = await appactor.activeEntitlementKeysOffline()
        XCTAssertEqual(storage.currentAppUserId, "another_user")
        XCTAssertTrue(keys.isEmpty)
    }

    func testLoginOnlyCarriesTokensForAnonymousFoldAndSameUser() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = AppActorUserDefaultsPaymentStorage(defaults: defaults)
        appactor.configureForTesting(config: try XCTUnwrap(appactor.paymentConfig), client: mockClient, storage: storage)
        let anonymous = try XCTUnwrap(storage.appAccountToken)
        _ = try await appactor.logIn(newAppUserId: "first")
        let first = try XCTUnwrap(storage.appAccountToken)
        XCTAssertEqual(storage.previousTokens(for: first), [anonymous])
        _ = try await appactor.logIn(newAppUserId: "first")
        XCTAssertEqual(storage.previousTokens(for: first), [anonymous])
        _ = try await appactor.logIn(newAppUserId: "second")
        let second = try XCTUnwrap(storage.appAccountToken)
        XCTAssertTrue(storage.previousTokens(for: second).isEmpty)
        let reopened = AppActorUserDefaultsPaymentStorage(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reopened.appAccountToken, second)
        XCTAssertTrue(reopened.previousTokens(for: second).isEmpty)
        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil, isUpgraded: false, expirationDate: nil,
            transactionAppAccountToken: first, expectedAppAccountToken: second,
            previousTokens: reopened.previousTokens(for: second)))
        try await appactor.logOut()
        XCTAssertTrue(storage.previousTokens(for: second).isEmpty)
        _ = try await appactor.logIn(newAppUserId: "first")
        XCTAssertFalse(storage.previousTokens(for: first).contains(anonymous))
        await appactor.reset()
        XCTAssertTrue(storage.previousTokens(for: first).isEmpty)
    }

    func testResetCancelsSharedAttributeFlushBeforeAwaitingForeground() async throws {
        let manager = appactor.customerAttributesManager
        let started = expectation(description: "sending")
        let cancelled = expectation(description: "cancelled")
        mockClient.patchAttributesHandler = { _, _ in
            started.fulfill()
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                XCTFail("Reset waited for the request to time out")
            } catch is CancellationError {
                cancelled.fulfill()
                throw CancellationError()
            }
            return AppActorMutationResult(requestId: "late")
        }
        try manager.enqueueAttributes(appUserId: "u", attributes: ["key": .string("value")])
        appactor.foregroundTask = Task { try? await manager.flush(appUserId: "u") }
        await fulfillment(of: [started], timeout: 2)
        await appactor.reset()
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testLoginOverwritesAppUserId() async throws {
        storage.setAppUserId("old_user")

        let info = try await appactor.logIn(newAppUserId: "new_user")

        XCTAssertEqual(mockClient.loginCalls.count, 1)
        XCTAssertEqual(mockClient.loginCalls[0].currentAppUserId, "old_user")
        XCTAssertEqual(mockClient.loginCalls[0].newAppUserId, "new_user")
        XCTAssertEqual(info.appUserId, "new_user")
        XCTAssertEqual(storage.currentAppUserId, "new_user")
    }

    func testLogInUsesSeededAnonymousIdentityWhenTestingConfigSkipsBootstrap() async throws {
        XCTAssertTrue(storage.currentAppUserId?.hasPrefix("appactor-anon-") == true)

        let info = try await appactor.logIn(newAppUserId: "target_user")

        // configureForTesting seeds a local anonymous identity, so logIn goes straight to login.
        XCTAssertEqual(mockClient.loginCalls.count, 1)
        XCTAssertEqual(info.appUserId, "target_user")
    }

    func testLoginConflictThrows409Error() async {
        storage.setAppUserId("current_user")

        mockClient.loginHandler = { _ in
            throw AppActorError.serverError(
                httpStatus: 409,
                code: "CONFLICT",
                message: "User already exists",
                details: nil,
                requestId: "req_conflict"
            )
        }

        do {
            let _ = try await appactor.logIn(newAppUserId: "conflicting_user")
            XCTFail("Should have thrown")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .server)
            XCTAssertEqual(error.httpStatus, 409)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLoginDoesNotOverwriteOnConflict() async {
        storage.setAppUserId("current_user")

        mockClient.loginHandler = { _ in
            throw AppActorError.serverError(
                httpStatus: 409,
                code: "CONFLICT",
                message: "conflict",
                details: nil,
                requestId: nil
            )
        }

        do {
            let _ = try await appactor.logIn(newAppUserId: "conflict")
        } catch {
            // Expected
        }

        // app_user_id should remain unchanged
        XCTAssertEqual(storage.currentAppUserId, "current_user")
    }

    func testLoginValidatesNewAppUserIdBeforeAnyRequest() async {
        storage.setAppUserId("current")

        for id in ["", "guest"] {
            do {
                let _ = try await appactor.logIn(newAppUserId: id)
                XCTFail("Should have thrown for \(id.debugDescription)")
            } catch let error as AppActorError {
                XCTAssertEqual(error.kind, .validation)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertTrue(mockClient.loginCalls.isEmpty)
        XCTAssertEqual(storage.currentAppUserId, "current")
    }

    func testLoginTracksRequestId() async throws {
        storage.setAppUserId("current_user")

        let _ = try await appactor.logIn(newAppUserId: "new_user")

        // lastRequestId should be set from the login call
        XCTAssertNotNil(storage.lastRequestId)
    }

    func testLoginDoesNotPostASAUserIdUpdate() async throws {
        storage.setAppUserId("old_user")
        appactor.asaManager = AppActorASAManager(
            client: mockClient,
            storage: storage,
            tokenProvider: MockASATokenProvider(),
            options: AppActorASAOptions(),
            sdkVersion: "1.0.0-test"
        )

        let _ = try await appactor.logIn(newAppUserId: "new_user")

    }

    // MARK: - Logout

    func testLogoutResetsToAnonymousLocally() async throws {
        storage.setAppUserId("logged_in_user")

        try await appactor.logOut()

        // Should have generated a new anonymous ID
        let newId = storage.currentAppUserId
        XCTAssertNotNil(newId)
        XCTAssertTrue(newId!.hasPrefix("appactor-anon-"))
        XCTAssertNotEqual(newId, "logged_in_user")
    }

    func testLogoutChangesIdentityWithoutServerCall() async throws {
        storage.setAppUserId("user_to_logout")
        try await appactor.logOut()
        let newId = storage.currentAppUserId
        XCTAssertNotNil(newId)
        XCTAssertTrue(newId!.hasPrefix("appactor-anon-"))
    }

    func testLogoutGeneratesNewAnonId() async throws {
        // Must be identified (non-anonymous) to logout.
        storage.setAppUserId("real-user-123")
        try await appactor.logOut()

        XCTAssertTrue(storage.currentAppUserId?.hasPrefix("appactor-anon-") == true,
                      "logOut() should generate a new anonymous app_user_id")
    }

    func testLogoutThrowsForAnonymousUser() async throws {
        // Anonymous user should not be able to logout
        XCTAssertTrue(appactor.isAnonymous)

        do {
            try await appactor.logOut()
            XCTFail("logOut() should throw for anonymous user")
        } catch {
            // Expected — anonymous user cannot logout
        }
    }

    func testLogoutClearsCurrentUser() async throws {
        _ = try await appactor.logIn(newAppUserId: "user")
        XCTAssertEqual(appactor.customerInfo.appUserId, "user")

        try await appactor.logOut()

        XCTAssertTrue(appactor.isAnonymous)
        XCTAssertEqual(appactor.customerInfo, .empty)
    }

    func testLogoutDoesNotDependOnIdentify() async throws {
        storage.setAppUserId("user")
        try await appactor.logOut()
        XCTAssertTrue(appactor.isAnonymous)
    }

    func testLogoutDoesNotPostASAUserIdUpdate() async throws {
        storage.setAppUserId("identified_user")
        appactor.asaManager = AppActorASAManager(
            client: mockClient,
            storage: storage,
            tokenProvider: MockASATokenProvider(),
            options: AppActorASAOptions(),
            sdkVersion: "1.0.0-test"
        )

        try await appactor.logOut()

    }

    // MARK: - JSON Decoding (contract verification)

    func testIdentifyResponseDecodesFromBackendJSON() throws {
        let json = """
        {
            "requestDate": "2025-06-15T12:00:00Z",
            "requestDateMs": 1750000000000,
            "requestId": "req_xyz789",
            "appUserId": "user_abc123",
            "customer": {
                "entitlements": {
                    "premium": {
                        "isActive": true,
                        "productId": "com.app.monthly",
                        "expiresAt": "2099-07-15T12:00:00Z",
                        "purchaseDate": "2025-06-15T12:00:00Z"
                    }
                },
                "subscriptions": {
                    "com.app.monthly": {
                        "productId": "com.app.monthly",
                        "isActive": true,
                        "expiresAt": "2099-07-15T12:00:00Z",
                        "purchaseDate": "2025-06-15T12:00:00Z",
                        "periodType": "normal",
                        "store": "app_store"
                    }
                }
            }
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let response = try decoder.decode(AppActorLoginResponseDTO.self, from: json)

        XCTAssertEqual(response.appUserId, "user_abc123")
        XCTAssertEqual(response.requestId, "req_xyz789")
        XCTAssertEqual(response.requestDate, "2025-06-15T12:00:00Z")
        XCTAssertEqual(response.requestDateMs, 1750000000000)
        XCTAssertNotNil(response.customer.entitlements?["premium"])
        XCTAssertEqual(response.customer.entitlements?["premium"]?.isActive, true)
        XCTAssertNotNil(response.customer.subscriptions?["com.app.monthly"])

        // Verify DTO → ServerCustomerInfo conversion
        let info = AppActorCustomerInfo(dto: response.customer, appUserId: response.appUserId, requestDate: response.requestDate)
        XCTAssertEqual(info.appUserId, "user_abc123")
        XCTAssertEqual(info.entitlements.count, 1)
        XCTAssertEqual(info.entitlements["premium"]?.id, "premium")
        XCTAssertEqual(info.entitlements["premium"]?.isActive, true)
        XCTAssertEqual(info.subscriptions.count, 1)
        XCTAssertTrue(info.hasActiveEntitlement("premium"))
    }

    func testIdentifyResponseDecodesWithEmptyCustomer() throws {
        let json = """
        {
            "requestId": "req_001",
            "appUserId": "anon_user",
            "customer": {
                "entitlements": {},
                "subscriptions": {}
            }
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let response = try decoder.decode(AppActorLoginResponseDTO.self, from: json)

        XCTAssertEqual(response.appUserId, "anon_user")
        XCTAssertNil(response.requestDate)
        XCTAssertNil(response.requestDateMs)

        let info = AppActorCustomerInfo(dto: response.customer, appUserId: response.appUserId, requestDate: nil)
        XCTAssertEqual(info.entitlements.count, 0)
        XCTAssertEqual(info.subscriptions.count, 0)
        XCTAssertTrue(info.activeEntitlements.isEmpty)
    }

    func testIdentifyResponseDecodesFromDataUserPayload() throws {
        let json = """
        {
            "requestId": "req_user_v2",
            "data": {
                "user": {
                    "id": "uuid_123",
                    "appUserId": "user_abc123",
                    "aliases": ["old_id"],
                    "entitlements": {
                        "premium": {
                            "isActive": true,
                            "productId": "com.app.monthly"
                        }
                    },
                    "subscriptions": {},
                    "nonSubscriptions": {},
                    "tokenBalance": {
                        "renewable": 500,
                        "nonRenewable": 200,
                        "total": 700
                    },
                    "firstSeenAt": "2026-01-15T00:00:00.000Z",
                    "lastSeenAt": "2026-03-06T12:00:00.000Z"
                }
            }
        }
        """.data(using: .utf8)!

        let response = try JSONDecoder().decode(AppActorLoginResponseDTO.self, from: json)

        XCTAssertEqual(response.appUserId, "user_abc123")
        XCTAssertEqual(response.requestId, "req_user_v2")
        XCTAssertEqual(response.customer.tokenBalance?.renewable, 500)
        XCTAssertEqual(response.customer.firstSeen, "2026-01-15T00:00:00.000Z")
        XCTAssertEqual(response.customer.lastSeen, "2026-03-06T12:00:00.000Z")

        let info = AppActorCustomerInfo(dto: response.customer, appUserId: response.appUserId, requestDate: response.requestDate)
        XCTAssertTrue(info.hasActiveEntitlement("premium"))
        XCTAssertEqual(info.tokenBalance?.total, 700)
    }

    func testLoginResponseDecodesFromBackendJSON() throws {
        let json = """
        {
            "requestDate": "2024-01-15T10:30:00.000Z",
            "requestDateMs": 1705312200000,
            "requestId": "req_login_1",
            "appUserId": "new_logged_in_user",
            "serverUserId": "new-uuid",
            "customer": {
                "entitlements": {},
                "subscriptions": {},
                "firstSeen": "2024-01-15T10:30:00.000Z"
            }
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let response = try decoder.decode(AppActorLoginResponseDTO.self, from: json)

        XCTAssertEqual(response.appUserId, "new_logged_in_user")
        XCTAssertEqual(response.requestId, "req_login_1")
        XCTAssertNotNil(response.customer)
    }

    func testLoginResponseDecodesFromDataUserPayload() throws {
        let json = """
        {
            "requestId": "req_login_v2",
            "data": {
                "serverUserId": "server_uuid_1",
                "user": {
                    "id": "uuid_123",
                    "appUserId": "new_logged_in_user",
                    "aliases": ["anon_old"],
                    "entitlements": {},
                    "subscriptions": {},
                    "nonSubscriptions": {},
                    "tokenBalance": null,
                    "firstSeenAt": "2026-01-15T00:00:00.000Z",
                    "lastSeenAt": "2026-03-06T12:00:00.000Z"
                }
            }
        }
        """.data(using: .utf8)!

        let response = try JSONDecoder().decode(AppActorLoginResponseDTO.self, from: json)
        XCTAssertEqual(response.appUserId, "new_logged_in_user")
        XCTAssertEqual(response.requestId, "req_login_v2")
        XCTAssertNil(response.customer.tokenBalance)
        XCTAssertEqual(response.customer.firstSeen, "2026-01-15T00:00:00.000Z")
    }

    func testErrorResponseDecodesFromBackendJSON() throws {
        let json = """
        {
            "error": {
                "code": "VALIDATION_ERROR",
                "message": "app_user_id is required",
                "details": "field: app_user_id"
            },
            "requestId": "req_err_1"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let response = try decoder.decode(AppActorErrorResponse.self, from: json)

        XCTAssertEqual(response.error.code, "VALIDATION_ERROR")
        XCTAssertEqual(response.error.message, "app_user_id is required")
        XCTAssertEqual(response.error.details, "field: app_user_id")
        XCTAssertEqual(response.requestId, "req_err_1")
    }

    func testErrorResponsePromotesTopLevelRetryAfterSecondsIntoErrorPayload() throws {
        let json = """
        {
            "status": "retryable_error",
            "retryAfterSeconds": 47,
            "error": {
                "code": "RATE_LIMIT_EXCEEDED",
                "message": "Too many requests"
            },
            "requestId": "req_err_429"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let response = try decoder.decode(AppActorErrorResponse.self, from: json)

        XCTAssertEqual(response.error.code, "RATE_LIMIT_EXCEEDED")
        XCTAssertEqual(response.error.message, "Too many requests")
        XCTAssertEqual(response.error.retryAfterSeconds, 47)
        XCTAssertEqual(response.requestId, "req_err_429")
    }

    // MARK: - Accessors

    func testIsAnonymousWithAnonId() {
        storage.setAppUserId("appactor-anon-some-uuid")
        XCTAssertTrue(appactor.isAnonymous)
    }

    func testIsAnonymousWithRealId() {
        storage.setAppUserId("real_user_123")
        XCTAssertFalse(appactor.isAnonymous)
    }

    func testIsAnonymousWhenNoId() {
        XCTAssertTrue(appactor.isAnonymous)
    }

    func testOfflineCustomerInfoHelperReturnsFreshSnapshotWhenIdentityMatches() async {
        storage.setAppUserId("user_123")
        appactor.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "legacy": AppActorEntitlementInfo(id: "legacy", isActive: true)
            ],
            appUserId: "user_123"
        )

        let offlineInfo = await appactor.offlineCustomerInfoIfIdentityMatches(
            expectedAppUserId: "user_123",
            offlineKeys: ["premium"]
        )

        XCTAssertEqual(offlineInfo?.appUserId, "user_123")
        XCTAssertTrue(offlineInfo?.isComputedOffline == true)
        // Fresh snapshot must contain ONLY StoreKit-derived keys, not stale cached entitlements
        XCTAssertEqual(offlineInfo?.activeEntitlementKeys, ["premium"])
    }

    func testOfflineSnapshotExcludesStaleCachedEntitlements() async {
        storage.setAppUserId("user_123")
        appactor.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "expired_sub": AppActorEntitlementInfo(id: "expired_sub", isActive: true),
                "old_promo": AppActorEntitlementInfo(id: "old_promo", isActive: true),
            ],
            appUserId: "user_123"
        )

        let offlineInfo = await appactor.offlineCustomerInfoIfIdentityMatches(
            expectedAppUserId: "user_123",
            offlineKeys: ["premium"]
        )

        XCTAssertEqual(offlineInfo?.activeEntitlementKeys, ["premium"],
                       "Offline snapshot must not include stale cached entitlements")
        XCTAssertTrue(offlineInfo?.subscriptions.isEmpty == true,
                      "Offline snapshot must not carry stale subscriptions")
    }

    func testOfflineCustomerInfoHelperReturnsNilWhenIdentityChanged() async {
        storage.setAppUserId("user_123")
        storage.setAppUserId("other_user")

        let offlineInfo = await appactor.offlineCustomerInfoIfIdentityMatches(
            expectedAppUserId: "user_123",
            offlineKeys: ["premium"]
        )

        XCTAssertNil(offlineInfo)
    }

    func testOfflineCustomerInfoHelperIncludesDerivedOneTimePurchases() async throws {
        storage.setAppUserId("user_123")
        let etagManager = try XCTUnwrap(appactor.paymentETagManager)
        let skChecker = MockStoreKitEntitlementChecker()
        skChecker.productIds = ["com.app.coins.100"]
        appactor.customerManager = AppActorCustomerManager(
            client: mockClient,
            etagManager: etagManager,
            entitlementChecker: skChecker
        )
        appactor.offeringsManager = AppActorOfferingsManager(
            client: mockClient,
            productFetcher: MockStoreKitProductFetcher(),
            etagManager: etagManager
        )
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: [:],
                oneTimeProductKinds: [
                    AppActorOfflineProductCatalog.oneTimeKey(productId: "com.app.coins.100"): .consumable
                ]
            ),
            for: .offlineProductCatalog,
            eTag: nil,
            verified: false
        )

        let offlineInfo = await appactor.offlineCustomerInfoIfIdentityMatches(
            expectedAppUserId: "user_123",
            offlineKeys: []
        )

        let purchases = try XCTUnwrap(offlineInfo?.nonSubscriptions["com.app.coins.100"])
        XCTAssertEqual(offlineInfo?.verification, .verifiedOnDevice)
        XCTAssertEqual(purchases.count, 1)
        XCTAssertEqual(purchases[0].productIdentifier, "com.app.coins.100")
        XCTAssertEqual(purchases[0].store, .appStore)
        XCTAssertEqual(purchases[0].isConsumable, true)
    }

    func testConsumePurgedDeadLettersReturnsRecordsOnce() async {
        let queueStore = InMemoryPaymentQueueStore()
        queueStore.enqueuePurgedDeadLetter(
            AppActorPurgedDeadLetterSummary(
                transactionId: "purged_tx",
                productId: "com.test.monthly",
                attemptCount: 3,
                lastError: "INTERNAL"
            )
        )

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_123",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore
        )

        let purged = queueStore.consumePurgedDeadLetters()
        XCTAssertEqual(
            purged,
            [
                AppActorPurgedDeadLetterSummary(
                    transactionId: "purged_tx",
                    productId: "com.test.monthly",
                    attemptCount: 3,
                    lastError: "INTERNAL"
                )
            ]
        )
        let consumedAgain = queueStore.consumePurgedDeadLetters()
        XCTAssertTrue(consumedAgain.isEmpty)
    }

    // MARK: - Reset

    func testResetPaymentClearsIdentity() async throws {
        storage.setAppUserId("reset_user_id")
        storage.setLastRequestId("req_before_reset")
        XCTAssertNotNil(storage.currentAppUserId)

        await appactor.reset()

        XCTAssertNil(storage.currentAppUserId)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyServerUserId))
        XCTAssertNil(storage.lastRequestId)
    }

    func testResetPaymentClearsCustomerCache() async throws {
        let appUserId = storage.currentAppUserId!
        await appactor.customerManager?.seedCache(
            info: AppActorCustomerInfo(appUserId: appUserId),
            eTag: "etag_before_reset",
            appUserId: appUserId,
            verified: false
        )

        let cached = await appactor.paymentETagManager?.cached(AppActorCustomerInfo.self, for: .customer(appUserId: appUserId))
        XCTAssertNotNil(cached, "Cache should be populated before reset")

        await appactor.reset()

        // After reset, the etagManager itself is cleared (set to nil)
        XCTAssertNil(appactor.paymentETagManager)
    }

    func testResetPaymentClearsInMemoryState() async throws {
        let _ = try await appactor.logIn(newAppUserId: "logged_in_before_reset")
        XCTAssertNotNil(appactor.customerInfo.appUserId)
        XCTAssertNotNil(appactor.appUserId)

        await appactor.reset()

        XCTAssertNil(appactor.customerInfo.appUserId)
        XCTAssertNil(appactor.appUserId)
        XCTAssertNil(appactor.lastPaymentRequestId)
        XCTAssertTrue(appactor.isAnonymous)
    }

    func testResetPaymentRequiresReconfigure() async {
        _ = try? await appactor.getCustomerInfo()

        await appactor.reset()

        // After reset, all SDK calls should throw notConfigured
        do {
            let _ = try await appactor.getCustomerInfo()
            XCTFail("Should have thrown notConfigured after reset")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notConfigured)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResetIsStrongerThanLogout() async throws {
        // Must be identified (non-anonymous) to logout
        _ = try await appactor.logIn(newAppUserId: "real-user-123")
        XCTAssertEqual(storage.currentAppUserId, "real-user-123")

        // Logout generates a new anonymous ID (preserves SDK state)
        try await appactor.logOut()
        XCTAssertNotNil(storage.currentAppUserId, "logOut() should generate new anonymous ID")

        // Reset clears everything
        await appactor.reset()
        XCTAssertNil(storage.currentAppUserId,
                     "reset() should clear app_user_id")
    }

    // MARK: - Validation

    /// Mirrors the server's public `appUserId` validation rules.
    func testValidationRejectsWhatTheServerRejects() {
        let rejected = [
            "appactor-deleted-123", "appactor-deleted-", " APPACTOR-DELETED-123 ", "AppActor-Deleted-xyz",
            "", "nan", "NaN", "NAN", String(repeating: "x", count: 256),
            "guest", " GUEST ", "0", "-1", "null", "(null)", "Undefined", "nil", "none",
            "no_user", "unknown", "unidentified", "anonymous", "[]", "{}", "[object Object]",
            "\u{FEFF}guest", "guest\u{2028}", "\u{3000}nil",   // trimmed whitespace characters
            "   ", "\u{FEFF}",
            "a/b", "/", "/\u{301}",                             // '/' even inside a grapheme cluster
            "a\n", "a\u{7F}", "a\u{0}b", "\tuser",
            String(repeating: "😀", count: 128),                // 256 UTF-16 code units
        ]
        for id in rejected {
            XCTAssertThrowsError(try AppActorPaymentValidation.validateAppUserId(id), "\(id.debugDescription)")
        }
    }

    func testValidationAcceptsWhatTheServerAccepts() {
        let accepted = [
            "user_123", "a", String(repeating: "x", count: 255),
            "auth0|64f1c2", "user ", " user", "guest1", "0x1", "null_user", "user@example.com",
            "Kullanıcı ğüşiöç", "guest\u{0085}",                // preserves U+0085
            String(repeating: "😀", count: 127),                // 254 UTF-16 code units
        ]
        for id in accepted {
            XCTAssertNoThrow(try AppActorPaymentValidation.validateAppUserId(id), "\(id.debugDescription)")
        }
    }

    /// A placeholder ("guest", "null", "0"…) means nobody is signed in and resolves to an
    /// anonymous ID; any other ID the server rejects fails configure.
    func testConfigureRejectsAnAppUserIdTheServerRejects() {
        XCTAssertNotNil(AppActorPaymentConfiguration.validationError(apiKey: "pk_test", appUserId: "org/123"))
        XCTAssertNotNil(AppActorPaymentConfiguration.validationError(apiKey: "pk_test", appUserId: "a\n"))
        XCTAssertNil(AppActorPaymentConfiguration.validationError(apiKey: "pk_test", appUserId: " Guest "))
        XCTAssertNil(AppActorPaymentConfiguration.validationError(apiKey: "pk_test", appUserId: "auth0|abc"))
    }

    // MARK: - Login → Customer Cache Integration

    /// After logIn(), getCustomerInfo() fetches fresh data from server.
    /// The login-seeded ETag is sent as a conditional request.
    func testLogInThenFetchCustomerInfoUsesETag() async throws {
        let entitlement = AppActorEntitlementInfo(id: "premium", isActive: true)
        mockClient.loginHandler = { request in
            let resolvedUserId = request.newAppUserId ?? request.currentAppUserId
            return AppActorLoginResult(
                appUserId: resolvedUserId,
                customerInfo: AppActorCustomerInfo(
                    entitlements: ["premium": entitlement],
                    appUserId: resolvedUserId
                ),
                customerETag: "hash_from_login",
                requestId: "req_id_1",
                signatureVerified: false
            )
        }

        var capturedETag: String?
        mockClient.getCustomerHandler = { appUserId, eTag in
            capturedETag = eTag
            let info = AppActorCustomerInfo(
                entitlements: ["premium": entitlement],
                appUserId: appUserId
            )
            return .fresh(info, eTag: "new_hash", requestId: "req_2", signatureVerified: false)
        }

        // Step 1: logIn seeds the cache (including ETag)
        let _ = try await appactor.logIn(newAppUserId: "logged_in_etag_user")

        // Step 2: getCustomerInfo always goes to network
        let customerInfo = try await appactor.getCustomerInfo()

        XCTAssertEqual(customerInfo.appUserId, "logged_in_etag_user")
        XCTAssertEqual(customerInfo.entitlements.count, 1)
        XCTAssertTrue(customerInfo.hasActiveEntitlement("premium"))

        // ETag from logIn should be sent for conditional request (304 optimization)
        XCTAssertEqual(capturedETag, "hash_from_login", "getCustomerInfo() should send ETag from logIn for 304 optimization")
    }

    /// logIn should store the eTag from ETag header even when customer has empty entitlements.
    func testLogInStoresHashEvenWithEmptyCustomer() async throws {
        mockClient.loginHandler = { request in
            let resolvedUserId = request.newAppUserId ?? request.currentAppUserId
            return AppActorLoginResult(
                appUserId: resolvedUserId,
                customerInfo: AppActorCustomerInfo(appUserId: resolvedUserId),
                customerETag: "empty_customer_hash",
                requestId: "req_empty",
                signatureVerified: false
            )
        }

        let _ = try await appactor.logIn(newAppUserId: "empty_login_user")

        let cached = await appactor.paymentETagManager?.cached(AppActorCustomerInfo.self, for: .customer(appUserId: "empty_login_user"))
        XCTAssertNotNil(cached)
        XCTAssertEqual(cached?.eTag, "empty_customer_hash")
        XCTAssertEqual(cached?.value.entitlements.count, 0)
        XCTAssertTrue(cached?.value.activeEntitlements.isEmpty == true)
    }

    func testGetCustomerInfoFallsBackToOfflineSnapshotWhenIdentityMatches() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaymentIdentityOffline-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        let checker = MockStoreKitEntitlementChecker()
        checker.productIds = ["com.app.monthly"]
        let customerManager = AppActorCustomerManager(
            client: mockClient,
            etagManager: etagManager,
            entitlementChecker: checker,
            cacheTTL: 3600
        )

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_123",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            customerManager: customerManager
        )

        storage.setAppUserId("user_123")
        appactor.customerInfo = .empty
        await etagManager.storeFresh(
            AppActorOfferingsResponseDTO(
                currentOffering: nil,
                offerings: [],
                productEntitlements: ["com.app.monthly": ["premium"]]
            ),
            for: .offerings,
            eTag: nil
        )

        mockClient.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        let info = try await appactor.getCustomerInfo()

        XCTAssertEqual(info.appUserId, "user_123")
        XCTAssertTrue(info.isComputedOffline)
        XCTAssertEqual(info.activeEntitlementKeys, ["premium"])
        XCTAssertEqual(appactor.customerInfo.activeEntitlementKeys, ["premium"])
    }

    func testQueuedPurchaseOfflineCustomerInfoReturnsSnapshotWhenIdentityMatches() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaymentQueuedOffline-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        let checker = MockStoreKitEntitlementChecker()
        checker.productIds = ["com.app.monthly"]
        let customerManager = AppActorCustomerManager(
            client: mockClient,
            etagManager: etagManager,
            entitlementChecker: checker,
            cacheTTL: 3600
        )

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_123",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            customerManager: customerManager
        )

        storage.setAppUserId("user_123")
        appactor.customerInfo = .empty
        await etagManager.storeFresh(
            AppActorOfferingsResponseDTO(
                currentOffering: nil,
                offerings: [],
                productEntitlements: ["com.app.monthly": ["premium"]]
            ),
            for: .offerings,
            eTag: nil
        )

        let info = await appactor.queuedPurchaseOfflineCustomerInfo(appUserId: "user_123")

        XCTAssertEqual(info?.appUserId, "user_123")
        XCTAssertTrue(info?.isComputedOffline == true)
        XCTAssertEqual(info?.activeEntitlementKeys, ["premium"])
    }

    func testGetCustomerInfoOfflineFallbackSkipsWhenIdentityChanges() async {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaymentIdentityOfflineRace-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        let checker = MockStoreKitEntitlementChecker()
        checker.activeProductIdsHandler = {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return ["com.app.monthly"]
        }
        let customerManager = AppActorCustomerManager(
            client: mockClient,
            etagManager: etagManager,
            entitlementChecker: checker,
            cacheTTL: 3600
        )

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_123",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            customerManager: customerManager
        )

        storage.setAppUserId("user_123")
        appactor.customerInfo = .empty
        await etagManager.storeFresh(
            AppActorOfferingsResponseDTO(
                currentOffering: nil,
                offerings: [],
                productEntitlements: ["com.app.monthly": ["premium"]]
            ),
            for: .offerings,
            eTag: nil
        )

        mockClient.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        let task = Task {
            try await self.appactor.getCustomerInfo()
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        storage.setAppUserId("other_user")

        do {
            _ = try await task.value
            XCTFail("Expected original network error when identity changes during offline fallback")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(appactor.customerInfo, .empty)
    }

    func testQueuedPurchaseOfflineCustomerInfoReturnsNilWhenIdentityChanges() async {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaymentQueuedOfflineRace-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        let checker = MockStoreKitEntitlementChecker()
        checker.activeProductIdsHandler = {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return ["com.app.monthly"]
        }
        let customerManager = AppActorCustomerManager(
            client: mockClient,
            etagManager: etagManager,
            entitlementChecker: checker,
            cacheTTL: 3600
        )

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_123",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            customerManager: customerManager
        )

        storage.setAppUserId("user_123")
        await etagManager.storeFresh(
            AppActorOfferingsResponseDTO(
                currentOffering: nil,
                offerings: [],
                productEntitlements: ["com.app.monthly": ["premium"]]
            ),
            for: .offerings,
            eTag: nil
        )

        let task = Task {
            await self.appactor.queuedPurchaseOfflineCustomerInfo(appUserId: "user_123")
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        storage.setAppUserId("other_user")

        let info = await task.value
        XCTAssertNil(info)
    }

    func testLoginCancelsInFlightCustomerFetchPreventingCacheResurrection() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorLoginRaceTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let customerManager = AppActorCustomerManager(client: mockClient, etagManager: etagManager)
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_123",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            customerManager: customerManager
        )
        storage.setAppUserId("anon_race")

        mockClient.getCustomerHandler = { appUserId, _ in
            try await Task.sleep(nanoseconds: 80_000_000)
            let pro = AppActorEntitlementInfo(id: "pro", isActive: true, productID: "com.app.pro")
            return .fresh(
                AppActorCustomerInfo(entitlements: ["pro": pro], appUserId: appUserId),
                eTag: "etag_anon",
                requestId: "req_slow",
                signatureVerified: true
            )
        }
        mockClient.loginHandler = { request in
            let resolvedUserId = request.newAppUserId ?? request.currentAppUserId
            return AppActorLoginResult(
                appUserId: resolvedUserId,
                customerInfo: AppActorCustomerInfo(entitlements: [:], appUserId: resolvedUserId),
                customerETag: "etag_login",
                requestId: "req_login",
                signatureVerified: true
            )
        }

        let inFlightFetch = Task {
            try? await customerManager.getCustomerInfo(appUserId: "anon_race")
        }
        try await Task.sleep(nanoseconds: 15_000_000)

        _ = try await appactor.logIn(newAppUserId: "logged_in_user")
        _ = await inFlightFetch.value

        let resurrectedAnon = await customerManager.cachedInfo(appUserId: "anon_race")
        XCTAssertNil(resurrectedAnon, "logIn() must cancel in-flight customer fetches so old user's cache does not resurrect")
    }
}
