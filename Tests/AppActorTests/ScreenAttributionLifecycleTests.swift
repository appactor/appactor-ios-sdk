import CryptoKit
import Foundation
import XCTest
@_spi(AppActorScreens) @testable import AppActor

final class ScreenAttributionLifecycleTests: XCTestCase {
    private let fullContext = AppActorScreenContext(
        placementId: "paywall_main",
        campaignId: "00000000-0000-7000-8000-000000000101",
        variantId: "00000000-0000-7000-8000-000000000201",
        splitVersion: 4,
        presentationId: "pres-attr-1",
        screenId: "pw_annual",
        revisionId: "00000000-0000-7000-8000-000000000301",
        buildId: "00000000-0000-7000-8000-000000000401",
        environment: "production",
        packageKey: "annual_pro",
        stepId: "checkout"
    )

    @MainActor
    func testResolveScreenContextForPurchaseFillsPackageKeyAndStripsPreview() {
        let withoutPackageKey = AppActorScreenContext(
            placementId: fullContext.placementId,
            campaignId: fullContext.campaignId,
            variantId: fullContext.variantId,
            splitVersion: fullContext.splitVersion,
            presentationId: fullContext.presentationId,
            screenId: fullContext.screenId,
            revisionId: fullContext.revisionId,
            buildId: fullContext.buildId,
            environment: fullContext.environment,
            packageKey: nil,
            stepId: fullContext.stepId
        )
        let filled = AppActor.resolveScreenContextForPurchase(withoutPackageKey, packageLookupKey: "annual_pro")
        XCTAssertEqual(filled, fullContext)

        let preserved = AppActor.resolveScreenContextForPurchase(fullContext, packageLookupKey: "monthly_basic")
        XCTAssertEqual(preserved?.packageKey, "annual_pro")

        for blank in ["", "   ", "\t\n"] {
            let blankPackageKey = AppActorScreenContext(
                placementId: fullContext.placementId,
                campaignId: fullContext.campaignId,
                variantId: fullContext.variantId,
                splitVersion: fullContext.splitVersion,
                presentationId: fullContext.presentationId,
                screenId: fullContext.screenId,
                revisionId: fullContext.revisionId,
                buildId: fullContext.buildId,
                environment: fullContext.environment,
                packageKey: blank,
                stepId: fullContext.stepId
            )
            XCTAssertEqual(
                AppActor.resolveScreenContextForPurchase(blankPackageKey, packageLookupKey: "annual_pro"),
                fullContext,
                "Expected blank packageKey '\(blank)' to fall back to package.lookupKey"
            )
            XCTAssertNil(
                AppActor.resolveScreenContextForPurchase(blankPackageKey, packageLookupKey: nil)?.packageKey,
                "Expected blank packageKey '\(blank)' with nil lookupKey to normalize to nil"
            )
        }

        for previewEnv in ["preview", "PREVIEW", "Preview"] {
            let preview = AppActorScreenContext(
                placementId: "pw",
                screenId: "s1",
                environment: previewEnv,
                packageKey: "annual_pro"
            )
            XCTAssertNil(AppActor.resolveScreenContextForPurchase(preview, packageLookupKey: "annual_pro"))
        }
        XCTAssertNil(AppActor.resolveScreenContextForPurchase(nil, packageLookupKey: "annual_pro"))
    }

    @MainActor
    func testIdentitySwitchAndResetDuringUncachedProductLookupAbortPurchase() async throws {
        let appactor = AppActor.shared
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenAttrIdentity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let package = AppActorPackage(
            id: "pkg_annual",
            lookupKey: "annual_pro",
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "com.test.annual",
            localizedPriceString: "$49.99",
            offeringId: "default",
            displayName: "Annual",
            metadata: nil,
            position: 0,
            price: 49.99,
            currencyCode: "USD",
            productType: "subscription",
            productName: "Annual Pro",
            productDescription: nil
        )

        func configureTestSession() -> (
            client: MockPaymentClient,
            storage: InMemoryPaymentStorage,
            queueStore: InMemoryPaymentQueueStore,
            fetcher: MockStoreKitProductFetcher
        ) {
            let client = MockPaymentClient()
            let storage = InMemoryPaymentStorage()
            storage.setAppUserId("user_a")
            let queueStore = InMemoryPaymentQueueStore()
            let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
            let fetcher = MockStoreKitProductFetcher()
            let offeringsManager = AppActorOfferingsManager(
                client: client,
                productFetcher: fetcher,
                etagManager: etagManager
            )
            appactor.configureForTesting(
                config: AppActorPaymentConfiguration(
                    apiKey: "pk_test_attr_identity",
                    baseURL: URL(string: "https://api.test.appactor.com")!
                ),
                client: client,
                storage: storage,
                etagManager: etagManager,
                offeringsManager: offeringsManager,
                paymentQueueStore: queueStore
            )
            return (client, storage, queueStore, fetcher)
        }

        // Case A: logIn() switches buyer while uncached product lookup is suspended.
        let loginCase = configureTestSession()
        let loginLookupStarted = expectation(description: "product lookup started before logIn")
        let releaseLoginLookup = AsyncSignal()
        loginCase.fetcher.fetchHandler = { _ in
            loginLookupStarted.fulfill()
            await releaseLoginLookup.wait()
            return [:]
        }

        let loginPurchaseTask = Task { @MainActor in
            try await appactor.purchasePackageForScreens(package: package, screenContext: self.fullContext)
        }
        await fulfillment(of: [loginLookupStarted], timeout: 2.0)

        _ = try await appactor.logIn(newAppUserId: "user_b")
        await releaseLoginLookup.signal()

        do {
            _ = try await loginPurchaseTask.value
            XCTFail("Expected STATE_CHANGED after logIn during uncached product lookup")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, AppActorError.stateChangedDuringOperation.code)
        }
        XCTAssertTrue(loginCase.queueStore.snapshot().isEmpty)
        XCTAssertTrue(loginCase.client.postReceiptCalls.isEmpty)
        XCTAssertTrue(
            loginCase.storage.allKeys().filter { $0.contains(AppActorPaymentStorageKey.pendingPurchaseContexts) }.isEmpty
        )
        await appactor.reset()

        // Case B: reset() ends session while uncached product lookup is suspended.
        let resetCase = configureTestSession()
        let resetLookupStarted = expectation(description: "product lookup started before reset")
        let releaseResetLookup = AsyncSignal()
        resetCase.fetcher.fetchHandler = { _ in
            resetLookupStarted.fulfill()
            await releaseResetLookup.wait()
            return [:]
        }

        let resetPurchaseTask = Task { @MainActor in
            try await appactor.purchasePackageForScreens(package: package, screenContext: self.fullContext)
        }
        await fulfillment(of: [resetLookupStarted], timeout: 2.0)

        await appactor.reset()
        await releaseResetLookup.signal()

        do {
            _ = try await resetPurchaseTask.value
            XCTFail("Expected notConfigured after reset during uncached product lookup")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notConfigured)
        }
    }

    func testPendingPurchaseContextPreservesAll10FieldsAndOriginalUserAcrossRelaunchAndLogin() async throws {
        let storage = InMemoryPaymentStorage()
        let token = UUID()
        let startedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let completedAt = startedAt.addingTimeInterval(3_600)

        let purchaseContext = AppActorClientPurchaseContext.purchaseAttempt(
            startedAt: startedAt,
            attemptId: UUID(),
            screenContext: fullContext
        )

        var firstSession = AppActorPendingPurchaseContextBuffer(storage: storage)
        firstSession.append(
            purchaseContext,
            productId: "com.test.annual",
            appUserId: "user_origin",
            appAccountToken: token,
            recordedAt: startedAt
        )

        // Simulate logIn switching current user to a new identity.
        storage.setAppUserId("user_after_login")

        // Reload buffer in a fresh session (interrupted Ask-to-Buy completion).
        var secondSession = AppActorPendingPurchaseContextBuffer(storage: storage)
        let matched = try XCTUnwrap(secondSession.consume(
            productId: "com.test.annual",
            appAccountToken: token,
            observedAt: completedAt,
            deliverySource: .transactionUpdates,
            transactionPurchaseDate: completedAt
        ))
        XCTAssertEqual(matched.appUserId, "user_origin")
        XCTAssertEqual(matched.context.screenContext, fullContext)
        XCTAssertEqual(matched.context.clientDeliverySource, .transactionUpdates)

        // Unrelated external transaction with another token must NOT inherit any screenContext.
        let external = secondSession.consume(
            productId: "com.test.annual",
            appAccountToken: UUID(),
            observedAt: completedAt,
            deliverySource: .transactionUpdates,
            transactionPurchaseDate: completedAt
        )
        XCTAssertNil(external)

        // Legacy persisted ClientPurchaseContext without screenContext decodes cleanly as nil.
        let legacyJSON = Data(#"{"clientObservedAt":1700000000,"clientDeliverySource":"purchase_flow","sdkOriginated":true,"sdkVersion":"0.0.8"}"#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decodedLegacy = try decoder.decode(AppActorClientPurchaseContext.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.screenContext)
    }

    func testReceiptPostRetainsAll10FieldsAcrossRetryWhileUnrelatedFlowsStayNil() async throws {
        let store = InMemoryPaymentQueueStore()
        let client = MockPaymentClient()
        let processor = AppActorPaymentProcessor(store: store, client: client)

        var attempt = 0
        client.postReceiptHandler = { _ in
            attempt += 1
            if attempt == 1 {
                throw AppActorError.serverError(httpStatus: 500, code: "INTERNAL", message: "boom", details: nil, requestId: nil)
            }
            return AppActorReceiptPostResponse(status: "ok", requestId: "req-ok")
        }

        let purchaseContext = AppActorClientPurchaseContext.purchaseAttempt(
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            attemptId: UUID(),
            screenContext: fullContext
        )

        var screenItem = AppActorPaymentQueueItem.fixture(
            key: "apple:1001",
            transactionId: "1001",
            appUserId: "user_origin",
            source: .purchase
        )
        screenItem.screenContext = fullContext
        screenItem.clientPurchaseContext = purchaseContext

        // Merge with a later sweep carrying a new user and nil screenContext: original snapshot & user remain immutable.
        var laterSweep = AppActorPaymentQueueItem.fixture(
            key: "apple:1001",
            transactionId: "1001",
            appUserId: "user_after_login",
            source: .sweep
        )
        laterSweep.clientPurchaseContext = AppActorClientPurchaseContext.forQueueSource(.sweep)
        screenItem.mergeFrom(laterSweep)

        XCTAssertEqual(screenItem.appUserId, "user_origin")
        XCTAssertEqual(screenItem.screenContext, fullContext)
        XCTAssertEqual(screenItem.clientPurchaseContext?.screenContext, fullContext)

        store.upsert(screenItem)

        // Attempt 1 fails with 500 -> stays queued with immutable context.
        await processor.drainAll()
        var queued = try XCTUnwrap(store.snapshot().first { $0.key == "apple:1001" })
        XCTAssertEqual(queued.attemptCount, 1)
        XCTAssertEqual(queued.appUserId, "user_origin")
        XCTAssertEqual(queued.screenContext, fullContext)
        queued.nextRetryAt = Date(timeIntervalSince1970: 0)
        store.update(queued)

        // Unrelated regular purchase, external update, and restore items enqueued right after must have screenContext == nil.
        let regularItem = AppActorPaymentQueueItem.fixture(
            key: "apple:1002",
            transactionId: "1002",
            appUserId: "user_after_login",
            source: .purchase
        )
        let restoreItem = AppActorPaymentQueueItem.fixture(
            key: "apple:1003",
            transactionId: "1003",
            appUserId: "user_after_login",
            source: .restore
        )
        let externalItem = AppActorPaymentQueueItem.fixture(
            key: "apple:1004",
            transactionId: "1004",
            appUserId: "user_after_login",
            source: .transactionUpdates
        )
        store.upsert(regularItem)
        store.upsert(restoreItem)
        store.upsert(externalItem)

        await processor.drainAll()

        let requests = client.postReceiptCalls
        let screenRequests = requests.filter { $0.transactionId == "1001" }
        XCTAssertEqual(screenRequests.count, 2)
        for req in screenRequests {
            XCTAssertEqual(req.appUserId, "user_origin")
            XCTAssertEqual(req.screenContext, fullContext)
        }
        XCTAssertEqual(screenRequests[1].clientDeliverySource, "queue_retry")

        // Verify JSON encoding preserves exact camelCase keys.
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        let encoded = try encoder.encode(screenRequests[1])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let encodedContext = try XCTUnwrap(json["screenContext"] as? [String: Any])
        XCTAssertEqual(Set(encodedContext.keys), Set([
            "placementId", "campaignId", "variantId", "splitVersion",
            "presentationId", "screenId", "revisionId", "buildId",
            "environment", "packageKey", "stepId"
        ]))

        for txId in ["1002", "1003", "1004"] {
            let req = try XCTUnwrap(requests.first { $0.transactionId == txId })
            XCTAssertNil(req.screenContext, "Expected nil screenContext for unrelated tx \(txId)")
        }

        // Direct non-screen helper contexts never carry screenContext.
        XCTAssertNil(AppActorClientPurchaseContext.purchaseAttempt().screenContext)
        XCTAssertNil(AppActorClientPurchaseContext.restoreFlow().screenContext)
        XCTAssertNil(AppActorClientPurchaseContext.foregroundSync().screenContext)
    }

    @MainActor
    func testAttributedQueuedReceiptSurvivesBulkRestoreAndMarkPostedReconcile() async throws {
        let appactor = AppActor.shared
        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId("user_origin")
        let queueStore = InMemoryPaymentQueueStore()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreAttr-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let attributedCandidate = AppActorSilentSyncTransaction(
            transactionId: "7001",
            originalTransactionId: "7001",
            productId: "com.test.annual",
            bundleId: "com.test.app",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_attributed_7001"
        )
        let ordinaryCandidate = AppActorSilentSyncTransaction(
            transactionId: "7002",
            originalTransactionId: "7002",
            productId: "com.test.monthly",
            bundleId: "com.test.app",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_ordinary_7002"
        )

        var queuedAttributed = AppActorPaymentQueueItem.fixture(
            key: "apple:7001",
            transactionId: "7001",
            appUserId: "user_origin",
            source: .purchase
        )
        queuedAttributed.jws = attributedCandidate.jwsRepresentation
        queuedAttributed.screenContext = fullContext
        queuedAttributed.clientPurchaseContext = AppActorClientPurchaseContext.purchaseAttempt(
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            attemptId: UUID(),
            screenContext: fullContext
        )
        queueStore.upsert(queuedAttributed)

        let fetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: nil,
            appTransactionHandler: nil,
            revokedTransactionsHandler: { [attributedCandidate, ordinaryCandidate] }
        )
        client.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(status: "ok", requestId: "req-attr-receipt")
        }
        client.postRestoreHandler = { request in
            AppActorRestoreResult(
                customerInfo: AppActorCustomerInfo(appUserId: request.appUserId),
                restoredCount: request.transactions.count,
                transferred: false,
                recordedTransactionIds: Set(request.transactions.map(\.transactionId)),
                requestId: "req-bulk-restore",
                customerETag: "etag-restore",
                signatureVerified: false
            )
        }
        client.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req-cust", signatureVerified: false)
        }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        let offeringsManager = AppActorOfferingsManager(
            client: client,
            productFetcher: MockStoreKitProductFetcher(),
            etagManager: etagManager
        )
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_restore_attr",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: client,
            storage: storage,
            etagManager: etagManager,
            offeringsManager: offeringsManager,
            paymentQueueStore: queueStore,
            silentSyncFetcher: fetcher
        )

        // Defense-in-depth: markPostedAndReconcile must not wipe or ledger-skip an unposted attributed item.
        let attributedLedgerKey = AppActorPaymentQueueItem.makeLedgerKey(
            appUserId: "user_origin",
            transactionId: "7001",
            isRevoked: false
        )
        var ordinaryItem = AppActorPaymentQueueItem.fixture(
            key: "apple:7003",
            transactionId: "7003",
            appUserId: "user_origin",
            source: .restore
        )
        ordinaryItem.screenContext = nil
        queueStore.upsert(ordinaryItem)
        let ordinaryLedgerKey = ordinaryItem.ledgerKey
        await appactor.paymentProcessor?.markPostedAndReconcile(keys: [attributedLedgerKey, ordinaryLedgerKey])
        XCTAssertTrue(queueStore.snapshot().contains { $0.transactionId == "7001" })
        XCTAssertFalse(queueStore.isPosted(key: attributedLedgerKey))
        XCTAssertFalse(queueStore.snapshot().contains { $0.transactionId == "7003" })
        XCTAssertTrue(queueStore.isPosted(key: ordinaryLedgerKey))

        _ = try await appactor.restorePurchases()

        // Bulk restore contains only the unattributed transaction.
        XCTAssertEqual(client.postRestoreCalls.count, 1)
        XCTAssertEqual(client.postRestoreCalls[0].transactions.map(\.transactionId), ["7002"])

        // Attributed transaction was delivered via /receipt with all screenContext fields intact.
        let attrReceipt = try XCTUnwrap(client.postReceiptCalls.first { $0.transactionId == "7001" })
        XCTAssertEqual(attrReceipt.screenContext, fullContext)
        XCTAssertNil(client.postReceiptCalls.first { $0.transactionId == "7002" })

        await appactor.reset()

        // Also verify when ONLY an attributed receipt is present: bulk restore is skipped completely.
        let soloClient = MockPaymentClient()
        let soloStorage = InMemoryPaymentStorage()
        soloStorage.setAppUserId("user_origin")
        let soloQueue = InMemoryPaymentQueueStore()
        soloQueue.upsert(queuedAttributed)
        soloClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(status: "ok", requestId: "req-solo-attr")
        }
        soloClient.getCustomerHandler = { userId, _ in
            .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "req-solo-cust", signatureVerified: false)
        }
        let soloFetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: nil,
            appTransactionHandler: nil,
            revokedTransactionsHandler: { [attributedCandidate] }
        )
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: "pk_test_restore_attr_solo",
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: soloClient,
            storage: soloStorage,
            etagManager: etagManager,
            offeringsManager: offeringsManager,
            paymentQueueStore: soloQueue,
            silentSyncFetcher: soloFetcher
        )

        _ = try await appactor.restorePurchases()
        XCTAssertTrue(soloClient.postRestoreCalls.isEmpty)
        let soloReceipt = try XCTUnwrap(soloClient.postReceiptCalls.first { $0.transactionId == "7001" })
        XCTAssertEqual(soloReceipt.screenContext, fullContext)
        await appactor.reset()
    }

    @MainActor
    func testResetWipesProjectScreensDirectoryAndNotifiesHandlersWhileKeepingInstallId() async throws {
        let appactor = AppActor.shared
        let apiKey = "pk_test_reset_screens_\(UUID().uuidString)"
        let otherApiKey = "pk_test_reset_other_\(UUID().uuidString)"
        let apiKeySha = AppActor.sha256Hex(apiKey)
        let otherSha = AppActor.sha256Hex(otherApiKey)

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let screensRoot = support.appendingPathComponent("appactor/screens", isDirectory: true)
        let projectScreensDir = screensRoot.appendingPathComponent(apiKeySha, isDirectory: true)
        let projectProdDir = projectScreensDir.appendingPathComponent("production", isDirectory: true)
        let otherScreensDir = screensRoot.appendingPathComponent(otherSha, isDirectory: true)
        let installDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallIdKeep-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: projectScreensDir)
            try? FileManager.default.removeItem(at: otherScreensDir)
            try? FileManager.default.removeItem(at: installDir)
        }

        try FileManager.default.createDirectory(at: projectProdDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherScreensDir, withIntermediateDirectories: true)
        for filename in ["telemetry-queue.json", "assignments.json", "frequency.json"] {
            try Data("{\"stale\":true}".utf8).write(to: projectProdDir.appendingPathComponent(filename))
        }
        try Data("{\"keep\":true}".utf8).write(to: otherScreensDir.appendingPathComponent("telemetry-queue.json"))

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResetScreensCache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        appactor.configureForTesting(
            config: AppActorPaymentConfiguration(
                apiKey: apiKey,
                baseURL: URL(string: "https://api.test.appactor.com")!
            ),
            client: client,
            storage: storage,
            etagManager: etagManager,
            directory: installDir
        )
        let installIdBefore = try XCTUnwrap(appactor.paymentContext.installIdStore?.installId)

        let callbackHashes = NSLockBox<[String?]>([])
        let token = AppActor.registerScreensResetHandler { hash in
            callbackHashes.mutate { $0.append(hash) }
        }
        defer { AppActor.unregisterScreensResetHandler(token) }

        await appactor.reset()

        XCTAssertFalse(FileManager.default.fileExists(atPath: projectScreensDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherScreensDir.appendingPathComponent("telemetry-queue.json").path))
        XCTAssertEqual(callbackHashes.value, [apiKeySha])

        // Re-reading core installId from the same directory returns the exact same value.
        let installIdAfter = AppActorInstallIdStore(apiKey: apiKey, baseDirectory: installDir).installId
        XCTAssertEqual(installIdAfter, installIdBefore)
    }
}

private extension AppActor {
    static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private final class NSLockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        self.storage = value
    }

    var value: T {
        lock.withLock { storage }
    }

    func mutate(_ transform: (inout T) -> Void) {
        lock.withLock { transform(&storage) }
    }
}
