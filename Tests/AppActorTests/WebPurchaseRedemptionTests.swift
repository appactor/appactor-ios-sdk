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

        // 200 success with nonce header
        var seenNonce: String?
        StubProtocol.handler = { request in
            seenNonce = request.value(forHTTPHeaderField: "X-AppActor-Nonce")
            return (200, Data("""
            {"customerInfo":{"appUserId":"buyer","entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"syncedTransactions":1,"ownershipTransferred":true,"requestId":"r1"}
            """.utf8))
        }
        StubProtocol.requestCount = 0
        if case .success(let info, let synced, let transferred, let requestId, _) = try await client.postRedeemStripe(req) {
            XCTAssertEqual(info.appUserId, "buyer")
            XCTAssertEqual(synced, 1)
            XCTAssertTrue(transferred)
            XCTAssertEqual(requestId, "r1")
        } else {
            XCTFail("Expected .success")
        }
        XCTAssertNotNil(seenNonce)
        XCTAssertEqual(StubProtocol.requestCount, 1)

        // 404 -> .invalidToken
        StubProtocol.handler = { _ in (404, Data("{\"error\":{\"code\":\"NOT_FOUND\",\"message\":\"Not found\"},\"requestId\":\"r2\"}".utf8)) }
        if case .invalidToken = try await client.postRedeemStripe(req) {} else { XCTFail("Expected .invalidToken") }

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
}
