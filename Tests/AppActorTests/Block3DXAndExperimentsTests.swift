import XCTest
@testable import AppActor

@MainActor
final class Block3DXAndExperimentsTests: XCTestCase {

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
            .appendingPathComponent("Block3DXTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let crypto = AppActorCacheCryptoEngine(keychain: ExperimentTestKeychain())
        etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir, crypto: crypto))

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_block3",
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

        // Codable round-trip preserves 3.1.2 metadata while keeping storeProduct transient.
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

        // Ensure background bootstrap actually started cleanly
        await fulfillment(of: [fetchStarted], timeout: 2.0)

        // Calling configureAndStart while healthy background startup is still in flight must NOT block.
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

    // MARK: - Item 12: Batch Evaluate, 5m TTL Cache, Deduped Exposures, Holdouts & Offering Override

    func testExperimentCacheHitMissAndDedupedExplicitExposure() async throws {
        storage.setAppUserId("user_exp_1")
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "onboarding_v2": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "11111111-1111-1111-1111-111111111111", key: "onboarding_v2", exposureMode: "explicit", shouldReportExposure: true),
                        variant: .init(id: "22222222-2222-2222-2222-222222222222", key: "variant_b", valueType: "json", payload: .dictionary(["headline": .string("Try Pro")]), target: nil, isHoldout: false),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    ),
                    "holdout_test": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "33333333-3333-3333-3333-333333333333", key: "holdout_test", exposureMode: "explicit", shouldReportExposure: false),
                        variant: .init(id: "44444444-4444-4444-4444-444444444444", key: "holdout", valueType: "boolean", payload: .bool(false), target: nil, isHoldout: true),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    ),
                    "not_enrolled": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: false,
                        reason: "not_targeted",
                        experiment: nil,
                        variant: nil,
                        assignedAt: nil
                    )
                ]),
                requestId: "req_eval_batch",
                signatureVerified: true
            )
        }

        // First read (cache miss): evaluates batch once and emits automatic explicit exposure
        let firstExp = try await appactor.experiment("onboarding_v2")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)
        XCTAssertTrue(firstExp.isEnrolled)
        XCTAssertEqual(firstExp.variantKey, "variant_b")
        XCTAssertEqual(firstExp["headline"]?.stringValue, "Try Pro")

        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 1)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.first?.appUserId, "user_exp_1")
        XCTAssertEqual(mockClient.postExperimentExposureCalls.first?.request.experimentId, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(mockClient.postExperimentExposureCalls.first?.request.variantId, "22222222-2222-2222-2222-222222222222")

        // Subsequent experiment() & getExperimentAssignment() hits 5m batch cache and deduplicates exposure
        let cachedExp = try await appactor.experiment("onboarding_v2")
        let rawAssignment = try await appactor.getExperimentAssignment(experimentKey: "onboarding_v2")
        XCTAssertEqual(cachedExp.variantKey, "variant_b")
        XCTAssertEqual(rawAssignment?.variantKey, "variant_b")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1, "Subsequent reads within 5m TTL reuse batch cache")
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 1, "Duplicate reads for same assignment must be deduplicated")

        // Holdout never emits exposures on read
        let holdout = try await appactor.experiment("holdout_test")
        XCTAssertTrue(holdout.isEnrolled)
        XCTAssertTrue(holdout.isHoldout)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 1, "Holdouts must never report exposures")

        // Non-enrolled experiment
        let missing = try await appactor.experiment("not_enrolled")
        XCTAssertFalse(missing.isEnrolled)
        XCTAssertNil(missing.variantKey)
        XCTAssertTrue(missing.boolValue(default: true))
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1, "Non-enrolled reads within 5m TTL reuse batch cache")
    }

    private func stubExplicitAssignment(revision: String? = nil) {
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(.init(assignments: [
                "key": .init(inExperiment: true, reason: nil,
                             experiment: .init(id: "e", key: "key", exposureMode: "explicit", shouldReportExposure: true),
                             variant: .init(id: "v", key: "v", valueType: "string", payload: .string("v")),
                             assignedAt: "today", exposureToken: "proof")
            ], hasActiveExperiments: true, revision: revision), requestId: nil, signatureVerified: true)
        }
    }

    func testEvaluationAdvancesPersistedCatalogUntilNextObservation() async throws {
        let user = try XCTUnwrap(appactor.paymentStorage?.currentAppUserId)
        let version = AppActorAutoDeviceInfo.appVersion
        let country = Locale.current.region?.identifier
        let initial = try XCTUnwrap(appactor.experimentManager)
        await initial.observeCatalog(.init(hasActive: true, revision: "rev-a"))
        stubExplicitAssignment(revision: "rev-a")
        try await initial.evaluateAll(appUserId: "other", appVersion: version, country: country)

        // Omit the last-context storage guard so only the catalog can reject the older batch.
        let manager = AppActorExperimentManager(client: mockClient, etagManager: etagManager)
        appactor.experimentManager = manager
        stubExplicitAssignment(revision: "rev-b")
        try await appactor.refreshExperimentsForBootstrap()
        let memory = await manager.loadCachedBatch(appUserId: user, appVersion: version, country: country)
        XCTAssertEqual(memory?["key"]?.exposureToken, "proof")
        let cached = await manager.cached(experimentKey: "key")
        XCTAssertNotNil(cached)
        let old = await manager.loadCachedBatch(appUserId: "other", appVersion: version, country: country)
        XCTAssertNil(old)

        let cold = AppActorExperimentManager(client: mockClient, etagManager: etagManager)
        appactor.experimentManager = cold
        let seeded = await cold.seedFromDiskCache(appUserId: user, appVersion: version, country: country)
        XCTAssertNotNil(seeded?["key"])
        let reported = try await appactor.trackExposure(experimentKey: "key")
        XCTAssertTrue(reported)
        await cold.observeCatalog(.init(hasActive: true, revision: "rev-b"))
        try await appactor.refreshExperimentsForBootstrap()
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 2)
        await cold.observeCatalog(.init(hasActive: true, revision: "rev-c"))
        let invalidated = await cold.loadCachedBatch(appUserId: user, appVersion: version, country: country)
        XCTAssertNil(invalidated)
    }

    func testExposureDeliveryFailureCleanupAndCancellation() async throws {
        stubExplicitAssignment()
        try await appactor.refreshExperimentsForBootstrap()
        let assignment = try XCTUnwrap(appactor.paymentCachedExperiments["key"])
        let manager = try XCTUnwrap(appactor.experimentManager)
        let user = try XCTUnwrap(appactor.paymentStorage?.currentAppUserId)
        let pending = AppActorPaymentStorageKey.pendingExperimentExposures
        mockClient.postExperimentExposureHandler = { _, _ in throw URLError(.notConnectedToInternet) }
        let offline = try await appactor.trackExposure(experimentKey: "key")
        XCTAssertFalse(offline)
        XCTAssertNotNil(appactor.paymentStorage?.string(forKey: pending))
        mockClient.postExperimentExposureHandler = { _, _ in
            throw AppActorError.serverError(httpStatus: 400, code: nil, message: nil, details: nil, requestId: nil)
        }
        let rejected = try await appactor.trackExposure(assignment: assignment)
        XCTAssertFalse(rejected)
        await manager.drainExposures(appUserId: user)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 2)
        XCTAssertNil(appactor.paymentStorage?.string(forKey: pending))

        mockClient.postExperimentExposureHandler = { _, _ in throw CancellationError() }
        do {
            try await appactor.trackExposure(experimentKey: "key")
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        mockClient.postExperimentExposureHandler = { [weak manager] _, _ in
            await manager?.clearPendingExposures()
            throw URLError(.timedOut)
        }
        let cleared = try await appactor.trackExposure(assignment: assignment)
        XCTAssertFalse(cleared)
        XCTAssertNil(appactor.paymentStorage?.string(forKey: pending))
        await appactor.reset()
        do {
            try await appactor.trackExposure(experimentKey: "key")
            XCTFail("Expected unconfigured SDK")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notConfigured)
        }
    }

    func testTrackExposureUsesCachedAssignmentsAndSharesDeduplication() async throws {
        do {
            try await appactor.trackExposure(experimentKey: "  ")
            XCTFail("Expected blank key validation")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
        }
        let missing = try await appactor.trackExposure(experimentKey: "key")
        XCTAssertFalse(missing)
        XCTAssertTrue(mockClient.evaluateExperimentsCalls.isEmpty)

        stubExplicitAssignment()
        try await appactor.refreshExperimentsForBootstrap()
        let cached = try XCTUnwrap(appactor.paymentCachedExperiments["key"])
        appactor.experimentManager = AppActorExperimentManager(client: mockClient, etagManager: etagManager)
        let reported = try await appactor.trackExposure(experimentKey: "key")
        XCTAssertTrue(reported)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.first?.request.exposureToken, "proof")
        let duplicate = try await appactor.trackExposure(assignment: cached)
        XCTAssertFalse(duplicate)
        let direct = try await appactor.trackExposure(assignment: .init(
            experimentId: "second", experimentKey: "second", variantId: "v", variantKey: "v",
            payload: .bool(true), valueType: .boolean, assignedAt: "today",
            exposureMode: "explicit", shouldReportExposure: true))
        XCTAssertTrue(direct)
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 2)
    }

    func testExperimentFiveMinuteTTLCacheHitVsMissAndOfflineDiskFallback() async throws {
        final class ClockBox: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_750_000_000)
        }
        let clockBox = ClockBox()
        appactor.experimentManager = AppActorExperimentManager(
            client: mockClient,
            etagManager: etagManager,
            storage: storage,
            dateProvider: { clockBox.now }
        )
        storage.setAppUserId("user_ttl_exp")

        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "exp_ttl": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_1", key: "exp_ttl", exposureMode: "explicit", shouldReportExposure: true),
                        variant: .init(id: "var_a", key: "variant_a", valueType: "string", payload: .string("a")),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ], revision: "evaluate-only"),
                requestId: "req_ttl_1",
                signatureVerified: true
            )
        }

        // Initial miss evaluates network and reports exposure
        let first = try await appactor.experiment("exp_ttl")
        XCTAssertEqual(first.variantKey, "variant_a")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 1)

        // Within 5m TTL -> cache hit, no network evaluate, no duplicate exposure
        clockBox.now = clockBox.now.addingTimeInterval(4 * 60)
        let cached = try await appactor.experiment("exp_ttl")
        XCTAssertEqual(cached.variantKey, "variant_a")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 1)

        // Past 5m TTL -> cache miss re-evaluates fresh variant
        clockBox.now = clockBox.now.addingTimeInterval(2 * 60)
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "exp_ttl": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_1", key: "exp_ttl", exposureMode: "explicit", shouldReportExposure: true),
                        variant: .init(id: "var_b", key: "variant_b", valueType: "string", payload: .string("b")),
                        assignedAt: "2026-12-01T00:06:00.000Z"
                    )
                ]),
                requestId: "req_ttl_2",
                signatureVerified: true
            )
        }
        let refreshed = try await appactor.experiment("exp_ttl")
        XCTAssertEqual(refreshed.variantKey, "variant_b")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 2)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 2, "New enrollment variant reports its exposure once")

        // Past 5m TTL while offline -> encrypted disk fallback preserves latest cached assignment
        clockBox.now = clockBox.now.addingTimeInterval(6 * 60)
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        let offlineFallback = try await appactor.experiment("exp_ttl")
        XCTAssertEqual(offlineFallback.variantKey, "variant_b")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 3)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 2, "Offline disk fallback keeps exposure deduplicated")

        clockBox.now = clockBox.now.addingTimeInterval(7 * 86400 - 6 * 60)
        let boundary = try await appactor.experiment("exp_ttl")
        XCTAssertEqual(boundary.variantKey, "variant_b")
        clockBox.now = clockBox.now.addingTimeInterval(1)
        do {
            _ = try await appactor.experiment("exp_ttl")
            XCTFail("Expired disk cache must not mask the network failure")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        }
        let expired = await appactor.resolveAssignmentsForOfferingOverride()
        XCTAssertTrue(expired.isEmpty)
    }

    func testOfferingsAppliesExperimentOfferingOverride() async throws {
        let pkgMonthly = AppActorPackageDTO(
            id: "pkg_m", packageType: "monthly", displayName: "Monthly", position: 0, isActive: true,
            metadata: nil, products: [AppActorProductRefDTO(id: nil, storeProductId: "com.app.monthly", productType: "auto_renewable", displayName: nil)]
        )
        let defaultOffDTO = AppActorOfferingDTO(id: "uuid_off_default", lookupKey: "default", displayName: "Default", isCurrent: true, metadata: nil, packages: [pkgMonthly])
        let expOffDTO = AppActorOfferingDTO(id: "uuid_off_exp", lookupKey: "variant_paywall", displayName: "Variant Paywall", isCurrent: false, metadata: nil, packages: [pkgMonthly])
        let offeringsDTO = AppActorOfferingsResponseDTO(currentOffering: defaultOffDTO, offerings: [defaultOffDTO, expOffDTO])
        let skInfo = AppActorOfferingsManager.EnrichedProductInfo(
            displayPrice: "$9.99", price: 9.99, currencyCode: "USD", displayName: "Monthly", description: "Desc"
        )
        let prebuiltOfferings = AppActorOfferingsManager.buildOfferings(from: offeringsDTO, products: ["com.app.monthly": skInfo])

        storage.setAppUserId("user_offering_exp")
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "paywall_exp": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_paywall", key: "paywall_exp", exposureMode: "explicit", shouldReportExposure: true),
                        variant: .init(
                            id: "var_paywall_b",
                            key: "variant_b",
                            valueType: "string",
                            payload: .string("variant_paywall"),
                            target: .init(type: "offering", offeringId: "uuid_off_exp"),
                            isHoldout: false
                        ),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_eval_off",
                signatureVerified: true
            )
        }

        await appactor.offeringsManager?.seedCachedOfferingsForTesting(prebuiltOfferings)
        appactor.paymentContext.baseOfferings = prebuiltOfferings
        appactor.paymentOfferings = prebuiltOfferings

        try await appactor.refreshExperimentsForBootstrap()
        try await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertEqual(appactor.cachedOfferings?.current?.id, "uuid_off_exp")
        XCTAssertEqual(appactor.cachedOfferings?.current?.isCurrent, true)
        XCTAssertEqual(appactor.cachedOfferings?.all.count, 2)
        XCTAssertEqual(appactor.cachedOfferings?.all["default"]?.isCurrent, false)
        XCTAssertEqual(appactor.cachedOfferings?.all["variant_paywall"]?.isCurrent, true)
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 0, "refreshExperimentsForBootstrap() must NOT emit exposures on background/bootstrap prefetch")

        // Explicit user-facing offerings() call applies override AND logs exposure once
        let reported = expectation(description: "explicit offering exposure")
        mockClient.postExperimentExposureHandler = { _, _ in
            reported.fulfill()
            return true
        }
        let presented = try await appactor.offerings()
        await fulfillment(of: [reported], timeout: 3)
        XCTAssertEqual(presented.current?.id, "uuid_off_exp")
        XCTAssertEqual(mockClient.postExperimentExposureCalls.count, 1, "offerings() must report exposure once for explicit offering override")
    }

    func testHoldoutSuppressesEarlierOfferingOverrideAndPreservesOfflineEntitlements() async throws {
        let base = AppActorOffering(id: "off", displayName: "Default", isCurrent: true,
                                    lookupKey: "default", metadata: nil, packages: [])
        let offerings = AppActorOfferings(current: base, all: ["default": base],
                                          productEntitlements: ["product": ["pro"]], verification: .verified)
        await appactor.offeringsManager?.seedCachedOfferingsForTesting(offerings)
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(.init(assignments: [
                "a": .init(inExperiment: true, reason: nil,
                           experiment: .init(id: "a", key: "a", exposureMode: "explicit", shouldReportExposure: true),
                           variant: .init(id: "v", key: "v", valueType: "string", payload: .string("v"),
                                          target: .init(type: "offering", offeringId: "off")),
                           assignedAt: "today"),
                "z": .init(inExperiment: true, reason: nil,
                           experiment: .init(id: "z", key: "z", exposureMode: "explicit", shouldReportExposure: true),
                           variant: .init(id: "h", key: "h", valueType: "string", payload: .string("h"), isHoldout: true),
                           assignedAt: "today")
            ]), requestId: nil, signatureVerified: true)
        }
        try await appactor.refreshExperimentsForBootstrap()
        XCTAssertEqual(appactor.cachedOfferings?.all.count, 0)
        let presented = try await appactor.offerings()
        XCTAssertNil(presented.current)
        XCTAssertTrue(presented.all.isEmpty)
        XCTAssertEqual(presented.productEntitlements, offerings.productEntitlements)
        XCTAssertEqual(presented.verification, .verified)
        let reported = try await appactor.trackExposure(experimentKey: "z")
        XCTAssertFalse(reported)
        XCTAssertTrue(mockClient.postExperimentExposureCalls.isEmpty)
    }

    func testOfferingsIdentitySwitchMidExperimentResolutionDropsStaleOverrideAndExposure() async throws {
        let pkgMonthly = AppActorPackageDTO(
            id: "pkg_m", packageType: "monthly", displayName: "Monthly", position: 0, isActive: true,
            metadata: nil, products: [AppActorProductRefDTO(id: nil, storeProductId: "com.app.monthly", productType: "auto_renewable", displayName: nil)]
        )
        let defaultOffDTO = AppActorOfferingDTO(id: "uuid_off_default", lookupKey: "default", displayName: "Default", isCurrent: true, metadata: nil, packages: [pkgMonthly])
        let expOffDTO = AppActorOfferingDTO(id: "uuid_off_user_a", lookupKey: "variant_a", displayName: "Variant A", isCurrent: false, metadata: nil, packages: [pkgMonthly])
        let offeringsDTO = AppActorOfferingsResponseDTO(currentOffering: defaultOffDTO, offerings: [defaultOffDTO, expOffDTO])
        let skInfo = AppActorOfferingsManager.EnrichedProductInfo(
            displayPrice: "$9.99", price: 9.99, currencyCode: "USD", displayName: "Monthly", description: "Desc"
        )
        let prebuiltOfferings = AppActorOfferingsManager.buildOfferings(from: offeringsDTO, products: ["com.app.monthly": skInfo])
        await appactor.offeringsManager?.seedCachedOfferingsForTesting(prebuiltOfferings)

        storage.setAppUserId("user_a_before_switch")
        mockClient.evaluateExperimentsHandler = { [weak storage] _, _, _ in
            // Flip active user mid-evaluate to simulate concurrent logIn/logOut
            storage?.setAppUserId("user_b_after_switch")
            return .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "exp_race": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_race_1", key: "exp_race", exposureMode: "explicit", shouldReportExposure: true),
                        variant: .init(
                            id: "var_a",
                            key: "variant_a",
                            valueType: "string",
                            payload: .string("variant_a"),
                            target: .init(type: "offering", offeringId: "uuid_off_user_a"),
                            isHoldout: false
                        ),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_eval_race",
                signatureVerified: true
            )
        }

        let resolved = try await appactor.offerings()
        try await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertEqual(resolved.current?.id, "uuid_off_default", "Stale user A offering override must not apply after identity switch")
        XCTAssertTrue(mockClient.postExperimentExposureCalls.isEmpty, "Stale user A exposure must NEVER be misattributed to user B")
    }

    func testResolveAssignmentsForOfferingOverrideRespectsFiveMinuteTTL() async throws {
        final class ClockBox: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_750_000_000)
        }
        let clockBox = ClockBox()
        let manager = AppActorExperimentManager(
            client: mockClient,
            etagManager: etagManager,
            storage: storage,
            dateProvider: { clockBox.now }
        )
        appactor.experimentManager = manager
        storage.setAppUserId("ttl_offering_user")

        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "exp_ttl": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "e1", key: "exp_ttl"),
                        variant: .init(id: "v1", key: "variant_a", valueType: "string", payload: .string("a"), target: .init(type: "offering", offeringId: "off_a")),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_1",
                signatureVerified: false
            )
        }

        let first = await appactor.resolveAssignmentsForOfferingOverride()
        XCTAssertEqual(first["exp_ttl"]?.target?.offeringId, "off_a")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)

        // Within 5m TTL -> cached (no extra network evaluate)
        clockBox.now = clockBox.now.addingTimeInterval(60)
        let withinTTL = await appactor.resolveAssignmentsForOfferingOverride()
        XCTAssertEqual(withinTTL["exp_ttl"]?.target?.offeringId, "off_a")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)

        // Past 5m TTL -> re-evaluates fresh assignments
        clockBox.now = clockBox.now.addingTimeInterval(5 * 60)
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "exp_ttl": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "e1", key: "exp_ttl"),
                        variant: .init(id: "v2", key: "variant_b", valueType: "string", payload: .string("b"), target: .init(type: "offering", offeringId: "off_b")),
                        assignedAt: "2026-12-01T00:05:00.000Z"
                    )
                ]),
                requestId: "req_2",
                signatureVerified: false
            )
        }
        let expiredRefreshed = await appactor.resolveAssignmentsForOfferingOverride()
        XCTAssertEqual(expiredRefreshed["exp_ttl"]?.target?.offeringId, "off_b")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 2)
    }

    func testSubscriptionStatusMapsPausedAndOnHoldAsNonEntitled() {
        XCTAssertEqual(AppActorSubscriptionStatus(serverStatus: "paused"), .paused)
        XCTAssertEqual(AppActorSubscriptionStatus(serverStatus: "on_hold"), .onHold)
        XCTAssertEqual(AppActorSubscriptionStatus(serverStatus: "onHold"), .onHold)
        XCTAssertFalse(AppActorSubscriptionStatus.paused.isEntitled)
        XCTAssertFalse(AppActorSubscriptionStatus.onHold.isEntitled)
    }

    func testConfigureWarmsDiskCachedExperimentsForImmediateAccess() async throws {
        await appactor.reset()

        let seededBatch = AppActorExperimentManager.CachedBatch(
            assignments: [
                "warm_exp": AppActorExperimentAssignment(
                    experimentId: "exp_warm",
                    experimentKey: "warm_exp",
                    variantId: "var_warm",
                    variantKey: "treatment",
                    payload: .bool(true),
                    valueType: .boolean,
                    assignedAt: "2026-12-01T00:00:00.000Z"
                )
            ],
            cachedAt: Date()
        )
        let seedClient = MockPaymentClient()
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let trimmedVersion = appVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedVersion = (trimmedVersion?.isEmpty == false) ? trimmedVersion : nil
        let normalizedCountry = Locale.current.region?.identifier.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        let project = AppActorProjectStorage.open(base: AppActorUserDefaultsPaymentStorage(), apiKey: "pk_test_warm_exp")
        let diskStore = AppActorCacheDiskStore(directory: project.projectDirectory(root: nil)?.appendingPathComponent("http-cache-v2"))
        let warmETagMgr = AppActorETagManager(diskStore: diskStore)
        await warmETagMgr.storeFresh(
            seededBatch,
            for: .experimentsContext(appUserId: "warm_user_1", appVersion: normalizedVersion, country: normalizedCountry),
            eTag: nil,
            verified: true
        )

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_warm_exp",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            appUserId: "warm_user_1"
        )
        // Stall background network so configureAndStart + experiment() tests pure disk warm!
        seedClient.evaluateExperimentsHandler = { _, _, _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return .success(AppActorExperimentsEvaluateResponseDTO(assignments: [:]), requestId: nil, signatureVerified: true)
        }
        try await appactor.configureAndStart(config, testClient: seedClient)

        let start = Date()
        let warmed = try await appactor.experiment("warm_exp")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.0, "experiment() must return immediately from launch-warmed disk cache without blocking on stalled network")
        XCTAssertTrue(warmed.isEnrolled)
        XCTAssertEqual(warmed.variantKey, "treatment")
        XCTAssertTrue(warmed.boolValue(default: false))
    }

    func testLoginAndLogoutIsolateExperimentCaches() async throws {
        storage.setAppUserId("user_before_switch")
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "feature_flag": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_flag", key: "feature_flag"),
                        variant: .init(id: "var_flag", key: "on", valueType: "boolean", payload: .bool(true)),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_switch",
                signatureVerified: false
            )
        }
        let initialExp = try await appactor.experiment("feature_flag")
        XCTAssertTrue(initialExp.isEnrolled)
        XCTAssertEqual(initialExp.variantKey, "on")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 1)

        try await appactor.logOut()
        XCTAssertTrue(appactor.paymentCachedExperiments.isEmpty, "logOut() must clear in-memory cached experiments")

        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "feature_flag": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_flag", key: "feature_flag"),
                        variant: .init(id: "var_flag_2", key: "control", valueType: "boolean", payload: .bool(false)),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_switch_2",
                signatureVerified: false
            )
        }
        let loggedOutExp = try await appactor.experiment("feature_flag")
        XCTAssertEqual(loggedOutExp.variantKey, "control")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 2, "experiment() after logOut() must evaluate for the new anonymous user instead of reusing old cache")
        XCTAssertNotEqual(mockClient.evaluateExperimentsCalls.last?.appUserId, "user_before_switch")

        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "feature_flag": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "exp_flag", key: "feature_flag"),
                        variant: .init(id: "var_flag_3", key: "treatment_b", valueType: "boolean", payload: .bool(true)),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_switch_3",
                signatureVerified: false
            )
        }
        _ = try await appactor.logIn(newAppUserId: "user_after_switch")
        XCTAssertTrue(appactor.paymentCachedExperiments.isEmpty, "logIn() must clear in-memory cached experiments")

        let loggedInExp = try await appactor.experiment("feature_flag")
        XCTAssertEqual(loggedInExp.variantKey, "treatment_b")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.count, 3, "experiment() after logIn() must evaluate for the new logged-in user")
        XCTAssertEqual(mockClient.evaluateExperimentsCalls.last?.appUserId, "user_after_switch")
    }
}
