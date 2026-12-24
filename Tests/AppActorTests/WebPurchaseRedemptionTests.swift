import XCTest
@testable import AppActor

final class WebPurchaseRedemptionTests: XCTestCase {

    // MARK: - URL Parsing

    func testParseFragmentTokenPreferredOverQuery() throws {
        let fragToken = String(repeating: "A", count: 43)
        let queryToken = String(repeating: "B", count: 43)
        let url = try XCTUnwrap(URL(string: "https://shop.example/open?token=\(queryToken)#a=1&token=\(fragToken)"))
        XCTAssertEqual(AppActor.parseAsWebPurchaseRedemption(url)?.token, fragToken)
        XCTAssertEqual(url.asWebPurchaseRedemption?.token, fragToken)
    }

    func testParseCustomSchemeFragmentAndQueryFallbacks() throws {
        let token = "abcDEF_012-3456789012345678901234567890123"
        let custom = try XCTUnwrap(URL(string: "myapp://redeem#token=\(token)"))
        XCTAssertEqual(AppActorWebPurchaseRedemption.parse(from: custom)?.token, token)

        let query = try XCTUnwrap(URL(string: "https://shop.example/open?redemption_token=\(token)"))
        XCTAssertEqual(AppActorWebPurchaseRedemption.parse(from: query)?.token, token)

        let queryToken = try XCTUnwrap(URL(string: "https://shop.example/open?token=\(token)"))
        XCTAssertEqual(AppActorWebPurchaseRedemption.parse(from: queryToken)?.token, token)
    }

    func testRejectsEmptyOrUnsafeTokens() {
        XCTAssertNil(AppActorWebPurchaseRedemption(token: ""))
        XCTAssertNil(AppActorWebPurchaseRedemption(token: "   "))
        XCTAssertNil(AppActorWebPurchaseRedemption(token: "bad token!"))
        XCTAssertNil(AppActorWebPurchaseRedemption(token: String(repeating: "x", count: 257)))
        XCTAssertNil(AppActorWebPurchaseRedemption.parse(from: URL(string: "https://shop.example/open#token=")!))
        XCTAssertNil(AppActorWebPurchaseRedemption.parse(from: URL(string: "https://shop.example/open")!))
    }

    // MARK: - CustomerInfo Duplicate Stores & Redemption DTO

    func testCustomerInfoDecodesDuplicateSubscriptionStoresAndStripeStore() throws {
        let json = Data("""
        {
          "entitlements": {
            "pro": { "isActive": true, "store": "stripe", "productId": "price_123" }
          },
          "subscriptions": {},
          "managementUrl": "https://billing.stripe.com/session/abc",
          "duplicateSubscriptionStores": ["app_store", "stripe"]
        }
        """.utf8)
        let dto = try JSONDecoder().decode(AppActorCustomerDTO.self, from: json)
        let info = AppActorCustomerInfo(dto: dto, appUserId: "buyer", requestDate: nil)
        XCTAssertEqual(info.managementUrl, "https://billing.stripe.com/session/abc")
        XCTAssertEqual(info.duplicateSubscriptionStores, ["app_store", "stripe"])
        XCTAssertEqual(info.entitlements["pro"]?.store, .stripe)

        let roundTripped = try JSONDecoder().decode(AppActorCustomerInfo.self, from: JSONEncoder().encode(info))
        XCTAssertEqual(roundTripped.duplicateSubscriptionStores, ["app_store", "stripe"])
        XCTAssertEqual(roundTripped.withVerification(.verified).duplicateSubscriptionStores, ["app_store", "stripe"])
    }

    func testCustomerInfoLeavesDuplicateSubscriptionStoresNilWhenOmitted() throws {
        let dto = try JSONDecoder().decode(AppActorCustomerDTO.self, from: Data("{\"entitlements\":{}}".utf8))
        let info = AppActorCustomerInfo(dto: dto, appUserId: "buyer", requestDate: nil)
        XCTAssertNil(info.duplicateSubscriptionStores)
        XCTAssertNil(AppActorCustomerInfo.empty.duplicateSubscriptionStores)
    }

    func testRedemptionResponseDTOMapsUserInfoShape() throws {
        let json = Data("""
        {
          "customerInfo": {
            "appUserId": "buyer",
            "entitlements": {
              "pro": { "isActive": true, "store": "stripe", "productId": "pro_monthly" }
            },
            "subscriptions": {
              "stripe:sub_123": { "productId": "pro_monthly", "store": "stripe", "status": "active" }
            },
            "nonSubscriptions": {},
            "firstSeenAt": "2026-12-19T00:00:00Z",
            "lastSeenAt": "2026-12-20T00:00:00Z"
          },
          "syncedTransactions": 1,
          "ownershipTransferred": true,
          "requestId": "req_redeem"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(AppActorStripeRedemptionResponseDTO.self, from: json)
        let info = decoded.customerInfo.toCustomerInfo(fallbackAppUserId: "fallback", requestId: decoded.requestId)
        XCTAssertEqual(info.appUserId, "buyer")
        XCTAssertEqual(info.requestId, "req_redeem")
        XCTAssertEqual(info.subscriptions["stripe:sub_123"]?.isActive, true)
        XCTAssertEqual(info.subscriptions["stripe:sub_123"]?.store, .stripe)
        XCTAssertNotNil(info.firstSeen)
        XCTAssertNotNil(info.lastSeen)
    }

    // MARK: - PaymentClient HTTP Contract

    func testPostRedeemStripeMapsStatusesAndNeverRetries() async throws {
        final class StubProtocol: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
            nonisolated(unsafe) static var requestCount = 0

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                Self.lock.lock()
                Self.requestCount += 1
                let fn = Self.handler
                Self.lock.unlock()
                let (status, body) = fn?(request) ?? (500, Data())
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let client = AppActorPaymentClient(
            baseURL: URL(string: "https://api.example.com")!,
            apiKey: "pk_test_123",
            session: session,
            maxRetries: 3,
            verifySignatures: false,
            requireSignatures: false
        )
        let req = AppActorStripeRedemptionRequest(appUserId: "buyer", token: String(repeating: "a", count: 43))

        // 200 success with nonce header and camelCase retryKey
        var seenNonce: String?
        var seenBodyJSON: [String: Any]?
        StubProtocol.handler = { request in
            seenNonce = request.value(forHTTPHeaderField: "X-AppActor-Nonce")
            var body = request.httpBody
            if body == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    data.append(buffer, count: count)
                }
                body = data
            }
            if let body {
                seenBodyJSON = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            }
            return (200, Data("""
            {"customerInfo":{"appUserId":"buyer","entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"syncedTransactions":1,"ownershipTransferred":true,"requestId":"r1"}
            """.utf8))
        }
        StubProtocol.requestCount = 0
        let retryReq = AppActorStripeRedemptionRequest(
            appUserId: "buyer",
            token: String(repeating: "a", count: 43),
            retryKey: "rk_test_123"
        )
        if case .success(let info, let synced, let transferred, let requestId, _) = try await client.postRedeemStripe(retryReq) {
            XCTAssertEqual(info.appUserId, "buyer")
            XCTAssertEqual(synced, 1)
            XCTAssertTrue(transferred)
            XCTAssertEqual(requestId, "r1")
        } else {
            XCTFail("Expected .success")
        }
        XCTAssertNotNil(seenNonce)
        XCTAssertEqual(seenBodyJSON?["retryKey"] as? String, "rk_test_123")
        XCTAssertEqual(StubProtocol.requestCount, 1)

        // 404 redemption_token_expired -> .expired
        StubProtocol.handler = { _ in (404, Data("{\"error\":{\"code\":\"redemption_token_expired\",\"message\":\"Expired\"},\"requestId\":\"r_exp\"}".utf8)) }
        if case .expired = try await client.postRedeemStripe(req) {} else { XCTFail("Expected .expired") }

        // 404 (plain / other code) -> .invalidToken
        StubProtocol.handler = { _ in (404, Data("{\"error\":{\"code\":\"NOT_FOUND\",\"message\":\"Not found\"},\"requestId\":\"r2\"}".utf8)) }
        if case .invalidToken = try await client.postRedeemStripe(req) {} else { XCTFail("Expected .invalidToken") }

        // 422 stripe_purchase_not_found -> throws error
        StubProtocol.handler = { _ in (422, Data("{\"error\":{\"code\":\"stripe_purchase_not_found\",\"message\":\"Missing\"},\"requestId\":\"r422\"}".utf8)) }
        do {
            _ = try await client.postRedeemStripe(req)
            XCTFail("Expected throw for 422")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 422)
            XCTAssertEqual(error.code, "stripe_purchase_not_found")
        }

        // 403 stripe_permission_denied -> throws error
        StubProtocol.handler = { _ in (403, Data("{\"error\":{\"code\":\"stripe_permission_denied\",\"message\":\"Denied\"},\"requestId\":\"r403\"}".utf8)) }
        do {
            _ = try await client.postRedeemStripe(req)
            XCTFail("Expected throw for 403")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 403)
            XCTAssertEqual(error.code, "stripe_permission_denied")
        }

        // 409 already_owned -> .alreadyOwned
        StubProtocol.handler = { _ in (409, Data("{\"error\":{\"code\":\"already_owned\",\"message\":\"Owned\"},\"requestId\":\"r3\"}".utf8)) }
        if case .alreadyOwned = try await client.postRedeemStripe(req) {} else { XCTFail("Expected .alreadyOwned") }

        // 500 -> single attempt (no retry for single-use token!)
        StubProtocol.requestCount = 0
        StubProtocol.handler = { _ in (500, Data("{\"error\":{\"code\":\"INTERNAL_ERROR\"},\"requestId\":\"r4\"}".utf8)) }
        do {
            _ = try await client.postRedeemStripe(req)
            XCTFail("Expected throw")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 500)
        }
        XCTAssertEqual(StubProtocol.requestCount, 1)
    }

    // MARK: - AppActor End-to-End

    @MainActor
    func testRedeemWebPurchaseRefreshesCanonicalCustomerInfoAndHandlesConflicts() async throws {
        let sdk = AppActor.shared
        await sdk.reset()
        defer { Task { await sdk.reset() } }

        let mock = MockPaymentClient()
        let canonical = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true, store: .stripe)],
            appUserId: "buyer",
            managementUrl: "https://billing.stripe.com/portal",
            duplicateSubscriptionStores: ["app_store", "stripe"]
        )
        mock.getCustomerHandler = { _, _ in
            .fresh(canonical, eTag: "\"v2\"", requestId: "req_cust", signatureVerified: false)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redeem-\(UUID().uuidString)")
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem", appUserId: "buyer"),
            testClient: mock,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )

        let redemption = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "c", count: 43)))
        let result = await sdk.redeemWebPurchase(redemption)
        if case .success(let info) = result {
            XCTAssertEqual(info.managementUrl, "https://billing.stripe.com/portal")
            XCTAssertEqual(info.duplicateSubscriptionStores, ["app_store", "stripe"])
            XCTAssertEqual(sdk.customerInfo.managementUrl, "https://billing.stripe.com/portal")
            XCTAssertEqual(sdk.customerInfo.duplicateSubscriptionStores, ["app_store", "stripe"])
        } else {
            XCTFail("Expected .success")
        }
        XCTAssertEqual(mock.postRedeemStripeCalls.count, 1)
        XCTAssertEqual(mock.getCustomerCalls.count, 1)

        mock.postRedeemStripeHandler = { _ in .alreadyOwned }
        if case .alreadyOwned = await sdk.redeemWebPurchase(redemption) {} else { XCTFail("Expected .alreadyOwned") }

        mock.postRedeemStripeHandler = { _ in .invalidToken }
        if case .invalidToken = await sdk.redeemWebPurchase(redemption) {} else { XCTFail("Expected .invalidToken") }

        mock.postRedeemStripeHandler = { _ in .expired }
        if case .expired = await sdk.redeemWebPurchase(redemption) {} else { XCTFail("Expected .expired") }
    }

    @MainActor
    func testRedeemWebPurchaseFailsFastWhenIdentityGateBusy() async throws {
        let sdk = AppActor.shared
        await sdk.reset()

        let mock = MockPaymentClient()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redeem-busy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_busy", appUserId: "buyer"),
            testClient: mock,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )

        try await sdk.paymentContext.identityGate.acquire()
        let redemption = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "b", count: 43)))
        let result = await sdk.redeemWebPurchase(redemption)
        sdk.paymentContext.identityGate.release()

        if case .error(let error) = result {
            XCTAssertEqual(error.code, AppActorError.stateChangedDuringOperation.code)
        } else {
            XCTFail("Expected .error(.stateChangedDuringOperation)")
        }
        XCTAssertTrue(mock.postRedeemStripeCalls.isEmpty)
        await sdk.reset()
    }

    @MainActor
    func testRedeemWebPurchaseDropsResultWhenIdentityChangesDuringPostOrFollowUpGet() async throws {
        let sdk = AppActor.shared
        await sdk.reset()

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redeem-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let redemption = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "e", count: 43)))

        // Case 1: Identity changes during POST
        let mockPost = MockPaymentClient()
        let postStarted = AsyncSignal()
        let releasePost = AsyncSignal()
        let stalePro = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true, store: .stripe)],
            appUserId: "user_a"
        )
        mockPost.postRedeemStripeHandler = { _ in
            await postStarted.signal()
            await releasePost.wait()
            return .success(customerInfo: stalePro, syncedTransactions: 1, ownershipTransferred: false, requestId: "r_post", signatureVerified: true)
        }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_race1", appUserId: "user_a"),
            testClient: mockPost,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )

        let postTask = Task { await sdk.redeemWebPurchase(redemption) }
        await postStarted.wait()
        try await sdk.logIn(newAppUserId: "user_b")
        await releasePost.signal()
        let postResult = await postTask.value

        if case .error(let error) = postResult {
            XCTAssertEqual(error.code, AppActorError.stateChangedDuringOperation.code)
        } else {
            XCTFail("Expected .error(.stateChangedDuringOperation) when identity changes during POST")
        }
        XCTAssertEqual(sdk.customerInfo.appUserId, "user_b")
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("pro"))

        // Case 2: Identity changes during follow-up GET
        await sdk.reset()
        let mockGet = MockPaymentClient()
        let getStarted = AsyncSignal()
        let releaseGet = AsyncSignal()
        mockGet.postRedeemStripeHandler = { _ in
            .success(customerInfo: stalePro, syncedTransactions: 1, ownershipTransferred: false, requestId: "r_get", signatureVerified: true)
        }
        mockGet.getCustomerHandler = { userId, _ in
            if userId == "user_a" {
                await getStarted.signal()
                await releaseGet.wait()
                return .fresh(stalePro, eTag: "\"v1\"", requestId: "r_cust_a", signatureVerified: true)
            }
            return .fresh(AppActorCustomerInfo(appUserId: userId), eTag: nil, requestId: "r_cust_b", signatureVerified: true)
        }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_race2", appUserId: "user_a"),
            testClient: mockGet,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )

        let getTask = Task { await sdk.redeemWebPurchase(redemption) }
        await getStarted.wait()
        try await sdk.logIn(newAppUserId: "user_b")
        await releaseGet.signal()
        let getResult = await getTask.value

        if case .error(let error) = getResult {
            XCTAssertEqual(error.code, AppActorError.stateChangedDuringOperation.code)
        } else {
            XCTFail("Expected .error(.stateChangedDuringOperation) when identity changes during follow-up GET")
        }
        XCTAssertEqual(sdk.customerInfo.appUserId, "user_b")
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("pro"))
        await sdk.reset()
    }

    @MainActor
    func testRedeemWebPurchaseRetryKeyFormatReuseAndIsolation() async throws {
        let sdk = AppActor.shared
        await sdk.reset()

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redeem-rk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let base64URLPattern = try NSRegularExpression(pattern: "^[A-Za-z0-9_-]{43}$")

        let mock = MockPaymentClient()
        mock.postRedeemStripeHandler = { _ in .invalidToken }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_rk", appUserId: "user_a"),
            testClient: mock,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )

        let token1 = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "x", count: 43)))
        let token2 = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "y", count: 43)))

        _ = await sdk.redeemWebPurchase(token1)
        _ = await sdk.redeemWebPurchase(token1)
        _ = await sdk.redeemWebPurchase(token2)

        let firstKey = try XCTUnwrap(mock.postRedeemStripeCalls[0].retryKey)
        let secondKey = try XCTUnwrap(mock.postRedeemStripeCalls[1].retryKey)
        let otherTokenKey = try XCTUnwrap(mock.postRedeemStripeCalls[2].retryKey)
        XCTAssertEqual(base64URLPattern.numberOfMatches(in: firstKey, range: NSRange(location: 0, length: firstKey.utf16.count)), 1)
        XCTAssertEqual(firstKey, secondKey, "Same (session, identity, appUserId, token) must reuse retryKey")
        XCTAssertNotEqual(firstKey, otherTokenKey, "Different token must get a distinct retryKey")

        // Identity change clears and isolates cache (even when re-entering same user ID)
        try await sdk.logIn(newAppUserId: "user_a")
        _ = await sdk.redeemWebPurchase(token1)
        let afterLoginKey = try XCTUnwrap(mock.postRedeemStripeCalls[3].retryKey)
        XCTAssertNotEqual(firstKey, afterLoginKey, "Identity transition must clear retryKey cache")

        // Reset clears and isolates cache
        await sdk.reset()
        let mockAfterReset = MockPaymentClient()
        mockAfterReset.postRedeemStripeHandler = { _ in .invalidToken }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_rk", appUserId: "user_a"),
            testClient: mockAfterReset,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )
        _ = await sdk.redeemWebPurchase(token1)
        let afterResetKey = try XCTUnwrap(mockAfterReset.postRedeemStripeCalls[0].retryKey)
        XCTAssertNotEqual(afterLoginKey, afterResetKey, "Reset must clear retryKey cache")
        await sdk.reset()
    }

    @MainActor
    func testRedeemWebPurchaseTransientFollowUpReturnsFallbackResetsFreshnessAndFencesStaleGet() async throws {
        let user = "buyer_d4"
        let sdk = AppActor.shared
        await sdk.reset()

        let mock = MockPaymentClient()
        let redeemedInfo = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true, store: .stripe)],
            appUserId: user,
            requestDate: AppActorCustomerDateParser.date(from: "2026-12-21T10:00:00.000Z")
        )
        let staleFreeInfo = AppActorCustomerInfo(
            entitlements: [:],
            appUserId: user,
            requestDate: AppActorCustomerDateParser.date(from: "2026-12-21T10:00:05.000Z")
        )

        let startedStaleGet = AsyncSignal()
        let releaseStaleGet = AsyncSignal()
        var customerCalls = 0
        mock.getCustomerHandler = { _, eTag in
            customerCalls += 1
            if customerCalls == 1 {
                await startedStaleGet.signal()
                await releaseStaleGet.wait()
                return .fresh(staleFreeInfo, eTag: "etag_free", requestId: "req_stale", signatureVerified: true)
            }
            XCTAssertNil(eTag, "Follow-up GET after web redemption must forceRefresh (eTag == nil)")
            throw AppActorError.networkError(URLError(.timedOut))
        }
        mock.postRedeemStripeHandler = { _ in
            .success(
                customerInfo: redeemedInfo,
                syncedTransactions: 1,
                ownershipTransferred: false,
                requestId: "req_redeem_d4",
                signatureVerified: true
            )
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redeem-d4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_d4", appUserId: user),
            testClient: mock,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )
        let manager = try XCTUnwrap(sdk.customerManager)
        await manager.seedCache(info: staleFreeInfo, eTag: "etag_pre", appUserId: user, verified: true)

        let preRedeemGet = Task { try await sdk.getCustomerInfo() }
        await startedStaleGet.wait()

        let redemption = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "d", count: 43)))
        let result = await sdk.redeemWebPurchase(redemption)
        await releaseStaleGet.signal()
        let staleReturn = try await preRedeemGet.value

        if case .success(let info) = result {
            XCTAssertTrue(info.hasActiveEntitlement("pro"))
        } else {
            XCTFail("Expected fallback .success on transient follow-up error")
        }
        XCTAssertEqual(mock.getCustomerCalls.count, 3, "Redemption forces a follow-up GET and non-disk recordMutation forces pre-redeem GET to retry instead of serving stale disk cache")
        XCTAssertTrue(sdk.customerInfo.hasActiveEntitlement("pro"), "In-flight pre-redemption Free GET must not overwrite redeemed entitlement")
        XCTAssertTrue(staleReturn.hasActiveEntitlement("pro"), "Stale GET caller must not receive Free after redemption")
        let isFresh = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(isFresh, "Transient follow-up failure must reset cache freshness")
        await sdk.reset()
    }

    #if DEBUG
    @MainActor
    func testRedeemWebPurchaseDoesNotPublishWhenIdentityGateFlipsBusyDuringCacheClear() async throws {
        let sdk = AppActor.shared
        await sdk.reset()

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redeem-gate-clear-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let user = "user_a"
        let proInfo = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true, store: .stripe)],
            appUserId: user
        )
        let mock = MockPaymentClient()
        mock.postRedeemStripeHandler = { _ in
            .success(
                customerInfo: proInfo,
                syncedTransactions: 1,
                ownershipTransferred: false,
                requestId: "r_gate_clear",
                signatureVerified: true
            )
        }
        mock.getCustomerHandler = { _, _ in
            .fresh(proInfo, eTag: "\"v1\"", requestId: "r_cust_gate", signatureVerified: true)
        }

        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_redeem_gate_clear", appUserId: user),
            testClient: mock,
            baseStorage: InMemoryPaymentStorage(),
            directory: dir
        )

        var listenerUpdates: [AppActorCustomerInfo] = []
        sdk.onCustomerInfoChanged = { listenerUpdates.append($0) }
        defer { sdk.onCustomerInfoChanged = nil }

        let rcManager = try XCTUnwrap(sdk.remoteConfigManager)
        let redemption = try XCTUnwrap(AppActorWebPurchaseRedemption(token: String(repeating: "f", count: 43)))
        let acquireGateDuringClearCache: @Sendable () async -> Void = {
            try? await sdk.paymentContext.identityGate.acquire()
        }

        // Case 1: Fresh follow-up snapshot path
        await rcManager.setClearCacheHookForTesting(acquireGateDuringClearCache)
        let freshResult = await sdk.redeemWebPurchase(redemption)
        await rcManager.setClearCacheHookForTesting(nil)
        XCTAssertTrue(sdk.paymentContext.identityGate.busy, "Hook must have acquired identityGate during clearCache")
        sdk.paymentContext.identityGate.release()

        if case .error(let error) = freshResult {
            XCTAssertEqual(error.code, AppActorError.stateChangedDuringOperation.code)
        } else {
            XCTFail("Expected .error(.stateChangedDuringOperation) on fresh path")
        }
        XCTAssertNil(sdk.customerInfo.appUserId)
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertTrue(listenerUpdates.isEmpty)

        // Case 2: Fallback snapshot path (transient follow-up GET failure)
        mock.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.timedOut))
        }
        await rcManager.setClearCacheHookForTesting(acquireGateDuringClearCache)
        let fallbackResult = await sdk.redeemWebPurchase(redemption)
        await rcManager.setClearCacheHookForTesting(nil)
        XCTAssertTrue(sdk.paymentContext.identityGate.busy, "Hook must have acquired identityGate during fallback clearCache")
        sdk.paymentContext.identityGate.release()

        if case .error(let error) = fallbackResult {
            XCTAssertEqual(error.code, AppActorError.stateChangedDuringOperation.code)
        } else {
            XCTFail("Expected .error(.stateChangedDuringOperation) on fallback path")
        }
        XCTAssertNil(sdk.customerInfo.appUserId)
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("pro"))
        XCTAssertTrue(listenerUpdates.isEmpty)

        // Case 3: Stale expectedSession is rejected before publishing
        let accepted = await sdk.setCustomerInfoIfIdentityMatches(
            proInfo,
            expectedAppUserId: user,
            isMutation: true,
            expectedSession: sdk.sessionGeneration &+ 1,
            requireIdleIdentityGate: true
        )
        XCTAssertFalse(accepted)
        XCTAssertTrue(listenerUpdates.isEmpty)

        await sdk.reset()
    }
    #endif
}
