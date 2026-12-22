import XCTest
import CryptoKit
import Foundation
@testable import AppActor

// MARK: - Shared Helpers (file-private)

/// Thread-safe mutable date provider for TTL testing.
private final class MockDateProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ date: Date = Date()) { _now = date }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return _now }
        set { lock.lock(); defer { lock.unlock() }; _now = newValue }
    }

    func advance(by interval: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        _now = _now.addingTimeInterval(interval)
    }
}

/// Creates a simple `AppActorOfferingsResponseDTO` for testing.
private func makeDTO(
    offeringId: String = "default",
    productIds: [String] = ["com.app.monthly"],
    isCurrent: Bool = true,
    productEntitlements: [String: [String]]? = nil
) -> AppActorOfferingsResponseDTO {
    let products = productIds.map {
        AppActorProductRefDTO(id: nil, storeProductId: $0, productType: "auto_renewable", displayName: nil)
    }
    let package = AppActorPackageDTO(
        id: nil, packageType: "monthly", displayName: "Monthly",
        position: 0, isActive: true, metadata: nil, products: products
    )
    let offering = AppActorOfferingDTO(
        id: offeringId, lookupKey: offeringId, displayName: offeringId.capitalized,
        isCurrent: isCurrent, metadata: nil, packages: [package]
    )
    return AppActorOfferingsResponseDTO(
        currentOffering: isCurrent ? offering : nil,
        offerings: [offering],
        productEntitlements: productEntitlements
    )
}

// MARK: - CACH-01/02/04/05 Unit-Level Tests

final class CachingCorrectnessTests: XCTestCase {

    private var client: MockPaymentClient!
    private var fetcher: MockStoreKitProductFetcher!
    private var cacheDir: URL!
    private var diskStore: AppActorCacheDiskStore!
    private var etagManager: AppActorETagManager!

    override func setUp() {
        super.setUp()
        client = MockPaymentClient()
        fetcher = MockStoreKitProductFetcher()

        // Isolated temp dir for disk cache
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appactor_caching_test_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        diskStore = AppActorCacheDiskStore(directory: cacheDir)
        etagManager = AppActorETagManager(diskStore: diskStore)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cacheDir)
        super.tearDown()
    }

    // MARK: - CACH-01: 304 Handling Tests

    /// CACH-01: A 304 response resets the TTL clock.
    /// After 304, the cache should be fresh again within the 5-min window.
    func testCACH01_304ResetsTTLTimestamp() async throws {
        let emptyDTO = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { eTag in
            networkCalls += 1
            if networkCalls == 1 {
                // First call: fresh 200 with eTag
                return .fresh(emptyDTO, eTag: "hash_v1", requestId: "req_1", signatureVerified: false)
            }
            // Second call (after 6 min): server returns 304 — content unchanged
            XCTAssertEqual(eTag, "hash_v1", "Second call should send stored eTag")
            return .notModified(eTag: "hash_v1", requestId: "req_304")
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        // First call: fresh 200
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1)

        // Advance 6 minutes — past the 5-min foreground TTL
        clock.advance(by: 6 * 60)

        // Second call: TTL expired → default freshIfStale policy waits for the 304 validation
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 2, "Stale cache should be revalidated immediately under .freshIfStale")

        // Third call: cache was refreshed by background 304, should be fresh
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 2, "Third call uses refreshed cache — no new network call")
    }

    /// CACH-01: When a 304 arrives but no local cache exists, the SDK retries without ETag.
    func testCACH01_304CacheMissRefetchesWithoutETag() async throws {
        let emptyDTO = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var callCount = 0
        client.getOfferingsHandler = { eTag in
            callCount += 1
            if callCount == 1 {
                // First call returns 304 but cache is empty — eTag would be nil since no disk cache
                return .notModified(eTag: "hash_v1", requestId: "req_304")
            }
            // Retry must NOT send eTag
            XCTAssertNil(eTag, "Retry after 304 cache-miss must NOT send eTag")
            return .fresh(emptyDTO, eTag: "repaired_hash", requestId: "req_200_repair", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // No disk cache — 304 should trigger retry without eTag
        let result = try await manager.getOfferings()
        XCTAssertEqual(callCount, 2, "Should retry after 304 cache miss (2 calls: 304 + fresh 200)")
        XCTAssertNotNil(result)

        // Cache should be repaired with new eTag from the fresh 200
        let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entry, "Cache should be populated after successful retry")
        XCTAssertEqual(entry?.eTag, "repaired_hash", "ETag from repair 200 should be stored")
    }

    /// CACH-02: CustomerManager always makes a network request (ETag handles bandwidth).
    /// forceRefresh: true additionally skips ETag to guarantee a fresh 200.
    func testCACH02_alwaysNetworkWithETagOptimization() async throws {
        let customerInfo = AppActorCustomerInfo(appUserId: "user1")

        var networkCalls = 0
        var receivedETags: [String?] = []
        client.getCustomerHandler = { appUserId, eTag in
            networkCalls += 1
            receivedETags.append(eTag)
            return .fresh(
                AppActorCustomerInfo(appUserId: appUserId),
                eTag: "customer_hash_\(networkCalls)",
                requestId: "req_\(networkCalls)",
                signatureVerified: false
            )
        }

        let customerManager = AppActorCustomerManager(
            client: client,
            etagManager: etagManager,
            cacheTTL: 24 * 60 * 60  // 24h TTL (used only for offline fallback)
        )

        // Seed fresh cache
        await etagManager.storeFresh(customerInfo, for: .customer(appUserId: "user1"), eTag: "initial_hash")

        // Normal call — always hits network, sends ETag for 304 optimization
        _ = try await customerManager.getCustomerInfo(appUserId: "user1")
        XCTAssertEqual(networkCalls, 1, "getCustomerInfo should always make a network request")
        XCTAssertEqual(receivedETags[0], "initial_hash", "Should send ETag for conditional request")

        // forceRefresh: true — hits network WITHOUT ETag (guarantees fresh 200)
        _ = try await customerManager.getCustomerInfo(appUserId: "user1", forceRefresh: true)
        XCTAssertEqual(networkCalls, 2, "forceRefresh should also hit network")
        XCTAssertNil(receivedETags[1], "forceRefresh should skip ETag to guarantee fresh response")
    }

    // MARK: - CACH-04: Corrupt Cache File Handling Tests

    /// CACH-04: A corrupt JSON file is silently deleted when load() fails to decode it.
    func testCACH04_corruptCacheFileSilentlyDeletedOnRead() async throws {
        // Write invalid JSON bytes to the offerings cache file path manually
        let offeringsCacheKey = AppActorCacheResource.offerings.cacheKey
        let cacheFilePath = cacheDir.appendingPathComponent("\(offeringsCacheKey).cache")

        // Ensure directory exists
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // Write corrupt (non-JSON) bytes
        let corruptData = Data("this is not valid json {{{".utf8)
        try corruptData.write(to: cacheFilePath)

        // Verify the corrupt file exists before the test
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFilePath.path), "Corrupt cache file must exist before load()")

        // Load should return nil (failed to decode)
        let result = await diskStore.load(.offerings)
        XCTAssertNil(result, "load() should return nil for corrupt cache file")

        // The corrupt file should now be deleted from disk
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFilePath.path), "Corrupt cache file must be deleted after decode failure")

        // Calling load() again should also return nil (file was cleaned up)
        let result2 = await diskStore.load(.offerings)
        XCTAssertNil(result2, "Second load() after corruption cleanup should return nil")
    }

    /// CACH-04: A valid cache file is NOT deleted on successful load.
    func testCACH04_validCacheFileNotDeleted() async throws {
        let dto = makeDTO(offeringId: "valid_test")

        // Save a valid cache entry via etagManager
        await etagManager.storeFresh(dto, for: .offerings, eTag: "valid_etag")

        let offeringsCacheKey = AppActorCacheResource.offerings.cacheKey
        let cacheFilePath = cacheDir.appendingPathComponent("\(offeringsCacheKey).cache")

        // Verify the file exists after save
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFilePath.path), "Valid cache file must exist after save()")

        // Load should succeed and return the entry
        let result = await diskStore.load(.offerings)
        XCTAssertNotNil(result, "load() should return the valid cache entry")

        // The valid file must still be present on disk
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFilePath.path), "Valid cache file must NOT be deleted after successful load()")
    }

    // MARK: - CACH-05: Single-Flight Coalescing Tests

    /// CACH-05: N concurrent getOfferings() calls produce exactly 1 network request.
    func testCACH05_concurrentCallsCoalesceIntoOneRequest() async throws {
        let emptyDTO = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            // Simulate 50ms network delay so concurrent calls actually race
            try await Task.sleep(nanoseconds: 50_000_000)
            return .fresh(emptyDTO, eTag: "hash_coalesce", requestId: "req_coalesce", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // Launch 5 concurrent calls (no cache exists — all would normally hit network)
        async let r1 = manager.getOfferings()
        async let r2 = manager.getOfferings()
        async let r3 = manager.getOfferings()
        async let r4 = manager.getOfferings()
        async let r5 = manager.getOfferings()

        let results = try await [r1, r2, r3, r4, r5]

        // All 5 should return the same (empty) result
        for result in results {
            XCTAssertTrue(result.all.isEmpty, "All concurrent results should be consistent")
        }

        // Only 1 network call should have been made (single-flight coalescing)
        XCTAssertEqual(networkCalls, 1, "CACH-05: Concurrent getOfferings() calls must coalesce into exactly 1 network request")
    }

    /// CACH-05: clearCache() increments generation — an in-flight task cannot overwrite cleared state.
    func testCACH05_clearCacheGenerationPreventsStaleWrite() async throws {
        let emptyDTO = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            // Slow network: 200ms delay
            try await Task.sleep(nanoseconds: 200_000_000)
            return .fresh(emptyDTO, eTag: "hash_stale", requestId: "req_stale", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // Launch getOfferings() in a background Task (don't await yet)
        let fetchTask = Task<AppActorOfferings, Error> {
            try await manager.getOfferings()
        }

        // Wait 50ms to let the fetch start (it's mid-flight now with 200ms total delay)
        try await Task.sleep(nanoseconds: 50_000_000)

        // Call clearCache() while fetch is in-flight
        await manager.clearCache()

        // Await the original fetch — it should complete (may return the data or fail with cancellation)
        // Either way, after clearCache(), in-memory cache must be nil
        _ = try? await fetchTask.value

        // Verify in-memory cache is nil — clearCache() generation guard prevented stale write
        let cachedAfterClear = await manager.cached
        XCTAssertNil(cachedAfterClear, "CACH-05: clearCache() generation guard must prevent in-flight stale task from writing cleared state")

        // A fresh call after clearCache() must trigger a NEW network request
        let secondNetworkCalls = networkCalls
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            return .fresh(emptyDTO, eTag: "hash_fresh", requestId: "req_fresh", signatureVerified: false)
        }
        _ = try? await manager.getOfferings()
        XCTAssertGreaterThan(networkCalls, secondNetworkCalls, "A fresh call after clearCache() must hit the network again")
    }
}

// MARK: - CACH-03: Identity Change Cache Preservation Tests

private struct CustomerCacheKeychain: AppActorCacheKeychainStore {
    private let key = SymmetricKey(size: .bits256)
    func readKey() -> AppActorCacheKeyReadResult { .found(key) }
    func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult { .duplicateItem }
    func deleteKey() {}
}

@MainActor
final class CacheIdentityChangeTests: XCTestCase {

    private var client: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!
    private var cacheDir: URL!
    private var diskStore: AppActorCacheDiskStore!
    private var etagManager: AppActorETagManager!
    private var offeringsManager: AppActorOfferingsManager!
    private var remoteConfigManager: AppActorRemoteConfigManager!
    private var experimentManager: AppActorExperimentManager!
    private var customerManager: AppActorCustomerManager!
    private let appactor = AppActor.shared

    override func setUp() {
        super.setUp()
        client = MockPaymentClient()
        storage = InMemoryPaymentStorage()

        // Isolated temp dir for disk cache
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appactor_identity_test_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        diskStore = AppActorCacheDiskStore(directory: cacheDir, crypto: .init(keychain: CustomerCacheKeychain()))
        etagManager = AppActorETagManager(diskStore: diskStore)

        // Create managers with shared etagManager
        let fetcher = MockStoreKitProductFetcher()
        offeringsManager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )
        remoteConfigManager = AppActorRemoteConfigManager(client: client, etagManager: etagManager)
        experimentManager = AppActorExperimentManager(client: client, etagManager: etagManager)
        customerManager = AppActorCustomerManager(client: client, etagManager: etagManager)

        // Configure AppActor for testing with all injected managers (does NOT run startup)
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_cach03",
            baseURL: URL(string: "https://test.appactor.com")!,
            options: .init()
        )
        appactor.configureForTesting(
            config: config,
            client: client,
            storage: storage,
            etagManager: etagManager,
            offeringsManager: offeringsManager,
            customerManager: customerManager,
            remoteConfigManager: remoteConfigManager,
            experimentManager: experimentManager
        )
    }

    override func tearDown() {
        // Reset AppActor state synchronously (avoids races with next test's setUp)
        appactor.paymentConfig = nil
        appactor.paymentStorage = nil
        appactor.paymentClient = nil
        appactor.paymentETagManager = nil
        appactor.offeringsManager = nil
        appactor.customerManager = nil
        appactor.remoteConfigManager = nil
        appactor.experimentManager = nil
        appactor.paymentLifecycle = .idle
        try? FileManager.default.removeItem(at: cacheDir)
        super.tearDown()
    }

    // MARK: - CACH-03: logIn preserves offerings cache

    /// CACH-03: logIn preserves offerings cache (disk + in-memory) while clearing customer cache.
    func testCACH03_loginPreservesOfferingsCache() async throws {
        // Setup: set old user and seed offerings cache
        storage.setAppUserId("old-user")

        let offeringsDTO = makeDTO(offeringId: "premium_plan")
        await etagManager.storeFresh(offeringsDTO, for: .offerings, eTag: "off_etag_1")

        // Seed customer cache for old user
        let oldCustomerInfo = AppActorCustomerInfo(appUserId: "old-user")
        await etagManager.storeFresh(oldCustomerInfo, for: .customer(appUserId: "old-user"), eTag: "cust_etag_old")

        // Set up login handler to return a valid result for new-user
        client.loginHandler = { _ in
            AppActorLoginResult(
                appUserId: "new-user",
                customerInfo: AppActorCustomerInfo(appUserId: "new-user"),
                customerETag: "cust_etag_new",
                requestId: "req_login_1",
                signatureVerified: false
            )
        }

        // Perform login
        _ = try await appactor.logIn(newAppUserId: "new-user")

        // VERIFY: Offerings DISK cache is preserved
        let offDiskEntry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(offDiskEntry, "CACH-03: Offerings disk cache must be preserved after logIn")
        XCTAssertEqual(offDiskEntry?.eTag, "off_etag_1", "Offerings ETag must be preserved after logIn")

        // VERIFY: Customer cache for OLD user is cleared
        let oldCustEntry = await etagManager.cached(AppActorCustomerInfo.self, for: .customer(appUserId: "old-user"))
        XCTAssertNil(oldCustEntry, "CACH-03: Old user's customer cache must be cleared after logIn")
    }

    /// CACH-03: logOut preserves offerings cache (disk + in-memory) while clearing customer cache.
    func testCACH03_logoutPreservesOfferingsCache() async throws {
        // Setup: set current user and seed offerings cache
        storage.setAppUserId("user-to-logout")

        let offeringsDTO = makeDTO(offeringId: "basic_plan")
        await etagManager.storeFresh(offeringsDTO, for: .offerings, eTag: "off_etag_logout")

        // Seed customer cache for current user
        let customerInfo = AppActorCustomerInfo(appUserId: "user-to-logout")
        await etagManager.storeFresh(customerInfo, for: .customer(appUserId: "user-to-logout"), eTag: "cust_etag_pre")

        // Perform logout
        try await appactor.logOut()

        // VERIFY: Offerings DISK cache is preserved
        let offDiskEntry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(offDiskEntry, "CACH-03: Offerings disk cache must be preserved after logOut")
        XCTAssertEqual(offDiskEntry?.eTag, "off_etag_logout", "Offerings ETag must be preserved after logOut")

        // VERIFY: Customer cache for old user is cleared
        let oldCustEntry = await etagManager.cached(AppActorCustomerInfo.self, for: .customer(appUserId: "user-to-logout"))
        XCTAssertNil(oldCustEntry, "CACH-03: Old user's customer cache must be cleared after logOut")
    }

    /// CACH-03: logIn clears experiment and remote config caches (user-scoped).
    func testCACH03_loginClearsExperimentAndRemoteConfigCaches() async throws {
        // Setup: set old user
        storage.setAppUserId("old-user-2")

        // Seed offerings, experiment, and remote config caches
        let offeringsDTO = makeDTO(offeringId: "exp_test")
        await etagManager.storeFresh(offeringsDTO, for: .offerings, eTag: "off_etag_exp")

        // Seed experiments and remote config caches with placeholder data
        let experimentDTO = AppActorExperimentsEvaluateResponseDTO(assignments: [:])
        await etagManager.storeFresh(experimentDTO, for: .experiments(appUserId: "old-user-2"), eTag: "exp_etag_1")

        let remoteConfigDTO: [AppActorRemoteConfigItemDTO] = []
        await etagManager.storeFresh(remoteConfigDTO, for: .remoteConfigs(appUserId: "old-user-2"), eTag: "rc_etag_1")

        // Set up login handler
        client.loginHandler = { _ in
            AppActorLoginResult(
                appUserId: "new-user-2",
                customerInfo: AppActorCustomerInfo(appUserId: "new-user-2"),
                customerETag: nil,
                requestId: "req_login_exp",
                signatureVerified: false
            )
        }

        // Perform login
        _ = try await appactor.logIn(newAppUserId: "new-user-2")

        // VERIFY: Experiments cache is cleared (user-scoped)
        let expEntry = await etagManager.cached(AppActorExperimentsEvaluateResponseDTO.self, for: .experiments(appUserId: "old-user-2"))
        XCTAssertNil(expEntry, "CACH-03: Experiments cache must be cleared after logIn")

        // VERIFY: Remote configs cache is cleared (user-scoped)
        let rcEntry = await etagManager.cached([AppActorRemoteConfigItemDTO].self, for: .remoteConfigs(appUserId: "old-user-2"))
        XCTAssertNil(rcEntry, "CACH-03: Remote configs cache must be cleared after logIn")

        // VERIFY: Offerings cache is still present (project-level)
        let offEntry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(offEntry, "CACH-03: Offerings cache must be preserved after logIn")
    }

    func testCACH03_entitlementChangeInvalidatesTargetingCaches() async throws {
        let appUserId = "target-user"
        storage.setAppUserId(appUserId)
        appactor.customerInfo = .empty
        appactor.paymentRemoteConfigs = nil

        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(
                [AppActorRemoteConfigItemDTO(key: "paywall", value: .string("A"), valueType: "string")],
                eTag: "rc_etag",
                requestId: "req_rc",
                signatureVerified: false,
                requiresUserContext: false
            )
        }
        client.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "paywall_copy": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: AppActorExperimentEvaluationEntryDTO.ExperimentRef(id: "exp_1", key: "paywall_copy"),
                        variant: AppActorExperimentEvaluationEntryDTO.VariantRef(
                            id: "var_1",
                            key: "control",
                            valueType: "string",
                            payload: .string("copy")
                        ),
                        assignedAt: "2026-03-14T12:00:00Z"
                    )
                ]),
                requestId: "req_exp",
                signatureVerified: false
            )
        }

        _ = try await remoteConfigManager.getRemoteConfigs(appUserId: appUserId, appVersion: "1.0.0", country: "TR")
        _ = try await experimentManager.getAssignment(experimentKey: "paywall_copy", appUserId: appUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 1)
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 1)

        let updatedInfo = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true)],
            appUserId: appUserId
        )
        await appactor.setCustomerInfoIfIdentityMatches(updatedInfo, expectedAppUserId: appUserId)

        _ = try await remoteConfigManager.getRemoteConfigs(appUserId: appUserId, appVersion: "1.0.0", country: "TR")
        _ = try await experimentManager.getAssignment(experimentKey: "paywall_copy", appUserId: appUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 2)
        XCTAssertNil(appactor.cachedRemoteConfigs)
    }

    func testCACH03_entitlementChangeClearsRemoteConfigsBeforeCustomerCallback() async throws {
        let appUserId = "callback-target-user"
        storage.setAppUserId(appUserId)
        appactor.customerInfo = .empty
        appactor.paymentRemoteConfigs = AppActorRemoteConfigs(items: [
            AppActorRemoteConfigItem(key: "paywall", value: .string("stale"), valueType: .string)
        ])

        var cachedConfigsSeenInCallback: AppActorRemoteConfigs?
        appactor.onCustomerInfoChanged = { _ in
            cachedConfigsSeenInCallback = AppActor.shared.cachedRemoteConfigs
        }
        defer { appactor.onCustomerInfoChanged = nil }

        let updatedInfo = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true)],
            appUserId: appUserId
        )
        await appactor.setCustomerInfoIfIdentityMatches(updatedInfo, expectedAppUserId: appUserId)

        XCTAssertNil(cachedConfigsSeenInCallback)
        XCTAssertNil(appactor.cachedRemoteConfigs)
    }

    func testCACH03_loginClearsTargetUserTargetingCaches() async throws {
        let targetUserId = "returning-target-user"
        storage.setAppUserId("old-user")
        appactor.customerInfo = .empty
        appactor.paymentRemoteConfigs = nil

        var remoteValues = ["stale", "fresh"]
        client.getRemoteConfigsHandler = { _, _, _, _ in
            let value = remoteValues.removeFirst()
            return .fresh(
                [AppActorRemoteConfigItemDTO(key: "paywall", value: .string(value), valueType: "string")],
                eTag: "rc_\(value)",
                requestId: "req_rc_\(value)",
                signatureVerified: false,
                requiresUserContext: false
            )
        }

        var experimentValues = ["stale", "fresh"]
        client.evaluateExperimentsHandler = { _, _, _ in
            let variant = experimentValues.removeFirst()
            return .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "paywall_copy": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: AppActorExperimentEvaluationEntryDTO.ExperimentRef(id: "exp_1", key: "paywall_copy"),
                        variant: AppActorExperimentEvaluationEntryDTO.VariantRef(
                            id: "var_\(variant)",
                            key: variant,
                            valueType: "string",
                            payload: .string(variant)
                        ),
                        assignedAt: "2026-03-14T12:00:00Z"
                    )
                ]),
                requestId: "req_exp_\(variant)",
                signatureVerified: false
            )
        }

        let staleConfigs = try await remoteConfigManager.getRemoteConfigs(appUserId: targetUserId, appVersion: "1.0.0", country: "TR")
        let staleAssignment = try await experimentManager.getAssignment(experimentKey: "paywall_copy", appUserId: targetUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(staleConfigs["paywall"]?.stringValue, "stale")
        XCTAssertEqual(staleAssignment?.variantKey, "stale")

        client.loginHandler = { _ in
            AppActorLoginResult(
                appUserId: targetUserId,
                customerInfo: AppActorCustomerInfo(
                    entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true)],
                    appUserId: targetUserId
                ),
                customerETag: "cust_target",
                requestId: "req_login_target",
                signatureVerified: false
            )
        }

        _ = try await appactor.logIn(newAppUserId: targetUserId)

        let freshConfigs = try await remoteConfigManager.getRemoteConfigs(appUserId: targetUserId, appVersion: "1.0.0", country: "TR")
        let freshAssignment = try await experimentManager.getAssignment(experimentKey: "paywall_copy", appUserId: targetUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(freshConfigs["paywall"]?.stringValue, "fresh")
        XCTAssertEqual(freshAssignment?.variantKey, "fresh")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertEqual(client.evaluateExperimentsCalls.count, 2)
        XCTAssertNil(appactor.cachedRemoteConfigs)
    }

    /// CACH-03: reset() clears ALL caches (offerings, customer, experiments, remoteConfigs).
    func testCACH03_resetClearsAllCaches() async throws {
        // Setup: seed all caches
        storage.setAppUserId("reset-user")

        let offeringsDTO = makeDTO(offeringId: "reset_plan")
        await etagManager.storeFresh(offeringsDTO, for: .offerings, eTag: "off_etag_reset")

        let customerInfo = AppActorCustomerInfo(appUserId: "reset-user")
        await etagManager.storeFresh(customerInfo, for: .customer(appUserId: "reset-user"), eTag: "cust_etag_reset")

        let experimentDTO = AppActorExperimentsEvaluateResponseDTO(assignments: [:])
        await etagManager.storeFresh(experimentDTO, for: .experiments(appUserId: "reset-user"), eTag: "exp_etag_reset")

        let remoteConfigDTO: [AppActorRemoteConfigItemDTO] = []
        await etagManager.storeFresh(remoteConfigDTO, for: .remoteConfigs(appUserId: "reset-user"), eTag: "rc_etag_reset")

        // Verify all caches present before reset
        let offBefore = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(offBefore, "Offerings cache must be populated before reset")

        // Perform reset()
        await appactor.reset()

        // VERIFY: All caches are cleared
        let offAfter = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNil(offAfter, "CACH-03: Offerings cache must be cleared after reset()")

        let custAfter = await etagManager.cached(AppActorCustomerInfo.self, for: .customer(appUserId: "reset-user"))
        XCTAssertNil(custAfter, "CACH-03: Customer cache must be cleared after reset()")

        let expAfter = await etagManager.cached(AppActorExperimentsEvaluateResponseDTO.self, for: .experiments(appUserId: "reset-user"))
        XCTAssertNil(expAfter, "CACH-03: Experiments cache must be cleared after reset()")

        let rcAfter = await etagManager.cached([AppActorRemoteConfigItemDTO].self, for: .remoteConfigs(appUserId: "reset-user"))
        XCTAssertNil(rcAfter, "CACH-03: Remote configs cache must be cleared after reset()")

        // VERIFY: Payment lifecycle is idle after reset
        XCTAssertEqual(appactor.paymentLifecycle, .idle, "CACH-03: paymentLifecycle must be .idle after reset()")
    }

    func testSyncResponseAfterLogoutCannotReseedCustomer() async throws {
        storage.setAppUserId("logout-user")
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(appTransactionHandler: {
            .init(bundleId: "test", environment: "sandbox", jwsRepresentation: "jws")
        })
        client.postReceiptHandler = { _ in
            try await AppActor.shared.logOut()
            return .init(status: "ok", customer: .init())
        }
        do {
            _ = try await appactor.syncPurchases()
            XCTFail("Sync should discard the outgoing user's result")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "STATE_CHANGED")
        }
        let cached = await customerManager.cachedInfo(appUserId: "logout-user")
        XCTAssertNil(cached)
        XCTAssertNil(appactor.customerInfo.appUserId)
    }

    func testRestoreCannotSwitchUsersDuringAppStoreSync() async throws {
        storage.setAppUserId("before-sync")
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher()
        appactor.paymentContext.appStoreSync = {
            _ = try await AppActor.shared.logIn(newAppUserId: "after-sync")
        }
        defer { appactor.paymentContext.appStoreSync = AppActorPaymentContext.defaultAppStoreSync }
        do {
            _ = try await appactor.restorePurchases(syncWithAppStore: true)
            XCTFail("Restore should stop after an identity change")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "STATE_CHANGED")
        }
        XCTAssertTrue(client.getCustomerCalls.isEmpty)
        XCTAssertEqual(appactor.customerInfo.appUserId, "after-sync")
    }

    func testBulkRestoreAfterLoginDoesNotReseedOrRebindOldUser() async throws {
        storage.setAppUserId("restore-a")
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(revokedTransactionsHandler: {
            [.init(transactionId: "tx", originalTransactionId: "tx", productId: "sku", bundleId: "test",
                   environment: "sandbox", storefront: nil, jwsRepresentation: "jws")]
        })
        client.postRestoreHandler = { request in
            _ = try await AppActor.shared.logIn(newAppUserId: "restore-b")
            return .init(customerInfo: .init(appUserId: request.appUserId), restoredCount: 0, transferred: false,
                         recordedTransactionIds: [], requestId: nil, customerETag: nil, signatureVerified: false)
        }
        do {
            _ = try await appactor.restorePurchases()
            XCTFail("Restore should discard the outgoing user's result")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "STATE_CHANGED")
        }
        let old = await customerManager.cachedInfo(appUserId: "restore-a")
        let current = await customerManager.cachedInfo()
        XCTAssertNil(old)
        XCTAssertEqual(current?.appUserId, "restore-b")
        XCTAssertEqual(appactor.customerInfo.appUserId, "restore-b")
        XCTAssertTrue(client.getCustomerCalls.isEmpty)
    }

    func testLateReceiptAndGetCannotReplaceNewerCustomerOrETag() async throws {
        let user = "ordered"
        storage.setAppUserId(user)
        let newer = AppActorCustomerInfo(appUserId: user, requestId: "new",
                                         requestDate: AppActorCustomerDateParser.date(from: "2026-05-01T00:00:00Z"))
        appactor.customerInfo = newer
        await customerManager.seedCache(info: newer, eTag: "new", appUserId: user, verified: true)
        appactor.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(appTransactionHandler: {
            .init(bundleId: "test", environment: "sandbox", jwsRepresentation: "jws")
        })
        client.postReceiptHandler = { _ in
            try JSONDecoder().decode(AppActorReceiptPostResponse.self, from: Data(
                #"{"status":"ok","requestDate":"2026-04-01T00:00:00Z","customer":{}}"#.utf8
            ))
        }
        let receipt = try await appactor.syncPurchases()
        XCTAssertEqual(receipt.requestDate, AppActorCustomerDateParser.date(from: "2026-04-01T00:00:00Z"))
        XCTAssertEqual(appactor.customerInfo.requestId, "new")
        let afterSeed = await etagManager.eTag(for: .customer(appUserId: user))
        XCTAssertEqual(afterSeed, "new")

        client.getCustomerHandler = { _, _ in
            .fresh(.init(appUserId: user, requestDate: .distantPast), eTag: "old", requestId: nil, signatureVerified: false)
        }
        _ = try await customerManager.getCustomerInfo(appUserId: user, forceRefresh: true)
        let cached = await etagManager.cached(AppActorCustomerInfo.self, for: .customer(appUserId: user))
        XCTAssertEqual(cached?.value.requestId, "new")
        XCTAssertEqual(cached?.verification, .verified)
        XCTAssertEqual(cached?.eTag, "new")
    }

    // MARK: - ios-19: Out-of-order customer info guard

    /// ios-19: Concurrent receipt POSTs can land in `setCustomerInfoIfIdentityMatches`
    /// out of order. An older snapshot for the same identity must NOT overwrite a newer
    /// one already published (which would cause entitlement flicker).
    func testIOS19_olderSnapshotDoesNotOverwriteNewerForSameUser() async throws {
        let appUserId = "monotonic-user"
        storage.setAppUserId(appUserId)
        appactor.customerInfo = .empty

        let newer = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true)],
            snapshotDate: Date(),
            appUserId: appUserId
        )
        await appactor.setCustomerInfoIfIdentityMatches(newer, expectedAppUserId: appUserId)
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("premium"))

        // An older snapshot (no premium) arrives late — must be discarded.
        let older = AppActorCustomerInfo(
            entitlements: [:],
            snapshotDate: newer.snapshotDate.addingTimeInterval(-5),
            appUserId: appUserId
        )
        await appactor.setCustomerInfoIfIdentityMatches(older, expectedAppUserId: appUserId)
        XCTAssertTrue(
            appactor.customerInfo.hasActiveEntitlement("premium"),
            "ios-19: older out-of-order snapshot must not overwrite the newer published snapshot"
        )
    }

    /// ios-19: A strictly newer snapshot for the same identity must still apply, and the
    /// guard must never block the first real snapshot replacing `.empty`'s `.distantPast`.
    func testIOS19_newerSnapshotStillApplies() async throws {
        let appUserId = "monotonic-user-2"
        storage.setAppUserId(appUserId)
        appactor.customerInfo = .empty

        let older = AppActorCustomerInfo(
            entitlements: [:],
            snapshotDate: Date(),
            appUserId: appUserId
        )
        await appactor.setCustomerInfoIfIdentityMatches(older, expectedAppUserId: appUserId)
        XCTAssertFalse(appactor.customerInfo.hasActiveEntitlement("premium"))

        let newer = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true)],
            snapshotDate: older.snapshotDate.addingTimeInterval(5),
            appUserId: appUserId
        )
        await appactor.setCustomerInfoIfIdentityMatches(newer, expectedAppUserId: appUserId)
        XCTAssertTrue(
            appactor.customerInfo.hasActiveEntitlement("premium"),
            "ios-19: a strictly newer snapshot for the same identity must apply"
        )
    }
}
