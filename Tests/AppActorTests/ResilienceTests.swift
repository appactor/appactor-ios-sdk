import XCTest
@testable import AppActor

final class ResilienceTests: XCTestCase {
    func testLoginHistoryIsOwnerScopedAndClearedWithIdentity() {
        let storage = InMemoryPaymentStorage()
        let anonymous = storage.generateAnonymousAppUserId()
        let first = storage.ensureAppAccountToken()
        storage.setAppUserId("user")
        storage.setFoldedAnonymousAppUser((anonymousId: anonymous, into: "user"))
        storage.bindLoginToken(from: anonymous, to: "user")
        let owner = storage.appAccountToken
        func eligible(_ token: UUID?) -> Bool {
            AppActorStoreKitEntitlementChecker.isTransactionEligible(
                revocationDate: nil, isUpgraded: false, expirationDate: nil,
                transactionAppAccountToken: token, expectedAppAccountToken: owner,
                previousTokens: storage.previousTokens(for: owner))
        }
        XCTAssertTrue(eligible(nil))
        XCTAssertTrue(eligible(owner))
        XCTAssertTrue(eligible(first))
        XCTAssertFalse(eligible(UUID()))
        XCTAssertTrue(storage.previousTokens(for: UUID()).isEmpty)
        storage.clearAppAccountToken()
        XCTAssertFalse(eligible(first))
    }

    func testLegacyHistoryCannotAuthorizeAnotherIdentifiedAccount() {
        let storage = InMemoryPaymentStorage()
        let anonymous = storage.generateAnonymousAppUserId()
        let alias = storage.ensureAppAccountToken()
        storage.setFoldedAnonymousAppUser((anonymousId: anonymous, into: "first"))
        let first = InMemoryPaymentStorage.deterministicAppAccountToken(for: "first")
        let second = InMemoryPaymentStorage.deterministicAppAccountToken(for: "second")
        storage.set([second, first, alias].map(\.uuidString).joined(separator: ","),
                    forKey: AppActorPaymentStorageKey.tokenHistory)
        XCTAssertTrue(storage.previousTokens(for: second).isEmpty)
        storage.setFoldedAnonymousAppUser((anonymousId: anonymous, into: "second"))
        XCTAssertEqual(storage.previousTokens(for: second), [alias])
    }

    func testSubscriptionExpiresOfflineAndPreservesWireGrant() throws {
        let expiry = Date(timeIntervalSince1970: 100)
        let sub = AppActorSubscriptionInfo(productIdentifier: "p", isActive: true, expiresDate: expiry)
        XCTAssertTrue(sub.isActive(at: expiry.addingTimeInterval(-1)))
        XCTAssertFalse(sub.isActive(at: expiry))
        XCTAssertFalse(sub.isActive)
        XCTAssertEqual(try JSONDecoder().decode(AppActorSubscriptionInfo.self, from: JSONEncoder().encode(sub)), sub)
        for status in ["grace", "grace_period"] {
            let grace = AppActorSubscriptionInfo(productIdentifier: "p", isActive: true,
                expiresDate: expiry, status: status, gracePeriodExpiresAt: expiry.addingTimeInterval(10))
            XCTAssertTrue(grace.isInGracePeriod)
            XCTAssertTrue(grace.isActive(at: expiry))
            XCTAssertFalse(grace.isActive(at: expiry.addingTimeInterval(10)))
        }
        XCTAssertFalse(AppActorSubscriptionInfo(productIdentifier: "p", isActive: true, status: "revoked").isActive)
    }

    func testCacheMigrationPreservesCiphertextAndExcludesBackup() throws {
        XCTAssertTrue(AppActorCacheDiskStore.defaultDirectory.path.hasSuffix("/Application Support/appactor/http-cache-v2"))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("old")
        let new = root.appendingPathComponent("new")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: old.appendingPathComponent("item.cache"))
        _ = AppActorCacheDiskStore(directory: new, legacyDirectory: old)
        XCTAssertEqual(try new.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("item.cache")), bytes)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
    }

    func testConcurrentFlushAndMissingAttributeDelete() async throws {
        let client = MockPaymentClient()
        client.deleteAttributeHandler = { _, _ in
            try await Task.sleep(nanoseconds: 20_000_000)
            throw AppActorError.serverError(httpStatus: 404, code: "missing", message: nil, details: nil, requestId: nil)
        }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: client)
        try manager.enqueueAttributes(appUserId: "u", attributes: [:], unsetKeys: ["legacy"])
        async let first: Void = manager.flush(appUserId: "u")
        async let second: Void = manager.flush(appUserId: "u")
        _ = try await (first, second)
        XCTAssertEqual(client.deleteAttributeCalls.count, 1)
        XCTAssertNil(manager.pendingBucket(appUserId: "u"))
    }

    func testLateCompletionCannotRemoveSameValueInNewSession() async throws {
        let client = MockPaymentClient()
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: client)
        let started = expectation(description: "old request in flight")
        let (stream, gate) = AsyncStream<Void>.makeStream()
        // Simulate an HTTP transport that still returns success after cancellation.
        let response = Task { for await _ in stream { break } }
        client.patchAttributesHandler = { _, _ in
            started.fulfill()
            await response.value
            return AppActorMutationResult(requestId: "old")
        }
        try manager.enqueueAttributes(appUserId: "u", attributes: ["key": .string("same")])
        let old = Task { try await manager.flush(appUserId: "u") }
        await fulfillment(of: [started], timeout: 2)
        manager.resetToDefaultStorage(clearQueue: true)
        let next = MockPaymentClient()
        manager.updateDependencies(storage: InMemoryPaymentStorage(), client: next)
        try manager.enqueueAttributes(appUserId: "u", attributes: ["key": .string("same")])
        gate.finish()
        do {
            try await old.value
            XCTFail("Expected stale flush to stop")
        } catch is CancellationError {}
        XCTAssertEqual(manager.pendingBucket(appUserId: "u")?.attributes["key"], .string("same"))
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(next.patchAttributesCalls.count, 1)
    }

    func testInFlightUpdateIsSentAfterFirstBatch() async throws {
        let client = MockPaymentClient()
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: client)
        client.patchAttributesHandler = { [weak manager] user, request in
            if request.attributes["key"] == .string("first") {
                try manager?.enqueueAttributes(appUserId: user, attributes: ["key": .string("second")])
            }
            return AppActorMutationResult(requestId: "ok")
        }
        try manager.enqueueAttributes(appUserId: "u", attributes: ["key": .string("first")])
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(client.patchAttributesCalls.map { $0.request.attributes["key"] }, [.string("first"), .string("second")])
        XCTAssertNil(manager.pendingBucket(appUserId: "u"))
    }

    func testRateLimitAllowsManagerFallback() {
        XCTAssertTrue(AppActorError.serverError(httpStatus: 429, code: nil, message: nil,
            details: nil, requestId: nil).isNetworkOrServerError)
    }

    func testConcurrentLoggingAndParsing() {
        let saved = AppActorLogger.level
        defer { AppActorLogger.level = saved }
        DispatchQueue.concurrentPerform(iterations: 50) { i in
            AppActorLogger.level = i.isMultiple(of: 2) ? .default : .verbose
            _ = AppActorLogger.level
            XCTAssertNotNil(AppActorCustomerDateParser.date(from: "2026-01-01T00:00:00.123Z"))
        }
    }
}
