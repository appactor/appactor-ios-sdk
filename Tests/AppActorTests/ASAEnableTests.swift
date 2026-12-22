import XCTest
import Security
@testable import AppActor

/// Tests for `enableAppleSearchAdsTracking()` guard clauses and lifecycle.

@MainActor
final class ASAEnableTests: XCTestCase {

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
        appactor.asaTask?.cancel()
        appactor.asaTask = nil
        appactor.foregroundTask?.cancel()
        appactor.foregroundTask = nil
        appactor.asaManager = nil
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
        appactor.isBootstrapComplete = false
        appactor.paymentLifecycle = .idle
        super.tearDown()
    }

    // MARK: - Guard: Not Configured

    func testEnableASAThrowsWhenNotConfigured() {
        XCTAssertEqual(appactor.paymentLifecycle, .idle)

        XCTAssertThrowsError(try appactor.enableAppleSearchAdsTracking()) { error in
            XCTAssertTrue(error is AppActorError)
        }
        XCTAssertNil(appactor.asaManager)
    }

    // MARK: - Guard: Succeeds Right After Configure Before Bootstrap Completes

    func testEnableASASucceedsBeforeBootstrapCompletes() throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_boot")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        appactor.isBootstrapComplete = false

        try appactor.enableAppleSearchAdsTracking()
        XCTAssertNotNil(appactor.asaManager)
    }

    // MARK: - Guard: Already Enabled (Idempotent)

    func testEnableASAIsIdempotent() throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_idem")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        try appactor.enableAppleSearchAdsTracking()
        let firstManager = appactor.asaManager
        XCTAssertNotNil(firstManager)

        // Second call should be no-op
        try appactor.enableAppleSearchAdsTracking()
        XCTAssertTrue(appactor.asaManager === firstManager, "Second call should not create a new manager")
    }

    // MARK: - Happy Path

    func testEnableASACreatesManager() throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_happy")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        XCTAssertNil(appactor.asaManager)

        try appactor.enableAppleSearchAdsTracking()

        XCTAssertNotNil(appactor.asaManager)
        XCTAssertNotNil(appactor.asaTask)
    }

    func testLateASAActivationUsesFirstConfigurationDateBeforePurchase() async throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_asa_delayed")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        let key = AppActorPaymentStorageKey.asaInstallDate
        let initial = try XCTUnwrap(storage.string(forKey: key))
        let purchase = Date()
        XCTAssertLessThanOrEqual(try XCTUnwrap(ISO8601DateFormatter().date(from: initial)), purchase)
        try await Task.sleep(nanoseconds: 1_050_000_000)
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        try appactor.enableAppleSearchAdsTracking()
        appactor.asaTask?.cancel()
        XCTAssertEqual(storage.string(forKey: key), initial)
        let manager = AppActorASAManager(
            client: mockClient, storage: storage, tokenProvider: MockASATokenProvider(),
            options: .init(), sdkVersion: "test",
            keychain: .init(firstInstallOnDevice: { true }, firstInstallOnAccount: { true }, markAttributionCompleted: {})
        )
        _ = await manager.performAttributionIfNeeded()
        XCTAssertEqual(mockClient.attributionCalls.first?.installDate, initial)
    }

    func testASAKeychainAddsDeviceOnlyAndSyncableAccountMarkers() {
        for syncable in [false, true] {
            var added = false
            let keychain = AppActorASAKeychainHelper.Keychain(add: { query in
                added = true
                let expected = syncable ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                XCTAssertEqual(query[kSecAttrAccessible as String] as? String, expected as String)
                XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool ?? false, syncable)
                return errSecSuccess
            })
            AppActorASAKeychainHelper.storeBool(false, forKey: "marker", syncable: syncable, keychain: keychain)
            XCTAssertTrue(added)
        }
    }

    func testExistingDeviceMarkerIsReadableAndMigratesInPlace() {
        let accessible = kSecAttrAccessible as String
        let data = kSecValueData as String
        var item: [String: AnyObject] = [
            accessible: kSecAttrAccessibleAfterFirstUnlock,
            data: Data("false".utf8) as AnyObject
        ]
        let keychain = AppActorASAKeychainHelper.Keychain(
            add: { _ in errSecDuplicateItem },
            update: { match, changes in
                XCTAssertNil(match[accessible])
                XCTAssertNil(match[data])
                item.merge(changes) { _, new in new }
                return errSecSuccess
            },
            read: { query in
                XCTAssertNil(query[accessible])
                XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
                XCTAssertEqual(query[kSecReturnAttributes as String] as? Bool, true)
                return item
            }
        )
        let key = "first_install_on_device"
        XCTAssertEqual(AppActorASAKeychainHelper.boolValue(forKey: key, syncable: false, keychain: keychain), false)
        XCTAssertEqual(item[accessible] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        item[accessible] = kSecAttrAccessibleAfterFirstUnlock
        AppActorASAKeychainHelper.storeBool(true, forKey: key, syncable: false, keychain: keychain)
        XCTAssertEqual(item[accessible] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(AppActorASAKeychainHelper.boolValue(forKey: key, syncable: false, keychain: keychain), true)
    }

    // MARK: - Options Propagation & Compatibility

    func testEnableASARespectsOptionsAndPendingCountIsZero() async throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_opts")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        let options = AppActorASAOptions(debugMode: true)
        try appactor.enableAppleSearchAdsTracking(options: options)

        XCTAssertNotNil(appactor.asaManager)

        let diag = await appactor.asaDiagnostics()
        XCTAssertEqual(diag?.pendingPurchaseEventCount, 0)
        XCTAssertEqual(diag?.debugMode, true)
    }

    func testResetRemovesLegacyASAKeysAndEventFiles() async throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_reset")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        storage.set("[\"orig_1\"]", forKey: AppActorPaymentStorageKey.asaSentOriginalTransactionIds)
        storage.set("2", forKey: AppActorPaymentStorageKey.asaTokenOnlyAttempts)

        let dir = AppActorAtomicJSONQueueStore.defaultDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacyASAFile1 = dir.appendingPathComponent("asa_events.json")
        let legacyASAFile2 = dir.appendingPathComponent("appactor_asa_events.json")
        try Data("[]".utf8).write(to: legacyASAFile1)
        try Data("[]".utf8).write(to: legacyASAFile2)

        await appactor.reset()

        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.asaSentOriginalTransactionIds))
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.asaTokenOnlyAttempts))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyASAFile1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyASAFile2.path))
    }

    func testForegroundRetriesDeferredAttributionAfterLocalIdentityRecovers() async throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_retry")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)

        storage.remove(forKey: AppActorPaymentStorageKey.appUserId)

        let manager = AppActorASAManager(
            client: mockClient,
            storage: storage,
            tokenProvider: MockASATokenProvider(),
            options: AppActorASAOptions(debugMode: false),
            sdkVersion: "1.0.0-test"
        )
        appactor.asaManager = manager

        let deferred = await manager.performAttributionIfNeeded()
        XCTAssertNil(deferred, "Initial attribution should defer while appUserId is unavailable")
        XCTAssertEqual(mockClient.attributionCalls.count, 0)

        storage.setAppUserId("recovered-user")

        await appactor.runForegroundMaintenance()

        XCTAssertEqual(mockClient.attributionCalls.count, 1, "Foreground maintenance should retry deferred attribution once appUserId is available")
        XCTAssertEqual(mockClient.attributionCalls.first?.userId, "recovered-user")
    }

    func testResetInvalidatesInFlightASAManagerSoStale200DoesNotWriteKeychainOrStorage() async throws {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_asa_reset_race")
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        storage.setAppUserId("user_race")

        let postEntered = expectation(description: "In-flight ASA POST started")
        let releasePost = AsyncSignal()
        let keychainMarkCount = LockedCounter()

        mockClient.attributionHandler = { _ in
            postEntered.fulfill()
            await releasePost.wait()
            return AppActorASAAttributionResponseDTO(
                status: "ok",
                attribution: AppActorASAAttributionResultDTO(attributionStatus: "attributed", campaignId: 99)
            )
        }

        let keychain = AppActorASAManager.KeychainBridge(
            firstInstallOnDevice: { true },
            firstInstallOnAccount: { true },
            markAttributionCompleted: { keychainMarkCount.increment() }
        )
        let manager = AppActorASAManager(
            client: mockClient,
            storage: storage,
            tokenProvider: MockASATokenProvider(),
            options: AppActorASAOptions(debugMode: false),
            sdkVersion: "1.0.0-test",
            keychain: keychain
        )
        appactor.asaManager = manager

        let orphanedForegroundTask = Task {
            await manager.performAttributionIfNeeded()
        }
        await fulfillment(of: [postEntered], timeout: 2.0)

        await appactor.reset()
        await releasePost.signal()
        _ = await orphanedForegroundTask.value

        XCTAssertFalse(storage.asaAttributionCompleted, "Reset must prevent orphaned ASA task from marking completed")
        XCTAssertEqual(keychainMarkCount.value, 0, "Reset must prevent orphaned ASA task from writing Keychain")
    }

}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
}
