import XCTest
@testable import AppActor

// MARK: - Helpers

private func makeDTOs(_ configs: [(String, AppActorConfigValue, String)]) -> [AppActorRemoteConfigItemDTO] {
    configs.map { AppActorRemoteConfigItemDTO(key: $0.0, value: $0.1, valueType: $0.2) }
}

// MARK: - Tests

final class RemoteConfigManagerTests: XCTestCase {

    private let defaultUserId = "user_123"

    private var client: MockPaymentClient!
    private var etagManager: AppActorETagManager!
    private var cacheDir: URL!
    private var currentDate: Date!
    private var manager: AppActorRemoteConfigManager!

    override func setUp() {
        super.setUp()
        client = MockPaymentClient()
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appactor_remote_config_test_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        currentDate = Date()
        manager = AppActorRemoteConfigManager(
            client: client,
            etagManager: etagManager,
            dateProvider: { [unowned self] in self.currentDate }
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cacheDir)
        super.tearDown()
    }

    // MARK: - Basic Fetch

    func testFreshFetchReturnsItems() async throws {
        let dtos = makeDTOs([
            ("has_rating", .bool(true), "boolean"),
            ("min_version", .string("2.0.0"), "string"),
            ("max_retries", .int(5), "number"),
        ])
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(dtos, eTag: "etag_1", requestId: "req_1", signatureVerified: false, requiresUserContext: false)
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)

        XCTAssertEqual(configs.items.count, 3)
        XCTAssertEqual(configs["has_rating"]?.boolValue, true)
        XCTAssertEqual(configs["min_version"]?.stringValue, "2.0.0")
        XCTAssertEqual(configs["max_retries"]?.intValue, 5)
    }

    // MARK: - TTL Cache

    func testReturnsCachedWithinTTL() async throws {
        let dtos = makeDTOs([("flag", .bool(true), "boolean")])
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(dtos, eTag: "etag_1", requestId: "req_1", signatureVerified: false, requiresUserContext: false)
        }

        // First call: fetches from network
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 1)

        // Advance 2 minutes (within 5min TTL)
        currentDate = currentDate.addingTimeInterval(120)

        // Second call: returns from cache, no network call
        let cached = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 1) // Still 1
        XCTAssertEqual(cached["flag"]?.boolValue, true)
    }

    func testAppVersionChangeBypassesFreshMemoryCache() async throws {
        client.getRemoteConfigsHandler = { _, appVersion, _, _ in
            let value = appVersion == "2.0.0" ? "v2" : "v1"
            return .fresh(makeDTOs([("flag", .string(value), "string")]), eTag: "etag_\(value)", requestId: "req_\(value)", signatureVerified: false, requiresUserContext: false)
        }

        let first = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(first["flag"]?.stringValue, "v1")

        currentDate = currentDate.addingTimeInterval(120)

        let second = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.0.0", country: "TR")
        XCTAssertEqual(second["flag"]?.stringValue, "v2")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
    }

    func testCountryChangeBypassesFreshMemoryCache() async throws {
        client.getRemoteConfigsHandler = { _, _, country, _ in
            let value = country == "US" ? "us" : "tr"
            return .fresh(makeDTOs([("country_flag", .string(value), "string")]), eTag: "etag_\(value)", requestId: "req_\(value)", signatureVerified: false, requiresUserContext: false)
        }

        let first = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "tr")
        XCTAssertEqual(first["country_flag"]?.stringValue, "tr")
        XCTAssertEqual(client.getRemoteConfigsCalls[0].country, "TR")

        currentDate = currentDate.addingTimeInterval(120)

        let second = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "US")
        XCTAssertEqual(second["country_flag"]?.stringValue, "us")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
    }

    func testRefetchesAfterTTLExpiry() async throws {
        let dtos = makeDTOs([("flag", .bool(true), "boolean")])
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(dtos, eTag: "etag_1", requestId: "req_1", signatureVerified: false, requiresUserContext: false)
        }

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 1)

        // Advance 6 minutes (past 5min TTL)
        currentDate = currentDate.addingTimeInterval(360)

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
    }

    // MARK: - 304 Not Modified

    func testNotModifiedReturnsInMemoryCache() async throws {
        let dtos = makeDTOs([("flag", .bool(true), "boolean")])
        var callCount = 0
        client.getRemoteConfigsHandler = { _, _, _, _ in
            callCount += 1
            if callCount == 1 {
                return .fresh(dtos, eTag: "etag_1", requestId: "req_1", signatureVerified: false, requiresUserContext: false)
            }
            return .notModified(eTag: "etag_1", requestId: "req_2", requiresUserContext: false)
        }

        // First call: fresh
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)

        // Expire TTL
        currentDate = currentDate.addingTimeInterval(360)

        // Second call: 304, should return cached
        let result = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertEqual(result["flag"]?.boolValue, true)
        XCTAssertEqual(callCount, 2)
    }

    // MARK: - Clear Cache

    func testClearCacheRemovesInMemoryState() async throws {
        let dtos = makeDTOs([("flag", .bool(true), "boolean")])
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(dtos, eTag: "etag_1", requestId: "req_1", signatureVerified: false, requiresUserContext: false)
        }

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        let cached = await manager.cached
        XCTAssertNotNil(cached)

        await manager.clearCache(appUserId: defaultUserId)
        let after = await manager.cached
        XCTAssertNil(after)
    }

    func testClearCacheRemovesAllContextVariantsForUser() async throws {
        client.getRemoteConfigsHandler = { _, appVersion, _, _ in
            let value = appVersion == "2.0.0" ? "v2" : "v1"
            return .fresh(makeDTOs([("flag", .string(value), "string")]), eTag: "etag_\(value)", requestId: "req_\(value)", signatureVerified: false, requiresUserContext: false)
        }

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "TR")
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.0.0", country: "TR")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)

        await manager.clearCache(appUserId: defaultUserId)

        currentDate = currentDate.addingTimeInterval(120)
        let refetched = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(refetched["flag"]?.stringValue, "v1")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 3)
    }

    func testClearCacheCancelsInFlightAndPreventsStaleWrite() async throws {
        client.getRemoteConfigsHandler = { _, _, _, _ in
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                // Simulate a transport layer that still returns after cancellation.
            }
            return .fresh(
                makeDTOs([("flag", .string("stale"), "string")]),
                eTag: "etag_stale",
                requestId: "req_stale",
                signatureVerified: false,
                requiresUserContext: false
            )
        }

        let fetchTask = Task<AppActorRemoteConfigs, Error> {
            try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "TR")
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        await manager.clearCache(appUserId: defaultUserId)

        do {
            _ = try await fetchTask.value
            XCTFail("Expected in-flight remote config fetch to be cancelled after clearCache")
        } catch is CancellationError {
            // Expected: stale response must not repopulate cache after invalidation.
        }

        let cachedAfterClear = await manager.cached
        XCTAssertNil(cachedAfterClear)

        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(
                makeDTOs([("flag", .string("fresh"), "string")]),
                eTag: "etag_fresh",
                requestId: "req_fresh",
                signatureVerified: false,
                requiresUserContext: false
            )
        }
        let refetched = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "1.0.0", country: "TR")
        XCTAssertEqual(refetched["flag"]?.stringValue, "fresh")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[1].eTag)
    }

    // MARK: - Query Params Forwarding

    func testPassesQueryParamsToClient() async throws {
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh([], eTag: nil, requestId: "req_public", signatureVerified: false, requiresUserContext: false)
        }

        _ = try await manager.getRemoteConfigs(
            appUserId: "user_123",
            appVersion: "2.1.0",
            country: "TR"
        )

        XCTAssertEqual(client.getRemoteConfigsCalls.count, 1)
        let call = client.getRemoteConfigsCalls[0]
        XCTAssertNil(call.appUserId)
        XCTAssertEqual(call.appVersion, "2.1.0")
        XCTAssertEqual(call.country, "TR")
    }

    func testPublicFirstFetchRefetchesWithUserWhenRequired() async throws {
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                return .fresh(
                    makeDTOs([("paywall", .string("public"), "string")]),
                    eTag: "etag_public",
                    requestId: "req_public",
                    signatureVerified: false,
                    requiresUserContext: true
                )
            }
            return .fresh(
                makeDTOs([("paywall", .string("premium"), "string")]),
                eTag: "etag_user",
                requestId: "req_user",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "tr")

        XCTAssertEqual(configs["paywall"]?.stringValue, "premium")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[0].country, "TR")
        XCTAssertEqual(client.getRemoteConfigsCalls[1].appUserId, defaultUserId)
    }

    func testMissingUserContextHeaderRefetchesWithUserWhenAppUserIdPresent() async throws {
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                return .fresh(
                    makeDTOs([("audience", .string("public"), "string")]),
                    eTag: "etag_public",
                    requestId: "req_public",
                    signatureVerified: false,
                    requiresUserContext: nil
                )
            }
            return .fresh(
                makeDTOs([("audience", .string("premium"), "string")]),
                eTag: "etag_user",
                requestId: "req_user",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["audience"]?.stringValue, "premium")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[1].appUserId, defaultUserId)
    }

    func testHeaderlessFreshPublicCacheDoesNotSatisfyUserContext() async throws {
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                return .fresh(
                    makeDTOs([("audience", .string("public"), "string")]),
                    eTag: "etag_public",
                    requestId: "req_public",
                    signatureVerified: false,
                    requiresUserContext: nil
                )
            }
            return .fresh(
                makeDTOs([("audience", .string("premium"), "string")]),
                eTag: "etag_user",
                requestId: "req_user",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        _ = try await manager.getRemoteConfigs(appUserId: nil, appVersion: "2.1.0", country: "TR")
        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["audience"]?.stringValue, "premium")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[1].appUserId, defaultUserId)
    }

    func testConcurrentPublicProbeAwaitersAllRefetchWithUserWhenRequired() async throws {
        var publicCalls = 0
        var userCalls = 0
        let lock = NSLock()
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                lock.withLock { publicCalls += 1 }
                try await Task.sleep(nanoseconds: 20_000_000)
                return .fresh(
                    makeDTOs([("audience", .string("public"), "string")]),
                    eTag: "etag_public",
                    requestId: "req_public",
                    signatureVerified: false,
                    requiresUserContext: true
                )
            }
            lock.withLock { userCalls += 1 }
            try await Task.sleep(nanoseconds: 20_000_000)
            return .fresh(
                makeDTOs([("audience", .string("premium"), "string")]),
                eTag: "etag_user",
                requestId: "req_user",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        async let first = manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        async let second = manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        let results = try await [first, second]

        XCTAssertEqual(results.map { $0["audience"]?.stringValue }, ["premium", "premium"])
        XCTAssertEqual(lock.withLock { publicCalls }, 1)
        XCTAssertEqual(lock.withLock { userCalls }, 1)
    }

    func testRememberedUserModeSkipsPublicProbe() async throws {
        var callCount = 0
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            callCount += 1
            if callCount == 1 {
                XCTAssertNil(appUserId)
                return .fresh([], eTag: "etag_public", requestId: "req_public", signatureVerified: false, requiresUserContext: true)
            }
            XCTAssertEqual(appUserId, self.defaultUserId)
            return .fresh(
                makeDTOs([("audience", .string("user"), "string")]),
                eTag: "etag_user_\(callCount)",
                requestId: "req_user_\(callCount)",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        await manager.clearCache(appUserId: defaultUserId)

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["audience"]?.stringValue, "user")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 3)
        XCTAssertEqual(client.getRemoteConfigsCalls[2].appUserId, defaultUserId)
    }

    func testRememberedUserModeExpiresAndProbesPublicAgain() async throws {
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                return .fresh([], eTag: "etag_public", requestId: "req_public", signatureVerified: false, requiresUserContext: true)
            }
            return .fresh(
                makeDTOs([("audience", .string("user"), "string")]),
                eTag: "etag_user",
                requestId: "req_user",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        currentDate = currentDate.addingTimeInterval(360)
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(client.getRemoteConfigsCalls.count, 4)
        XCTAssertNil(client.getRemoteConfigsCalls[2].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[3].appUserId, defaultUserId)
    }

    func testPublicNotModifiedWithUserContextHeaderRefetchesWithUser() async throws {
        await etagManager.storeFresh(
            makeDTOs([("audience", .string("public"), "string")]),
            for: .remoteConfigsContext(appUserId: nil, appVersion: "2.1.0", country: "TR"),
            eTag: "etag_public"
        )
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                return .notModified(eTag: "etag_public", requestId: "req_public_304", requiresUserContext: true)
            }
            return .fresh(
                makeDTOs([("audience", .string("premium"), "string")]),
                eTag: "etag_user",
                requestId: "req_user",
                signatureVerified: false,
                requiresUserContext: true
            )
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["audience"]?.stringValue, "premium")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[1].appUserId, defaultUserId)
    }

    func testUnknownPublicDiskFallbackPrefersUserCacheWhenAvailable() async throws {
        await etagManager.storeFresh(
            makeDTOs([("audience", .string("public"), "string")]),
            for: .remoteConfigsContext(appUserId: nil, appVersion: "2.1.0", country: "TR"),
            eTag: "etag_public"
        )
        await etagManager.storeFresh(
            makeDTOs([("audience", .string("premium"), "string")]),
            for: .remoteConfigsContext(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR"),
            eTag: "etag_user"
        )
        client.getRemoteConfigsHandler = { _, _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["audience"]?.stringValue, "premium")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[1].appUserId, defaultUserId)
    }

    func testRateLimitServesCachedConfigs() async throws {
        await etagManager.storeFresh(
            makeDTOs([("layout", .string("cached"), "string")]),
            for: .remoteConfigsContext(appUserId: nil, appVersion: "2.1.0", country: "TR"),
            eTag: "etag_public"
        )
        client.getRemoteConfigsHandler = { _, _, _, _ in
            throw AppActorError.serverError(httpStatus: 429, code: "RATE_LIMIT", message: nil, details: nil, requestId: nil)
        }
        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        XCTAssertEqual(configs["layout"]?.stringValue, "cached")
        XCTAssertFalse(client.getRemoteConfigsCalls.isEmpty)
    }

    func testColdStartOfflineServesTheDiskCopyInsteadOfThrowing() async throws {
        // The debt this closes: a process that has just started has no memory
        // of whether the project needs the user context, so it probes. Offline
        // the probe falls back to a perfectly good document on disk -- and the
        // refetch that follows cannot reach the network either. Dropping the
        // public copy before that refetch threw the good document away, so a
        // document that was sitting on disk did not load.
        await etagManager.storeFresh(
            makeDTOs([("layout", .string("cached"), "string")]),
            for: .remoteConfigsContext(appUserId: nil, appVersion: "2.1.0", country: "TR"),
            eTag: "etag_public"
        )
        client.getRemoteConfigsHandler = { _, _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["layout"]?.stringValue, "cached")
        // Both attempts were made -- the probe and the refetch -- and the
        // answer still came back rather than the error the refetch produced.
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 2)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
        XCTAssertEqual(client.getRemoteConfigsCalls[1].appUserId, defaultUserId)

        // And the copy is still there for the next call: it was never a probe
        // the server told us to distrust.
        let again = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        XCTAssertEqual(again["layout"]?.stringValue, "cached")
    }

    func testUserRequiredPublicProbeIsNotReusedAfterUserFetchFailure() async throws {
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            if appUserId == nil {
                return .fresh(
                    makeDTOs([("audience", .string("public"), "string")]),
                    eTag: "etag_public",
                    requestId: "req_public",
                    signatureVerified: false,
                    requiresUserContext: true
                )
            }
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        do {
            _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
            XCTFail("Expected user refetch to fail")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        }

        let restartedManager = AppActorRemoteConfigManager(
            client: client,
            etagManager: etagManager,
            dateProvider: { [unowned self] in self.currentDate }
        )
        client.getRemoteConfigsHandler = { _, _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        do {
            _ = try await restartedManager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
            XCTFail("Expected restarted manager to miss unsafe public disk cache")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        }
    }

    func testUserContextProjectOfflineFallsBackToTheUsersCopy() async throws {
        // The project needs the user context: the user fetch succeeds, and the public probe's
        // copy is discarded, so the user's copy is the only one on disk.
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            .fresh(
                makeDTOs([("audience", .string(appUserId == nil ? "public" : "premium"), "string")]),
                eTag: appUserId == nil ? "etag_public" : "etag_user",
                requestId: "req",
                signatureVerified: false,
                requiresUserContext: true
            )
        }
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        client.getRemoteConfigsHandler = { _, _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        // Relaunched offline: nothing remembers that the project needs the user context.
        let relaunched = AppActorRemoteConfigManager(
            client: client,
            etagManager: etagManager,
            dateProvider: { [unowned self] in self.currentDate }
        )
        let afterRelaunch = try await relaunched.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        XCTAssertEqual(afterRelaunch["audience"]?.stringValue, "premium")

        // Offline in the same session, once the remembered decision has expired.
        currentDate = currentDate.addingTimeInterval(360)
        let afterExpiry = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")
        XCTAssertEqual(afterExpiry["audience"]?.stringValue, "premium")

        // Each offline call made one request, the probe; the copy came from disk, not a second cycle.
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 4)
        XCTAssertNil(client.getRemoteConfigsCalls[2].appUserId)
        XCTAssertNil(client.getRemoteConfigsCalls[3].appUserId)
    }

    func testPublicModeDoesNotFetchUserSpecificRemoteConfig() async throws {
        client.getRemoteConfigsHandler = { appUserId, _, _, _ in
            XCTAssertNil(appUserId)
            return .fresh(
                makeDTOs([("layout", .string("public"), "string")]),
                eTag: "etag_public",
                requestId: "req_public",
                signatureVerified: false,
                requiresUserContext: false
            )
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: "2.1.0", country: "TR")

        XCTAssertEqual(configs["layout"]?.stringValue, "public")
        XCTAssertEqual(client.getRemoteConfigsCalls.count, 1)
        XCTAssertNil(client.getRemoteConfigsCalls[0].appUserId)
    }

    // MARK: - Value Type Parsing

    func testConfigValueTypes() async throws {
        let dtos = makeDTOs([
            ("bool_flag", .bool(false), "boolean"),
            ("str_flag", .string("hello"), "string"),
            ("int_flag", .int(42), "number"),
            ("double_flag", .double(3.14), "number"),
        ])
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(dtos, eTag: nil, requestId: nil, signatureVerified: false, requiresUserContext: false)
        }

        let configs = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)

        XCTAssertEqual(configs["bool_flag"]?.boolValue, false)
        XCTAssertEqual(configs["str_flag"]?.stringValue, "hello")
        XCTAssertEqual(configs["int_flag"]?.intValue, 42)
        XCTAssertEqual(configs["double_flag"]?.doubleValue, 3.14)

        // Cross-type coercion
        XCTAssertEqual(configs["int_flag"]?.doubleValue, 42.0) // Int → Double
        XCTAssertNil(configs["double_flag"]?.intValue) // 3.14 is not a whole number

        // Wrong type returns nil
        XCTAssertNil(configs["bool_flag"]?.stringValue)
        XCTAssertNil(configs["str_flag"]?.boolValue)
    }

    /// A number outside Int's range decodes as .double; reading it as an Int is nil, not a trap.
    func testIntValueOfANumberBeyondIntRangeIsNil() throws {
        for json in ["9223372036854776000", "1e19", "-1e19", "99999999999999999999"] {
            let value = try JSONDecoder().decode(AppActorConfigValue.self, from: Data(json.utf8))
            XCTAssertNil(value.intValue, json)
        }
        XCTAssertEqual(try JSONDecoder().decode(AppActorConfigValue.self, from: Data("9223372036854775807".utf8)).intValue, Int.max)
        XCTAssertEqual(AppActorConfigValue.double(3.0).intValue, 3)
        XCTAssertEqual(AppActorConfigValue.double(-9.007199254740992e15).intValue, -9_007_199_254_740_992)
        XCTAssertNil(AppActorConfigValue.double(3.5).intValue)
        XCTAssertNil(AppActorConfigValue.double(.nan).intValue)
        XCTAssertNil(AppActorConfigValue.double(.infinity).intValue)
    }

    // MARK: - Empty Response

    func testEmptyResponseReturnsEmptyConfigs() async throws {
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh([], eTag: nil, requestId: nil, signatureVerified: false)
        }

        let configs = try await manager.getRemoteConfigs(appUserId: nil, appVersion: nil, country: nil)
        XCTAssertEqual(configs.items.count, 0)
        XCTAssertNil(configs["anything"])
    }

    // MARK: - ETag Forwarding

    func testSendsETagOnSubsequentCalls() async throws {
        // Clear any disk-persisted eTag from previous test runs
        await etagManager.clear(.remoteConfigs(appUserId: defaultUserId))

        let dtos = makeDTOs([("flag", .bool(true), "boolean")])
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh(dtos, eTag: "etag_abc", requestId: "req_1", signatureVerified: false, requiresUserContext: false)
        }

        // First call: no eTag
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertNil(client.getRemoteConfigsCalls[0].eTag)

        // Expire TTL
        currentDate = currentDate.addingTimeInterval(360)

        // Second call: should send cached eTag
        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        XCTAssertEqual(client.getRemoteConfigsCalls[1].eTag, "etag_abc")
    }

    // MARK: - Request ID Tracking

    func testTracksLastRequestId() async throws {
        client.getRemoteConfigsHandler = { _, _, _, _ in
            .fresh([], eTag: nil, requestId: "req_xyz", signatureVerified: false, requiresUserContext: false)
        }

        _ = try await manager.getRemoteConfigs(appUserId: defaultUserId, appVersion: nil, country: nil)
        let rid = await manager.requestId
        XCTAssertEqual(rid, "req_xyz")
    }

    func testDiskFallbackDoesNotLeakAnotherUsersRemoteConfigCache() async throws {
        let cachedDTOs = makeDTOs([("from_old_user", .string("A"), "string")])
        await etagManager.storeFresh(
            cachedDTOs,
            for: .remoteConfigsContext(appUserId: "user_A", appVersion: nil, country: nil),
            eTag: "etag_user_A"
        )
        client.getRemoteConfigsHandler = { _, _, _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }

        do {
            _ = try await manager.getRemoteConfigs(appUserId: "user_B", appVersion: nil, country: nil)
            XCTFail("Expected user-scoped disk fallback to miss for a different user")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .network)
        }
    }
}
