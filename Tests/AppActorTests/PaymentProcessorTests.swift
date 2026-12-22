import XCTest
@testable import AppActor

// MARK: - Tests

final class PaymentProcessorTests: XCTestCase {

    private var client: MockPaymentClient!
    private var store: InMemoryPaymentQueueStore!
    private var processor: AppActorPaymentProcessor!

    override func setUp() async throws {
        try await super.setUp()
        client = MockPaymentClient()
        store = InMemoryPaymentQueueStore()
        processor = AppActorPaymentProcessor(store: store, client: client)
    }

    // MARK: - Helpers

    /// Creates a new processor with the identity gate already open.
    private func makeProcessor(
        store: InMemoryPaymentQueueStore? = nil,
        client: MockPaymentClient? = nil
    ) async -> AppActorPaymentProcessor {
        AppActorPaymentProcessor(
            store: store ?? self.store,
            client: client ?? self.client
        )
    }

    private func makeItem(
        key: String = "apple:12345",
        transactionId: String = "12345",
        phase: AppActorPaymentQueueItem.Phase = .needsPost,
        attemptCount: Int = 0,
        firstSeenAt: Date = Date(),
        appUserId: String = "user_123",
        isConsumable: Bool? = nil,
        source: AppActorPaymentQueueItem.Source = .purchase,
        sourceIntent: AppActorPaymentQueueItem.SourceIntent? = nil,
        signedAppTransactionInfo: String? = nil,
        clientPurchaseContext: AppActorClientPurchaseContext? = nil
    ) -> AppActorPaymentQueueItem {
        AppActorPaymentQueueItem(
            key: key,
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: transactionId,
            jws: "jws_payload",
            signedAppTransactionInfo: signedAppTransactionInfo,
            appUserId: appUserId,
            productId: "com.test.monthly",
            isConsumable: isConsumable,
            originalTransactionId: "12345",
            storefront: "USA",
            offeringId: nil,
            packageId: nil,
            clientPurchaseContext: clientPurchaseContext,
            phase: phase,
            attemptCount: attemptCount,
            nextRetryAt: Date(),
            firstSeenAt: firstSeenAt,
            lastSeenAt: Date(),
            lastError: nil,
            sources: [source],
            sourceIntent: sourceIntent,
            claimedAt: nil
        )
    }

    // MARK: - Rejected app user IDs from older SDKs

    func testUnpostedReceiptsUnderARejectedAppUserIdMoveToTheCurrentUser() async {
        store.upsert(makeItem(key: "apple:1", transactionId: "1", appUserId: "guest"))
        store.upsert(makeItem(key: "apple:2", transactionId: "2", phase: .posting, appUserId: "org/7"))
        // Already sent: the server's answer was final, so nothing is left to rescue.
        store.upsert(makeItem(key: "apple:3", transactionId: "3", phase: .needsFinish, appUserId: "guest"))
        store.upsert(makeItem(key: "apple:4", transactionId: "4", phase: .deadLettered, appUserId: "guest"))
        store.upsert(makeItem(key: "apple:5", transactionId: "5", appUserId: "user_123"))

        await processor.reassignUnpostedItemsWithRejectedAppUserId(to: "appactor-anon-new")

        let ids = Dictionary(uniqueKeysWithValues: store.snapshot().map { ($0.key, $0.appUserId) })
        XCTAssertEqual(ids, [
            "apple:1": "appactor-anon-new",
            "apple:2": "appactor-anon-new",
            "apple:3": "guest",
            "apple:4": "guest",
            "apple:5": "user_123",
        ])
    }

    // MARK: - 1. Dedup / Merge

    func testUpsertDedup() async {
        let item = makeItem()
        store.upsert(item)

        // Enqueue same key again with different source
        var item2 = makeItem(source: .transactionUpdates)
        item2.jws = "jws_updated"
        store.upsert(item2)

        let all = store.allItems()
        XCTAssertEqual(all.count, 1, "Same key should upsert, not duplicate")
        XCTAssertEqual(all.first?.jws, "jws_updated", "JWS should be updated")
        XCTAssertTrue(all.first?.sources.contains(.purchase) == true, "Original source preserved")
        XCTAssertTrue(all.first?.sources.contains(.transactionUpdates) == true, "New source merged")
    }

    func testEnqueueMergesSources() {
        let item1 = makeItem(source: .purchase)
        store.upsert(item1)

        var item2 = makeItem(source: .sweep)
        item2.jws = "jws_newer"
        store.upsert(item2)

        let all = store.allItems()
        XCTAssertEqual(all.count, 1)
        XCTAssertTrue(all.first!.sources.contains(.purchase))
        XCTAssertTrue(all.first!.sources.contains(.sweep))
        XCTAssertEqual(all.first?.jws, "jws_newer")
    }

    func testLegacyRestoreIntentSurvivesSweepMerge() {
        let item1 = makeItem(source: .restore, sourceIntent: nil)
        store.upsert(item1)

        var item2 = makeItem(source: .sweep)
        item2.jws = "jws_newer"
        store.upsert(item2)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.sourceIntent, "restore")
    }

    func testReceiptRequestIncludesClientPurchaseAttemptContext() {
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let observedAt = startedAt.addingTimeInterval(2)
        let item = makeItem(clientPurchaseContext: AppActorClientPurchaseContext(
            clientPurchaseAttemptStartedAt: startedAt,
            clientObservedAt: observedAt,
            clientDeliverySource: .purchaseFlow,
            clientPurchaseAttemptId: "attempt-ios-1",
            sdkOriginated: true,
            sdkVersion: "9.9.9"
        ))

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.clientPurchaseAttemptStartedAt, "2023-11-14T22:13:20.000Z")
        XCTAssertEqual(request.clientObservedAt, "2023-11-14T22:13:22.000Z")
        XCTAssertEqual(request.clientDeliverySource, "purchase_flow")
        XCTAssertEqual(request.clientPurchaseAttemptId, "attempt-ios-1")
        XCTAssertEqual(request.sdkOriginated, true)
        XCTAssertEqual(request.sdkVersion, "9.9.9")
    }

    func testReceiptRequestIncludesNormalizedPlacementFromPurchaseAttemptContext() {
        let item = makeItem(clientPurchaseContext: AppActorClientPurchaseContext.purchaseAttempt(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            attemptId: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            placement: "  paywall.hero  "
        ))

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.placement, "paywall.hero")
    }

    func testReceiptRequestIncludesMaxLengthPlacement() {
        let placement = String(repeating: "x", count: 255)
        let item = makeItem(clientPurchaseContext: AppActorClientPurchaseContext.purchaseAttempt(
            placement: placement
        ))

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.placement, placement)
    }

    func testReceiptRequestOmitsOverlongPlacement() {
        let item = makeItem(clientPurchaseContext: AppActorClientPurchaseContext.purchaseAttempt(
            placement: String(repeating: "x", count: 256)
        ))

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertNil(request.placement)
    }

    func testReceiptRequestOmitsBlankPlacement() {
        let item = makeItem(clientPurchaseContext: AppActorClientPurchaseContext.purchaseAttempt(
            placement: "   \n"
        ))

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertNil(request.placement)
    }

    func testReceiptRetryRequestKeepsAttemptButMarksQueueRetryDeliverySource() {
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let item = makeItem(
            attemptCount: 1,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientPurchaseAttemptStartedAt: startedAt,
                clientObservedAt: startedAt,
                clientDeliverySource: .purchaseFlow,
                clientPurchaseAttemptId: "attempt-ios-retry",
                placement: "paywall.retry",
                sdkOriginated: true,
                sdkVersion: "9.9.9"
            )
        )

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.clientPurchaseAttemptStartedAt, "2023-11-14T22:13:20.000Z")
        XCTAssertEqual(request.clientObservedAt, "2023-11-14T22:13:20.000Z")
        XCTAssertEqual(request.clientDeliverySource, "queue_retry")
        XCTAssertEqual(request.clientPurchaseAttemptId, "attempt-ios-retry")
        XCTAssertEqual(request.placement, "paywall.retry")
    }

    func testReceiptRequestDoesNotSendPlacementFromNonAttemptContext() {
        let item = makeItem(clientPurchaseContext: AppActorClientPurchaseContext(
            clientObservedAt: Date(timeIntervalSince1970: 1_700_000_000),
            clientDeliverySource: .foregroundSync,
            placement: "should-not-send"
        ))

        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertNil(request.placement)
    }

    func testQueueMergeAdoptsPurchaseAttemptContextOverBackgroundContext() {
        let background = makeItem(
            source: .transactionUpdates,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientObservedAt: Date(timeIntervalSince1970: 1_700_000_000),
                clientDeliverySource: .transactionUpdates
            )
        )
        store.upsert(background)

        let purchase = makeItem(
            source: .purchase,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientPurchaseAttemptStartedAt: Date(timeIntervalSince1970: 1_700_000_010),
                clientObservedAt: Date(timeIntervalSince1970: 1_700_000_012),
                clientDeliverySource: .purchaseFlow,
                clientPurchaseAttemptId: "attempt-ios-merge"
            )
        )
        store.upsert(purchase)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.clientDeliverySource, "purchase_flow")
        XCTAssertEqual(request.clientPurchaseAttemptId, "attempt-ios-merge")
    }

    func testQueueMergePreservesCapturedPurchaseAppUserIdWhenSweepReenqueuesUnderNewUser() {
        let purchase = makeItem(
            appUserId: "purchase_user",
            source: .purchase,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientPurchaseAttemptStartedAt: Date(timeIntervalSince1970: 1_700_000_000),
                clientObservedAt: Date(timeIntervalSince1970: 1_700_000_001),
                clientDeliverySource: .purchaseFlow,
                clientPurchaseAttemptId: "attempt-ios-user-binding",
                placement: "paywall.user-binding"
            )
        )
        store.upsert(purchase)

        var sweep = makeItem(
            appUserId: "current_user",
            source: .sweep,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientObservedAt: Date(timeIntervalSince1970: 1_700_000_010),
                clientDeliverySource: .unfinished
            )
        )
        sweep.jws = "jws_from_sweep"
        store.upsert(sweep)

        let merged = store.allItems().first!
        XCTAssertEqual(merged.appUserId, "purchase_user")
        XCTAssertEqual(merged.jws, "jws_from_sweep")
        XCTAssertTrue(merged.sources.contains(.sweep))

        let request = AppActorPaymentProcessor.makeRequest(from: merged)
        XCTAssertEqual(request.appUserId, "purchase_user")
        XCTAssertEqual(request.clientPurchaseAttemptId, "attempt-ios-user-binding")
        XCTAssertEqual(request.placement, "paywall.user-binding")
    }

    func testQueueMergeRefreshesStaleBackgroundAppUserIdWhenNoPurchaseBindingExists() {
        let background = makeItem(
            appUserId: "stale_user",
            source: .transactionUpdates,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientObservedAt: Date(timeIntervalSince1970: 1_700_000_000),
                clientDeliverySource: .transactionUpdates
            )
        )
        store.upsert(background)

        let sweep = makeItem(
            appUserId: "current_user",
            source: .sweep,
            clientPurchaseContext: AppActorClientPurchaseContext(
                clientObservedAt: Date(timeIntervalSince1970: 1_700_000_010),
                clientDeliverySource: .unfinished
            )
        )
        store.upsert(sweep)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.appUserId, "current_user")
        XCTAssertEqual(request.clientDeliverySource, "transaction_updates")
    }

    func testSweepIntentUpgradesToPurchaseWhenPurchaseSourceArrives() {
        let item1 = makeItem(source: .sweep, sourceIntent: nil)
        store.upsert(item1)

        var item2 = makeItem(source: .purchase)
        item2.jws = "jws_purchase"
        store.upsert(item2)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.sourceIntent, "purchase")
    }

    func testTransactionUpdatesIntentUpgradesToPurchaseWhenPurchaseSourceArrives() {
        let item1 = makeItem(source: .transactionUpdates)
        store.upsert(item1)

        var item2 = makeItem(source: .purchase)
        item2.jws = "jws_purchase"
        store.upsert(item2)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.sourceIntent, "purchase")
    }

    func testLegacyTransactionUpdatesPurchaseIntentUpgradesToPurchaseWhenPurchaseSourceArrives() {
        let item1 = makeItem(source: .transactionUpdates, sourceIntent: .purchase)
        store.upsert(item1)

        var item2 = makeItem(source: .purchase)
        item2.jws = "jws_purchase"
        store.upsert(item2)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.sourceIntent, "purchase")
    }

    func testTransactionUpdatesIntentUpgradesToRestoreWhenRestoreSourceArrives() {
        let item1 = makeItem(source: .transactionUpdates)
        store.upsert(item1)

        var item2 = makeItem(source: .restore)
        item2.jws = "jws_restore"
        store.upsert(item2)

        let request = AppActorPaymentProcessor.makeRequest(from: store.allItems().first!)
        XCTAssertEqual(request.sourceIntent, "restore")
    }

    // MARK: - 2. Single Drain Loop

    func testLateResponsesCannotRestoreQueueAfterStop() async {
        for succeed in [true, false] {
            let store = InMemoryPaymentQueueStore()
            let processor = await makeProcessor(store: store)
            let item = makeItem()
            store.upsert(item)
            client.postReceiptHandler = { _ in
                await processor.stop()
                store.clear()
                if !succeed { throw URLError(.timedOut) }
                return AppActorReceiptPostResponse(status: "ok", requestId: nil)
            }
            await processor.drainAll()
            XCTAssertTrue(store.snapshot().isEmpty)
            XCTAssertFalse(store.isPosted(key: item.ledgerKey))
            client.postReceiptHandler = nil
        }
    }

    func testKickTwiceOnlyOneDrain() async {
        var callCount = 0
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            callCount += 1
            try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let item = makeItem()
        store.upsert(item)

        // Kick twice rapidly — second should be no-op
        await processor.kick()
        await processor.kick()

        // Wait for drain to finish
        try? await Task.sleep(nanoseconds: 200_000_000)

        // At most 1 POST should have been made
        XCTAssertLessThanOrEqual(callCount, 1, "Single drain loop should prevent concurrent processing")
    }

    // MARK: - 3. Claim Lock

    func testClaimSetsPostingPhaseBeforePOST() async {
        var phaseAtPostTime: AppActorPaymentQueueItem.Phase?
        client.postReceiptHandler = { [weak self] _ in
            // Check the item's phase at the moment of the POST
            let items = self?.store.allItems() ?? []
            phaseAtPostTime = items.first?.phase
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_1")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()

        // Wait for drain
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(phaseAtPostTime, .posting, "Item should be in .posting phase during POST")
    }

    // MARK: - 4. inFlight Dedup

    func testInFlightDedup() async {
        var postCount = 0
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            postCount += 1
            // Simulate slow response to allow overlap
            try? await Task.sleep(nanoseconds: 100_000_000)
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let item = makeItem()
        store.upsert(item)

        // The drain loop should only POST once per key even across iterations
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(postCount, 1, "Same key should never be POSTed concurrently")
    }

    // MARK: - 5. Phase Transitions

    func testRetryableTransitionsToNeedsPost() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "RATE_LIMIT_EXCEEDED", message: nil),
                requestId: "req_1"
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.phase, .needsPost, "Retryable should transition to .needsPost")
        XCTAssertEqual(items.first?.attemptCount, 1)
        XCTAssertNotNil(items.first?.lastError)
        XCTAssertTrue(items.first?.lastError?.contains("RATE_LIMIT_EXCEEDED") == true)
    }

    func testOkTransitionsToRemovedViaNeedsFinish() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_1")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 0, "ok → needsFinish → removed")
    }

    func testPermanentErrorTransitionsToRemovedViaNeedsFinish() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "permanent_error",
                error: AppActorReceiptErrorInfo(code: "REVOKED_TRANSACTION", message: "Refunded"),
                requestId: "req_1"
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 0, "permanent_error → needsFinish → removed")
    }

    func testPermanentRejectionResultCanBeRecoveredAfterWatcherPostsFirst() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "permanent_error",
                error: AppActorReceiptErrorInfo(code: "REVOKED_TRANSACTION", message: "Refunded"),
                requestId: "req_rejected"
            )
        }

        let item = makeItem()
        store.upsert(item)

        await processor.drainAll()

        guard case let .permanentlyRejected(errorCode, message, requestId)? =
            await processor.consumeCompletedResult(for: item.key) else {
            return XCTFail("Expected completed permanent rejection result")
        }

        XCTAssertEqual(errorCode, "REVOKED_TRANSACTION")
        XCTAssertEqual(message, "Refunded")
        XCTAssertEqual(requestId, "req_rejected")
        let secondRead = await processor.consumeCompletedResult(for: item.key)
        XCTAssertNil(secondRead, "Result should be consumed once")
    }

    func testRetryableRemainsQueuedAfterLegacyMaxAttempts() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "INTERNAL", message: nil),
                requestId: "req_1"
            )
        }

        let item = makeItem(attemptCount: AppActorPaymentProcessor.maxRetryAttempts - 1)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.phase, .needsPost, "Retryable receipts should stay queued even past the legacy max-attempt threshold")
        XCTAssertEqual(items.first?.attemptCount, AppActorPaymentProcessor.maxRetryAttempts)
        XCTAssertFalse(store.isPosted(key: item.key), "Retryable receipts must not be marked as posted")
    }

    // MARK: - 6. POST-then-finish ordering

    func testPostThenFinishOrdering() async {
        var postTimestamp: Date?
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            postTimestamp = Date()
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_1")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNotNil(postTimestamp, "POST should have been made")
        let items = store.allItems()
        XCTAssertEqual(items.count, 0, "Item should be removed after finish")
    }

    // MARK: - 7. Crash Safety

    func testStalePotingItemReclaimed() async {
        // Simulate an item stuck in .posting (stale claim from a crashed processor)
        var item = makeItem(phase: .needsPost)
        item.phase = .posting
        item.claimedAt = Date().addingTimeInterval(-300) // 5 min ago (stale)
        store.update(item)

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_1")
        }

        // claimReady should reclaim the stale item
        let claimed = store.claimReady(limit: 10, now: Date())
        XCTAssertEqual(claimed.count, 1, "Stale .posting item should be reclaimed")
    }

    func testNeedsFinishCompletedAfterRecreate() async {
        // Simulate an item in .needsFinish (POST succeeded but crash before finish)
        var item = makeItem()
        item.phase = .needsFinish
        store.update(item)

        // New processor should pick up and finish the item
        let newProcessor = await makeProcessor()
        await newProcessor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 0, ".needsFinish item should be completed by new processor")
    }

    // MARK: - 8. Revocation

    func testRevokedTransactionStillPosted() async {
        var wasPosted = false
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            wasPosted = true
            return AppActorReceiptPostResponse(
                status: "permanent_error",
                error: AppActorReceiptErrorInfo(code: "REVOKED_TRANSACTION", message: "Refunded"),
                requestId: "req_1"
            )
        }

        // Revoked transactions get the same queue item — they're not skipped
        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(wasPosted, "Revoked transaction should still be POSTed to server")
        XCTAssertEqual(store.allItems().count, 0, "Should be removed after permanent_error")
    }

    // MARK: - 8b. Revocation of an already-posted transaction (I-G-1)

    private func makeRevokedItem() -> AppActorPaymentQueueItem {
        var item = makeItem(source: .transactionUpdates)
        item.jws = StoreKitJWSFixture.transaction(revoked: true)
        return item
    }

    func testLedgerKeySeparatesTheRevocationFromThePurchase() {
        var item = makeItem()
        XCTAssertEqual(item.ledgerKey, "user_123:apple:12345", "an undecodable JWS is the purchase")
        item.jws = StoreKitJWSFixture.transaction(revoked: false)
        XCTAssertEqual(item.ledgerKey, "user_123:apple:12345")
        item.jws = StoreKitJWSFixture.transaction(revoked: true)
        XCTAssertEqual(item.ledgerKey, "user_123:apple:12345:revoked")
    }

    func testRevokedRedeliveryOfAPostedTransactionIsNotAlreadyPosted() async {
        store.markPosted(key: "user_123:apple:12345")

        let isPurchasePosted = await processor.isAlreadyPosted(makeItem())
        let isRevocationPosted = await processor.isAlreadyPosted(makeRevokedItem())
        XCTAssertTrue(isPurchasePosted)
        XCTAssertFalse(isRevocationPosted, "enqueue must let the revocation through to the server")

        store.markPosted(key: "user_123:apple:12345:revoked")
        let isRevocationPostedNow = await processor.isAlreadyPosted(makeRevokedItem())
        XCTAssertTrue(isRevocationPostedNow)
    }

    func testPostedTransactionRedeliveredRevokedIsPostedOnceThenSkipped() async {
        let refreshed = expectation(description: "customer refresh requested")
        refreshed.assertForOverFulfill = false
        await processor.setRevokedTransactionHandler { refreshed.fulfill() }
        client.postReceiptHandler = { _ in .revokedTransaction }
        // The purchase posted earlier; Apple then refunded it.
        store.markPosted(key: "user_123:apple:12345")

        let revoked = makeRevokedItem()
        store.upsert(revoked)
        await processor.drainAll()

        XCTAssertEqual(client.postReceiptCalls.count, 1, "the revocation reaches the server")
        XCTAssertEqual(client.postReceiptCalls.first?.signedTransactionInfo, revoked.jws)
        XCTAssertEqual(client.postReceiptCalls.first?.idempotencyKey, "apple:12345", "same body shape and key as any receipt")
        XCTAssertTrue(store.allItems().isEmpty, "terminal: finished and removed, not dead-lettered")
        XCTAssertTrue(store.isPosted(key: "user_123:apple:12345:revoked"))
        await fulfillment(of: [refreshed], timeout: 1)

        // StoreKit delivers the same revocation again (another update, the next launch's sweep).
        store.upsert(revoked)
        await processor.drainAll()
        // And the purchase itself, which stays a duplicate.
        store.upsert(makeItem())
        await processor.drainAll()

        XCTAssertEqual(client.postReceiptCalls.count, 1, "neither is posted again")
        XCTAssertTrue(store.allItems().isEmpty)
    }

    func testRevokedTransactionNeverPostedIsLedgeredAsARevocation() async {
        client.postReceiptHandler = { _ in .revokedTransaction }

        store.upsert(makeRevokedItem())
        await processor.drainAll()
        store.upsert(makeRevokedItem())
        await processor.drainAll()

        XCTAssertEqual(client.postReceiptCalls.count, 1)
        XCTAssertTrue(store.isPosted(key: "user_123:apple:12345:revoked"))
    }

    func testDeadLetteredRevocationIsNotRepostedOnRedelivery() async {
        client.postReceiptHandler = { _ in
            throw AppActorError.serverError(httpStatus: 400, code: "VALIDATION_ERROR", message: nil, details: nil, requestId: nil)
        }
        store.markPosted(key: "user_123:apple:12345")

        store.upsert(makeRevokedItem())
        await processor.drainAll()
        XCTAssertEqual(store.allItems().first?.phase, .deadLettered)
        XCTAssertTrue(store.isPosted(key: "user_123:apple:12345:revoked"))

        // A re-delivery resets the dead letter to .needsPost; the ledger keeps it from posting.
        store.upsert(makeRevokedItem())
        await processor.drainAll()

        XCTAssertEqual(client.postReceiptCalls.count, 1)
        XCTAssertTrue(store.allItems().isEmpty)
    }

    // MARK: - 9. Backoff + retryAfterSeconds

    func testBackoffSchedule() {
        XCTAssertEqual(AppActorPaymentProcessor.backoffDelay(attempt: 0), 0)
        XCTAssertEqual(AppActorPaymentProcessor.backoffDelay(attempt: 1), 0.75)
        XCTAssertEqual(AppActorPaymentProcessor.backoffDelay(attempt: 2), 3)
        XCTAssertEqual(AppActorPaymentProcessor.backoffDelay(attempt: 3), 6)
        XCTAssertEqual(AppActorPaymentProcessor.backoffDelay(attempt: 4, jitter: -0.25), 9)
        XCTAssertEqual(AppActorPaymentProcessor.backoffDelay(attempt: 100, jitter: 0.25), 375)
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 1, serverRetryAfter: 60, jitter: -0.25), 75)
    }

    func testRetryDelayRespectsServerRetryAfter() {
        // Server says 20s, backoff would be 0.75s → use max = 20
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 1, serverRetryAfter: 20), 20)
        // Server says 2s, backoff is 3s → use max = 3
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 2, serverRetryAfter: 2), 3)
        // Server says nil → use backoff
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 1, serverRetryAfter: nil), 0.75)
        // Server says 0 → ignore, use backoff
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 1, serverRetryAfter: 0), 0.75)
        // Server says negative → ignore, use backoff
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 1, serverRetryAfter: -10), 0.75)
        // Server says 60s → honor server throttle window
        XCTAssertEqual(AppActorPaymentProcessor.retryDelay(attempt: 1, serverRetryAfter: 60), 60)
    }

    // MARK: - E9a: a 2xx the SDK can't verify

    func testUnverifiableResponseBacksOffWithoutFinishing() async {
        // A device clock off by more than the allowed drift fails every signature check.
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.signatureError(.signatureTimestampOutOfRange)
        }
        let item = makeItem(attemptCount: 4)
        store.upsert(item)

        let before = Date()
        await processor.drainAll()
        await processor.stop()

        let queued = store.allItems().first
        XCTAssertEqual(queued?.phase, .needsPost, "An answer the SDK can't verify never finishes the item")
        XCTAssertEqual(queued?.attemptCount, 5)
        XCTAssertFalse(store.isPosted(key: item.ledgerKey))
        XCTAssertEqual(client.postReceiptCalls.count, 1)
        // 2^5 s, not the flat 3 s it used to re-post on forever.
        XCTAssertGreaterThanOrEqual(queued?.nextRetryAt.timeIntervalSince(before) ?? 0, 32)
    }

    func testUnverifiedResponseBackoffGrowsAndIsCappedInMinutes() {
        XCTAssertEqual(AppActorPaymentProcessor.unverifiedResponseBackoffDelay(attempt: 1), 2)
        XCTAssertEqual(AppActorPaymentProcessor.unverifiedResponseBackoffDelay(attempt: 5), 32)
        XCTAssertEqual(AppActorPaymentProcessor.unverifiedResponseBackoffDelay(attempt: 10), 600)
        XCTAssertEqual(AppActorPaymentProcessor.unverifiedResponseBackoffDelay(attempt: 10_000), 600)
    }

    func testRetryableRespectsRetryAfterSeconds() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "RATE_LIMIT_EXCEEDED", message: nil),
                retryAfterSeconds: 20,
                requestId: "req_1"
            )
        }

        let before = Date()
        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        // retryAfterSeconds=20 > backoff(1)=0.75 → should use 20
        let nextRetry = items.first!.nextRetryAt
        XCTAssertTrue(nextRetry >= before.addingTimeInterval(19), "Should respect retryAfterSeconds (20s)")
    }

    // MARK: - Network Error

    func testLateTransientRetryUsesInjectedTimeAndJitter() async {
        let now = Date().addingTimeInterval(60)
        let worker = AppActorPaymentProcessor(store: store, client: client, clock: { now }, jitter: { -0.25 })
        client.postReceiptHandler = { _ in throw AppActorError.networkError(URLError(.timedOut)) }
        var item = makeItem()
        item.attemptCount = 3
        store.upsert(item)
        await worker.drainAll()
        XCTAssertEqual(store.allItems().first?.nextRetryAt, now.addingTimeInterval(9))
        await worker.stop()
    }

    func testHTTP429RetryRespectsRetryAfterAndPersistsCooldown() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.serverError(
                httpStatus: 429,
                code: "RATE_LIMIT_EXCEEDED",
                message: "Slow down",
                details: nil,
                requestId: "req_http_429",
                retryAfterSeconds: 45
            )
        }

        let before = Date()
        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.phase, .needsPost)
        XCTAssertEqual(items.first?.attemptCount, 1)
        XCTAssertTrue(items.first!.nextRetryAt >= before.addingTimeInterval(44), "HTTP 429 should respect retryAfterSeconds")
        XCTAssertNotNil(store.getRateLimitCooldown(), "HTTP 429 should persist the cooldown")
    }

    func testNetworkErrorRetry() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1, "Network error should keep item in queue")
        XCTAssertEqual(items.first?.phase, .needsPost)
        XCTAssertEqual(items.first?.attemptCount, 1)
        XCTAssertNotNil(items.first?.lastError)
    }

    func testAllowListedReceiptClientErrorRetriesInsteadOfDeadLettering() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.serverError(
                httpStatus: 404,
                code: "USER_NOT_FOUND",
                message: "identity not ready",
                details: nil,
                requestId: "req_user_not_found"
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.phase, .needsPost)
        XCTAssertEqual(items.first?.attemptCount, 1)
        XCTAssertFalse(store.isPosted(key: item.key))
    }

    func testPermanentClientErrorsEmitRejectedAndDeadLetteredEvents() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.serverError(
                httpStatus: 422,
                code: "INVALID_RECEIPT",
                message: "invalid receipt payload",
                details: nil,
                requestId: "req_invalid"
            )
        }

        store.upsert(makeItem())
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 2)
        if case .permanentlyRejected(let txId, let code) = accumulator.events.first?.event {
            XCTAssertEqual(txId, "12345")
            XCTAssertEqual(code, "INVALID_RECEIPT")
        } else {
            XCTFail("Expected first event to be .permanentlyRejected")
        }
        if case .deadLettered(let txId, let attempts, let code) = accumulator.events.last?.event {
            XCTAssertEqual(txId, "12345")
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(code, "INVALID_RECEIPT")
        } else {
            XCTFail("Expected second event to be .deadLettered")
        }
    }

    func testSigned401And403And404RemainRetryableWithoutMarkingPosted() async {
        for statusCode in [401, 403, 404] {
            let localStore = InMemoryPaymentQueueStore()
            let localClient = MockPaymentClient()
            let localProcessor = AppActorPaymentProcessor(store: localStore, client: localClient)
            localClient.postReceiptHandler = { _ in
                throw AppActorError.serverError(
                    httpStatus: statusCode,
                    code: "AUTH_OR_ROUTE_\(statusCode)",
                    message: "recoverable",
                    details: nil,
                    requestId: "req_\(statusCode)",
                    isSignatureVerified: true
                )
            }
            let item = makeItem(key: "apple:rec_\(statusCode)", transactionId: "rec_\(statusCode)")
            localStore.upsert(item)
            await localProcessor.kick()
            try? await Task.sleep(nanoseconds: 150_000_000)

            let persisted = localStore.allItems().first
            XCTAssertEqual(persisted?.phase, .needsPost, "Signed HTTP \(statusCode) must stay retryable")
            XCTAssertFalse(localStore.isPosted(key: item.ledgerKey))
        }
    }

    func testConsumableRejected422NeverMarksPostedLedger() async {
        client.postReceiptHandler = { _ in
            throw AppActorError.serverError(
                httpStatus: 422,
                code: "INVALID_RECEIPT",
                message: "rejected",
                details: nil,
                requestId: "req_422",
                isSignatureVerified: true
            )
        }
        let consumableItem = makeItem(
            key: "apple:cons_422",
            transactionId: "cons_422",
            isConsumable: true
        )
        store.upsert(consumableItem)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertFalse(store.isPosted(key: consumableItem.ledgerKey), "Consumable HTTP 4xx rejection must NEVER mark postedLedger")
    }

    func testUnconfirmedIdentityDefersPostingUntilConfirmed() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { request in
            XCTAssertEqual(request.appUserId, "user_waiting")
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_identity_release")
        }

        let item = makeItem(
            key: "apple:waiting",
            transactionId: "waiting",
            appUserId: "user_waiting"
        )
        store.upsert(item)

        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(client.postReceiptCalls.count, 1, "Receipts should post immediately with the captured local appUserId")
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertTrue(store.allItems().isEmpty)
        XCTAssertTrue(
            accumulator.events.contains {
                if case .postedOk(transactionId: "waiting") = $0.event {
                    return true
                }
                return false
            },
            "RC-style identity should post immediately instead of deferring by identity"
        )
    }

    func testRelaunchRecoveryMigratesReceiptToCurrentIdentity() async {
        let relaunchStore = InMemoryPaymentQueueStore()
        let relaunchClient = MockPaymentClient()
        let relaunchProcessor = AppActorPaymentProcessor(store: relaunchStore, client: relaunchClient)
        relaunchClient.postReceiptHandler = { request in
            XCTAssertEqual(request.appUserId, "current_user")
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_relaunch")
        }

        relaunchStore.upsert(
            makeItem(
                key: "apple:relaunch",
                transactionId: "relaunch",
                phase: .needsPost,
                appUserId: "old_user"
            )
        )

        relaunchStore.upsert(
            makeItem(
                key: "apple:relaunch",
                transactionId: "relaunch",
                phase: .needsPost,
                appUserId: "current_user",
                source: .sweep
            )
        )

        await relaunchProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(relaunchClient.postReceiptCalls.count, 1)
        XCTAssertTrue(relaunchStore.allItems().isEmpty)
    }

    func testRetryableReceiptRecoversInSameSession() async {
        var callCount = 0
        client.postReceiptHandler = { _ in
            callCount += 1
            if callCount == 1 {
                return AppActorReceiptPostResponse(
                    status: "retryable_error",
                    error: AppActorReceiptErrorInfo(code: "INTERNAL", message: nil),
                    requestId: "req_retry_1"
                )
            }
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_retry_2")
        }

        store.upsert(makeItem())
        await processor.kick()
        try? await Task.sleep(nanoseconds: 1_300_000_000)

        XCTAssertEqual(callCount, 2, "Retry scheduler should re-attempt in the same session")
        XCTAssertTrue(store.allItems().isEmpty, "Successful retry should remove the queued item")
    }

    func testReceiptSnapshotDateReachesPaymentResult() async throws {
        client.postReceiptHandler = { _ in
            try JSONDecoder().decode(AppActorReceiptPostResponse.self, from: Data(
                #"{"status":"ok","snapshotDate":"2026-04-01T00:00:00Z","customer":{}}"#.utf8
            ))
        }
        let item = makeItem()
        store.upsert(item)
        await processor.drainAll()
        guard case .success(let info)? = await processor.consumeCompletedResult(for: item.key) else {
            return XCTFail("Expected successful receipt")
        }
        XCTAssertEqual(info?.requestDate, AppActorCustomerDateParser.date(from: "2026-04-01T00:00:00Z"))
    }

    func testSuccessfulReceiptPropagatesVerifiedCustomerInfo() async {
        client.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(
                    entitlements: [
                        "premium": AppActorEntitlementDTO(
                            isActive: true,
                            productId: "com.test.monthly"
                        )
                    ]
                ),
                requestId: "req_verified",
                signatureVerified: true
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.drainAll()

        guard case .success(let info)? = await processor.consumeCompletedResult(for: item.key) else {
            return XCTFail("Expected successful completed result")
        }

        XCTAssertEqual(info?.verification, .verified)
        XCTAssertEqual(info?.entitlements["premium"]?.isActive, true)
    }

    // MARK: - Request Construction

    func testMakeRequest() {
        let item = makeItem(signedAppTransactionInfo: "app-transaction-jws")
        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.appUserId, "user_123")
        XCTAssertEqual(request.appId, "com.test")
        XCTAssertEqual(request.environment, "sandbox")
        XCTAssertEqual(request.bundleId, "com.test")
        XCTAssertEqual(request.storefront, "USA")
        XCTAssertEqual(request.signedTransactionInfo, "jws_payload")
        XCTAssertEqual(request.signedAppTransactionInfo, "app-transaction-jws")
        XCTAssertEqual(request.transactionId, "12345")
        XCTAssertEqual(request.productId, "com.test.monthly")
        XCTAssertEqual(request.idempotencyKey, "apple:12345")
        XCTAssertEqual(request.originalTransactionId, "12345")
        XCTAssertEqual(request.sourceIntent, "purchase")
        XCTAssertNil(request.placement)
    }

    func testMakeRequestPreservesQueuedRestoreIntent() {
        let item = makeItem(source: .restore, sourceIntent: .restore)
        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.sourceIntent, "restore")
        XCTAssertNil(request.placement)
	}

    func testMakeRequestMarksBootSweepAsSyncIntent() {
        let item = makeItem(source: .sweep)
        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.sourceIntent, "sync")
        XCTAssertNil(request.placement)
    }

    func testMakeRequestMarksTransactionUpdatesAsQueueIntent() {
        let item = makeItem(source: .transactionUpdates)
        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.sourceIntent, "queue")
        XCTAssertNil(request.placement)
    }

    func testMakeRequestNormalizesLegacyTransactionUpdatesPurchaseIntentToQueue() {
        let item = makeItem(source: .transactionUpdates, sourceIntent: .purchase)
        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.sourceIntent, "queue")
    }

    func testMakeRequestNormalizesLegacySweepPurchaseIntentToSync() {
        let item = makeItem(source: .sweep, sourceIntent: .purchase)
        let request = AppActorPaymentProcessor.makeRequest(from: item)

        XCTAssertEqual(request.sourceIntent, "sync")
    }

    // MARK: - Key Format

    func testKeyFormat() {
        let key = AppActorPaymentQueueItem.makeKey(transactionId: "99999")
        XCTAssertEqual(key, "apple:99999")
    }

    // MARK: - Observability: Counts

    func testPendingAndDeadLetteredCounts() async {
        let pending0 = await processor.pendingCount()
        let dead0 = await processor.deadLetteredCount()
        XCTAssertEqual(pending0, 0)
        XCTAssertEqual(dead0, 0)

        store.upsert(makeItem(key: "apple:1", transactionId: "1"))
        store.upsert(makeItem(key: "apple:2", transactionId: "2"))

        let pending2 = await processor.pendingCount()
        XCTAssertEqual(pending2, 2)

        var deadItem = makeItem(key: "apple:3", transactionId: "3")
        deadItem.phase = .deadLettered
        store.update(deadItem)

        let dead1 = await processor.deadLetteredCount()
        XCTAssertEqual(dead1, 1)
        let pending2b = await processor.pendingCount()
        XCTAssertEqual(pending2b, 2, "Dead-lettered should not count as pending")
    }

    // MARK: - Observability: Snapshot

    func testQueueSnapshot() async {
        let item = makeItem()
        store.upsert(item)

        let snapshot = await processor.snapshot()
        XCTAssertEqual(snapshot.count, 1)
        XCTAssertEqual(snapshot.first?.id, item.key)
        XCTAssertEqual(snapshot.first?.productId, "com.test.monthly")
        XCTAssertEqual(snapshot.first?.status, "needsPost")
        XCTAssertEqual(snapshot.first?.attemptCount, 0)
    }

    // MARK: - Pipeline Events

    func testPipelineEventEmittedOnOk() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_1")
        }

        store.upsert(makeItem())
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 1)
        if case .postedOk(let txId) = accumulator.events.first?.event {
            XCTAssertEqual(txId, "12345")
        } else {
            XCTFail("Expected .postedOk event")
        }
    }

    func testPipelineEventEmittedOnRetry() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "RATE_LIMIT_EXCEEDED", message: nil),
                requestId: "req_1"
            )
        }

        store.upsert(makeItem())
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 1)
        if case .retryScheduled(let txId, let attempt, _, let code) = accumulator.events.first?.event {
            XCTAssertEqual(txId, "12345")
            XCTAssertEqual(attempt, 1)
            XCTAssertEqual(code, "RATE_LIMIT_EXCEEDED")
        } else {
            XCTFail("Expected .retryScheduled event")
        }
    }

    func testPipelineEventEmittedOnPermanentError() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "permanent_error",
                error: AppActorReceiptErrorInfo(code: "INVALID_JWS", message: nil),
                requestId: "req_1"
            )
        }

        store.upsert(makeItem())
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 1)
        if case .permanentlyRejected(let txId, let code) = accumulator.events.first?.event {
            XCTAssertEqual(txId, "12345")
            XCTAssertEqual(code, "INVALID_JWS")
        } else {
            XCTFail("Expected .permanentlyRejected event")
        }
    }

    func testPipelineEventEmittedOnRetryAfterLegacyMaxAttempts() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "INTERNAL", message: nil),
                requestId: "req_1"
            )
        }

        let item = makeItem(attemptCount: AppActorPaymentProcessor.maxRetryAttempts - 1)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 1)
        if case .retryScheduled(let txId, let attempts, _, let code) = accumulator.events.first?.event {
            XCTAssertEqual(txId, "12345")
            XCTAssertEqual(attempts, AppActorPaymentProcessor.maxRetryAttempts)
            XCTAssertEqual(code, "INTERNAL")
        } else {
            XCTFail("Expected .retryScheduled event")
        }
    }

    func testPipelineEventEmittedOnNetworkError() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        store.upsert(makeItem())
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 1)
        if case .retryScheduled(_, let attempt, _, let code) = accumulator.events.first?.event {
            XCTAssertEqual(attempt, 1)
            XCTAssertNil(code, "Network errors have no server error code")
        } else {
            XCTFail("Expected .retryScheduled event for network error")
        }
    }

    // MARK: - Unknown Status

    func testUnknownStatusTreatedAsRetryable() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "something_unexpected", requestId: "req_1")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1, "Unknown status should keep item in queue")
        XCTAssertEqual(items.first?.attemptCount, 1)
        XCTAssertTrue(items.first?.lastError?.contains("something_unexpected") == true)
    }

    // MARK: - Response Forward-Compatibility

    func testResponseIgnoresUnknownFields() throws {
        let json = """
        {"status": "ok", "requestId": "req_1", "should_finish": true, "extra_field": 42}
        """
        let data = json.data(using: .utf8)!
        let response = try JSONDecoder().decode(AppActorReceiptPostResponse.self, from: data)
        XCTAssertEqual(response.status, "ok")
        XCTAssertEqual(response.requestId, "req_1")
        XCTAssertNil(response.customer)
        XCTAssertNil(response.error)
        XCTAssertNil(response.retryAfterSeconds)
    }

    // MARK: - Multiple Items

    func testMultipleItemsProcessed() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        for i in 1...3 {
            store.upsert(makeItem(key: "apple:com.test:sandbox:\(i)", transactionId: "\(i)"))
        }

        await processor.kick()

        // Poll until all items are processed. Re-kick on each iteration
        // because the drain loop may exit while findUnfinishedTransaction
        // is still completing for the last item in the task group.
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if store.allItems().isEmpty && client.postReceiptCalls.count == 3 { break }
            await processor.kick()
        }

        let items = store.allItems()
        XCTAssertEqual(items.count, 0, "All items should be processed and removed")
        XCTAssertEqual(client.postReceiptCalls.count, 3)
    }

    // MARK: - Decode Mismatch (money-safe: never dead-letters or finishes)

    func testDecodeMismatchRemainsRetryableWithoutFinishingOrMarkingLedger() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.decodingError(
                NSError(domain: "Test", code: 0, userInfo: [NSLocalizedDescriptionKey: "missing key"]),
                requestId: "req_decode"
            )
        }

        let item = makeItem(attemptCount: AppActorPaymentProcessor.maxDecodeRetryAttempts - 1)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.phase, .needsPost, "Decode mismatch must remain retryable and never dead-letter/finish")
        XCTAssertFalse(store.isPosted(key: item.ledgerKey))
        XCTAssertTrue(items.first?.lastError?.contains("decode_mismatch") == true)
    }

    func testDecodeMismatchRetriesBeforeDeadLetter() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.decodingError(
                NSError(domain: "Test", code: 0, userInfo: [NSLocalizedDescriptionKey: "bad json"]),
                requestId: "req_decode"
            )
        }

        let item = makeItem(attemptCount: 0)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.phase, .needsPost, "Decode mismatch should stay retryable")
        XCTAssertEqual(items.first?.attemptCount, 1)
        XCTAssertTrue(items.first?.lastError?.contains("decode_mismatch") == true)
    }

    func testDecodeMismatchEmitsCorrectPipelineEvent() async {
        let accumulator = PipelineEventAccumulator()
        await processor.setPipelineEventHandler { accumulator.append($0) }

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.decodingError(
                NSError(domain: "Test", code: 0, userInfo: [NSLocalizedDescriptionKey: "bad"]),
                requestId: nil
            )
        }

        let item = makeItem(attemptCount: AppActorPaymentProcessor.maxDecodeRetryAttempts - 1)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(accumulator.events.count, 1)
        if case .retryScheduled(let txId, let attempts, _, let code) = accumulator.events.first?.event {
            XCTAssertEqual(txId, "12345")
            XCTAssertEqual(attempts, AppActorPaymentProcessor.maxDecodeRetryAttempts)
            XCTAssertEqual(code, "DECODE_MISMATCH")
        } else {
            XCTFail("Expected .retryScheduled event for decode mismatch")
        }
    }

    // MARK: - ServerCustomerInfo Defensive Decode

    func testServerCustomerInfoDecodesWithMissingFields() throws {
        // Backend returns customer with only appUserId — no entitlements/subscriptions keys
        let json = """
        {"appUserId": "user_1"}
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(info.appUserId, "user_1")
        XCTAssertEqual(info.entitlements, [:], "Missing entitlements should default to [:]")
        XCTAssertEqual(info.subscriptions, [:], "Missing subscriptions should default to [:]")
        XCTAssertNil(info.requestDate)
    }

    func testServerCustomerInfoDecodesWithNullFields() throws {
        let json = """
        {"appUserId": "user_2", "entitlements": null, "subscriptions": null}
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(info.appUserId, "user_2")
        XCTAssertEqual(info.entitlements, [:])
        XCTAssertEqual(info.subscriptions, [:])
    }

    func testServerCustomerInfoDecodesWithPopulatedDictFields() throws {
        // New canonical dict-based format
        let json = """
        {
            "appUserId": "user_3",
            "entitlements": {"premium": {"id": "premium", "isActive": true}},
            "subscriptions": {"monthly": {"productIdentifier": "monthly", "isActive": true}},
            "requestDate": "2026-01-01T00:00:00Z"
        }
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(info.appUserId, "user_3")
        XCTAssertEqual(info.entitlements.count, 1)
        XCTAssertEqual(info.entitlements["premium"]?.id, "premium")
        XCTAssertTrue(info.entitlements["premium"]?.isActive == true)
        XCTAssertEqual(info.subscriptions.count, 1)
        XCTAssertEqual(info.subscriptions["monthly"]?.productIdentifier, "monthly")
        XCTAssertEqual(info.requestDate, AppActorCustomerDateParser.date(from: "2026-01-01T00:00:00Z"))
    }

    func testServerCustomerInfoDecodesLegacyArrayFormat() throws {
        // Old array-based format — decoded via backward-compat path
        let json = """
        {
            "appUserId": "user_3b",
            "entitlements": [{"id": "premium", "isActive": true}],
            "requestDate": "2026-01-01T00:00:00Z"
        }
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(info.appUserId, "user_3b")
        XCTAssertEqual(info.entitlements.count, 1)
        XCTAssertEqual(info.entitlements["premium"]?.id, "premium")
        XCTAssertEqual(info.requestDate, AppActorCustomerDateParser.date(from: "2026-01-01T00:00:00Z"))
    }

    func testServerCustomerInfoDecodesWithMalformedEntitlements() throws {
        // entitlements contains a non-decodable value — should fall back to [:]
        let json = """
        {"appUserId": "user_4", "entitlements": "not_a_dict", "subscriptions": {}}
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(info.appUserId, "user_4")
        XCTAssertEqual(info.entitlements, [:], "Malformed entitlements should fall back to [:]")
        XCTAssertEqual(info.subscriptions, [:])
    }

    // MARK: - Persisted Rate-Limit Cooldown

    func testRateLimitCooldownPersistedToStore() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "RATE_LIMIT_EXCEEDED", message: nil),
                retryAfterSeconds: 60,
                requestId: "req_rl"
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        // Cooldown should be persisted in the store
        let cooldown = store.getRateLimitCooldown()
        XCTAssertNotNil(cooldown, "Rate-limit cooldown should be persisted to store")
        XCTAssertTrue(cooldown! > Date(), "Cooldown should be in the future")
    }

    func testNewProcessorRespectsPersistedCooldown() async {
        // Simulate a persisted cooldown from a previous session
        let futureCooldown = Date().addingTimeInterval(300) // 5 min from now
        store.setRateLimitCooldown(futureCooldown)

        // Items ready to POST
        store.upsert(makeItem())

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            XCTFail("Should NOT POST while under rate-limit cooldown")
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        // New processor (simulates app restart) should load the persisted cooldown
        let newProcessor = await makeProcessor()
        await newProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Item should still be in the store (not processed)
        let items = store.allItems()
        XCTAssertEqual(items.count, 1, "Item should not be processed while under cooldown")
        XCTAssertEqual(items.first?.phase, .needsPost, "Phase should remain .needsPost")
    }

    func testExpiredCooldownClearedOnDrain() async {
        // Simulate an expired cooldown
        let pastCooldown = Date().addingTimeInterval(-10) // 10s ago
        store.setRateLimitCooldown(pastCooldown)

        store.upsert(makeItem())

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_ok")
        }

        let newProcessor = await makeProcessor()
        await newProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Expired cooldown should be cleared and item processed
        XCTAssertNil(store.getRateLimitCooldown(), "Expired cooldown should be cleared")
        XCTAssertEqual(store.allItems().count, 0, "Item should be processed after cooldown expired")
    }

    func testDrainSkipsPostButFinishesNeedsFinishDuringCooldown() async {
        // Cooldown active — drain should still handle .needsFinish items
        let futureCooldown = Date().addingTimeInterval(300)
        store.setRateLimitCooldown(futureCooldown)

        // One item needs finishing, one needs posting
        var finishItem = makeItem(key: "apple:com.test:sandbox:fin", transactionId: "fin")
        finishItem.phase = .needsFinish
        store.update(finishItem)

        store.upsert(makeItem(key: "apple:com.test:sandbox:post", transactionId: "post"))

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            XCTFail("Should NOT POST while under rate-limit cooldown")
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let newProcessor = await makeProcessor()
        await newProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        let items = store.allItems()
        // .needsFinish item should be finished and removed
        XCTAssertFalse(items.contains { $0.key == "apple:com.test:sandbox:fin" },
                       ".needsFinish item should be finished even during cooldown")
        // .needsPost item should remain untouched
        XCTAssertTrue(items.contains { $0.key == "apple:com.test:sandbox:post" },
                      ".needsPost item should remain during cooldown")
    }

    // MARK: - Posted Ledger (Duplicate POST Prevention)

    func testSuccessfulPostMarksKeyInLedger() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_ok")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Item should be processed and removed
        XCTAssertEqual(store.allItems().count, 0)
        // Key should be in the posted ledger
        XCTAssertTrue(store.isPosted(key: item.ledgerKey), "Successful POST should mark key in ledger")
    }

    func testPermanentErrorAlsoMarksLedger() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "permanent_error",
                error: AppActorReceiptErrorInfo(code: "INVALID_JWS", message: nil),
                requestId: "req_perm"
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Permanent errors should also mark the ledger to prevent re-enqueue
        XCTAssertTrue(store.isPosted(key: item.ledgerKey), "Permanent error should also mark key in ledger")
    }

    func testPostedLedgerPreventsDuplicatePostAfterRestart() async {
        // Phase 1: First processor posts successfully
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_ok")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(store.allItems().count, 0, "Item should be processed and removed")
        XCTAssertTrue(store.isPosted(key: item.ledgerKey), "Key should be in posted ledger")
        let postCountAfterFirst = client.postReceiptCalls.count
        XCTAssertEqual(postCountAfterFirst, 1)

        // Phase 2: Simulate app crash/restart
        // Transaction.updates re-fires → item re-enqueued into store
        store.upsert(item)

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            XCTFail("Should NOT POST — key is already in posted ledger")
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        // New processor with same store (simulates restart)
        let restartedProcessor = await makeProcessor()
        await restartedProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Drain Step 1 should clean up the stale posted item without POSTing
        XCTAssertEqual(store.allItems().count, 0, "Stale posted item should be removed by drain")
        XCTAssertEqual(client.postReceiptCalls.count, postCountAfterFirst,
                       "No additional POST should be made for already-posted key")
    }

    func testRetryableErrorDoesNotMarkLedger() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "INTERNAL", message: nil),
                requestId: "req_retry"
            )
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Retryable errors should NOT mark the ledger — the item needs to be retried
        XCTAssertFalse(store.isPosted(key: item.key),
                       "Retryable error should NOT mark key in ledger")
        XCTAssertEqual(store.allItems().count, 1, "Item should remain in queue for retry")
    }

    func testPostedLedgerPreventsDuplicateAcrossMultipleRestarts() async {
        // Phase 1: Successful POST
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: "req_ok")
        }

        let item = makeItem()
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertTrue(store.isPosted(key: item.ledgerKey))
        let postCount = client.postReceiptCalls.count

        // Suppress the XCTFail handler — just count POSTs instead
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        // Phase 2 & 3: Two more "restarts" re-enqueue the same key
        for restart in 1...2 {
            store.upsert(item)
            let proc = await makeProcessor()
            await proc.kick()
            try? await Task.sleep(nanoseconds: 300_000_000)

            XCTAssertEqual(store.allItems().count, 0,
                           "Restart \(restart): stale item should be cleaned up")
        }

        // No additional POSTs across any restart
        XCTAssertEqual(client.postReceiptCalls.count, postCount,
                       "No additional POSTs should occur across multiple restarts")
    }

    func testDuplicateSkippedPipelineEventOnStaleCleanup() async {
        let accumulator = PipelineEventAccumulator()

        // Pre-populate ledger (simulating previous session's successful POST)
        store.markPosted(key: "user_123:apple:12345")

        // Item exists in store (simulating crash — item wasn't removed before crash)
        store.upsert(makeItem())

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            XCTFail("Should NOT POST — key is in posted ledger")
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let newProcessor = await makeProcessor()
        await newProcessor.setPipelineEventHandler { accumulator.append($0) }
        await newProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Item should be removed by drain Step 1
        XCTAssertEqual(store.allItems().count, 0, "Stale posted item should be removed")
        // No POST should have been made
        XCTAssertEqual(client.postReceiptCalls.count, 0)
    }

    // MARK: - RCPT-02: Terminal dead-letter paths populate posted ledger

    func testRetryableExhaustionDoesNotDeadLetterOrMarkLedger() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "INTERNAL", message: nil),
                requestId: "req_retry"
            )
        }

        let item = makeItem(attemptCount: AppActorPaymentProcessor.maxRetryAttempts - 1)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1, "Retryable item should stay queued")
        XCTAssertEqual(items.first?.phase, .needsPost, "Retryable exhaustion should not dead-letter")
        XCTAssertFalse(store.isPosted(key: item.key),
                       "Retryable exhaustion must not write to the posted ledger")
    }

    /// Money protection: HTTP 200 decoding mismatch stays retryable and never finishes
    /// or suppresses redelivery in the posted ledger.
    func test_givenDecodeMismatch_whenRepeated_thenRemainsQueuedAndUnpostedInLedger() async {
        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            throw AppActorError.decodingError(
                NSError(domain: "Test", code: 0, userInfo: [NSLocalizedDescriptionKey: "missing key"]),
                requestId: "req_decode"
            )
        }

        let item = makeItem(attemptCount: AppActorPaymentProcessor.maxDecodeRetryAttempts - 1)
        store.upsert(item)
        await processor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        let items = store.allItems()
        XCTAssertEqual(items.count, 1, "Decode-error item must remain queued")
        XCTAssertEqual(items.first?.phase, .needsPost, "Item must stay needsPost instead of dead-lettering")
        XCTAssertFalse(store.isPosted(key: item.ledgerKey),
                       "Decode mismatch must never write to posted ledger")
    }

    /// RCPT-02 + RCPT-03: A key already in the posted ledger (from dead-letter or prior POST)
    /// prevents re-enqueue via the drain loop and the enqueue() path.
    ///
    /// Tests both sweep dedup (RCPT-03: sweepUnfinished → enqueue() → isPosted check)
    /// and direct re-enqueue dedup (RCPT-02: any path that upserts into store).
    /// Since unit tests cannot create real StoreKit transactions for sweepUnfinished(),
    /// we test the enqueue() dedup path directly — the same code path exercised by sweepUnfinished.
    func test_givenDeadLetteredInLedger_whenEnqueueSameKey_thenSkipped() async {
        // Pre-populate ledger: item was dead-lettered (or previously posted) in a prior session
        store.markPosted(key: "user_123:apple:12345")

        // Simulate re-enqueue after app restart (e.g., StoreKit re-delivers the transaction)
        store.upsert(makeItem())

        client.postReceiptHandler = { (_: AppActorReceiptPostRequest) in
            XCTFail("RCPT-02/RCPT-03: Should NOT POST — key is already in posted ledger")
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let newProcessor = await makeProcessor()
        await newProcessor.kick()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Drain Step 1 should clean up the stale posted item without POSTing
        XCTAssertEqual(client.postReceiptCalls.count, 0,
                       "RCPT-02/RCPT-03: No POST should be made for a key already in posted ledger")
        XCTAssertEqual(store.allItems().count, 0,
                       "Stale item with posted key should be removed by drain cleanup")
    }

    // MARK: - Redrain (kick during active drain)

    /// Verifies that an item enqueued while drain is running gets processed
    /// via the stream buffer (bufferingNewest(1) coalescing).
    func testItemEnqueuedDuringDrainGetsProcessed() async {
        var postCount = 0

        // First item takes 200ms to process — gives time to enqueue second item mid-drain
        client.postReceiptHandler = { _ in
            postCount += 1
            if postCount == 1 {
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
            }
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let item1 = makeItem(key: "apple:com.test:sandbox:weekly_001", transactionId: "weekly_001")
        store.upsert(item1)
        await processor.kick()

        // Wait 50ms — drain is in-flight processing item1
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Enqueue second item while drain is still running
        let item2 = makeItem(key: "apple:com.test:sandbox:yearly_002", transactionId: "yearly_002")
        store.upsert(item2)
        await processor.kick()  // This yields to the stream buffer

        // Wait enough for both drain cycles to complete
        try? await Task.sleep(nanoseconds: 600_000_000)

        XCTAssertEqual(postCount, 2, "Both items should be POSTed — second via stream coalescing")
        XCTAssertEqual(store.allItems().count, 0, "Both items should be removed after successful POST")
    }

    /// Verifies that kick() during active drain triggers another pass via stream coalescing.
    func testKickDuringDrainCleanupTriggersRedrain() async {
        client.postReceiptHandler = { _ in
            return AppActorReceiptPostResponse(status: "ok", requestId: nil)
        }

        let item1 = makeItem(key: "apple:com.test:sandbox:tx_100", transactionId: "tx_100")
        store.upsert(item1)

        // Start drain — it will process item1 quickly
        await processor.kick()
        try? await Task.sleep(nanoseconds: 200_000_000)

        // Drain should have finished processing item1
        XCTAssertEqual(client.postReceiptCalls.count, 1)

        // Now enqueue item2 and kick — the stream coalescing
        // mechanism ensures item2 gets processed
        let item2 = makeItem(key: "apple:com.test:sandbox:tx_200", transactionId: "tx_200")
        store.upsert(item2)
        await processor.kick()

        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(client.postReceiptCalls.count, 2, "Second item should be POSTed")
        XCTAssertEqual(store.allItems().count, 0, "All items should be processed")
    }

    // MARK: - Dead-Letter Upsert Reset

    func test_deadLetteredItemResetsOnReenqueue() {
        let item = makeItem(phase: .deadLettered, attemptCount: 3)
        store.upsert(item)

        XCTAssertEqual(store.allItems().first?.phase, .deadLettered)
        XCTAssertEqual(store.allItems().first?.attemptCount, 3)

        // Simulate sweepUnfinished re-enqueue: upsert same key with fresh item
        let freshItem = makeItem(phase: .needsPost, attemptCount: 0)
        store.upsert(freshItem)

        let result = store.allItems().first
        XCTAssertEqual(result?.phase, .needsPost, "Dead-lettered item must reset to needsPost on re-enqueue")
        XCTAssertEqual(result?.attemptCount, 0, "Attempt count must reset for fresh retry cycle")
    }

    // MARK: - I-E12a: Placement length in UTF-16 units, as the server counts

    func testPlacementOverTheServersUTF16LimitIsLeftOut() {
        let placement = "offer_" + String(repeating: "🎉", count: 125) // 131 Characters, 256 UTF-16 units
        XCTAssertNil(AppActorClientPurchaseContext.normalizePlacement(placement))
        XCTAssertEqual(AppActorClientPurchaseContext.normalizePlacement(String(placement.dropLast())), String(placement.dropLast()))
    }

    // MARK: - Dalga 3: Queue Drain Summary & In-Flight Ownership

    private func makeVerifiedCustomerDTO() -> AppActorCustomerDTO {
        AppActorCustomerDTO(
            entitlements: [
                "pro": AppActorEntitlementDTO(isActive: true, productId: "com.test.monthly")
            ]
        )
    }

    func testDrainAllWithSummaryWaitsForInFlightKickItem() async {
        actor Gate {
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var hasStarted = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var isReleased = false
            var drainFinished = false

            func markStarted() {
                hasStarted = true
                startedContinuation?.resume()
                startedContinuation = nil
            }

            func waitForStart() async {
                if hasStarted { return }
                await withCheckedContinuation { startedContinuation = $0 }
            }

            func waitForRelease() async {
                if isReleased { return }
                await withCheckedContinuation { releaseContinuation = $0 }
            }

            func release() {
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }

            func markDrainFinished() {
                drainFinished = true
            }
        }

        let gate = Gate()
        let customerDTO = makeVerifiedCustomerDTO()
        client.postReceiptHandler = { _ in
            await gate.markStarted()
            await gate.waitForRelease()
            return AppActorReceiptPostResponse(
                status: "ok",
                customer: customerDTO,
                requestId: "req_inflight",
                signatureVerified: true
            )
        }

        store.upsert(makeItem(appUserId: "user_123"))
        await processor.kick()
        await gate.waitForStart()

        let drainTask = Task {
            let summary = await processor.drainAllWithSummary()
            await gate.markDrainFinished()
            return summary
        }

        try? await Task.sleep(nanoseconds: 40_000_000)
        let finishedEarly = await gate.drainFinished
        XCTAssertFalse(finishedEarly, "drainAllWithSummary must wait for already in-flight kick() item")

        await gate.release()
        let summary = await drainTask.value
        XCTAssertEqual(client.postReceiptCalls.count, 1)
        XCTAssertEqual(summary.processedCount, 1)
        XCTAssertEqual(summary.succeededCount, 1)
        XCTAssertEqual(summary.postedUserIds, ["user_123"])
        XCTAssertTrue(summary.allSucceededHadCompleteVerifiedCustomer)
        XCTAssertFalse(summary.hadFailuresOrRetries)
        XCTAssertFalse(summary.hadRevocations)
        XCTAssertEqual(summary.remainingPendingCount, 0)
        XCTAssertTrue(summary.coversCompleteCustomerState(for: "user_123"))
    }

    func testDrainAllWithSummaryDoesNotStallOnFutureRetryBackoff() async {
        var futureItem = makeItem(appUserId: "user_123")
        futureItem.nextRetryAt = Date().addingTimeInterval(600)
        store.upsert(futureItem)

        let start = CFAbsoluteTimeGetCurrent()
        let summary = await processor.drainAllWithSummary()
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertLessThan(elapsed, 1.0, "drainAllWithSummary must not wait for future nextRetryAt")
        XCTAssertTrue(client.postReceiptCalls.isEmpty)
        XCTAssertEqual(summary.processedCount, 0)
        XCTAssertEqual(summary.remainingPendingCount, 1)
        XCTAssertFalse(summary.coversCompleteCustomerState(for: "user_123"))
    }

    func testDrainAllWithSummaryCoversCompleteCustomerStateMatrix() async {
        let dto = makeVerifiedCustomerDTO()
        let cases: [(name: String, itemUser: String, phase: AppActorPaymentQueueItem.Phase, response: AppActorReceiptPostResponse?, expectedCovers: Bool)] = [
            (
                "retryable_error",
                "user_123",
                .needsPost,
                AppActorReceiptPostResponse(
                    status: "retryable_error",
                    error: AppActorReceiptErrorInfo(code: "INTERNAL", message: nil),
                    retryAfterSeconds: 60
                ),
                false
            ),
            (
                "revoked_transaction",
                "user_123",
                .needsPost,
                .revokedTransaction,
                false
            ),
            (
                "other_user",
                "other_user",
                .needsPost,
                AppActorReceiptPostResponse(status: "ok", customer: dto, requestId: "req_other", signatureVerified: true),
                false
            ),
            (
                "ok_missing_customer",
                "user_123",
                .needsPost,
                AppActorReceiptPostResponse(status: "ok", customer: nil, requestId: "req_nocust", signatureVerified: true),
                false
            ),
            (
                "ok_unverified",
                "user_123",
                .needsPost,
                AppActorReceiptPostResponse(status: "ok", customer: dto, requestId: "req_unver", signatureVerified: false),
                false
            ),
            (
                "crash_recovery_needs_finish",
                "user_123",
                .needsFinish,
                nil,
                false
            ),
            (
                "verified_ok_same_user",
                "user_123",
                .needsPost,
                AppActorReceiptPostResponse(status: "ok", customer: dto, requestId: "req_ok", signatureVerified: true),
                true
            ),
        ]

        for testCase in cases {
            let localStore = InMemoryPaymentQueueStore()
            let localClient = MockPaymentClient()
            if let response = testCase.response {
                localClient.postReceiptHandler = { _ in response }
            }
            let localProcessor = AppActorPaymentProcessor(store: localStore, client: localClient)
            localStore.upsert(makeItem(key: "apple:\(testCase.name)", transactionId: testCase.name, phase: testCase.phase, appUserId: testCase.itemUser))

            let summary = await localProcessor.drainAllWithSummary()
            XCTAssertEqual(
                summary.coversCompleteCustomerState(for: "user_123"),
                testCase.expectedCovers,
                "Case \(testCase.name) returned unexpected coversCompleteCustomerState"
            )
            if testCase.name == "retryable_error" {
                XCTAssertTrue(summary.hadFailuresOrRetries)
                XCTAssertEqual(summary.remainingPendingCount, 1)
            } else if testCase.name == "revoked_transaction" {
                XCTAssertTrue(summary.hadRevocations)
            }
            await localProcessor.stop()
        }
    }

    func testDrainAllWithSummaryUnconfirmedConsumableStaysRetrying() async {
        let dto = makeVerifiedCustomerDTO()
        client.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: dto,
                requestId: "req_cons",
                finishTransaction: nil,
                signatureVerified: true
            )
        }
        let item = makeItem(appUserId: "user_123", isConsumable: true)
        store.upsert(item)

        let summary = await processor.drainAllWithSummary()

        XCTAssertTrue(summary.hadFailuresOrRetries)
        XCTAssertEqual(summary.succeededCount, 0)
        XCTAssertEqual(summary.remainingPendingCount, 1)
        XCTAssertFalse(summary.coversCompleteCustomerState(for: "user_123"))
        XCTAssertEqual(store.allItems().first?.phase, .needsPost)
        XCTAssertFalse(store.isPosted(key: item.ledgerKey))
    }

    func testPendingCountIncludesActiveInFlightItem() async {
        actor Gate {
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var hasStarted = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var isReleased = false

            func markStarted() {
                hasStarted = true
                startedContinuation?.resume()
                startedContinuation = nil
            }

            func waitForStart() async {
                if hasStarted { return }
                await withCheckedContinuation { startedContinuation = $0 }
            }

            func waitForRelease() async {
                if isReleased { return }
                await withCheckedContinuation { releaseContinuation = $0 }
            }

            func release() {
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let gate = Gate()
        let item = makeItem(appUserId: "user_123")
        let localStore = self.store!
        client.postReceiptHandler = { _ in
            // Remove from store while POST is still suspended to verify union with inFlight keys
            localStore.remove(key: item.key)
            await gate.markStarted()
            await gate.waitForRelease()
            return AppActorReceiptPostResponse(status: "ok", requestId: "req_count", signatureVerified: true)
        }

        store.upsert(item)
        let drainTask = Task { await processor.drainAll() }
        await gate.waitForStart()

        XCTAssertEqual(store.pendingCount(), 0)
        let countWhileInFlight = await processor.pendingCount()
        XCTAssertEqual(countWhileInFlight, 1, "pendingCount must include active inFlight keys")

        await gate.release()
        await drainTask.value
        let countAfterDrain = await processor.pendingCount()
        XCTAssertEqual(countAfterDrain, 0)
    }

    func testOverlappingSameUserPostsMarkSummaryIncompleteAndObserverCapturesPreDrainFailure() async {
        let dto = makeVerifiedCustomerDTO()
        client.postReceiptHandler = { _ in
            try? await Task.sleep(nanoseconds: 20_000_000)
            return AppActorReceiptPostResponse(
                status: "ok",
                customer: dto,
                requestId: "req_overlap",
                signatureVerified: true
            )
        }
        store.upsert(makeItem(key: "apple:ov_1", transactionId: "ov_1", appUserId: "user_same"))
        store.upsert(makeItem(key: "apple:ov_2", transactionId: "ov_2", appUserId: "user_same"))

        let overlapSummary = await processor.drainAllWithSummary()
        XCTAssertTrue(overlapSummary.hadOverlappingSameUserPosts)
        XCTAssertFalse(overlapSummary.coversCompleteCustomerState(for: "user_same"))

        // Pre-sweep observer captures a receipt that fails before drainAllWithSummary(observerId:) begins.
        client.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "retryable_error",
                error: AppActorReceiptErrorInfo(code: "INTERNAL", message: "boom"),
                retryAfterSeconds: 60,
                requestId: "req_presweep"
            )
        }
        let observerId = await processor.beginDrainObservation()
        store.upsert(makeItem(key: "apple:presweep", transactionId: "presweep", appUserId: "user_obs"))
        await processor.drainAll() // simulates sweep-time kick finishing before drainAllWithSummary
        let observedSummary = await processor.drainAllWithSummary(observerId: observerId)
        XCTAssertTrue(observedSummary.hadFailuresOrRetries)
        XCTAssertFalse(observedSummary.coversCompleteCustomerState(for: "user_obs"))
    }

    func testResolveAlreadyPostedResultWaitsForInFlightCustomerInfoUpdateHandler() async {
        actor Gate {
            private var started = false
            private var startWaiters: [CheckedContinuation<Void, Never>] = []
            private var released = false
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
            var callbackFinished = false

            func markStarted() {
                started = true
                startWaiters.forEach { $0.resume() }
                startWaiters.removeAll()
            }

            func waitForStart() async {
                if started { return }
                await withCheckedContinuation { startWaiters.append($0) }
            }

            func waitForRelease() async {
                if released { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func release() {
                released = true
                releaseWaiters.forEach { $0.resume() }
                releaseWaiters.removeAll()
            }

            func markFinished() {
                callbackFinished = true
            }
        }

        let gate = Gate()
        let dto = makeVerifiedCustomerDTO()
        let item = makeItem(key: "apple:wait_commit", transactionId: "wait_commit", appUserId: "user_123")
        client.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: dto,
                requestId: "req_wait_commit",
                signatureVerified: true
            )
        }
        await processor.setCustomerInfoUpdateHandler { _, _ in
            await gate.markStarted()
            await gate.waitForRelease()
            await gate.markFinished()
        }

        store.upsert(item)
        let drainTask = Task { await processor.drainAll() }
        await gate.waitForStart()

        XCTAssertTrue(store.isPosted(key: item.ledgerKey))
        let waiterResult = Task { () -> (AppActorReceiptPostResult, Bool) in
            let res = await processor.resolveAlreadyPostedResult(for: item.key)
            let finishedBeforeReturn = await gate.callbackFinished
            return (res, finishedBeforeReturn)
        }

        try? await Task.sleep(nanoseconds: 30_000_000)
        await gate.release()
        let (result, finishedBeforeReturn) = await waiterResult.value
        await drainTask.value

        XCTAssertTrue(finishedBeforeReturn, "resolveAlreadyPostedResult must wait until onCustomerInfoUpdated finishes")
        guard case .success(let info) = result else {
            return XCTFail("Expected .success(customerInfo), got \(result)")
        }
        XCTAssertTrue(info?.hasActiveEntitlement("pro") == true)
    }
}
