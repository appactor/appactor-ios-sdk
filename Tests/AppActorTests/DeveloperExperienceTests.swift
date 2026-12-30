import XCTest
@testable import AppActor

@MainActor
final class DeveloperExperienceTests: XCTestCase {

    private var appactor: AppActor!
    private var mockClient: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!
    private var cacheDir: URL!
    private var etagManager: AppActorETagManager!

    override func setUp() async throws {
        try await super.setUp()
        appactor = AppActor.shared
        mockClient = MockPaymentClient()
        storage = InMemoryPaymentStorage()
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeveloperExperienceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_dx",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager
        )
    }

    override func tearDown() async throws {
        await appactor.reset()
        if let cacheDir {
            try? FileManager.default.removeItem(at: cacheDir)
        }
        try await super.tearDown()
    }

    // MARK: - Item 9: Apple 3.1.2 Package Subscription Period, Offers & Transient StoreProduct

    func testPackageExposes312PeriodAndOffersThroughBuildOfferingsAndCodable() throws {
        let period = AppActorSubscriptionPeriod(value: 1, unit: .year)
        let intro = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        let promo = AppActorSubscriptionOffer(
            id: "promo_winback_50",
            type: .promotional,
            paymentMode: .payUpFront,
            price: Decimal(string: "19.99")!,
            localizedPriceString: "$19.99",
            period: AppActorSubscriptionPeriod(value: 6, unit: .month),
            periodCount: 1
        )

        let productDTO = AppActorProductRefDTO(
            id: nil,
            storeProductId: "com.app.pro.annual",
            productType: "auto_renewable",
            displayName: "Pro Annual"
        )
        let packageDTO = AppActorPackageDTO(
            id: "pkg_annual_uuid",
            packageType: "annual",
            displayName: "Annual Plan",
            position: 0,
            isActive: true,
            metadata: nil,
            products: [productDTO]
        )
        let offeringDTO = AppActorOfferingDTO(
            id: "off_uuid_main",
            lookupKey: "main_paywall",
            displayName: "Main Paywall",
            isCurrent: true,
            metadata: nil,
            packages: [packageDTO]
        )
        let dto = AppActorOfferingsResponseDTO(currentOffering: offeringDTO, offerings: [offeringDTO])

        let enriched = AppActorOfferingsManager.EnrichedProductInfo(
            displayPrice: "$39.99",
            price: Decimal(string: "39.99")!,
            currencyCode: "USD",
            displayName: "Pro Annual",
            description: "Full annual access",
            subscriptionGroupId: "grp_pro",
            subscriptionPeriod: period,
            introductoryOffer: intro,
            isEligibleForIntroOffer: true,
            promotionalOffers: [promo],
            storeProduct: nil
        )

        let offerings = AppActorOfferingsManager.buildOfferings(
            from: dto,
            products: ["com.app.pro.annual": enriched]
        )

        let package = try XCTUnwrap(offerings.current?.annual)
        XCTAssertEqual(package.subscriptionGroupId, "grp_pro")
        XCTAssertEqual(package.subscriptionPeriod, period)
        XCTAssertEqual(package.introductoryOffer, intro)
        XCTAssertTrue(package.isEligibleForIntroOffer)
        XCTAssertEqual(package.promotionalOffers, [promo])
        XCTAssertNil(package.storeProduct)

        let data = try JSONEncoder().encode(package)
        let decoded = try JSONDecoder().decode(AppActorPackage.self, from: data)
        XCTAssertEqual(decoded.subscriptionPeriod, period)
        XCTAssertEqual(decoded.introductoryOffer, intro)
        XCTAssertTrue(decoded.isEligibleForIntroOffer)
        XCTAssertEqual(decoded.promotionalOffers, [promo])
        XCTAssertNil(decoded.storeProduct)

        let rawJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertFalse(rawJSON.keys.contains("storeProduct"))
    }

    // MARK: - Item 11: offerings.all Keyed by offeringKey

    func testOfferingsAllIsKeyedByOfferingKeyNotServerUUID() {
        let pkgA = AppActorPackageDTO(
            id: "pkg_a", packageType: "monthly", displayName: "Monthly", position: 0, isActive: true,
            metadata: nil, products: [AppActorProductRefDTO(id: nil, storeProductId: "com.app.monthly", productType: "auto_renewable", displayName: nil)]
        )
        let pkgB = AppActorPackageDTO(
            id: "pkg_b", packageType: "annual", displayName: "Annual", position: 0, isActive: true,
            metadata: nil, products: [AppActorProductRefDTO(id: nil, storeProductId: "com.app.annual", productType: "auto_renewable", displayName: nil)]
        )
        let offA = AppActorOfferingDTO(id: "uuid_default_111", lookupKey: "default", displayName: "Default", isCurrent: true, metadata: nil, packages: [pkgA])
        let offB = AppActorOfferingDTO(id: "uuid_onboarding_222", lookupKey: "onboarding", displayName: "Onboarding", isCurrent: false, metadata: nil, packages: [pkgB])
        let dto = AppActorOfferingsResponseDTO(currentOffering: offA, offerings: [offA, offB])

        let skInfo = AppActorOfferingsManager.EnrichedProductInfo(
            displayPrice: "$9.99", price: 9.99, currencyCode: "USD", displayName: "Sub", description: "Desc"
        )
        let offerings = AppActorOfferingsManager.buildOfferings(
            from: dto,
            products: ["com.app.monthly": skInfo, "com.app.annual": skInfo]
        )

        XCTAssertNotNil(offerings.all["default"])
        XCTAssertNotNil(offerings.all["onboarding"])
        XCTAssertNil(offerings.all["uuid_default_111"])
        XCTAssertNil(offerings.all["uuid_onboarding_222"])
        XCTAssertEqual(offerings["onboarding"]?.id, "uuid_onboarding_222")
        XCTAssertEqual(offerings.all["onboarding"]?.id, "uuid_onboarding_222")
        XCTAssertEqual(offerings.offering(id: "uuid_onboarding_222")?.offeringKey, "onboarding")
    }

    // MARK: - Item 10: Non-Blocking configure() & Consistent Invalid Config Error

    func testConfigureReturnsImmediatelyWhenNetworkIsStalledAndSecondConfigureDoesNotBlock() async throws {
        await appactor.reset()

        let stalledClient = MockPaymentClient()
        let fetchStarted = expectation(description: "background customer fetch started")
        fetchStarted.assertForOverFulfill = false
        stalledClient.getCustomerHandler = { appUserId, _ in
            fetchStarted.fulfill()
            try await Task.sleep(nanoseconds: 20_000_000_000)
            return .fresh(AppActorCustomerInfo(appUserId: appUserId), eTag: nil, requestId: nil, signatureVerified: false)
        }
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_nonblocking",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )

        let start = Date()
        try await appactor.configureAndStart(config, testClient: stalledClient)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 1.0, "configure() must return immediately without awaiting stalled network fetches")
        XCTAssertEqual(appactor.paymentLifecycle, .configured)
        XCTAssertNotNil(appactor.appUserId)

        await fulfillment(of: [fetchStarted], timeout: 2.0)

        let secondStart = Date()
        try await appactor.configureAndStart(config, testClient: stalledClient)
        let secondElapsed = Date().timeIntervalSince(secondStart)
        XCTAssertLessThan(secondElapsed, 0.5, "Duplicate configure() must immediately hit .configured guard without awaiting background startup")

        await appactor.reset()
    }

    func testCachedOfferingsCanBeReadOffMainActor() async {
        let original = appactor.paymentOfferings
        defer { appactor.paymentOfferings = original }
        appactor.paymentOfferings = AppActorOfferings(current: nil, all: [:])
        let cached = await Task.detached { AppActor.shared.cachedOfferings }.value
        XCTAssertNotNil(cached)
        appactor.paymentOfferings = nil
        let cleared = await Task.detached { AppActor.shared.cachedOfferings }.value
        XCTAssertNil(cleared)
    }

    func testInvalidConfigurationThrowsBeforeStartingBootstrap() async throws {
        await appactor.reset()
        do {
            try await AppActor.configure(apiKey: "   ")
            XCTFail("Blank keys must be rejected")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
            XCTAssertNotNil(error.errorDescription)
        }
        XCTAssertEqual(appactor.paymentLifecycle, .idle)
        XCTAssertNil(appactor.paymentContext.startupTask)
    }

    func testSyncConfigureSetsIdentityImmediatelyAndRejectsInvalidKeyCleanly() async {
        await appactor.reset()
        let savedAvailable = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = savedAvailable }
        AppActorProtectedData.isAvailable = { true }

        func configureSynchronously(apiKey: String, appUserId: String? = nil) {
            AppActor.configure(apiKey: apiKey, appUserId: appUserId)
        }

        configureSynchronously(apiKey: "   ")
        XCTAssertFalse(appactor.isConfigured)
        XCTAssertEqual(appactor.paymentLifecycle, .idle)
        XCTAssertNil(appactor.paymentContext.startupTask)

        configureSynchronously(apiKey: "pk_sync_dx_test", appUserId: "usr_sync_dx_1")
        XCTAssertTrue(appactor.isConfigured)
        XCTAssertEqual(appactor.appUserId, "usr_sync_dx_1")
        XCTAssertFalse(appactor.isAnonymous)
        XCTAssertNotNil(appactor.paymentContext.startupTask)

        await appactor.reset()
        XCTAssertFalse(appactor.isConfigured)
    }

    func testCustomerInfoStreamEmitsInitialAndSubsequentUpdatesToMultipleSubscribers() async {
        let initial = AppActorCustomerInfo(appUserId: "usr_stream_1")
        appactor.customerInfo = initial

        var firstIterator = appactor.customerInfoStream.makeAsyncIterator()
        var secondIterator = appactor.customerInfoStream.makeAsyncIterator()

        let firstInitial = await firstIterator.next()
        let secondInitial = await secondIterator.next()
        XCTAssertEqual(firstInitial, initial)
        XCTAssertEqual(secondInitial, initial)

        let updated = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
            appUserId: "usr_stream_1"
        )
        appactor.customerInfo = updated

        let firstUpdated = await firstIterator.next()
        let secondUpdated = await secondIterator.next()
        XCTAssertEqual(firstUpdated, updated)
        XCTAssertEqual(secondUpdated, updated)
    }

    func testSubscriptionStatusMapsPausedAndOnHoldAsNonEntitled() {
        XCTAssertEqual(AppActorSubscriptionStatus(serverStatus: "paused"), .paused)
        XCTAssertEqual(AppActorSubscriptionStatus(serverStatus: "on_hold"), .onHold)
        XCTAssertEqual(AppActorSubscriptionStatus(serverStatus: "onHold"), .onHold)
        XCTAssertFalse(AppActorSubscriptionStatus.paused.isEntitled)
        XCTAssertFalse(AppActorSubscriptionStatus.onHold.isEntitled)
    }

    func testNotifyIfEntitlementsExpiredInBackgroundYieldsOnCustomerInfoStream() async {
        let expired = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    expirationDate: Date().addingTimeInterval(-60)
                )
            ],
            appUserId: "usr_bg_expiry"
        )
        appactor.customerInfo = expired
        var iterator = appactor.customerInfoStream.makeAsyncIterator()
        _ = await iterator.next() // Consume initial value.

        appactor.paymentContext.lastObservedActiveEntitlementKeys = ["pro"]
        var callbackCount = 0
        appactor.onCustomerInfoChanged = { _ in callbackCount += 1 }

        await appactor.notifyIfEntitlementsExpiredInBackground()

        let emitted = await iterator.next()
        XCTAssertEqual(emitted?.appUserId, "usr_bg_expiry")
        XCTAssertTrue(emitted?.activeEntitlementKeys.isEmpty == true)
        XCTAssertEqual(callbackCount, 1)
    }

    func testMakePaymentProcessorWiresHandlersImmediatelyAndSyncSaltPurgeCleansOnlyUnverified() async throws {
        let processor = try XCTUnwrap(appactor.paymentProcessor)
        let isWired = await processor.hasCustomerInfoUpdateHandler
        XCTAssertTrue(isWired, "Receipt handlers must be wired immediately during configure/init")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncSaltPurge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppActorCacheDiskStore(directory: dir)
        let etag = AppActorETagManager(diskStore: store, responseVerificationEnabled: true)
        await etag.storeFresh(["v": "signed"], for: .customer(appUserId: "u1"), eTag: nil, verified: true)
        await etag.storeFresh(["v": "unsigned"], for: .offerings, eTag: nil, verified: false)
        await etag.storeFresh(["v": "signed"], for: .remoteConfigs(appUserId: nil), eTag: nil, verified: true)
        await etag.storeFresh(["v": "unsigned"], for: .remoteConfigs(appUserId: "u1"), eTag: nil, verified: false)

        AppActorCacheDiskStore.clearUnverifiedSaltRouteEntriesSync(directory: dir)

        let customer = await etag.cached([String: String].self, for: .customer(appUserId: "u1"))
        let offerings = await etag.cached([String: String].self, for: .offerings)
        let signedRC = await etag.cached([String: String].self, for: .remoteConfigs(appUserId: nil))
        let unsignedRC = await etag.cached([String: String].self, for: .remoteConfigs(appUserId: "u1"))
        XCTAssertEqual(customer?.value["v"], "signed")
        XCTAssertEqual(signedRC?.value["v"], "signed")
        XCTAssertNil(offerings)
        XCTAssertNil(unsignedRC)
    }
}
