import XCTest
import StoreKit
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif
@testable import AppActor

private struct MockSubscriptionStatusProvider: AppActorStoreKitSubscriptionStatusProviding {
    let handler: @Sendable (Set<String>) async -> [AppActorSubscriptionStatusSnapshot]

    func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot] {
        await handler(subscriptionGroupIds)
    }
}

private struct MockRevocableTx: AppActorRevocableTransaction {
    let id: Int
    let revocationDate: Date?
}

@MainActor
final class LifecycleSyncTests: XCTestCase {

    private var appactor: AppActor!
    private var mockClient: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        mockClient = MockPaymentClient()
        storage = InMemoryPaymentStorage()
    }

    override func tearDown() async throws {
        await appactor.reset()
        try await super.tearDown()
    }

    // MARK: - 1. Subscription Status Signals

    func testSubscriptionStatusSignalsDetectCancellationGraceRetryAndDowngrade() {
        let cancelled = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_1",
            transactionId: "tx_1",
            originalTransactionId: "orig_1",
            productId: "com.app.annual",
            jwsRepresentation: "jws_1",
            state: .subscribed,
            willAutoRenew: false,
            autoRenewPreference: "com.app.annual",
            isRevoked: false
        )
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertFalse(cancelled.hasScheduledPlanChange)
        XCTAssertTrue(cancelled.hasLifecycleAlert)

        let grace = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_1",
            transactionId: "tx_2",
            originalTransactionId: "orig_2",
            productId: "com.app.monthly",
            jwsRepresentation: "jws_2",
            state: .inGracePeriod,
            willAutoRenew: true,
            autoRenewPreference: "com.app.monthly",
            isRevoked: false
        )
        XCTAssertTrue(grace.isInGracePeriod)
        XCTAssertTrue(grace.hasLifecycleAlert)

        let retry = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_1",
            transactionId: "tx_3",
            originalTransactionId: "orig_3",
            productId: "com.app.monthly",
            jwsRepresentation: "jws_3",
            state: .inBillingRetryPeriod,
            willAutoRenew: true,
            autoRenewPreference: nil,
            isRevoked: false
        )
        XCTAssertTrue(retry.isInBillingRetry)
        XCTAssertTrue(retry.hasLifecycleAlert)

        let downgrade = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_1",
            transactionId: "tx_4",
            originalTransactionId: "orig_4",
            productId: "com.app.pro.annual",
            jwsRepresentation: "jws_4",
            state: .subscribed,
            willAutoRenew: true,
            autoRenewPreference: "com.app.basic.monthly",
            isRevoked: false
        )
        XCTAssertFalse(downgrade.isCancelled)
        XCTAssertTrue(downgrade.hasScheduledPlanChange)
        XCTAssertTrue(downgrade.hasLifecycleAlert)

        let changed = AppActorSubscriptionStatusSyncCoordinator.changedSnapshots(
            [cancelled, grace],
            previousFingerprints: [cancelled.originalTransactionId: cancelled.fingerprint]
        )
        XCTAssertEqual(changed, [grace], "Only unchanged fingerprints should be filtered out")
    }

    // MARK: - 2. Subscription Status Coordinator + Cooldown + Revocations

    func testSubscriptionStatusCoordinatorSyncsChangedStatesAndThrottlesCooldown() async throws {
        let initialSnapshot = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_1",
            transactionId: "tx_100",
            originalTransactionId: "orig_100",
            productId: "com.app.pro",
            jwsRepresentation: "jws_100",
            state: .subscribed,
            willAutoRenew: true,
            autoRenewPreference: "com.app.pro",
            isRevoked: false
        )
        let cancelledSnapshot = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_1",
            transactionId: "tx_100",
            originalTransactionId: "orig_100",
            productId: "com.app.pro",
            jwsRepresentation: "jws_100",
            state: .subscribed,
            willAutoRenew: false,
            autoRenewPreference: "com.app.pro",
            isRevoked: false
        )

        final class Box: @unchecked Sendable {
            var current: [AppActorSubscriptionStatusSnapshot] = []
        }
        let box = Box()
        box.current = [initialSnapshot]

        let revokedTx = AppActorSilentSyncTransaction(
            transactionId: "tx_rev_9",
            originalTransactionId: "orig_9",
            productId: "com.app.coins",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_rev_9"
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: { nil },
            appTransactionHandler: { nil },
            revokedTransactionsHandler: { [revokedTx] }
        )

        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: mockClient)
        let customerManager = AppActorCustomerManager(client: mockClient, etagManager: AppActorETagManager())
        let coordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: MockSubscriptionStatusProvider { _ in box.current },
            minimumSyncInterval: 60
        )

        // First sync uploads active status + un-ledgered revocation
        _ = await coordinator.syncIfNeeded(
            appUserId: "user_sync",
            knownGroupIds: ["grp_1"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: false
        )
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
        XCTAssertEqual(mockClient.postRestoreCalls[0].sourceIntent, "sync")
        XCTAssertEqual(Set(mockClient.postRestoreCalls[0].transactions.map(\.transactionId)), ["tx_100", "tx_rev_9"])
        XCTAssertTrue(queueStore.isPosted(key: "user_sync:apple:tx_rev_9:revoked"))

        // Second call within 60s cooldown is throttled even when state flips
        box.current = [cancelledSnapshot]
        _ = await coordinator.syncIfNeeded(
            appUserId: "user_sync",
            knownGroupIds: ["grp_1"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: false
        )
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1, "Cooldown should throttle rapid foreground calls")

        // Force / post-cooldown sync detects cancelled transition & skips already-ledgered revocation
        _ = await coordinator.syncIfNeeded(
            appUserId: "user_sync",
            knownGroupIds: ["grp_1"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: true
        )
        XCTAssertEqual(mockClient.postRestoreCalls.count, 2)
        XCTAssertEqual(mockClient.postRestoreCalls[1].transactions.map(\.transactionId), ["tx_100"])
    }

    // MARK: - 3. Platform Lifecycle Observers & Throttled Sweep

    func testLifecycleObserversRegisterOnMacOSAndCleanUpOnReset() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_lifecycle",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        XCTAssertTrue(try appactor.configureInternal(config, testClient: mockClient))
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        XCTAssertEqual(appactor.lifecycleObservers.count, 2, "macOS should register didResignActive + didBecomeActive observers")
        #endif

        await appactor.reset()
        XCTAssertTrue(appactor.lifecycleObservers.isEmpty, "reset() must remove all lifecycle observers")
    }

    func testSweepLeavesUnverifiedTransactionsUnfinished() {
        let tx = MockRevocableTx(id: 5, revocationDate: nil)
        XCTAssertNil(AppActorTransactionWatcher.verifiedForSweep(.unverified(tx, .invalidSignature)))
        XCTAssertEqual(AppActorTransactionWatcher.verifiedForSweep(.verified(tx))?.id, tx.id)
    }

    func testTransactionWatcherSweepUnfinishedThrottlesRapidForegroundCalls() async {
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: mockClient)
        let watcher = AppActorTransactionWatcher(
            processor: processor,
            storage: storage,
            silentSyncFetcher: MockStoreKitSilentSyncFetcher()
        )

        let now = Date()
        let first = await watcher.sweepUnfinishedIfNeeded(minimumInterval: 60, now: now)
        let second = await watcher.sweepUnfinishedIfNeeded(minimumInterval: 60, now: now.addingTimeInterval(5))
        let third = await watcher.sweepUnfinishedIfNeeded(minimumInterval: 60, now: now.addingTimeInterval(65))

        XCTAssertTrue(first)
        XCTAssertFalse(second, "Rapid second foreground return must be throttled")
        XCTAssertTrue(third, "Sweep must run again once cooldown elapses")
    }

    // MARK: - 4. StoreKitSilentSyncFetcher Revoked Visibility

    func testRevokedCandidatesCollectsAllVerifiedRevocations() async {
        let refunded1 = MockRevocableTx(id: 10, revocationDate: Date())
        let active = MockRevocableTx(id: 11, revocationDate: nil)
        let refunded2 = MockRevocableTx(id: 12, revocationDate: Date())

        let stream = AsyncStream<VerificationResult<MockRevocableTx>> { continuation in
            continuation.yield(.verified(refunded1))
            continuation.yield(.unverified(MockRevocableTx(id: 99, revocationDate: Date()), .invalidSignature))
            continuation.yield(.verified(active))
            continuation.yield(.verified(refunded2))
            continuation.finish()
        }

        let collected = await AppActorStoreKitSilentSyncFetcher.revokedCandidates(in: stream)
        let ids = collected.compactMap { result -> Int? in
            guard case .verified(let tx) = result else { return nil }
            return tx.id
        }
        XCTAssertEqual(ids, [10, 12])
    }

    func testSyncPurchasesIncludesUnledgeredRevokedTransactions() async throws {
        let revokedTx = AppActorSilentSyncTransaction(
            transactionId: "tx_refunded",
            originalTransactionId: "orig_refunded",
            productId: "com.app.pro",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_refunded"
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: { nil },
            appTransactionHandler: { nil },
            revokedTransactionsHandler: { [revokedTx] }
        )

        let queueStore = InMemoryPaymentQueueStore()
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_rev_sync",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: mockClient,
            storage: storage,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )

        _ = try await appactor.syncPurchases()
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
        XCTAssertEqual(mockClient.postRestoreCalls[0].sourceIntent, "sync")
        XCTAssertEqual(mockClient.postRestoreCalls[0].transactions.map(\.transactionId), ["tx_refunded"])

        let userId = try XCTUnwrap(appactor.appUserId)
        XCTAssertTrue(queueStore.isPosted(key: "\(userId):apple:tx_refunded:revoked"))

        // Subsequent syncPurchases with same revoked transaction does not keep reposting it
        _ = try await appactor.syncPurchases()
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
    }

    func testConflictStatusAndCrossAccountAppAccountTokenDoNotLoopForegroundSync() async throws {
        let tokenA = UUID()
        let tokenB = UUID()
        XCTAssertTrue(AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(transactionAppAccountToken: tokenA, expectedAppAccountToken: tokenA))
        XCTAssertTrue(AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(transactionAppAccountToken: nil, expectedAppAccountToken: tokenA))
        XCTAssertFalse(AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(transactionAppAccountToken: tokenB, expectedAppAccountToken: tokenA))

        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: mockClient)
        let customerManager = AppActorCustomerManager(client: mockClient, etagManager: AppActorETagManager())
        let conflictSnapshot = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_conflict",
            transactionId: "tx_conflict_1",
            originalTransactionId: "orig_conflict_1",
            productId: "com.app.pro",
            jwsRepresentation: "jws_conflict_1",
            state: .subscribed,
            willAutoRenew: false,
            autoRenewPreference: nil,
            isRevoked: false
        )
        let revokedConflict = AppActorSilentSyncTransaction(
            transactionId: "tx_conflict_rev_2",
            originalTransactionId: "orig_conflict_rev_2",
            productId: "com.app.pro",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_conflict_rev_2"
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: { nil },
            appTransactionHandler: { nil },
            revokedTransactionsHandler: { [revokedConflict] }
        )

        mockClient.postRestoreHandler = { request in
            AppActorRestoreResult(
                customerInfo: AppActorCustomerInfo(appUserId: request.appUserId),
                restoredCount: 0,
                transferred: false,
                recordedTransactionIds: [],
                conflictTransactionIds: ["tx_conflict_1", "tx_conflict_rev_2"],
                requestId: "req_conflict",
                customerETag: nil,
                signatureVerified: true
            )
        }

        let coordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: MockSubscriptionStatusProvider { _ in [conflictSnapshot] },
            minimumSyncInterval: 0
        )

        _ = await coordinator.syncIfNeeded(
            appUserId: "user_conflict",
            expectedAppAccountToken: tokenA,
            knownGroupIds: ["grp_conflict"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: true
        )
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
        XCTAssertTrue(queueStore.isPosted(key: "user_conflict:apple:tx_conflict_rev_2:revoked"))

        // Second sync with same conflict state must NOT keep hitting /v1/payment/restore/apple
        _ = await coordinator.syncIfNeeded(
            appUserId: "user_conflict",
            expectedAppAccountToken: tokenA,
            knownGroupIds: ["grp_conflict"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: true
        )
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1, "Conflict outcomes must settle fingerprint & revocation ledger so foreground sync does not loop every 60s")
    }

    func testSyncIfNeededDiscardsResultsAndDoesNotMutateFingerprintsOrCacheAfterIdentitySwitch() async throws {
        final class AtomicBool: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Bool
            init(_ value: Bool) { self.value = value }
            func get() -> Bool { lock.withLock { value } }
            func set(_ newValue: Bool) { lock.withLock { value = newValue } }
        }

        let isCurrent = AtomicBool(true)
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: mockClient)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorSyncIdentitySwitch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let customerManager = AppActorCustomerManager(client: mockClient, etagManager: etagManager)

        let cancelledSnapshot = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_switch",
            transactionId: "tx_switch_1",
            originalTransactionId: "orig_switch_1",
            productId: "com.app.pro",
            jwsRepresentation: "jws_switch_1",
            state: .subscribed,
            willAutoRenew: false,
            autoRenewPreference: nil,
            isRevoked: false
        )
        let revokedTx = AppActorSilentSyncTransaction(
            transactionId: "tx_switch_rev",
            originalTransactionId: "orig_switch_rev",
            productId: "com.app.pro",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_switch_rev"
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: { nil },
            appTransactionHandler: { nil },
            revokedTransactionsHandler: { [revokedTx] }
        )
        mockClient.postRestoreHandler = { request in
            // Flip identity while postRestore is awaiting
            isCurrent.set(false)
            return AppActorRestoreResult(
                customerInfo: AppActorCustomerInfo(
                    entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
                    appUserId: request.appUserId
                ),
                restoredCount: 1,
                transferred: false,
                recordedTransactionIds: ["tx_switch_1", "tx_switch_rev"],
                requestId: "req_switch",
                customerETag: "etag_old",
                signatureVerified: true
            )
        }

        let coordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: MockSubscriptionStatusProvider { _ in [cancelledSnapshot] },
            minimumSyncInterval: 0
        )

        let result = await coordinator.syncIfNeeded(
            appUserId: "user_old",
            knownGroupIds: ["grp_switch"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: true,
            isIdentityCurrent: { isCurrent.get() }
        )

        XCTAssertNil(result)
        XCTAssertNil(storage.string(forKey: AppActorSubscriptionStatusSyncCoordinator.fingerprintsStorageKey(appUserId: "user_old")))
        XCTAssertFalse(queueStore.isPosted(key: "user_old:apple:tx_switch_rev:revoked"))
        let resurrected = await customerManager.cachedInfo(appUserId: "user_old")
        XCTAssertNil(resurrected, "Old user customer cache must not be resurrected after identity switch")
    }

    func testSubscriptionStatusSyncLogsDetailTimingWithoutLeakingSecrets() async {
        let previousLevel = AppActorLogger.level
        let collector = LockedLogCollector()
        AppActorLogger.level = .debug
        AppActorLogger.testSink = { level, message in
            collector.append(level: level, message: message)
        }
        defer {
            AppActorLogger.testSink = nil
            AppActorLogger.level = previousLevel
        }

        let accountToken = UUID()
        let statusJWS = "secret_jws_status_token"
        let revokedJWS = "secret_jws_revoked_token"
        let snapshot = AppActorSubscriptionStatusSnapshot(
            groupId: "grp_log",
            transactionId: "tx_log_status",
            originalTransactionId: "orig_log_status",
            productId: "com.app.pro",
            jwsRepresentation: statusJWS,
            state: .subscribed,
            willAutoRenew: false,
            autoRenewPreference: "com.app.pro",
            isRevoked: false
        )
        let revokedTx = AppActorSilentSyncTransaction(
            transactionId: "tx_log_rev",
            originalTransactionId: "orig_log_rev",
            productId: "com.app.pro",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: revokedJWS
        )
        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: { nil },
            appTransactionHandler: { nil },
            revokedTransactionsHandler: { [revokedTx] }
        )
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: mockClient)
        let customerManager = AppActorCustomerManager(client: mockClient, etagManager: AppActorETagManager())
        let coordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: MockSubscriptionStatusProvider { _ in [snapshot] },
            minimumSyncInterval: 0
        )

        _ = await coordinator.syncIfNeeded(
            appUserId: "user_log_test",
            expectedAppAccountToken: accountToken,
            knownGroupIds: ["grp_log"],
            silentSyncFetcher: fetcher,
            client: mockClient,
            processor: processor,
            customerManager: customerManager,
            force: true
        )

        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)
        XCTAssertTrue(queueStore.isPosted(key: "user_log_test:apple:tx_log_rev:revoked"))

        let logs = collector.snapshot().map(\.message)
        let detailLogs = logs.filter { $0.contains("subscriptionStatusSync/detail:") }
        XCTAssertEqual(detailLogs.count, 1)
        let detail = detailLogs[0]
        XCTAssertTrue(detail.contains("statusSnapshots="))
        XCTAssertTrue(detail.contains("revokedScan="))
        XCTAssertTrue(detail.contains("restorePost="))
        XCTAssertTrue(detail.contains("changed=1"))
        XCTAssertTrue(detail.contains("revoked=1"))
        for secret in [statusJWS, revokedJWS, "user_log_test", accountToken.uuidString] {
            XCTAssertFalse(detail.contains(secret), "Detail log must not leak sensitive value")
        }
    }

    func testAnonymousToLoggedInPreviousTokensPassedToSilentSyncAndRevocation() async throws {
        let anonId = "appactor-anon-123"
        let userId = "user_logged_in_456"
        let anonToken = InMemoryPaymentStorage.deterministicAppAccountToken(for: anonId)
        let ownerToken = InMemoryPaymentStorage.deterministicAppAccountToken(for: userId)
        let unrelatedToken = UUID()

        XCTAssertTrue(
            AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(
                transactionAppAccountToken: anonToken,
                expectedAppAccountToken: ownerToken,
                previousTokens: [anonToken]
            )
        )
        XCTAssertFalse(
            AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(
                transactionAppAccountToken: unrelatedToken,
                expectedAppAccountToken: ownerToken,
                previousTokens: [anonToken]
            )
        )

        storage.set(anonId, forKey: AppActorPaymentStorageKey.appUserId)
        storage.setFoldedAnonymousAppUser((anonymousId: anonId, into: userId))
        storage.bindLoginToken(from: anonId, to: userId)
        XCTAssertEqual(storage.previousTokens(for: ownerToken), [anonToken])

        let capturedStatusTokens = LockedTokenBox()
        let capturedRevokedTokens = LockedTokenBox()
        struct CapturingStatusProvider: AppActorStoreKitSubscriptionStatusProviding {
            let box: LockedTokenBox
            func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot] { [] }
            func collectStatusSnapshots(
                subscriptionGroupIds: Set<String>,
                expectedAppAccountToken: UUID?,
                previousTokens: Set<UUID>
            ) async -> [AppActorSubscriptionStatusSnapshot] {
                box.set(previousTokens)
                return []
            }
        }
        struct CapturingSilentSyncFetcher: AppActorStoreKitSilentSyncFetcherProtocol {
            let box: LockedTokenBox
            func firstVerifiedTransaction() async -> AppActorSilentSyncTransaction? { nil }
            func appTransaction() async -> AppActorSilentSyncAppTransaction? { nil }
            func revokedTransactions(
                expectedAppAccountToken: UUID?,
                previousTokens: Set<UUID>
            ) async -> [AppActorSilentSyncTransaction] {
                box.set(previousTokens)
                return []
            }
        }

        let coordinator = AppActorSubscriptionStatusSyncCoordinator(
            storage: storage,
            statusProvider: CapturingStatusProvider(box: capturedStatusTokens),
            minimumSyncInterval: 0
        )
        let customerManager = AppActorCustomerManager(client: mockClient, etagManager: AppActorETagManager())
        _ = await coordinator.syncIfNeeded(
            appUserId: userId,
            expectedAppAccountToken: ownerToken,
            knownGroupIds: ["grp_1"],
            silentSyncFetcher: CapturingSilentSyncFetcher(box: capturedRevokedTokens),
            client: mockClient,
            processor: nil,
            customerManager: customerManager,
            force: true
        )

        XCTAssertEqual(capturedStatusTokens.get(), [anonToken])
        XCTAssertEqual(capturedRevokedTokens.get(), [anonToken])
    }
}

private final class LockedTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: Set<UUID> = []
    func set(_ value: Set<UUID>) { lock.withLock { tokens = value } }
    func get() -> Set<UUID> { lock.withLock { tokens } }
}
