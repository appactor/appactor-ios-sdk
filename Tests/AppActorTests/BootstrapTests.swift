import XCTest
@testable import AppActor

@MainActor
final class BootstrapTests: XCTestCase {

    private var appactor: AppActor!
    private var mockClient: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!

    private func makeQueueItem(appUserId: String, transactionId: String) -> AppActorPaymentQueueItem {
        AppActorPaymentQueueItem(
            key: AppActorPaymentQueueItem.makeKey(transactionId: transactionId),
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: transactionId,
            jws: "jws_\(transactionId)",
            signedAppTransactionInfo: nil,
            appUserId: appUserId,
            productId: "com.test.monthly",
            originalTransactionId: transactionId,
            storefront: "USA",
            offeringId: nil,
            packageId: nil,
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: Date(),
            firstSeenAt: Date(),
            lastSeenAt: Date(),
            lastError: nil,
            sources: [.purchase],
            claimedAt: nil
        )
    }

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        mockClient = MockPaymentClient()
        storage = InMemoryPaymentStorage()
    }

    override func tearDown() {
        appactor.asaTask?.cancel()
        appactor.asaTask = nil
        appactor.foregroundTask?.cancel()
        appactor.foregroundTask = nil
        // A completed startup starts it on UIKit platforms.
        appactor.stalenessTimerTask?.cancel()
        appactor.stalenessTimerTask = nil
        appactor.offeringsPrefetchTask?.cancel()
        appactor.offeringsPrefetchTask = nil
        appactor.paymentConfig = nil
        appactor.paymentStorage = nil
        appactor.paymentClient = nil
        appactor.paymentETagManager = nil
        appactor.offeringsManager = nil
        appactor.customerManager = nil
        appactor.remoteConfigManager = nil
        appactor.experimentManager = nil
        appactor.paymentProcessor = nil
        appactor.transactionWatcher = nil
        appactor.paymentQueueStore = nil
        appactor.paymentLifecycle = .idle
        super.tearDown()
    }

    // MARK: - Configure awaits bootstrap

    func testConfigureAwaitsBootstrapCompletion() async {
        // configure is now async — when it returns, bootstrap is done
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_await",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        // After await, the local identity and offerings API warm-up should already be ready
        XCTAssertEqual(mockClient.getOfferingsCallCount, 1,
                       "Offerings API should be warmed during configure")
        XCTAssertNotNil(appactor.appUserId,
                        "Local appUserId should be ready after configure completes")
        let profileContext = mockClient.patchAttributesCalls.last?.request.attributes
        XCTAssertEqual(profileContext?[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertNotNil(profileContext?[AppActorAttributeKey.platform])
        XCTAssertNotNil(profileContext?[AppActorAttributeKey.locale])
        XCTAssertNotNil(profileContext?[AppActorAttributeKey.deviceModel])
        XCTAssertNil(profileContext?["$idfv"])
        XCTAssertNil(profileContext?["$idfa"])
        XCTAssertNil(profileContext?["$attConsentStatus"])
    }

    func testConfigureTreatsWhitespaceAppUserIdAsOmittedAndReusesCachedIdentity() async {
        storage.setAppUserId("cached_user")

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_whitespace_config",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            appUserId: "   "
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertEqual(appactor.appUserId, "cached_user")
        XCTAssertEqual(storage.currentAppUserId, "cached_user")
    }

    // MARK: - Bootstrap order

    func testBootstrapUsesLocalIdentityBeforeOfferingsApiWarmup() async {
        nonisolated(unsafe) var localIdentityReadyBeforeOfferingsStart = false
        let capturedStorage = storage!

        mockClient.getOfferingsHandler = { _ in
            localIdentityReadyBeforeOfferingsStart = capturedStorage.currentAppUserId != nil
            return .fresh(
                AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
                eTag: "offerings_hash",
                requestId: "req_offerings",
                signatureVerified: false
            )
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_order",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertEqual(mockClient.getOfferingsCallCount, 1, "Offerings API should be called once")
        XCTAssertTrue(localIdentityReadyBeforeOfferingsStart,
                      "Local appUserId must exist before offerings API warm-up starts")
    }

    // MARK: - Customer refresh failure

    func testBootstrapContinuesAfterCustomerRefreshFailureAndStillWarmsOfferingsApi() async {
        mockClient.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        var offeringsCalled = false
        mockClient.getOfferingsHandler = { _ in
            offeringsCalled = true
            return .fresh(
                AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
                eTag: nil,
                requestId: nil,
                signatureVerified: false
            )
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_identify_fail",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertTrue(offeringsCalled,
                      "Offerings API warm-up should still run even when customer refresh fails")
        XCTAssertTrue(appactor.customerInfo.activeEntitlementKeys.isEmpty,
                      "No server customer snapshot should be set when refresh failed")
    }

    func testSuccessfulCustomerFetchDrainsQueuedReceiptsInSameSession() async throws {
        storage.setAppUserId("current_user")
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: mockClient)
        let watcher = AppActorTransactionWatcher(
            processor: processor,
            storage: storage,
            silentSyncFetcher: AppActorStoreKitSilentSyncFetcher()
        )

        queueStore.upsert(makeQueueItem(appUserId: "current_user", transactionId: "tx_waiting"))

        mockClient.getCustomerHandler = { appUserId, _ in
            .fresh(
                AppActorCustomerInfo(
                    entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true)],
                    appUserId: appUserId
                ),
                eTag: "cust_hash",
                requestId: "req_customer_success",
                signatureVerified: false
            )
        }
        mockClient.postReceiptHandler = { request in
            XCTAssertEqual(request.appUserId, "current_user")
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_receipt_release")
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_identify_fail_release",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        appactor.paymentQueueStore = queueStore
        appactor.paymentProcessor = processor
        appactor.transactionWatcher = watcher

        await appactor.runStartupSequence()
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(mockClient.postReceiptCalls.count, 1,
                       "Bootstrap should drain queued receipts in the same session")
        XCTAssertTrue(queueStore.allItems().isEmpty)
    }

    func testReceiptForOldIdentityRefreshesCurrentCustomerState() async throws {
        storage.setAppUserId("current_user")
        let queueStore = InMemoryPaymentQueueStore()
        var customerFetchCount = 0

        mockClient.getCustomerHandler = { appUserId, _ in
            customerFetchCount += 1
            let entitlementId = customerFetchCount == 1 ? "stale" : "fresh"
            return .fresh(
                AppActorCustomerInfo(
                    entitlements: [entitlementId: AppActorEntitlementInfo(id: entitlementId, isActive: true)],
                    appUserId: appUserId
                ),
                eTag: "customer_hash_\(customerFetchCount)",
                requestId: "req_customer_\(customerFetchCount)",
                signatureVerified: false
            )
        }
        mockClient.postReceiptHandler = { request in
            XCTAssertEqual(request.appUserId, "old_user")
            return AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(
                    entitlements: [
                        "legacy": AppActorEntitlementDTO(
                            isActive: true,
                            productId: "com.test.monthly"
                        )
                    ]
                ),
                requestId: "req_old_receipt"
            )
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_old_receipt_refresh",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore
        )
        await appactor.runStartupSequence()
        let baselineCustomerFetches = mockClient.getCustomerCalls.count

        queueStore.upsert(makeQueueItem(appUserId: "old_user", transactionId: "tx_old"))
        await appactor.paymentProcessor?.kick()
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(mockClient.getCustomerCalls.count, baselineCustomerFetches + 1,
                       "An old-identity receipt should trigger a refresh for the current user")
        XCTAssertEqual(appactor.customerInfo.appUserId, "current_user")
        XCTAssertNotNil(appactor.customerInfo.entitlements["fresh"])
        XCTAssertTrue(queueStore.allItems().isEmpty)
    }

    // MARK: - Lazy offerings fetch

    func testOfferingsFetchesOnDemandAfterBootstrap() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_dedup",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertEqual(mockClient.getOfferingsCallCount, 1,
                       "Bootstrap should warm the offerings API exactly once")

        let offerings = try? await appactor.offerings()
        XCTAssertNotNil(offerings)
        XCTAssertEqual(mockClient.getOfferingsCallCount, 1,
                       "First explicit offerings() call should reuse the warmed in-flight/cached result")
    }

    // MARK: - Exactly once per configure

    func testBootstrapRunsExactlyOncePerConfigure() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_once",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertEqual(mockClient.getOfferingsCallCount, 1)

        // Re-configure — should start a new bootstrap, not duplicate
        await appactor.reset()
        let freshClient = MockPaymentClient()

        let config2 = AppActorPaymentConfiguration(
            apiKey: "pk_test_once",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config2, client: freshClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertEqual(freshClient.getOfferingsCallCount, 1,
                       "Second configure should run exactly one offerings API warm-up")
    }

    // MARK: - BOOT-01: appUserId set before TransactionWatcher starts

    /// BOOT-01: Proves `resolveAppUserId(explicit:)` runs synchronously in `configureInternal()`
    /// BEFORE `runStartupSequence()`. The first async bootstrap step now warms offerings,
    /// so when the offerings request starts the local appUserId is already set.
    func testAppUserIdSeededBeforeWatcherStart() async {
        nonisolated(unsafe) var userIdAtOfferingsTime: String? = nil

        let capturedStorage = storage!
        mockClient.getOfferingsHandler = { _ in
            userIdAtOfferingsTime = capturedStorage.currentAppUserId
            return .fresh(
                AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
                eTag: nil,
                requestId: "req_boot01",
                signatureVerified: false
            )
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_userid_order",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        XCTAssertNotNil(userIdAtOfferingsTime,
                        "appUserId must be set BEFORE the first async bootstrap step fires")
        XCTAssertTrue(userIdAtOfferingsTime?.hasPrefix("appactor-anon-") == true,
                      "appUserId should be anonymous when no explicit ID was provided")
    }

    // MARK: - BOOT-08: configure() completes all steps and swallows errors

    /// BOOT-08 (Part A): Proves configure() runs bootstrap steps — local identity,
    /// offerings warm-up, sweepUnfinished, and drainReceiptQueueAndRefreshCustomer().
    func testConfigureCompletesAllBootstrapSteps() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_all_steps",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        // Offerings API is warmed during bootstrap; StoreKit remains async/non-blocking
        XCTAssertEqual(mockClient.getOfferingsCallCount, 1,
                       "Offerings API should be warmed during bootstrap")

        XCTAssertNotNil(appactor.appUserId,
                        "Bootstrap must leave the SDK with a current local app user ID")
    }

    /// BOOT-08 (Part B): Proves configure() does NOT throw and SDK remains in .configured state
    /// even when bootstrap steps (offerings warm-up, drainReceiptQueueAndRefreshCustomer) fail.
    /// This locks the "partial-success" decision: errors are swallowed, SDK stays usable.
    func testConfigureDoesNotThrowWhenBootstrapStepsFail() async {
        mockClient.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        // configure() must NOT throw — it swallows all bootstrap errors per locked decision.
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_all_fail",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        // SDK must be in .configured state even though all steps failed
        XCTAssertEqual(appactor.paymentLifecycle, .configured,
                       "SDK must remain in .configured state even when all bootstrap steps fail")

        // No server snapshot set because customer refresh failed
        XCTAssertTrue(appactor.customerInfo.activeEntitlementKeys.isEmpty,
                      "No user should be set when customer refresh failed")

        XCTAssertNotNil(appactor.appUserId, "Local appUserId should still exist after partial bootstrap failure")
        XCTAssertEqual(mockClient.getOfferingsCallCount, 1,
                       "Offerings API warm-up should still be attempted during bootstrap")
    }

    // MARK: - BOOT-02: foreground notification behavior

    #if canImport(UIKit) && !os(watchOS)
    /// BOOT-02a: When customer cache is fresh (just bootstrapped), foreground does NOT
    /// trigger a customer refresh — only drains pending receipts.
    func testForegroundSkipsRefreshWhenCacheFresh() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_foreground_fresh",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        // Must register lifecycle observers (configureForTesting doesn't call registerLifecycleObservers)
        appactor.registerLifecycleObservers()
        await appactor.runStartupSequence()

        // Record how many customer fetches happened during bootstrap
        let customerCallsAfterBootstrap = mockClient.getCustomerCalls.count

        // Post the foreground notification — cache was just seeded by bootstrap, so it's fresh
        NotificationCenter.default.post(
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        let foreground = try XCTUnwrap(appactor.foregroundTask)
        await foreground.value

        // Customer cache is fresh → no additional getCustomer call
        XCTAssertEqual(
            mockClient.getCustomerCalls.count,
            customerCallsAfterBootstrap,
            "Foreground must NOT refresh customer info when cache is fresh (<5 min)"
        )
    }

    /// BOOT-02b: When customer cache is stale (cleared), foreground triggers a customer refresh.
    func testForegroundRefreshesWhenCacheStale() async throws {
        let etagManager = AppActorETagManager()

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_foreground_stale",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager
        )
        appactor.registerLifecycleObservers()
        await appactor.runStartupSequence()

        let customerCallsAfterBootstrap = mockClient.getCustomerCalls.count

        // Clear customer cache to simulate stale state (isFresh returns false)
        if let userId = storage.currentAppUserId {
            await etagManager.clear(.customer(appUserId: userId))
        }

        // Post the foreground notification — cache is now stale
        NotificationCenter.default.post(
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        let foreground = try XCTUnwrap(appactor.foregroundTask)
        await foreground.value

        // Customer cache is stale → getCustomer should be called
        XCTAssertGreaterThan(
            mockClient.getCustomerCalls.count,
            customerCallsAfterBootstrap,
            "Foreground must refresh customer info when cache is stale (>5 min)"
        )
    }
    #endif

    // MARK: - Dalga 4: Inline Commit, Auto-GET Skip & Foreground Expiry

    func testDrainAllCommitsVerifiedReceiptBeforeReturningAndBootstrapSkipsRedundantGet() async throws {
        let user = "d4_boot_user"
        storage.setAppUserId(user)
        let queueStore = InMemoryPaymentQueueStore()
        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(
                    entitlements: [
                        "premium": AppActorEntitlementDTO(isActive: true, productId: "com.test.monthly")
                    ]
                ),
                requestId: "req_d4_ok",
                signatureVerified: true
            )
        }
        queueStore.upsert(makeQueueItem(appUserId: user, transactionId: "tx_d4_1"))

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_d4_skip",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore
        )

        // Part A: drainAll() commits disk + MainActor synchronously before returning.
        await appactor.wireReceiptCustomerInfoUpdateHandler()
        await appactor.paymentProcessor?.drainAll()
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("premium"),
                      "MainActor customerInfo must already be published when drainAll() returns")
        let cachedAfterDrain = await appactor.customerManager?.cachedInfo(appUserId: user)
        XCTAssertTrue(cachedAfterDrain?.hasActiveEntitlement("premium") == true,
                      "Disk cache must already be seeded when drainAll() returns")

        // Part B: bootstrap with a completely settled verified receipt skips automatic GET.
        queueStore.upsert(makeQueueItem(appUserId: user, transactionId: "tx_d4_2"))
        let beforeBoot = mockClient.getCustomerCalls.count
        await appactor.runStartupSequence()
        XCTAssertEqual(mockClient.getCustomerCalls.count, beforeBoot,
                       "Bootstrap should skip automatic GET when drain settled current user's verified receipt")

        // Part C: foreground skips GET on complete verified receipt, but DOES GET on retry/failure.
        queueStore.upsert(makeQueueItem(appUserId: user, transactionId: "tx_d4_3"))
        await appactor.runForegroundMaintenance(force: true)
        XCTAssertEqual(mockClient.getCustomerCalls.count, beforeBoot,
                       "Foreground should skip automatic GET when drain settled current user's verified receipt")

        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "INTERNAL", message: "temp"),
                retryAfterSeconds: 60,
                requestId: "req_d4_retry"
            )
        }
        queueStore.upsert(makeQueueItem(appUserId: user, transactionId: "tx_d4_retry"))
        await appactor.runForegroundMaintenance(force: true)
        XCTAssertEqual(mockClient.getCustomerCalls.count, beforeBoot + 1,
                       "Foreground must NOT skip GET when a receipt is retrying/failed")

        // Part D: another user's receipt must NOT allow skipping GET.
        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(entitlements: [:]),
                requestId: "req_d4_other",
                signatureVerified: true
            )
        }
        var otherUserItem = makeQueueItem(appUserId: "other_user", transactionId: "tx_d4_other")
        otherUserItem.nextRetryAt = Date().addingTimeInterval(-1)
        queueStore.upsert(otherUserItem)
        let beforeOther = mockClient.getCustomerCalls.count
        await appactor.runForegroundMaintenance(force: true)
        XCTAssertGreaterThan(mockClient.getCustomerCalls.count, beforeOther,
                             "Foreground must NOT skip GET after another user's receipt")
    }

    func testForegroundDetectsBackgroundExpirationNotifiesAndClearsCaches() async throws {
        defer { AppActorClock.reset() }
        let user = "d4_expiry_user"
        storage.setAppUserId(user)
        let now = Date()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_d4_expiry",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        let expiring = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.test.monthly",
                    expirationDate: now.addingTimeInterval(30)
                )
            ],
            appUserId: user
        )
        appactor.customerInfo = expiring
        appactor.paymentRemoteConfigs = AppActorRemoteConfigs(
            items: [AppActorRemoteConfigItem(key: "flag", value: .bool(true), valueType: .boolean)]
        )
        appactor.paymentCachedExperiments = [
            "exp_1": AppActorExperimentAssignment(
                experimentId: "exp_1",
                experimentKey: "exp_1",
                variantId: "v1",
                variantKey: "control",
                payload: .bool(true),
                valueType: .boolean,
                assignedAt: "now",
                exposureMode: "explicit",
                shouldReportExposure: false
            )
        ]

        var callbackActiveKeys: Set<String>?
        appactor.onCustomerInfoChanged = { info in
            callbackActiveKeys = info.activeEntitlementKeys
        }
        defer { appactor.onCustomerInfoChanged = nil }

        AppActorClock.calibrate(serverTimestamp: now.addingTimeInterval(60).timeIntervalSince1970)
        await appactor.runForegroundMaintenance(force: false)

        XCTAssertEqual(callbackActiveKeys, [], "Foreground must notify listeners when active entitlement expired in background")
        XCTAssertNil(appactor.paymentRemoteConfigs)
        XCTAssertTrue(appactor.paymentCachedExperiments.isEmpty)
    }

    func testEqualSnapshotAssignmentWhileBackgroundedDoesNotConsumeExpiryNotification() async throws {
        defer { AppActorClock.reset() }
        let user = "d4_equal_expiry_user"
        storage.setAppUserId(user)
        let now = Date()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_equal_expiry",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        let expiring = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.test.monthly",
                    expirationDate: now.addingTimeInterval(30)
                )
            ],
            appUserId: user
        )
        appactor.customerInfo = expiring

        var callbackActiveKeys: Set<String>?
        appactor.onCustomerInfoChanged = { info in
            callbackActiveKeys = info.activeEntitlementKeys
        }
        defer { appactor.onCustomerInfoChanged = nil }

        AppActorClock.calibrate(serverTimestamp: now.addingTimeInterval(60).timeIntervalSince1970)
        // Re-assigning an equal snapshot while backgrounded must not swallow the expiry notification.
        appactor.customerInfo = expiring
        XCTAssertNil(callbackActiveKeys)

        await appactor.runForegroundMaintenance(force: false)
        XCTAssertEqual(callbackActiveKeys, [])
    }

    // MARK: - Dalga 5: Startup Lifecycle Refresh & Single Receipt Commit

    private struct EmptySubscriptionStatusProvider: AppActorStoreKitSubscriptionStatusProviding {
        func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot] {
            []
        }
    }

    func testStartupRefreshesCustomerWhenLifecycleSyncNeedsRefreshBeforeExperiments() async throws {
        let user = "d5_boot_refresh_user"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("d5-boot-refresh-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            appactor.storeKitSilentSyncFetcher = nil
            appactor.subscriptionStatusSyncCoordinator = nil
        }

        storage.setAppUserId(user)
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_d5_boot_refresh",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager
        )
        let manager = try XCTUnwrap(appactor.customerManager)
        let freshSnapshot = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true, productID: "com.test.monthly")],
            snapshotDate: Date(),
            appUserId: user,
            verification: .verified
        )
        await manager.seedCache(info: freshSnapshot, eTag: "etag_fresh", appUserId: user, verified: true)
        appactor.customerInfo = freshSnapshot
        appactor.subscriptionStatusSyncCoordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: EmptySubscriptionStatusProvider(),
            minimumSyncInterval: 0
        )

        // Part A: needsCustomerRefresh == false -> 0 extra customer GETs.
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher()
        await appactor.runStartupSequence()
        XCTAssertEqual(mockClient.getCustomerCalls.count, 0,
                       "Fresh cache with needsCustomerRefresh=false must execute 0 extra GETs")

        // Part B: needsCustomerRefresh == true (failed postRestore on revoked tx) -> GET runs before experiments.
        final class CallOrder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ value: String) { lock.withLock { values.append(value) } }
            func snapshot() -> [String] { lock.withLock { values } }
        }
        let order = CallOrder()
        await manager.seedCache(info: freshSnapshot, eTag: "etag_fresh", appUserId: user, verified: true)
        appactor.paymentContext.preparedSessionGeneration = nil
        appactor.paymentContext.sessionGeneration &+= 1
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: {
                [
                    AppActorSilentSyncTransaction(
                        transactionId: "tx_d5_revoked",
                        originalTransactionId: "orig_d5_revoked",
                        productId: "com.test.monthly",
                        bundleId: "com.test",
                        environment: "sandbox",
                        storefront: "USA",
                        jwsRepresentation: "jws_d5_revoked"
                    )
                ]
            }
        )
        mockClient.postRestoreHandler = { _ in
            order.append("postRestore")
            throw AppActorError.networkError(URLError(.timedOut))
        }
        mockClient.getCustomerHandler = { appUserId, _ in
            order.append("getCustomer")
            return .fresh(
                AppActorCustomerInfo(entitlements: [:], snapshotDate: Date().addingTimeInterval(2), appUserId: appUserId),
                eTag: "etag_after_revocation",
                requestId: "req_d5_after_rev",
                signatureVerified: true
            )
        }
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            order.append("evaluateExperiments")
            return .success(AppActorExperimentsEvaluateResponseDTO(assignments: [:]), requestId: "req_exp", signatureVerified: true)
        }

        await appactor.runStartupSequence()
        XCTAssertEqual(mockClient.getCustomerCalls.count, 1)
        let recorded = order.snapshot()
        let restoreIdx = try XCTUnwrap(recorded.firstIndex(of: "postRestore"))
        let getIdx = try XCTUnwrap(recorded.firstIndex(of: "getCustomer"))
        let expIdx = try XCTUnwrap(recorded.firstIndex(of: "evaluateExperiments"))
        XCTAssertLessThan(restoreIdx, getIdx)
        XCTAssertLessThan(getIdx, expIdx,
                          "Follow-up customer GET must finish before refreshExperimentsForBootstrap()")
    }

    func testReceiptCommitIsSingleWriteAndSingleGenerationBumpWhenWiredAndUnwired() async throws {
        let user = "d5_single_commit_user"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("d5-single-commit-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            appactor.onCustomerInfoChanged = nil
        }

        storage.setAppUserId(user)
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let wiredQueue = InMemoryPaymentQueueStore()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_d5_single_commit",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            paymentQueueStore: wiredQueue
        )
        let manager = try XCTUnwrap(appactor.customerManager)
        var changedEvents = 0
        appactor.onCustomerInfoChanged = { _ in changedEvents += 1 }

        // Part A: Wired processor commits inline exactly once (generation +1, disk epoch +1, listener +1).
        await appactor.wireReceiptCustomerInfoUpdateHandler()
        let isWired = await appactor.paymentProcessor?.hasCustomerInfoUpdateHandler
        XCTAssertEqual(isWired, true)

        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(
                    entitlements: ["premium": AppActorEntitlementDTO(isActive: true, productId: "com.test.monthly")]
                ),
                requestId: "req_d5_wired",
                signatureVerified: true
            )
        }
        let genBeforeWired = appactor.paymentContext.customerMutationGeneration
        let diskBeforeWired = await manager.mutationGeneration(for: user)
        wiredQueue.upsert(makeQueueItem(appUserId: user, transactionId: "tx_d5_wired"))
        await appactor.paymentProcessor?.drainAll()

        XCTAssertEqual(appactor.paymentContext.customerMutationGeneration, genBeforeWired + 1)
        let diskAfterWired = await manager.mutationGeneration(for: user)
        XCTAssertEqual(diskAfterWired, diskBeforeWired + 1)
        XCTAssertEqual(changedEvents, 1)
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("premium"))

        // Part B: Unwired processor skips inline commit; fallback commitReceiptCustomerInfo runs once.
        let unwiredQueue = InMemoryPaymentQueueStore()
        let unwiredProcessor = AppActorPaymentProcessor(store: unwiredQueue, client: mockClient)
        appactor.paymentProcessor = unwiredProcessor
        let isUnwired = await unwiredProcessor.hasCustomerInfoUpdateHandler
        XCTAssertFalse(isUnwired)

        unwiredQueue.upsert(makeQueueItem(appUserId: user, transactionId: "tx_d5_unwired"))
        let genBeforeUnwired = appactor.paymentContext.customerMutationGeneration
        let diskBeforeUnwired = await manager.mutationGeneration(for: user)
        await unwiredProcessor.drainAll()
        XCTAssertEqual(appactor.paymentContext.customerMutationGeneration, genBeforeUnwired)
        let diskAfterUnwiredDrain = await manager.mutationGeneration(for: user)
        XCTAssertEqual(diskAfterUnwiredDrain, diskBeforeUnwired)

        let unwiredInfo = AppActorCustomerInfo(
            entitlements: ["vip": AppActorEntitlementInfo(id: "vip", isActive: true, productID: "com.test.vip")],
            snapshotDate: Date().addingTimeInterval(5),
            appUserId: user,
            verification: .verified
        )
        await appactor.commitReceiptCustomerInfo(unwiredInfo, appUserId: user, session: appactor.sessionGeneration)
        XCTAssertEqual(appactor.paymentContext.customerMutationGeneration, genBeforeUnwired + 1)
        let diskAfterFallback = await manager.mutationGeneration(for: user)
        XCTAssertEqual(diskAfterFallback, diskBeforeUnwired + 1)
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("vip"))
    }

    func testBootstrapFollowUpGETDoesNotReverseUnsettledVerifiedAppleRevocationUntilSettled() async throws {
        let user = "d5_rev_persist_user"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("d5-rev-persist-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            appactor.storeKitSilentSyncFetcher = nil
            appactor.subscriptionStatusSyncCoordinator = nil
        }

        storage.setAppUserId(user)
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_d5_rev_persist",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        let queueStore = InMemoryPaymentQueueStore()
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            paymentQueueStore: queueStore
        )
        let manager = try XCTUnwrap(appactor.customerManager)
        let now = Date()
        let serverPremium = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(id: "pro", isActive: true, productID: "com.test.monthly", store: .appStore)
            ],
            snapshotDate: now,
            appUserId: user,
            requestDate: now,
            verification: .verified
        )
        await manager.seedCache(info: serverPremium, eTag: "etag_prem", appUserId: user, verified: true)
        appactor.customerInfo = serverPremium
        appactor.subscriptionStatusSyncCoordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: EmptySubscriptionStatusProvider(),
            minimumSyncInterval: 0
        )
        let revokedTx = AppActorSilentSyncTransaction(
            transactionId: "tx_d5_rev_persist",
            originalTransactionId: "orig_d5_rev_persist",
            productId: "com.test.monthly",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_d5_rev_persist"
        )
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(
            revokedTransactionsHandler: { [revokedTx] }
        )

        // Step 1: postRestore fails transiently while follow-up GET returns 304 (unchanged Premium).
        mockClient.postRestoreHandler = { _ in
            throw AppActorError.networkError(URLError(.timedOut))
        }
        mockClient.getCustomerHandler = { _, _ in
            .notModified(eTag: nil, requestId: "req_304_prem")
        }
        await appactor.runStartupSequence()
        XCTAssertFalse(appactor.customerInfo.hasActiveEntitlement("pro"), "304 unchanged Premium must not reverse local verified revocation")
        XCTAssertFalse(appactor.paymentContext.unresolvedVerifiedAppleRevocations[user]?.isEmpty ?? true)

        // Step 2: unchanged 200 Premium also must not reverse local verified revocation.
        mockClient.getCustomerHandler = { _, _ in
            .fresh(serverPremium, eTag: "etag_prem_2", requestId: "req_200_prem", signatureVerified: true)
        }
        let after200 = try await appactor.getCustomerInfo()
        XCTAssertFalse(after200.hasActiveEntitlement("pro"))

        // Step 3: later sync settles the revocation -> pruned and normal server response resumes.
        mockClient.postRestoreHandler = { _ in
            AppActorRestoreResult(
                customerInfo: serverPremium,
                restoredCount: 0,
                transferred: false,
                recordedTransactionIds: ["tx_d5_rev_persist"],
                conflictTransactionIds: [],
                requestId: "req_sync_settled",
                customerETag: "etag_after_sync",
                signatureVerified: true
            )
        }
        _ = await appactor.syncSubscriptionStatusesOnLifecycle(force: true)
        XCTAssertNil(appactor.paymentContext.unresolvedVerifiedAppleRevocations[user])
        let afterSettled = try await appactor.getCustomerInfo()
        XCTAssertTrue(afterSettled.hasActiveEntitlement("pro"), "Once revocation is settled, normal server state resumes")
    }
}
