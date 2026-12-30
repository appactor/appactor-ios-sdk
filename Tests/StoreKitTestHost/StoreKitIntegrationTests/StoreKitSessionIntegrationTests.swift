import XCTest
import Combine
import StoreKit
import StoreKitTest
@_spi(AppActorPlugin) @testable import AppActor

@MainActor
final class StoreKitSessionIntegrationTests: XCTestCase {

    private enum ProductID {
        static let monthly = "com.appactor.test.monthly"
        static let annual = "com.appactor.test.annual"
        static let lifetime = "com.appactor.test.lifetime"
        static let coins100 = "com.appactor.test.coins100"
    }

    @MainActor private static var sharedTestSession: SKTestSession?

    private var appactor: AppActor!
    private var mockClient: SKTestPaymentClient!
    private var storage: SKTestInMemoryStorage!
    private var tempDirectory: URL!
    private var queueStore: AppActorAtomicJSONQueueStore!
    private var etagManager: AppActorETagManager!
    private var testSession: SKTestSession!
    private var cancellables: Set<AnyCancellable> = []

    override class func tearDown() {
        MainActor.assumeIsolated {
            sharedTestSession?.clearTransactions()
            sharedTestSession?.resetToDefaultState()
            sharedTestSession = nil
        }
        super.tearDown()
    }

    override func setUp() async throws {
        try await super.setUp()
        appactor = AppActor.shared
        await appactor.reset()

        if let existing = Self.sharedTestSession {
            testSession = existing
        } else {
            let configURL = try XCTUnwrap(
                Bundle(for: Self.self).url(forResource: "AppActorTestProducts", withExtension: "storekit"),
                "Missing AppActorTestProducts.storekit in test bundle"
            )
            let created = try SKTestSession(contentsOf: configURL)
            Self.sharedTestSession = created
            testSession = created
        }
        testSession.resetToDefaultState()
        if !testSession.allTransactions().isEmpty {
            testSession.clearTransactions()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        testSession.disableDialogs = true
        testSession.askToBuyEnabled = false

        let clearedBeforeTest = await waitUntil {
            await self.unfinishedTransactionIDs().isEmpty
        }
        XCTAssertTrue(clearedBeforeTest, "SKTestSession must start with no unfinished transactions")

        mockClient = SKTestPaymentClient()
        storage = SKTestInMemoryStorage()

        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorSKTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        let queueDir = tempDirectory.appendingPathComponent("queue", isDirectory: true)
        let cacheDir = tempDirectory.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        queueStore = AppActorAtomicJSONQueueStore(directory: queueDir)
        let diskStore = AppActorCacheDiskStore(directory: cacheDir)
        etagManager = AppActorETagManager(diskStore: diskStore)
        cancellables.removeAll()
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        await appactor.reset()
        testSession = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func configureSDK(
        appUserId: String = "sk_test_user",
        startWatcher: Bool = false
    ) async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_sk2_session",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            appUserId: appUserId
        )
        mockClient.getOfferingsHandler = { _ in
            .fresh(
                Self.makeTestOfferingsDTO(),
                eTag: "etag_sk_offerings",
                requestId: "req_sk_offerings",
                signatureVerified: true
            )
        }
        appactor.configureForTesting(
            config: config,
            client: mockClient,
            storage: storage,
            etagManager: etagManager,
            paymentQueueStore: queueStore
        )
        await appactor.wireReceiptCustomerInfoUpdateHandler()
        if startWatcher {
            await appactor.transactionWatcher?.start()
        }
    }

    private static func makeTestOfferingsDTO() -> AppActorOfferingsResponseDTO {
        let offering = AppActorOfferingDTO(
            id: "off_default",
            lookupKey: "default",
            displayName: "Default Offering",
            isCurrent: true,
            metadata: ["tier": "pro"],
            packages: [
                AppActorPackageDTO(
                    id: "pkg_monthly",
                    packageType: "monthly",
                    lookupKey: "monthly",
                    displayName: "Monthly Pro",
                    position: 1,
                    isActive: true,
                    metadata: nil,
                    products: [
                        AppActorProductRefDTO(
                            id: "prod_monthly",
                            storeProductId: ProductID.monthly,
                            productType: "subscription",
                            displayName: "Pro Monthly"
                        )
                    ]
                ),
                AppActorPackageDTO(
                    id: "pkg_annual",
                    packageType: "annual",
                    lookupKey: "annual",
                    displayName: "Annual Pro",
                    position: 2,
                    isActive: true,
                    metadata: nil,
                    products: [
                        AppActorProductRefDTO(
                            id: "prod_annual",
                            storeProductId: ProductID.annual,
                            productType: "subscription",
                            displayName: "Pro Annual"
                        )
                    ]
                ),
                AppActorPackageDTO(
                    id: "pkg_lifetime",
                    packageType: "lifetime",
                    lookupKey: "lifetime",
                    displayName: "Lifetime Pro",
                    position: 3,
                    isActive: true,
                    metadata: nil,
                    products: [
                        AppActorProductRefDTO(
                            id: "prod_lifetime",
                            storeProductId: ProductID.lifetime,
                            productType: "non_consumable",
                            displayName: "Lifetime Pro"
                        )
                    ]
                ),
                AppActorPackageDTO(
                    id: "pkg_coins",
                    packageType: "coins_100",
                    lookupKey: "coins_100",
                    displayName: "100 Coins",
                    position: 4,
                    isActive: true,
                    metadata: nil,
                    tokenAmount: 100,
                    products: [
                        AppActorProductRefDTO(
                            id: "prod_coins",
                            storeProductId: ProductID.coins100,
                            productType: "consumable",
                            displayName: "100 Coins"
                        )
                    ]
                )
            ]
        )

        return AppActorOfferingsResponseDTO(
            currentOffering: offering,
            offerings: [offering],
            productEntitlements: [
                ProductID.monthly: ["pro"],
                ProductID.annual: ["pro"],
                ProductID.lifetime: ["pro"]
            ]
        )
    }

    private func makeActiveProCustomerDTO(productId: String = ProductID.monthly) -> AppActorCustomerDTO {
        AppActorCustomerDTO(
            entitlements: [
                "pro": AppActorEntitlementDTO(
                    isActive: true,
                    productId: productId,
                    expiresAt: productId == ProductID.lifetime ? nil : "2099-01-01T00:00:00Z",
                    purchaseDate: "2026-12-09T00:00:00Z",
                    status: "active",
                    store: "app_store",
                    isSandbox: true
                )
            ],
            subscriptions: productId == ProductID.lifetime ? [:] : [
                productId: AppActorSubscriptionDTO(
                    productId: productId,
                    isActive: true,
                    expiresAt: "2099-01-01T00:00:00Z",
                    purchaseDate: "2026-12-09T00:00:00Z",
                    store: "app_store",
                    status: "active",
                    autoRenew: true,
                    isSandbox: true
                )
            ]
        )
    }

    private func makeActiveProCustomerInfo(
        appUserId: String,
        productId: String = ProductID.monthly
    ) -> AppActorCustomerInfo {
        AppActorCustomerInfo(
            dto: makeActiveProCustomerDTO(productId: productId),
            appUserId: appUserId,
            requestDate: "2026-12-09T00:00:00Z",
            requestId: "req_sk_customer"
        )
    }

    private func unfinishedTransactionIDs() async -> [UInt64] {
        var ids: [UInt64] = []
        for await result in Transaction.unfinished {
            if case .verified(let tx) = result {
                ids.append(tx.id)
            }
        }
        return ids
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Offerings Enrichment from .storekit Catalog

    func testOfferingsLoadsRealStoreKit2MetadataFromCatalog() async throws {
        await configureSDK()

        let offerings = try await appactor.offerings()
        let current = try XCTUnwrap(offerings.current)
        XCTAssertEqual(current.packages.count, 4)

        let monthly = try XCTUnwrap(current.monthly)
        XCTAssertEqual(monthly.storeProduct?.id, ProductID.monthly)
        XCTAssertEqual(monthly.price, Decimal(string: "9.99"))
        XCTAssertEqual(monthly.currencyCode, "USD")
        XCTAssertFalse(monthly.localizedPriceString.isEmpty)
        XCTAssertEqual(monthly.subscriptionPeriod, AppActorSubscriptionPeriod(value: 1, unit: .month))
        XCTAssertEqual(monthly.subscriptionGroupId, "21000001")
        let eligible = await monthly.checkIntroOfferEligibility()
        XCTAssertTrue(eligible)
        XCTAssertTrue(monthly.isEligibleForIntroOffer)
        XCTAssertEqual(monthly.introductoryOffer?.type, .introductory)
        XCTAssertEqual(monthly.introductoryOffer?.paymentMode, .freeTrial)
        XCTAssertEqual(monthly.introductoryOffer?.period, AppActorSubscriptionPeriod(value: 1, unit: .week))
        XCTAssertEqual(monthly.introductoryOffer?.periodCount, 1)

        let annual = try XCTUnwrap(current.annual)
        XCTAssertEqual(annual.storeProduct?.id, ProductID.annual)
        XCTAssertEqual(annual.price, Decimal(string: "79.99"))
        XCTAssertEqual(annual.subscriptionPeriod, AppActorSubscriptionPeriod(value: 1, unit: .year))
        XCTAssertEqual(annual.introductoryOffer?.paymentMode, .payUpFront)
        XCTAssertEqual(annual.introductoryOffer?.price, Decimal(string: "39.99"))

        let lifetime = try XCTUnwrap(current.lifetime)
        XCTAssertEqual(lifetime.storeProduct?.id, ProductID.lifetime)
        XCTAssertEqual(lifetime.price, Decimal(string: "49.99"))
        XCTAssertNil(lifetime.subscriptionPeriod)
        XCTAssertNil(lifetime.introductoryOffer)
        XCTAssertFalse(lifetime.isEligibleForIntroOffer)

        let coins = try XCTUnwrap(current.package(lookupKey: "coins_100"))
        XCTAssertEqual(coins.storeProduct?.id, ProductID.coins100)
        XCTAssertEqual(coins.price, Decimal(string: "1.99"))
        XCTAssertEqual(coins.tokenAmount, 100)
    }

    // MARK: - 2. Purchase Flow (JWS + Receipt POST + Finish + @Published CustomerInfo)

    func testPurchasePackageCompletesSK2TransactionPostsReceiptFinishesAndPublishesCustomerInfo() async throws {
        await configureSDK(appUserId: "sk_buyer_1", startWatcher: true)
        let offerings = try await appactor.offerings()
        let monthly = try XCTUnwrap(offerings.current?.monthly)

        var publishedSnapshots: [AppActorCustomerInfo] = []
        appactor.$customerInfo
            .dropFirst()
            .sink { publishedSnapshots.append($0) }
            .store(in: &cancellables)

        mockClient.postReceiptHandler = { [self] request in
            XCTAssertEqual(request.appUserId, "sk_buyer_1")
            XCTAssertEqual(request.productId, ProductID.monthly)
            XCTAssertEqual(request.sourceIntent, "purchase")
            let jws = try XCTUnwrap(request.signedTransactionInfo)
            let payload = try XCTUnwrap(AppActorASATransactionSupport.decodeJWSPayload(jws))
            XCTAssertEqual(payload["productId"] as? String, ProductID.monthly)
            let expectedToken = storage.appAccountToken?.uuidString.lowercased()
            XCTAssertEqual((payload["appAccountToken"] as? String)?.lowercased(), expectedToken)

            return AppActorReceiptPostResponse(
                status: "ok",
                customer: makeActiveProCustomerDTO(productId: ProductID.monthly),
                requestId: "req_purchase_ok",
                finishTransaction: true,
                signatureVerified: true
            )
        }

        let result = try await appactor.purchase(package: monthly)
        guard case .success(let customerInfo, let purchaseInfo) = result else {
            return XCTFail("Expected .success purchase result, got \(result)")
        }

        let info = try XCTUnwrap(purchaseInfo)
        XCTAssertTrue(customerInfo.hasActiveEntitlement("pro"))
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertTrue(publishedSnapshots.contains(where: { $0.hasActiveEntitlement("pro") }))
        XCTAssertEqual(info.productId, ProductID.monthly)
        XCTAssertFalse((info.transactionId ?? "").isEmpty)
        XCTAssertTrue(info.isSandbox)
        XCTAssertEqual(mockClient.postReceiptCalls.count, 1)
        XCTAssertEqual(queueStore.pendingCount(), 0)

        let cleared = await waitUntil {
            await self.unfinishedTransactionIDs().isEmpty
        }
        let remainingUnfinished = await unfinishedTransactionIDs()
        let sessionTxs = testSession.allTransactions().map { "\($0.identifier):\($0.productIdentifier):state=\($0.state.rawValue)" }
        XCTAssertTrue(
            cleared,
            "Verified & accepted transaction must be finished; remainingUnfinished=\(remainingUnfinished), sessionTxs=\(sessionTxs)"
        )
    }

    // MARK: - 3. Offline / Transient 503 -> .queued -> Drain Recovery

    func testTransient503PurchaseReturnsQueuedWithOfflineEntitlementAndRecoversOnDrain() async throws {
        await configureSDK(appUserId: "sk_offline_user", startWatcher: true)
        let offerings = try await appactor.offerings()
        let monthly = try XCTUnwrap(offerings.current?.monthly)

        mockClient.postReceiptHandler = { _ in
            throw AppActorError.serverError(
                httpStatus: 503,
                code: "BACKEND_UNAVAILABLE",
                message: "Temporary outage",
                details: nil,
                requestId: "req_503",
                retryAfterSeconds: 60
            )
        }

        let purchaseResult = try await appactor.purchase(package: monthly)
        guard case .queued(let offlineInfo, let purchaseInfo) = purchaseResult else {
            return XCTFail("Expected .queued result on 503, got \(purchaseResult)")
        }

        let derivedInfo = try XCTUnwrap(offlineInfo)
        XCTAssertTrue(derivedInfo.isComputedOffline)
        XCTAssertEqual(derivedInfo.verification, .verifiedOnDevice)
        XCTAssertTrue(derivedInfo.hasActiveEntitlement("pro"))
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertEqual(queueStore.pendingCount(), 1)
        XCTAssertEqual(mockClient.postReceiptCalls.count, 1)

        let txIdString = try XCTUnwrap(purchaseInfo?.transactionId)
        let txId = try XCTUnwrap(UInt64(txIdString))
        let unfinishedWhileQueued = await unfinishedTransactionIDs()
        XCTAssertTrue(
            unfinishedWhileQueued.contains(txId),
            "Queued purchase must remain unfinished in StoreKit until server accepts it"
        )

        // Recover backend, make queued item due deterministically without a hardcoded sleep, then drain.
        mockClient.postReceiptHandler = { [self] _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: makeActiveProCustomerDTO(productId: ProductID.monthly),
                requestId: "req_drain_ok",
                finishTransaction: true,
                signatureVerified: true
            )
        }
        mockClient.getCustomerHandler = { [self] appUserId, _ in
            .fresh(
                makeActiveProCustomerInfo(appUserId: appUserId, productId: ProductID.monthly),
                eTag: "etag_recovered",
                requestId: "req_cust_ok",
                signatureVerified: true
            )
        }

        var queuedItem = try XCTUnwrap(queueStore.snapshot().first { $0.transactionId == txIdString })
        queuedItem.nextRetryAt = Date(timeIntervalSinceNow: -1)
        queueStore.update(queuedItem)

        let refreshed = try await appactor.drainReceiptQueueAndRefreshCustomer()

        XCTAssertTrue(refreshed.hasActiveEntitlement("pro"))
        XCTAssertFalse(refreshed.isComputedOffline)
        XCTAssertEqual(queueStore.pendingCount(), 0)
        XCTAssertEqual(mockClient.postReceiptCalls.count, 2)

        let finishedAfterDrain = await waitUntil {
            !(await self.unfinishedTransactionIDs().contains(txId))
        }
        XCTAssertTrue(finishedAfterDrain, "Transaction must be finished once drain succeeds")
    }

    // MARK: - 4. Restore Purchases Collects Real Transaction.currentEntitlements

    func testRestorePurchasesCollectsCurrentEntitlementsAndPostsBulkRestore() async throws {
        await configureSDK(appUserId: "sk_restore_user")
        let boughtTx = try await testSession.buyProduct(identifier: ProductID.monthly)

        let appearedInEntitlements = await waitUntil {
            for await result in Transaction.currentEntitlements {
                if case .verified(let tx) = result, tx.id == boughtTx.id {
                    return true
                }
            }
            return false
        }
        XCTAssertTrue(appearedInEntitlements, "SKTestSession purchase should appear in Transaction.currentEntitlements")

        mockClient.postRestoreHandler = { [self] request in
            XCTAssertEqual(request.appUserId, "sk_restore_user")
            XCTAssertEqual(request.sourceIntent, "restore")
            let restoredItem = try XCTUnwrap(
                request.transactions.first(where: { $0.transactionId == String(boughtTx.id) })
            )
            XCTAssertEqual(restoredItem.jwsRepresentation.split(separator: ".").count, 3)
            let payload = try XCTUnwrap(AppActorASATransactionSupport.decodeJWSPayload(restoredItem.jwsRepresentation))
            XCTAssertEqual(payload["productId"] as? String, ProductID.monthly)
            return AppActorRestoreResult(
                customerInfo: makeActiveProCustomerInfo(appUserId: request.appUserId, productId: ProductID.monthly),
                restoredCount: request.transactions.count,
                transferred: false,
                recordedTransactionIds: Set(request.transactions.map(\.transactionId)),
                requestId: "req_restore_ok",
                customerETag: "etag_restore",
                signatureVerified: true
            )
        }

        let restoredInfo = try await appactor.restorePurchases()
        XCTAssertTrue(restoredInfo.hasActiveEntitlement("pro"))
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertEqual(mockClient.postRestoreCalls.count, 1)

        let finishedAfterRestore = await waitUntil {
            !(await self.unfinishedTransactionIDs().contains(boughtTx.id))
        }
        XCTAssertTrue(finishedAfterRestore, "Recorded restored transaction should be finished")
    }

    // MARK: - 5. Quiet syncPurchases() Without AppStore.sync()

    func testSyncPurchasesQuietlySyncsVerifiedSK2TransactionWithoutAppStoreSync() async throws {
        await configureSDK(appUserId: "sk_sync_user")
        appactor.paymentContext.appStoreSync = {
            XCTFail("syncPurchases() must not invoke AppStore.sync()")
        }

        let products = try await Product.products(for: [ProductID.lifetime])
        let lifetimeProduct = try XCTUnwrap(products.first)
        let skPurchaseResult = try await lifetimeProduct.purchase()
        guard case .success(.verified(let boughtTx)) = skPurchaseResult else {
            return XCTFail("Expected verified lifetime StoreKit purchase, got \(skPurchaseResult)")
        }
        await boughtTx.finish()

        let appearedInHistory = await waitUntil {
            for await entry in Transaction.all {
                if case .verified(let tx) = entry, tx.id == boughtTx.id {
                    return true
                }
            }
            return false
        }
        XCTAssertTrue(appearedInHistory, "Purchased StoreKit transaction should appear in Transaction.all")

        mockClient.postReceiptHandler = { [self] request in
            XCTAssertEqual(request.appUserId, "sk_sync_user")
            XCTAssertEqual(request.sourceIntent, "sync")
            XCTAssertEqual(request.transactionId, String(boughtTx.id))
            XCTAssertEqual(request.productId, ProductID.lifetime)
            let jws = try XCTUnwrap(request.signedTransactionInfo)
            XCTAssertEqual(jws.split(separator: ".").count, 3)
            let payload = try XCTUnwrap(AppActorASATransactionSupport.decodeJWSPayload(jws))
            XCTAssertEqual(payload["productId"] as? String, ProductID.lifetime)

            return AppActorReceiptPostResponse(
                status: "ok",
                customer: makeActiveProCustomerDTO(productId: ProductID.lifetime),
                requestId: "req_quiet_sync",
                finishTransaction: true,
                signatureVerified: true
            )
        }

        let synced = try await appactor.syncPurchases()
        XCTAssertTrue(synced.hasActiveEntitlement("pro"))
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertEqual(mockClient.postReceiptCalls.count, 1)
    }

    // MARK: - 6. Refund / Revocation Surfaces Revoked State and Refreshes CustomerInfo

    func testRefundTransactionSurfacesRevokedStateAndRefreshesCustomerInfo() async throws {
        await configureSDK(appUserId: "sk_refund_user", startWatcher: true)
        let offerings = try await appactor.offerings()
        let monthly = try XCTUnwrap(offerings.current?.monthly)

        mockClient.postReceiptHandler = { [self] _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: makeActiveProCustomerDTO(productId: ProductID.monthly),
                requestId: "req_before_refund",
                finishTransaction: true,
                signatureVerified: true
            )
        }

        let purchaseResult = try await appactor.purchase(package: monthly)
        guard case .success(_, let purchaseInfo) = purchaseResult else {
            return XCTFail("Expected .success before refund, got \(purchaseResult)")
        }
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))

        let txIdString = try XCTUnwrap(purchaseInfo?.transactionId)
        let txID = try XCTUnwrap(UInt(txIdString))
        let revocationSynced = expectation(description: "Revoked transaction processed and customer info refreshed")
        var fulfilled = false

        var sawRevokedJWS = false

        mockClient.postReceiptHandler = { request in
            guard let jws = request.signedTransactionInfo else {
                XCTFail("Expected signedTransactionInfo on post-refund receipt")
                return AppActorReceiptPostResponse(status: "ok", requestId: "req_missing_jws")
            }
            XCTAssertEqual(jws.split(separator: ".").count, 3)
            let payload = AppActorASATransactionSupport.decodeJWSPayload(jws)
            XCTAssertEqual(request.transactionId, txIdString)
            XCTAssertEqual(request.productId, ProductID.monthly)
            XCTAssertNotNil(payload?["revocationDate"], "Refunded transaction JWS must contain revocationDate")
            sawRevokedJWS = true

            return AppActorReceiptPostResponse(
                status: "permanent_error",
                error: AppActorReceiptErrorInfo(code: "REVOKED_TRANSACTION", message: "Transaction revoked"),
                requestId: "req_revoked",
                finishTransaction: true,
                signatureVerified: true
            )
        }

        mockClient.getCustomerHandler = { appUserId, _ in
            .fresh(
                AppActorCustomerInfo(appUserId: appUserId),
                eTag: "etag_revoked",
                requestId: "req_cust_revoked",
                signatureVerified: true
            )
        }

        appactor.onCustomerInfoChanged = { info in
            if !fulfilled && !info.hasActiveEntitlement("pro") {
                fulfilled = true
                revocationSynced.fulfill()
            }
        }

        let preRefundFinished = await waitUntil {
            await self.unfinishedTransactionIDs().isEmpty
        }
        XCTAssertTrue(preRefundFinished, "Initial purchase transaction should finish before issuing refund")

        try testSession.refundTransaction(identifier: txID)

        await fulfillment(of: [revocationSynced], timeout: 10.0)

        XCTAssertTrue(sawRevokedJWS, "TransactionWatcher/pipeline must forward revoked JWS receipt to backend")
        XCTAssertFalse(appactor.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertGreaterThanOrEqual(mockClient.getCustomerCalls.count, 1)

        let finishedAfterRevocation = await waitUntil {
            await self.unfinishedTransactionIDs().isEmpty
        }
        XCTAssertTrue(finishedAfterRevocation, "Revoked transaction should be finished cleanly")

        var currentEntitlementIds: [UInt64] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let tx) = result {
                currentEntitlementIds.append(tx.id)
            }
        }
        XCTAssertFalse(currentEntitlementIds.contains(UInt64(txID)), "Refunded transaction must leave currentEntitlements")
    }

    // MARK: - 7. Ask-to-Buy / Deferred Purchase

    func testAskToBuyReturnsPendingAndApprovalDeliversDeferredPurchaseCallback() async throws {
        await configureSDK(appUserId: "sk_ask_to_buy_user", startWatcher: true)
        let offerings = try await appactor.offerings()
        let monthly = try XCTUnwrap(offerings.current?.monthly)

        testSession.askToBuyEnabled = true

        mockClient.postReceiptHandler = { [self] request in
            XCTAssertEqual(request.appUserId, "sk_ask_to_buy_user")
            XCTAssertEqual(request.productId, ProductID.monthly)
            XCTAssertEqual(request.clientDeliverySource, "transaction_updates")
            let jws = try XCTUnwrap(request.signedTransactionInfo)
            XCTAssertEqual(jws.split(separator: ".").count, 3)
            let payload = try XCTUnwrap(AppActorASATransactionSupport.decodeJWSPayload(jws))
            XCTAssertEqual(payload["productId"] as? String, ProductID.monthly)
            return AppActorReceiptPostResponse(
                status: "ok",
                customer: makeActiveProCustomerDTO(productId: ProductID.monthly),
                requestId: "req_deferred_ok",
                finishTransaction: true,
                signatureVerified: true
            )
        }

        let deferredResolved = expectation(description: "onDeferredPurchaseResolved fired")
        var resolvedProductId: String?
        var resolvedCustomerInfo: AppActorCustomerInfo?

        appactor.onDeferredPurchaseResolved = { productId, info in
            resolvedProductId = productId
            resolvedCustomerInfo = info
            deferredResolved.fulfill()
        }

        let purchaseResult = try await appactor.purchase(package: monthly)
        guard case .pending = purchaseResult else {
            return XCTFail("Expected .pending under Ask to Buy, got \(purchaseResult)")
        }
        XCTAssertEqual(mockClient.postReceiptCalls.count, 0)

        let pendingTx = try XCTUnwrap(
            testSession.allTransactions().first {
                $0.productIdentifier == ProductID.monthly && $0.pendingAskToBuyConfirmation
            },
            "Expected pending Ask to Buy transaction in SKTestSession"
        )

        testSession.askToBuyEnabled = false
        try testSession.approveAskToBuyTransaction(identifier: pendingTx.identifier)

        await fulfillment(of: [deferredResolved], timeout: 10.0)

        XCTAssertEqual(resolvedProductId, ProductID.monthly)
        XCTAssertEqual(resolvedCustomerInfo?.hasActiveEntitlement("pro"), true)
        XCTAssertTrue(appactor.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertEqual(mockClient.postReceiptCalls.count, 1)

        let finishedAfterApproval = await waitUntil {
            await self.unfinishedTransactionIDs().isEmpty
        }
        XCTAssertTrue(finishedAfterApproval, "Approved Ask-to-Buy transaction should be finished")
    }
}
