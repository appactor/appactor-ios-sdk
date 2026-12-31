import XCTest
@_spi(AppActorScreens) @testable import AppActor

@MainActor
final class CustomerAttributesTests: XCTestCase {
    private var appactor: AppActor!
    private var client: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        client = MockPaymentClient()
        storage = InMemoryPaymentStorage()

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_attributes",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: client, storage: storage)
    }

    override func tearDown() async throws {
        await appactor.reset()
        appactor = nil
        client = nil
        storage = nil
        try await super.tearDown()
    }

    private func waitForPatchAttributesCall(
        appUserId: String,
        matching predicate: @escaping ([String: AppActorAttributeValue]) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (appUserId: String, request: AppActorSetAttributesRequest) {
        for _ in 0..<100 {
            if let call = client.patchAttributesCalls.last(where: { call in
                call.appUserId == appUserId && predicate(call.request.attributes)
            }) {
                return call
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for patch attributes call for \(appUserId)", file: file, line: line)
        throw AppActorError.validationError("Timed out waiting for patch attributes call for \(appUserId)")
    }

    /// What `AppActor.platformName` reports on the destination these tests are
    /// running against. Hard-coding "macos" made tests pass only on `swift test`'s
    /// macOS destination and fail on an iOS simulator.
    private var expectedPlatform: String {
        #if os(iOS)
        return "ios"
        #elseif os(tvOS)
        return "tvos"
        #elseif os(watchOS)
        return "watchos"
        #elseif os(macOS)
        return "macos"
        #else
        return "apple"
        #endif
    }

    // MARK: - Profile Context & Hardware Limits

    func testProfileHardwareAndLocaleLimits() async throws {
        XCTAssertEqual(AppActor.normalizedLocale("en_US@calendar=gregorian;numbers=arab"), "en_US")
        XCTAssertEqual(AppActor.normalizedLocale("zh-Hant-TW"), "zh-Hant-TW")
        XCTAssertLessThanOrEqual(AppActor.normalizedLocale("en-GB-x-" + String(repeating: "x", count: 50)).utf16.count, 32)
        XCTAssertNotNil(AppActor.systemString("hw.machine"))
        let build = try XCTUnwrap(AppActor.systemString("kern.osversion"))
        try await appactor.collectAutomaticProfileContext()
        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes["$osBuild"], .string(build))
        XCTAssertEqual(attributes["$deviceModel"], .string(try XCTUnwrap(AppActor.deviceModelName)))
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            XCTAssertEqual(AppActor.deviceModelName, model)
        }
        #endif
    }

    func testAutomaticProfileContextSendsServerRoutedSystemAttributesWithoutAdSignals() async throws {
        try await appactor.collectAutomaticProfileContext()

        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertEqual(attributes[AppActorAttributeKey.platform], .string(expectedPlatform))
        XCTAssertNotNil(attributes[AppActorAttributeKey.locale])
        XCTAssertNotNil(attributes[AppActorAttributeKey.timezone])
        XCTAssertNotNil(attributes[AppActorAttributeKey.osVersion])
        XCTAssertNotNil(attributes[AppActorAttributeKey.deviceModel])
        XCTAssertNil(attributes["$idfv"])
        XCTAssertNil(attributes["$idfa"])
        XCTAssertNil(attributes["$attConsentStatus"])
        XCTAssertNil(attributes["$limitAdTracking"])
        XCTAssertNil(attributes["$apnsToken"])
        XCTAssertNil(attributes["$fcmToken"])
        XCTAssertTrue(attributes.keys.allSatisfy { $0.hasPrefix("$") })
    }

    func testAutomaticProfileContextIncludesWrapperPlatformInfo() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_attributes",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            options: .init(platformInfo: AppActorPlatformInfo(flavor: "flutter", version: "0.0.9"))
        )
        appactor.configureForTesting(config: config, client: client, storage: storage)

        try await appactor.collectAutomaticProfileContext()

        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes[AppActorAttributeKey.platformFlavor], .string("flutter"))
        XCTAssertEqual(attributes[AppActorAttributeKey.platformVersion], .string("0.0.9"))
    }

    func testAutomaticProfileContextSkipsRedundantWriteWhenUnchanged() async throws {
        try await appactor.collectAutomaticProfileContext()
        let countAfterFirst = client.patchAttributesCalls.count
        XCTAssertGreaterThanOrEqual(countAfterFirst, 1)

        // Second launch with identical device context must not issue another PATCH.
        try await appactor.collectAutomaticProfileContext()
        XCTAssertEqual(client.patchAttributesCalls.count, countAfterFirst)
    }

    func testAutomaticProfileContextResendsWhenDeviceContextChanges() async throws {
        try await appactor.collectAutomaticProfileContext()
        let countAfterFirst = client.patchAttributesCalls.count

        // Reconfigure with different wrapper platform info → device context changes.
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_attributes",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            options: .init(platformInfo: AppActorPlatformInfo(flavor: "flutter", version: "9.9.9"))
        )
        appactor.configureForTesting(config: config, client: client, storage: storage)

        try await appactor.collectAutomaticProfileContext()
        XCTAssertGreaterThan(client.patchAttributesCalls.count, countAfterFirst)
        XCTAssertEqual(
            client.patchAttributesCalls.last?.request.attributes[AppActorAttributeKey.platformVersion],
            .string("9.9.9")
        )
    }

    func testAutomaticProfileContextResendsAfterTransientFailure() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        // First launch fails transiently: flush swallows the error and leaves the bucket
        // queued, so the fingerprint must NOT be persisted as delivered.
        try await appactor.collectAutomaticProfileContext()
        let countAfterFailedLaunch = client.patchAttributesCalls.count

        // Recovery launch must NOT be skipped — it re-attempts and delivers.
        client.patchAttributesHandler = nil
        try await appactor.collectAutomaticProfileContext()
        XCTAssertGreaterThan(client.patchAttributesCalls.count, countAfterFailedLaunch)

        // Now that it delivered, an unchanged launch is correctly skipped.
        let countAfterDelivery = client.patchAttributesCalls.count
        try await appactor.collectAutomaticProfileContext()
        XCTAssertEqual(client.patchAttributesCalls.count, countAfterDelivery)
    }

    // MARK: - Receipt Preparation & ASA Coordination

    func testReceiptWaitsForASAAndPendingAttributes() async throws {
        let user = storage.ensureAppUserId()
        let queue = InMemoryPaymentQueueStore()
        let processor = appactor.makePaymentProcessor(store: queue, client: client)
        let (stream, release) = AsyncStream<Void>.makeStream()
        appactor.asaTask = Task { for await _ in stream {} }
        try appactor.customerAttributesManager.enqueueAttributes(appUserId: user, attributes: ["tier": "free"])
        queue.upsert(AppActorPaymentQueueItem(
            key: "apple:12345", bundleId: "test", environment: "sandbox", transactionId: "12345", jws: "jws",
            appUserId: user, productId: "monthly", originalTransactionId: "12345", storefront: "USA",
            offeringId: nil, packageId: nil, phase: .needsPost, attemptCount: 0, nextRetryAt: Date(),
            firstSeenAt: Date(), lastSeenAt: Date(), lastError: nil, sources: [.purchase], claimedAt: nil
        ))
        let drain = Task { await processor.drainAll() }
        for _ in 0..<100 where client.patchAttributesCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.patchAttributesCalls.count, 1)
        XCTAssertTrue(client.postReceiptCalls.isEmpty)
        let (writes, finishWrite) = AsyncStream<Void>.makeStream()
        client.patchAttributesHandler = { _, _ in
            for await _ in writes {}
            return AppActorMutationResult(requestId: "late")
        }
        let lateWrite = Task { try await appactor.setAttribute("plan", value: "pro") }
        for _ in 0..<100 where client.patchAttributesCalls.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.patchAttributesCalls.count, 2)
        release.finish()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(client.postReceiptCalls.isEmpty)
        finishWrite.finish()
        try await lateWrite.value
        await drain.value
        XCTAssertEqual(client.postReceiptCalls.count, 1)
        await processor.stop()
    }

    func testHungASAHasBoundedWaitWithoutCancellingUpload() async throws {
        let (stream, release) = AsyncStream<Void>.makeStream()
        appactor.asaTask = Task { for await _ in stream {} }
        let start = ContinuousClock.now
        await appactor.prepareReceipt(appUserId: storage.ensureAppUserId(), timeout: .milliseconds(30))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertFalse(try XCTUnwrap(appactor.asaTask).isCancelled)
        release.finish()
    }

    // MARK: - DTO Encoding & Validation

    func testAttributeDTOEncodesJSONCompatibleValues() throws {
        let date = Date(timeIntervalSince1970: 0)
        let request = AppActorSetAttributesRequest(attributes: [
            "name": .string("Ada"),
            "age": .number(42),
            "subscriber": .bool(true),
            "created_at": .date(date),
            "tags": .array([.string("ios"), .string("watch")]),
            "flags": .array([.bool(true), .bool(false)]),
        ])

        let data = try JSONEncoder().encode(request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let attributes = try XCTUnwrap(object["attributes"] as? [String: Any])

        XCTAssertEqual(attributes["name"] as? String, "Ada")
        XCTAssertEqual(attributes["age"] as? Double, 42)
        XCTAssertEqual(attributes["subscriber"] as? Bool, true)
        let createdAt = try XCTUnwrap(attributes["created_at"] as? [String: Any])
        XCTAssertEqual(createdAt["value"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(createdAt["valueType"] as? String, "date")
        let tags = try XCTUnwrap(attributes["tags"] as? [Any])
        XCTAssertEqual(tags[0] as? String, "ios")
        XCTAssertEqual(tags[1] as? String, "watch")
        let flags = try XCTUnwrap(attributes["flags"] as? [Any])
        XCTAssertEqual(flags[0] as? Bool, true)
        XCTAssertEqual(flags[1] as? Bool, false)
    }

    func testAttributeValueDecodesDateEnvelopeFromPluginPayload() throws {
        let data = #"{"value":"1970-01-01T00:00:00.000Z","valueType":"date"}"#.data(using: .utf8)!
        let value = try JSONDecoder().decode(AppActorAttributeValue.self, from: data)

        XCTAssertEqual(value, .date(Date(timeIntervalSince1970: 0)))
    }

    func testCustomKeysRejectReservedPrefixesAliasesAndRemovedKeys() async throws {
        try await appactor.setEmail("ada@example.com")

        let call = try XCTUnwrap(client.patchAttributesCalls.last)
        XCTAssertEqual(call.request.attributes[AppActorAttributeKey.email], .string("ada@example.com"))

        // Kept reserved keys pass validateReserved and fail validateCustom.
        for key in ["$email", "$displayName", "$phoneNumber", "$manufacturer", "$osBuild", "$osApiLevel", "$sdkVersion", "$storefrontCountry"] {
            XCTAssertNoThrow(try AppActorAttributeKey.validateReserved(key))
            XCTAssertThrowsError(try AppActorAttributeKey.validateCustom(key))
        }

        // Removed ad/consent/push/integration reserved keys fail BOTH validateReserved and validateCustom.
        for removedKey in [
            "$idfa", "$idfv", "$apnsToken", "$fcmToken", "$attConsentStatus",
            "$limitAdTracking", "$limit_ad_tracking", "$tcString", "$adUserData", "$adPersonalization",
            "$appsflyerId", "$mediaSource", "$clientIp", "$clientUserAgent"
        ] {
            XCTAssertThrowsError(try AppActorAttributeKey.validateReserved(removedKey), "\(removedKey) must not be a reserved key")
            XCTAssertThrowsError(try AppActorAttributeKey.validateCustom(removedKey), "\(removedKey) must not become a custom key")
        }

        // integration.* remains rejected with updated message (no stale setIntegrationIdentifier reference).
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("integration.adjust_id", value: "bad")) { error in
            let appError = error as? AppActorError
            XCTAssertEqual(appError?.kind, .validation)
            XCTAssertFalse(appError?.message?.contains("setIntegrationIdentifier") == true)
        }

        // Legacy profile aliases (including attConsentStatus) and ad-ID aliases stay rejected.
        for blocked in [
            "$email", "appactor.plan", "appVersion", "platform", "userCountry", "attConsentStatus",
            "idfa", "IDFA", "ios_ifa", "iosIfa", "ifa", "idfv", "gaid", "gps_adid", "fire_adid", "aaid",
            "bad key", "bad/key"
        ] {
            await XCTAssertThrowsErrorAsync(try await appactor.setAttribute(blocked, value: "bad")) { error in
                XCTAssertEqual((error as? AppActorError)?.kind, .validation, "\(blocked) should fail custom validation")
            }
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttributes([AppActorAttributeKey.appVersion: "1.2.3"])) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testAttributeArraysRejectMixedValuesAndDates() async throws {
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("mixed", value: .array([.string("a"), .number(1)]))) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("dates", value: .array([.date(Date())]))) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testEmailAndPhoneHelpersValidateFormats() async throws {
        await XCTAssertThrowsErrorAsync(try await appactor.setEmail("bad-email")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setPhoneNumber("abc")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testProfileHelpersSetAndClearReservedAttributes() async throws {
        try await AppActor.shared.setDisplayName("Ada Lovelace")
        try await AppActor.shared.setPhoneNumber("+1 555 123 4567")

        let sent = client.patchAttributesCalls.map(\.request.attributes)
        XCTAssertEqual(sent[0][AppActorAttributeKey.displayName], .string("Ada Lovelace"))
        XCTAssertEqual(sent[1][AppActorAttributeKey.phoneNumber], .string("+1 555 123 4567"))

        try await AppActor.shared.setEmail(nil)
        try await AppActor.shared.setDisplayName(nil)
        try await AppActor.shared.setPhoneNumber(nil)

        XCTAssertEqual(
            client.deleteAttributeCalls.map(\.key),
            [
                AppActorAttributeKey.email,
                AppActorAttributeKey.displayName,
                AppActorAttributeKey.phoneNumber,
            ]
        )
    }

    // MARK: - Queue Coalescing, Rejection Isolation & Eviction

    func testQueueCoalescesTransientFailuresAndFlushesLatestValues() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setAttribute("plan", value: "free")
        try await appactor.setAttribute("plan", value: "pro")
        try await appactor.unsetAttribute("legacy")

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        var pending = try XCTUnwrap(appactor.customerAttributesManager.pendingBucket(appUserId: appUserId))
        XCTAssertEqual(pending.attributes["plan"], .string("pro"))
        XCTAssertEqual(pending.unsetAttributeKeys, ["legacy"])

        client.patchAttributesHandler = nil
        try await appactor.flushPendingCustomerAttributeWritesForCurrentUser()

        pending = appactor.customerAttributesManager.pendingBucket(appUserId: appUserId) ?? .init()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["plan"], .string("pro"))
        XCTAssertEqual(client.deleteAttributeCalls.last?.key, "legacy")
    }

    func testOneBadKeyAmongManyIsIsolatedByHalving() async throws {
        let conflict = AppActorError.serverError(httpStatus: 409, code: "CONFLICT", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributesHandler = { _, request in
            if request.attributes["key_13"] != nil { throw conflict }
            return AppActorMutationResult(requestId: nil)
        }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        var attributes: [String: AppActorAttributeValue] = [:]
        for index in 0..<32 { attributes["key_\(index)"] = .number(Double(index)) }
        try manager.enqueueAttributes(appUserId: "user_1", attributes: attributes, unsetKeys: ["stale_flag"])

        try await manager.flush(appUserId: "user_1")

        // Only key_13 is dropped, and the unset queued behind the batch still goes out.
        XCTAssertNil(manager.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(rejectingClient.patchAttributesCalls.count, 11)
        XCTAssertEqual(rejectingClient.deleteAttributeCalls.map(\.key), ["stale_flag"])
        let delivered = rejectingClient.patchAttributesCalls
            .filter { $0.request.attributes["key_13"] == nil }
            .flatMap { $0.request.attributes.keys }
        XCTAssertEqual(Set(delivered), Set(attributes.keys).subtracting(["key_13"]))
    }

    func testUnsetForAUserTheServerDoesNotHaveIsDoneOnSigned404AndRetainedOnUnsigned404() async throws {
        let rejectingClient = MockPaymentClient()
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: [:], unsetKeys: ["plan"])

        // Unsigned 404 (e.g., proxy/captive portal) stays queued.
        rejectingClient.deleteAttributeHandler = { _, _ in
            throw AppActorError.serverError(
                httpStatus: 404, code: "PROXY_404", message: nil, details: nil, requestId: nil, isSignatureVerified: false
            )
        }
        try await manager.flush(appUserId: "user_1")
        XCTAssertEqual(manager.pendingBucket(appUserId: "user_1")?.unsetAttributeKeys, ["plan"])

        // Signed 404 completes the deletion.
        rejectingClient.deleteAttributeHandler = { _, _ in
            throw AppActorError.serverError(httpStatus: 404, code: "NOT_FOUND", message: nil, details: nil, requestId: nil)
        }
        try await manager.flush(appUserId: "user_1")
        XCTAssertNil(manager.pendingBucket(appUserId: "user_1"))
    }

    @MainActor
    func testKnownAttributesSurviveFlushUnsetRejectionMoveAndReset() async throws {
        let storage = InMemoryPaymentStorage()
        let rejectingClient = MockPaymentClient()
        let rejected = AppActorError.serverError(
            httpStatus: 422, code: "INVALID_ATTR", message: nil, details: nil, requestId: nil
        )
        rejectingClient.patchAttributesHandler = { _, request in
            if request.attributes["bad_key"] != nil { throw rejected }
            return AppActorMutationResult(requestId: nil)
        }

        let manager = AppActorCustomerAttributesManager(storage: storage, client: rejectingClient)
        try manager.enqueueAttributes(
            appUserId: "user_a",
            attributes: ["tier": .string("pro"), "country": .string("TR"), "bad_key": .string("invalid")]
        )
        XCTAssertEqual(manager.effectiveAttributes(appUserId: "user_a")["tier"], .string("pro"))
        XCTAssertEqual(manager.effectiveAttributes(appUserId: "user_a")["bad_key"], .string("invalid"))

        // Flush drains the upload queue, keeps accepted attributes, and drops permanently rejected keys.
        try await manager.flush(appUserId: "user_a")
        XCTAssertNil(manager.pendingBucket(appUserId: "user_a"))
        XCTAssertEqual(manager.effectiveAttributes(appUserId: "user_a"), [
            "tier": .string("pro"),
            "country": .string("TR")
        ])

        // Re-reading from a fresh manager confirms disk persistence decoupled from the upload queue.
        let reloaded = AppActorCustomerAttributesManager(storage: storage, client: rejectingClient)
        XCTAssertNil(reloaded.pendingBucket(appUserId: "user_a"))
        XCTAssertEqual(reloaded.effectiveAttributes(appUserId: "user_a"), [
            "tier": .string("pro"),
            "country": .string("TR")
        ])

        // Unsetting removes the attribute locally and survives queue drain.
        try reloaded.enqueueAttributes(appUserId: "user_a", attributes: [:], unsetKeys: ["country"])
        XCTAssertNil(reloaded.effectiveAttributes(appUserId: "user_a")["country"])
        try await reloaded.flush(appUserId: "user_a")
        XCTAssertEqual(reloaded.effectiveAttributes(appUserId: "user_a"), ["tier": .string("pro")])

        // Moving known attributes across users preserves newer keys on the destination user.
        try reloaded.enqueueAttributes(appUserId: "user_b", attributes: ["tier": .string("enterprise")])
        try await reloaded.flush(appUserId: "user_b")
        try reloaded.enqueueAttributes(appUserId: "user_a", attributes: ["onboarding_goal": .string("sleep")])
        try await reloaded.flush(appUserId: "user_a")
        reloaded.moveQueuedMutations(from: "user_a", to: "user_b")
        XCTAssertEqual(reloaded.effectiveAttributes(appUserId: "user_a"), [:])
        XCTAssertEqual(reloaded.effectiveAttributes(appUserId: "user_b"), [
            "tier": .string("enterprise"),
            "onboarding_goal": .string("sleep")
        ])

        // Reset clears persisted known attributes too.
        reloaded.resetToDefaultStorage(clearQueue: true)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.knownCustomerAttributes))
        XCTAssertEqual(reloaded.effectiveAttributes(appUserId: "user_b"), [:])

        // Verify AppActor.screensConfigurationSnapshot() exposes retained attributes after queue drain.
        let userId = try XCTUnwrap(appactor.paymentStorage?.currentAppUserId)
        appactor.refreshCachedScreensConfigurationSnapshot()
        try await appactor.setAttributes(["plan": .string("annual")])
        XCTAssertNil(appactor.customerAttributesManager.pendingBucket(appUserId: userId))
        XCTAssertEqual(
            appactor.screensConfigurationSnapshot()?.pendingCustomerAttributes["plan"],
            .string("annual")
        )
        XCTAssertEqual(
            appactor.cachedScreensConfigurationSnapshot()?.pendingCustomerAttributes["plan"],
            .string("annual")
        )
        try await appactor.unsetAttribute("plan")
        XCTAssertNil(appactor.screensConfigurationSnapshot()?.pendingCustomerAttributes["plan"])
        XCTAssertNil(appactor.cachedScreensConfigurationSnapshot()?.pendingCustomerAttributes["plan"])

        // Pre-configure unset must remove a previously persisted known attribute and stay absent after DELETE flush.
        let paymentStorage = try XCTUnwrap(appactor.paymentStorage)
        try await appactor.setAttributes(["plan": .string("annual"), "tier": .string("gold")])
        XCTAssertEqual(appactor.screensConfigurationSnapshot()?.pendingCustomerAttributes["plan"], .string("annual"))
        appactor.customerAttributesManager.resetToDefaultStorage(clearQueue: false)
        try appactor.customerAttributesManager.enqueueAttributes(appUserId: userId, attributes: [:], unsetKeys: ["plan"])
        appactor.customerAttributesManager.updateDependencies(storage: paymentStorage, client: client)
        XCTAssertNil(appactor.screensConfigurationSnapshot()?.pendingCustomerAttributes["plan"])
        XCTAssertNil(appactor.cachedScreensConfigurationSnapshot()?.pendingCustomerAttributes["plan"])
        try await appactor.customerAttributesManager.flush(appUserId: userId)
        XCTAssertTrue(client.deleteAttributeCalls.contains { $0.appUserId == userId && $0.key == "plan" })
        XCTAssertNil(appactor.screensConfigurationSnapshot()?.pendingCustomerAttributes["plan"])
        XCTAssertNil(appactor.cachedScreensConfigurationSnapshot()?.pendingCustomerAttributes["plan"])
        XCTAssertEqual(appactor.screensConfigurationSnapshot()?.pendingCustomerAttributes["tier"], .string("gold"))
        await appactor.reset()
        XCTAssertNil(appactor.cachedScreensConfigurationSnapshot())
    }

    func testAttributeWriteBeforeFirstUnlockDoesNotMintAnIdentity() async throws {
        let isAvailable = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = isAvailable }
        storage.remove(forKey: AppActorPaymentStorageKey.appUserId)
        AppActorProtectedData.isAvailable = { false }

        do {
            try await appactor.setAttribute("plan", value: "pro")
            XCTFail("The write should be refused while protected data is unavailable")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notAvailable)
        }
        XCTAssertNil(storage.currentAppUserId)

        AppActorProtectedData.isAvailable = { true }
        try await appactor.setAttribute("plan", value: "pro")
        XCTAssertNotNil(storage.currentAppUserId)
    }

    func testAuthFailureKeepsTheQueue() async throws {
        let unauthorized = AppActorError.serverError(httpStatus: 401, code: "UNAUTHORIZED", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributesHandler = { _, _ in throw unauthorized }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: ["plan": .string("pro")])

        do {
            try await manager.flush(appUserId: "user_1")
            XCTFail("A 401 should be thrown")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 401)
        }

        XCTAssertEqual(manager.pendingBucket(appUserId: "user_1")?.attributes["plan"], .string("pro"))
    }

    func testOfflineQueuePreservesDateBoolAndListAttributeValues() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setAttributes([
            "created_at": .date(createdAt),
            "subscriber": .bool(true),
            "tags": .array([.string("ios"), .string("pro")]),
        ])

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        var pending = try XCTUnwrap(appactor.customerAttributesManager.pendingBucket(appUserId: appUserId))
        XCTAssertEqual(pending.attributes["created_at"], .date(createdAt))
        XCTAssertEqual(pending.attributes["subscriber"], .bool(true))
        XCTAssertEqual(pending.attributes["tags"], .array([.string("ios"), .string("pro")]))

        client.patchAttributesHandler = nil
        try await appactor.flushPendingCustomerAttributeWritesForCurrentUser()

        pending = appactor.customerAttributesManager.pendingBucket(appUserId: appUserId) ?? .init()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["created_at"], .date(createdAt))
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["subscriber"], .bool(true))
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["tags"], .array([.string("ios"), .string("pro")]))
    }

    func testFlushPreservesConcurrentAttributeMutationForSameKey() async throws {
        let manager = appactor.customerAttributesManager
        let injectionState = AttributeFlushInjectionState()
        client.patchAttributesHandler = { appUserId, request in
            guard
                injectionState.shouldInject(),
                request.attributes["plan"] == .string("free")
            else {
                return AppActorMutationResult(requestId: "req_mock_attributes")
            }

            try manager.enqueueAttributes(
                appUserId: appUserId,
                attributes: ["plan": .string("pro")]
            )
            return AppActorMutationResult(requestId: "req_mock_attributes")
        }

        try await appactor.setAttribute("plan", value: "free")

        XCTAssertEqual(client.patchAttributesCalls.count, 2)
        XCTAssertEqual(client.patchAttributesCalls[0].request.attributes["plan"], .string("free"))
        XCTAssertEqual(client.patchAttributesCalls[1].request.attributes["plan"], .string("pro"))

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        let pending = appactor.customerAttributesManager.pendingBucket(appUserId: appUserId) ?? .init()
        XCTAssertTrue(pending.isEmpty)
    }

    func testQueuedUsersEvictOldestBeyondCap() throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        for i in 0..<13 {
            try manager.enqueueAttributes(appUserId: "anon_\(i)", attributes: ["profile": "v"])
        }
        XCTAssertEqual(manager.pendingUserIds().count, 10)
    }

    func testUnsigned400DoesNotDropQueuedCustomerAttributes() async throws {
        let unsigned400 = AppActorError.serverError(
            httpStatus: 400,
            code: "PROXY_BAD_REQUEST",
            message: nil,
            details: nil,
            requestId: nil,
            isSignatureVerified: false
        )
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributesHandler = { _, _ in throw unsigned400 }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: ["plan": .string("pro")])

        try await manager.flush(appUserId: "user_1")

        XCTAssertEqual(
            manager.pendingBucket(appUserId: "user_1")?.attributes["plan"],
            .string("pro"),
            "Unsigned 400 from a proxy/captive portal must remain queued for retry"
        )
    }

    // MARK: - Identity Transitions & Folding

    func testQueuedAnonymousAttributesFlushBeforeLoginWithOldIdentity() async throws {
        storage.setAppUserId("anon_user")
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setEmail("anon@example.com")

        client.patchAttributesHandler = nil
        client.loginHandler = { request in
            XCTAssertEqual(request.currentAppUserId, "anon_user")
            return AppActorLoginResult(
                appUserId: "identified_user",
                customerInfo: AppActorCustomerInfo(appUserId: "identified_user"),
                customerETag: nil,
                requestId: "req_login",
                signatureVerified: false
            )
        }

        _ = try await appactor.logIn(newAppUserId: "identified_user")

        _ = try await waitForPatchAttributesCall(appUserId: "identified_user") { attributes in
            attributes[AppActorAttributeKey.sdkVersion] == .string(AppActorSDK.version)
        }
        XCTAssertEqual(storage.currentAppUserId, "identified_user")
        XCTAssertEqual(client.patchAttributesCalls.map(\.appUserId), ["anon_user", "anon_user", "identified_user"])
        XCTAssertFalse(client.patchAttributesCalls.contains { call in
            call.appUserId == "identified_user" && call.request.attributes[AppActorAttributeKey.email] != nil
        })
    }

    func testLogInRefreshesAutomaticProfileContextForNewIdentity() async throws {
        storage.setAppUserId("anon_user")

        _ = try await appactor.logIn(newAppUserId: "identified_user")

        let call = try await waitForPatchAttributesCall(appUserId: "identified_user") { attributes in
            attributes[AppActorAttributeKey.sdkVersion] == .string(AppActorSDK.version)
        }
        XCTAssertEqual(call.appUserId, "identified_user")
        XCTAssertEqual(call.request.attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.platform])
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.locale])
    }

    func testLogOutRefreshesAutomaticProfileContextForNewAnonymousIdentity() async throws {
        storage.setAppUserId("identified_user")

        try await appactor.logOut()

        let newAppUserId = try XCTUnwrap(storage.currentAppUserId)
        XCTAssertTrue(newAppUserId.hasPrefix("appactor-anon-"))
        let call = try await waitForPatchAttributesCall(appUserId: newAppUserId) { attributes in
            attributes[AppActorAttributeKey.sdkVersion] == .string(AppActorSDK.version)
        }
        XCTAssertEqual(call.appUserId, newAppUserId)
        XCTAssertEqual(call.request.attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.platform])
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.locale])
    }

    func testAllUserAttributeFlushDrainsPreviousIdentityQueue() async throws {
        storage.setAppUserId("old_user")
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setEmail("old@example.com")

        client.loginHandler = { request in
            let resolvedUserId = request.newAppUserId ?? request.currentAppUserId
            return AppActorLoginResult(
                appUserId: resolvedUserId,
                customerInfo: AppActorCustomerInfo(appUserId: resolvedUserId),
                customerETag: "login_etag",
                requestId: "req_login",
                signatureVerified: false
            )
        }

        let info = try await appactor.logIn(newAppUserId: "identified_user")
        XCTAssertEqual(info.appUserId, "identified_user")
        XCTAssertNotNil(appactor.customerAttributesManager.pendingBucket(appUserId: "old_user"))

        client.patchAttributesHandler = nil
        try await appactor.flushPendingCustomerAttributeWritesForAllUsers()

        XCTAssertNil(appactor.customerAttributesManager.pendingBucket(appUserId: "old_user"))
        XCTAssertTrue(client.patchAttributesCalls.contains { call in
            call.appUserId == "old_user" && call.request.attributes[AppActorAttributeKey.email] == .string("old@example.com")
        })
    }

    func testIdentityTransitionsDoNotFailWhenAttributeFlushFails() async throws {
        storage.setAppUserId("old_user")
        try appactor.customerAttributesManager.enqueueAttributes(
            appUserId: "old_user",
            attributes: ["bad_server_value": .string("still_queued")]
        )
        client.patchAttributesHandler = { _, _ in
            throw AppActorError.validationError("server rejected attribute")
        }
        client.loginHandler = { request in
            let resolvedUserId = request.newAppUserId ?? request.currentAppUserId
            return AppActorLoginResult(
                appUserId: resolvedUserId,
                customerInfo: AppActorCustomerInfo(appUserId: resolvedUserId),
                customerETag: "login_etag",
                requestId: "req_login",
                signatureVerified: false
            )
        }

        let info = try await appactor.logIn(newAppUserId: "identified_user")

        XCTAssertEqual(info.appUserId, "identified_user")
        XCTAssertEqual(client.loginCalls.count, 1)
        XCTAssertEqual(
            appactor.customerAttributesManager.pendingBucket(appUserId: "old_user")?.attributes["bad_server_value"],
            .string("still_queued")
        )
    }

    func testQueuedMutationsMoveToTheUserTheAnonymousOneWasFoldedInto() throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        try manager.enqueueAttributes(appUserId: "user_b", attributes: ["plan": .string("old"), "kept": .string("b")])
        try manager.enqueueAttributes(appUserId: "anon_a", attributes: ["plan": .string("anon")], unsetKeys: ["kept"])

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(manager.pendingBucket(appUserId: "anon_a"))
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "user_b"))
        XCTAssertEqual(bucket.attributes, ["plan": .string("anon")])
        XCTAssertEqual(bucket.unsetAttributeKeys, ["kept"])

        try manager.enqueueAttributes(appUserId: "user_b", attributes: ["plan": .string("new")])
        XCTAssertEqual(manager.pendingBucket(appUserId: "user_b")?.attributes["plan"], .string("new"))
    }

    // MARK: - First-Launch Pre-Network Legacy Disk-Queue Migration & Idempotency

    func testFirstLaunchScrubsAllLegacyFormatsPreservesNormalAttributesAndIsIdempotent() async throws {
        let spyStorage = CountingPaymentStorage()
        let queueKey = AppActorPaymentStorageKey.customerAttributesQueue
        let deviceFpUnscoped = AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix + "mixed_user"
        let deviceFpScoped = "appactor_deadbeef01234567_\(AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix)mixed_user"

        spyStorage.seed(deviceFpUnscoped, value: "legacy_fp_1")
        spyStorage.seed(deviceFpScoped, value: "legacy_fp_2")
        spyStorage.seed(queueKey, value: """
        {
          "buckets": {
            "mixed_user": {
              "attributes": {
                "plan": "pro",
                "score": 42,
                "vip": true,
                "tags": ["ios", "watch"],
                "created_at": { "value": "2026-01-01T00:00:00.000Z", "valueType": "date" },
                "$email": "ada@example.com",
                "$sdkVersion": "0.3.10",
                "$idfa": { "nested": { "legacy": "synthetic-bad-shape" } },
                "$idfv": "synthetic-idfv",
                "$apnsToken": "deadbeef",
                "$fcmToken": "synthetic-fcm",
                "$attConsentStatus": "authorized",
                "$limitAdTracking": false,
                "$limit_ad_tracking": true,
                "$tcString": "CO.synthetic",
                "$adUserData": true,
                "$adPersonalization": false,
                "$clientIp": "192.0.2.1",
                "$clientUserAgent": "SyntheticUA",
                "$appsflyerId": "af_1",
                "$adjustId": "adj_1",
                "$branchId": "br_1",
                "$firebaseAppInstanceId": "fb_1",
                "$onesignalId": "os_1",
                "$airshipChannelId": "as_1",
                "$amplitudeId": "amp_1",
                "$mixpanelDistinctId": "mp_1",
                "$posthogDistinctId": "ph_1",
                "$customerioId": "cio_1",
                "$mediaSource": "meta",
                "$campaign": "launch",
                "$adGroup": "group",
                "$ad": "ad1",
                "$keyword": "kw",
                "$creative": "cr",
                "integration.custom": "x",
                "attConsentStatus": "denied",
                "idfa": "synthetic-idfa",
                "ios_ifa": "synthetic-ifa",
                "gaid": "synthetic-gaid",
                "fire_adid": "synthetic-fire"
              },
              "unsetAttributeKeys": [
                "old_custom", "$email", "$idfa", "$apnsToken", "$fcmToken", "$tcString",
                "$adUserData", "$attConsentStatus", "integration.old", "idfa"
              ],
              "integrationIdentifiers": { "gclid": "g_1", "appsflyer_id": "af_1" },
              "unsetIntegrationIdentifierKeys": ["idfa", "appsflyer_id"],
              "attribution": { "provider": "deep_link", "campaign": "spring", "metadata": { "fbclid": "f_1" } },
              "attributeOrder": ["$idfa", "plan", "$email", "old_custom"],
              "identifierOrder": ["gclid"],
              "updatedAt": 1700000000
            },
            "legacy_only_user": {
              "attributes": { "$adUserData": false, "$attConsentStatus": "denied", "$apnsToken": "abc" },
              "unsetAttributeKeys": ["$idfa", "$tcString"],
              "integrationIdentifiers": { "adjust_adid": "adj_1" },
              "unsetIntegrationIdentifierKeys": ["ifa"],
              "attribution": { "provider": "custom", "network": "meta" },
              "updatedAt": 1700000000
            }
          },
          "idfaKeys": { "mixed_user": ["$idfa", "idfa"] },
          "deliveredAttributionUserIds": ["mixed_user"],
          "customAttributionSnapshots": { "mixed_user": { "provider": "custom", "network": "facebook" } },
          "deliveredAttributions": { "mixed_user": { "provider": "custom", "network": "facebook" } }
        }
        """)

        // Launch 1: cleanup runs synchronously in init before any network calls.
        let firstLaunch = AppActorCustomerAttributesManager(storage: spyStorage, client: client)

        XCTAssertTrue(client.patchAttributesCalls.isEmpty)
        XCTAssertTrue(client.deleteAttributeCalls.isEmpty)
        XCTAssertNil(spyStorage.string(forKey: deviceFpUnscoped))
        XCTAssertNil(spyStorage.string(forKey: deviceFpScoped))
        XCTAssertEqual(firstLaunch.pendingUserIds(), ["mixed_user"])
        XCTAssertNil(firstLaunch.pendingBucket(appUserId: "legacy_only_user"))

        // Verify persisted disk bytes contain ZERO legacy keys/fields.
        let scrubbedRaw = try XCTUnwrap(spyStorage.string(forKey: queueKey))
        for forbidden in [
            "integrationIdentifiers", "unsetIntegrationIdentifierKeys", "attribution", "identifierOrder",
            "idfaKeys", "deliveredAttributionUserIds", "customAttributionSnapshots", "deliveredAttributions",
            "legacy_only_user", "$idfa", "$idfv", "$apnsToken", "$fcmToken", "$attConsentStatus",
            "$limitAdTracking", "$limit_ad_tracking", "$tcString", "$adUserData", "$adPersonalization",
            "$clientIp", "$clientUserAgent", "$appsflyerId", "$mediaSource", "integration.custom",
            "integration.old", "attConsentStatus", "ios_ifa", "gaid", "fire_adid", "gclid", "fbclid"
        ] {
            XCTAssertFalse(scrubbedRaw.contains(forbidden), "Persisted queue still contained \(forbidden)")
        }

        // Launch 2 (offline relaunch): strictly idempotent — zero writes!
        spyStorage.resetCounters()
        let secondLaunch = AppActorCustomerAttributesManager(storage: spyStorage, client: client)
        XCTAssertEqual(spyStorage.setCount, 0, "Second launch must not rewrite already-cleaned queue")
        XCTAssertEqual(spyStorage.removeCount, 0, "Second launch must not remove already-cleaned queue")

        // Network flush delivers ONLY the preserved normal attributes & unsets.
        try await secondLaunch.flush(appUserId: "mixed_user")
        let delivered = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(delivered["plan"], .string("pro"))
        XCTAssertEqual(delivered["score"], .number(42))
        XCTAssertEqual(delivered["vip"], .bool(true))
        XCTAssertEqual(delivered["tags"], .array([.string("ios"), .string("watch")]))
        XCTAssertNotNil(delivered["created_at"])
        XCTAssertEqual(delivered[AppActorAttributeKey.email], .string("ada@example.com"))
        XCTAssertEqual(delivered[AppActorAttributeKey.sdkVersion], .string("0.3.10"))
        XCTAssertEqual(delivered.count, 7)
        XCTAssertEqual(client.deleteAttributeCalls.map(\.key), ["old_custom", AppActorAttributeKey.email])
        XCTAssertTrue(secondLaunch.pendingUserIds().isEmpty)
        XCTAssertNil(spyStorage.string(forKey: queueKey))
    }

    func testFirstLaunchRemovesQueueCompletelyWhenOnlyLegacyDataPresentAndSecondLaunchIsNoop() {
        let spyStorage = CountingPaymentStorage()
        let queueKey = AppActorPaymentStorageKey.customerAttributesQueue
        spyStorage.seed(queueKey, value: """
        {
          "buckets": {
            "user_1": {
              "attributes": { "$attConsentStatus": "denied", "$adUserData": false },
              "unsetAttributeKeys": ["$idfa"],
              "integrationIdentifiers": { "gclid": "g_1" },
              "attribution": { "provider": "deep_link" }
            }
          },
          "idfaKeys": { "user_1": ["$idfa"] },
          "customAttributionSnapshots": { "user_2": { "provider": "custom" } },
          "deliveredAttributions": { "user_2": { "provider": "custom" } }
        }
        """)

        let first = AppActorCustomerAttributesManager(storage: spyStorage, client: client)
        XCTAssertTrue(first.pendingUserIds().isEmpty)
        XCTAssertNil(spyStorage.string(forKey: queueKey))
        XCTAssertEqual(spyStorage.removeCount, 1)

        spyStorage.resetCounters()
        let second = AppActorCustomerAttributesManager(storage: spyStorage, client: client)
        XCTAssertTrue(second.pendingUserIds().isEmpty)
        XCTAssertEqual(spyStorage.setCount, 0)
        XCTAssertEqual(spyStorage.removeCount, 0)
    }

    func testFirstLaunchRemovesLegacy024EmptyBucketsWithSnapshotKeys() {
        let spyStorage = CountingPaymentStorage()
        let queueKey = AppActorPaymentStorageKey.customerAttributesQueue
        spyStorage.seed(queueKey, value: """
        {
          "buckets": {},
          "customAttributionSnapshots": { "user_2": { "provider": "custom", "network": "facebook" } },
          "deliveredAttributions": { "user_2": { "provider": "custom", "network": "facebook" } }
        }
        """)

        let manager = AppActorCustomerAttributesManager(storage: spyStorage, client: client)
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
        XCTAssertNil(spyStorage.string(forKey: queueKey))
    }

    func testFirstLaunchMigrationDoesNotTouchHostLookalikeKeysAndVersionIs0114() {
        XCTAssertEqual(AppActor.sdkVersion, "0.1.18")
        let spyStorage = CountingPaymentStorage()
        let hostKeys: [String: String] = [
            "host_backup_appactor_device_ids_fp_v1_user1": "keep_1",
            "appactor_misc_appactor_customer_attributes_queue_v1": "keep_2",
            "appactor_1234_appactor_device_ids_fp_v1_user1": "keep_3",
            "appactor_0123456789ABCDEF_appactor_customer_attributes_queue_v1": "keep_4",
            "appactor_0123456789abcdef_other_key": "keep_5",
        ]
        for (k, v) in hostKeys { spyStorage.seed(k, value: v) }

        _ = AppActorCustomerAttributesManager(storage: spyStorage, client: client)
        XCTAssertEqual(spyStorage.setCount, 0)
        XCTAssertEqual(spyStorage.removeCount, 0)
        for (k, v) in hostKeys {
            XCTAssertEqual(spyStorage.string(forKey: k), v, "Host key '\(k)' must never be modified or deleted")
        }
    }
}

private final class CountingPaymentStorage: AppActorPaymentStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: String] = [:]
    private var _setCount = 0
    private var _removeCount = 0

    var setCount: Int { lock.withLock { _setCount } }
    var removeCount: Int { lock.withLock { _removeCount } }

    func seed(_ key: String, value: String) {
        lock.withLock { store[key] = value }
    }

    func resetCounters() {
        lock.withLock {
            _setCount = 0
            _removeCount = 0
        }
    }

    func string(forKey key: String) -> String? {
        lock.withLock { store[key] }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock {
            if let value {
                _setCount += 1
                store[key] = value
            } else {
                _removeCount += 1
                store.removeValue(forKey: key)
            }
        }
    }

    func remove(forKey key: String) {
        lock.withLock {
            _removeCount += 1
            store.removeValue(forKey: key)
        }
    }

    func allKeys() -> [String] {
        lock.withLock { Array(store.keys) }
    }
}

private final class AttributeFlushInjectionState: @unchecked Sendable {
    private let lock = NSLock()
    private var didInject = false

    func shouldInject() -> Bool {
        lock.withLock {
            guard !didInject else { return false }
            didInject = true
            return true
        }
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: @autoclosure () async throws -> Void,
    _ handler: (Error) -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected error to be thrown", file: file, line: line)
    } catch {
        handler(error)
    }
}
