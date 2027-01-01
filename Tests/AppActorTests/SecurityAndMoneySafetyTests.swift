import XCTest
import CryptoKit
@_spi(AppActorScreens) @testable import AppActor

private final class SecurityTestHTTPStubProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var responder: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.lock.withLock { Self.responder }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SecurityAndMoneySafetyTests: XCTestCase {

    override func tearDown() {
        AppActorClock.reset()
        SecurityTestHTTPStubProtocol.lock.withLock { SecurityTestHTTPStubProtocol.responder = nil }
        super.tearDown()
    }

    func testUnsignedIdentifyCannotAcknowledgeQueuedProfile() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SecurityTestHTTPStubProtocol.self]
        let client = AppActorPaymentClient(baseURL: URL(string: "https://example.test")!,
                                           apiKey: "pk_test_launch", session: URLSession(configuration: config))
        let posted = expectation(description: "signed anonymous identify")
        SecurityTestHTTPStubProtocol.lock.withLock {
            SecurityTestHTTPStubProtocol.responder = { request in
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/v1/payment/identify")
                XCTAssertNotNil(request.value(forHTTPHeaderField: "X-AppActor-Nonce"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-AppActor-Signature-Binding"), "request")
                posted.fulfill()
                let body = Data(#"{"appUserId":"user","profileQueued":true,"customer":{"entitlements":{}}}"#.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
        }
        let request = AppActorLaunchRequest(appUserId: "user", profile: ["$platform": .string("ios")])
        let data = try JSONEncoder().encode(request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["appUserId", "profile"])
        XCTAssertEqual(object["profile"] as? [String: String], ["$platform": "ios"])
        let result = try await client.identifyLaunch(request)
        XCTAssertNil(result)
        await fulfillment(of: [posted], timeout: 2)
    }

    // MARK: - 1. Dynamic Entitlement Expiration & Clock Calibration

    func testDynamicEntitlementExpirationEvaluatedAgainstCalibratedClock() {
        let now = Date()
        let active = AppActorEntitlementInfo(
            id: "pro",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(3600)
        )
        let expired = AppActorEntitlementInfo(
            id: "pro_expired",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-60)
        )
        let lifetime = AppActorEntitlementInfo(
            id: "lifetime",
            isActive: true,
            productID: "com.app.lifetime",
            expirationDate: nil
        )
        let disabled = AppActorEntitlementInfo(
            id: "disabled",
            isActive: false,
            productID: "com.app.lifetime",
            expirationDate: nil
        )

        let snapshot = AppActorCustomerInfo(entitlements: [
            "pro": active,
            "pro_expired": expired,
            "lifetime": lifetime,
            "disabled": disabled
        ])

        XCTAssertTrue(snapshot.hasActiveEntitlement("pro"))
        XCTAssertFalse(snapshot.hasActiveEntitlement("pro_expired"))
        XCTAssertTrue(snapshot.hasActiveEntitlement("lifetime"))
        XCTAssertFalse(snapshot.hasActiveEntitlement("disabled"))
        XCTAssertEqual(snapshot.activeEntitlementKeys, ["pro", "lifetime"])

        // Simulate calibrated clock jumping 2 hours forward past `active`'s expirationDate
        AppActorClock.calibrate(serverTimestamp: now.addingTimeInterval(7200).timeIntervalSince1970)
        XCTAssertFalse(snapshot.hasActiveEntitlement("pro"))
        XCTAssertTrue(snapshot.hasActiveEntitlement("lifetime"))
        XCTAssertEqual(snapshot.activeEntitlementKeys, ["lifetime"])
    }

    func testOfflineCacheGraceDropsStaleSnapshotAfter3DaysAndFallsThroughToStoreKit() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("grace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let diskStore = AppActorCacheDiskStore(directory: cacheDir)
        let etagManager = AppActorETagManager(diskStore: diskStore, responseVerificationEnabled: true)
        let client = MockPaymentClient()
        let skChecker = MockStoreKitEntitlementChecker()
        skChecker.productIds = ["com.app.annual"]

        let offeringsDTO = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [],
            productEntitlements: ["com.app.annual": ["pro"]]
        )
        await etagManager.storeFresh(offeringsDTO, for: .offerings, eTag: "off_1", verified: true)

        let manager = AppActorCustomerManager(
            client: client,
            etagManager: etagManager,
            entitlementChecker: skChecker,
            cacheTTL: 24 * 60 * 60,
            offlineCacheGraceTTL: 0.05
        )
        let cachedPremium = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.app.monthly",
                    expirationDate: Date().addingTimeInterval(86400)
                )
            ],
            appUserId: "user_grace",
            verification: .verified
        )
        await manager.seedCache(info: cachedPremium, eTag: "etag_grace", appUserId: "user_grace", verified: true)
        let freshCached = await manager.cachedInfo(appUserId: "user_grace")
        XCTAssertNotNil(freshCached)

        // Wait past bounded offline grace window
        try await Task.sleep(nanoseconds: 100_000_000)

        let staleCached = await manager.cachedInfo(appUserId: "user_grace")
        XCTAssertNil(staleCached, "Snapshot past offline grace must NOT continue masquerading as .verified")

        client.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        do {
            _ = try await manager.getCustomerInfo(appUserId: "user_grace")
            XCTFail("Expected transient error instead of serving expired offline cache")
        } catch let err as AppActorError {
            XCTAssertTrue(err.isTransient)
        }

        let offlineKeys = await manager.activeEntitlementKeysOffline(appUserId: "user_grace")
        XCTAssertEqual(offlineKeys, ["pro"], "Should fall through to StoreKit 2 after offline grace expires")
    }

    // MARK: - 2. Unsigned 4xx, 408, Consumables & Decoding Money Protection

    func testUnsigned4xxAnd408RemainRetryableAndNeverFinishTransactions() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SecurityTestHTTPStubProtocol.self]
        let httpClient = AppActorPaymentClient(
            baseURL: URL(string: "https://api.test.invalid")!,
            apiKey: "pk_test_123",
            session: URLSession(configuration: config),
            maxRetries: 1,
            verifySignatures: true,
            requireSignatures: true
        )

        for statusCode in [403, 408] {
            SecurityTestHTTPStubProtocol.lock.withLock {
                SecurityTestHTTPStubProtocol.responder = { request in
                    let resp = HTTPURLResponse(
                        url: request.url!,
                        statusCode: statusCode,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/html"]
                    )!
                    return (resp, Data("<html>WAF/Timeout</html>".utf8))
                }
            }

            let store = InMemoryPaymentQueueStore()
            let processor = AppActorPaymentProcessor(store: store, client: httpClient)
            let req = AppActorReceiptPostRequest(
                appUserId: "user_1",
                appId: "com.test",
                environment: "sandbox",
                bundleId: "com.test",
                storefront: "USA",
                sourceIntent: "purchase",
                signedTransactionInfo: "jws_1",
                signedAppTransactionInfo: nil,
                transactionId: "tx_\(statusCode)",
                productId: "com.test.consumable",
                idempotencyKey: "apple:tx_\(statusCode)",
                originalTransactionId: "tx_\(statusCode)",
                offeringId: nil,
                packageId: nil
            )

            do {
                _ = try await httpClient.postReceipt(req)
                XCTFail("Expected error for HTTP \(statusCode)")
            } catch let error as AppActorError {
                XCTAssertFalse(error.isSignatureVerified)
                XCTAssertFalse(error.isPermanentClientError, "HTTP \(statusCode) unsigned must NOT be permanent")
                XCTAssertTrue(error.isTransient, "HTTP \(statusCode) unsigned must be transient")
            }

            let item = AppActorPaymentQueueItem(
                key: "apple:tx_\(statusCode)",
                bundleId: "com.test",
                environment: "sandbox",
                transactionId: "tx_\(statusCode)",
                jws: "jws_1",
                signedAppTransactionInfo: nil,
                appUserId: "user_1",
                productId: "com.test.consumable",
                isConsumable: true,
                originalTransactionId: "tx_\(statusCode)",
                storefront: "USA",
                offeringId: nil,
                packageId: nil,
                phase: .needsPost,
                attemptCount: 0,
                nextRetryAt: Date(),
                firstSeenAt: Date(),
                lastSeenAt: Date(),
                lastError: nil,
                sources: [.purchase],
                claimedAt: nil
            )
            store.upsert(item)
            await processor.kick()
            try await Task.sleep(nanoseconds: 200_000_000)

            let persisted = store.allItems().first
            XCTAssertEqual(persisted?.phase, .needsPost, "HTTP \(statusCode) must stay retryable in queue")
            XCTAssertFalse(store.isPosted(key: item.ledgerKey))
        }
    }

    func testConsumableOkResponseRequiresExplicitFinishTrueAndCustomerBeforeMarkingPosted() async throws {
        let store = InMemoryPaymentQueueStore()
        let mockClient = MockPaymentClient()
        let processor = AppActorPaymentProcessor(store: store, client: mockClient)

        let item = AppActorPaymentQueueItem(
            key: "apple:tx_cons",
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: "tx_cons",
            jws: "jws_cons",
            signedAppTransactionInfo: nil,
            appUserId: "user_cons",
            productId: "com.test.coins_100",
            isConsumable: true,
            originalTransactionId: "tx_cons",
            storefront: "USA",
            offeringId: nil,
            packageId: nil,
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: Date(),
            firstSeenAt: Date(),
            lastSeenAt: Date(),
            lastError: nil,
            sources: [.purchase],
            claimedAt: nil
        )

        // Missing customer + nil finishTransaction must NOT mark ledger or drop item
        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: nil,
                requestId: "req_unconfirmed",
                finishTransaction: nil,
                signatureVerified: true
            )
        }
        store.upsert(item)
        await processor.drainAll()

        XCTAssertEqual(store.allItems().first?.phase, .needsPost)
        XCTAssertFalse(store.isPosted(key: item.ledgerKey))

        // Explicit finishTransaction == true + non-nil customer confirms fulfillment
        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(entitlements: [:]),
                requestId: "req_confirmed",
                finishTransaction: true,
                signatureVerified: true
            )
        }
        var retryReady = try XCTUnwrap(store.allItems().first)
        retryReady.nextRetryAt = Date().addingTimeInterval(-1)
        store.update(retryReady)
        await processor.drainAll()

        XCTAssertTrue(store.allItems().isEmpty)
        XCTAssertTrue(store.isPosted(key: item.ledgerKey))
    }

    // MARK: - 3. Cross-User StoreKit Isolation & Posted Ledger Scoping

    func testStoreKitEligibilityRejectsCrossUserUpgradedAndExpiredTransactions() {
        let now = Date()
        let tokenA = AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: "user_a")
        let tokenB = AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: "user_b")

        XCTAssertNotEqual(tokenA, tokenB)
        XCTAssertEqual(
            tokenA,
            AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: "user_a"),
            "appAccountToken must be deterministic per user"
        )

        XCTAssertTrue(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: false,
            expirationDate: now.addingTimeInterval(3600),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenA,
            now: now
        ))

        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: false,
            expirationDate: now.addingTimeInterval(3600),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenB,
            now: now
        ), "User A transaction must NOT leak to User B")

        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: true,
            expirationDate: now.addingTimeInterval(3600),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenA,
            now: now
        ), "Upgraded transactions must be ignored")

        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: false,
            expirationDate: now.addingTimeInterval(-1),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenA,
            now: now
        ), "Expired transactions must be ignored")
    }

    func testPostedLedgerIsolatedBetweenUsers() async {
        let store = InMemoryPaymentQueueStore()
        let client = MockPaymentClient()
        let processor = AppActorPaymentProcessor(store: store, client: client)
        client.postReceiptHandler = { _ in AppActorReceiptPostResponse(status: "ok", requestId: "r1") }

        let itemA = AppActorPaymentQueueItem(
            key: "apple:tx_shared",
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: "tx_shared",
            jws: "jws",
            signedAppTransactionInfo: nil,
            appUserId: "user_a",
            productId: "pro",
            originalTransactionId: "tx_shared",
            storefront: nil,
            offeringId: nil,
            packageId: nil,
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: Date(),
            firstSeenAt: Date(),
            lastSeenAt: Date(),
            lastError: nil,
            sources: [.purchase],
            claimedAt: nil
        )
        store.upsert(itemA)
        await processor.drainAll()
        XCTAssertTrue(store.isPosted(key: itemA.ledgerKey))

        var itemB = itemA
        itemB.appUserId = "user_b"
        let alreadyForB = await processor.isAlreadyPosted(itemB)
        XCTAssertFalse(alreadyForB, "Ledger entry for user_a must not swallow user_b post/restore")
    }

    // MARK: - 4. Disk Cache AES-GCM Integrity & Tamper Rejection

    func testDiskCacheRejectsPlaintextTamperedAndCrossResourceSwappedFiles() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crypto-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let diskStore = AppActorCacheDiskStore(directory: cacheDir)
        let etagManager = AppActorETagManager(diskStore: diskStore, responseVerificationEnabled: true)

        let infoA = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
            appUserId: "user_a",
            verification: .verified
        )
        await etagManager.storeFresh(infoA, for: .customer(appUserId: "user_a"), eTag: "e_a", verified: true)

        let urlA = cacheDir.appendingPathComponent("\(AppActorCacheResource.customer(appUserId: "user_a").cacheKey).cache")
        let urlB = cacheDir.appendingPathComponent("\(AppActorCacheResource.customer(appUserId: "user_b").cacheKey).cache")

        let sealedBytes = try Data(contentsOf: urlA)
        XCTAssertFalse(
            String(decoding: sealedBytes, as: UTF8.self).contains("user_a"),
            "Cache payload must be encrypted rather than plaintext JSON"
        )

        // Swapping user_a's cache file into user_b's path must fail AAD tag verification and delete
        try sealedBytes.write(to: urlB, options: .atomic)
        let swappedLoad = await diskStore.load(.customer(appUserId: "user_b"))
        XCTAssertNil(swappedLoad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlB.path))

        // Writing forged plaintext JSON to a .cache file must fail and be deleted
        let forgedPlaintext = Data(#"{"data":"","cachedAt":0,"responseVerified":true,"verificationResult":"verified"}"#.utf8)
        try forgedPlaintext.write(to: urlB, options: .atomic)
        let forgedLoad = await diskStore.load(.customer(appUserId: "user_b"))
        XCTAssertNil(forgedLoad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlB.path))
    }

    // MARK: - 5. Clock Calibration on Verified Nonce Response

    func testClockCalibrationSucceedsOnVerifiedNonceResponseDespiteClockSkew() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let v1Pub = signingKey.publicKey
        let serverNow = Date(timeIntervalSince1970: 1_796_700_000) // Dec 2026
        let skewedDeviceNow = serverNow.addingTimeInterval(-7200)   // Device clock 2h behind (> 300s)
        let body = Data(#"{"status":"ok"}"#.utf8)
        let nonce = "nonce-clock-1"
        let timestampStr = String(Int(serverNow.timeIntervalSince1970))
        let binding = ResponseSignatureVerifier.requestBinding(method: "GET", target: "/v1/customers/u1", body: nil)
        let payload = "\(nonce)\n\(timestampStr)\n200\npk_test\n\(binding)\n\(String(decoding: body, as: UTF8.self))"
        let sig = Data(try signingKey.signature(for: Data(payload.utf8))).base64EncodedString()

        let http = HTTPURLResponse(
            url: URL(string: "https://api.appactor.test/v1/customers/u1")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "X-AppActor-Request-Nonce": nonce,
                "X-AppActor-Signature": sig,
                "X-AppActor-Signature-Timestamp": timestampStr
            ]
        )!

        // Pure verify fails due to 2h clock skew
        let rawResult = ResponseSignatureVerifier.verify(
            response: http,
            body: body,
            sentNonce: nonce,
            apiKey: "pk_test",
            requestPath: "/v1/customers/u1",
            method: "GET",
            requestBody: nil,
            v1Key: v1Pub,
            rootKey: nil,
            now: skewedDeviceNow.timeIntervalSince1970
        )
        XCTAssertEqual(rawResult, .timestampOutOfRange)

        // verifyWithClockCalibration succeeds cryptographically and calibrates AppActorClock
        let calibratedResult = ResponseSignatureVerifier.verifyWithClockCalibration(
            response: http,
            body: body,
            sentNonce: nonce,
            apiKey: "pk_test",
            requestPath: "/v1/customers/u1",
            method: "GET",
            requestBody: nil,
            v1Key: v1Pub,
            rootKey: nil,
            deviceNow: { skewedDeviceNow.timeIntervalSince1970 }
        )
        XCTAssertEqual(calibratedResult, .success)
        XCTAssertTrue(AppActorClock.hasCalibrated())
        XCTAssertEqual(
            AppActorClock.calibratedTimestamp(deviceNow: skewedDeviceNow.timeIntervalSince1970),
            serverNow.timeIntervalSince1970,
            accuracy: 2.0
        )
    }

    func testFirstVerifiedNonceSuccessAnchorsMonotonicClockEvenWithSmallDrift() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let body = Data(#"{"status":"ok"}"#.utf8)
        let binding = ResponseSignatureVerifier.requestBinding(method: "GET", target: "/v1/customers/u1", body: nil)

        for drift in [0.0, 2.0] {
            AppActorClock.reset()
            let serverTimestamp = 1_796_700_000.0
            let deviceTimestamp = serverTimestamp + drift
            let nonce = "nonce-anchor-\(Int(drift))"
            let timestampStr = String(Int(serverTimestamp))
            let payload = "\(nonce)\n\(timestampStr)\n200\npk_test\n\(binding)\n\(String(decoding: body, as: UTF8.self))"
            let sig = Data(try signingKey.signature(for: Data(payload.utf8))).base64EncodedString()
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            let nearDateHeader = formatter.string(from: Date(timeIntervalSince1970: serverTimestamp + 120))
            let http = HTTPURLResponse(
                url: URL(string: "https://api.appactor.test/v1/customers/u1")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "X-AppActor-Request-Nonce": nonce,
                    "X-AppActor-Signature": sig,
                    "X-AppActor-Signature-Timestamp": timestampStr,
                    "Date": nearDateHeader
                ]
            )!

            XCTAssertFalse(AppActorClock.hasCalibrated())
            let result = ResponseSignatureVerifier.verifyWithClockCalibration(
                response: http,
                body: body,
                sentNonce: nonce,
                apiKey: "pk_test",
                requestPath: "/v1/customers/u1",
                method: "GET",
                requestBody: nil,
                v1Key: signingKey.publicKey,
                rootKey: nil,
                deviceNow: { deviceTimestamp },
                uptimeProvider: { 100 }
            )
            XCTAssertEqual(result, .success)
            XCTAssertTrue(AppActorClock.hasCalibrated(), "Initial verified nonce success with \(drift)s drift must anchor clock")
            XCTAssertEqual(AppActorClock.calibratedTimestamp(deviceNow: deviceTimestamp + 3600, uptime: 110), serverTimestamp + 10)
            XCTAssertEqual(AppActorClock.calibratedTimestamp(deviceNow: deviceTimestamp - 3600, uptime: 110), serverTimestamp + 10)
        }
    }

    func testBackwardClockRollbackPastFiveMinutesInvalidatesFreshnessAndOfflineGrace() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorBackwardDriftTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let diskStore = AppActorCacheDiskStore(directory: dir)
        let resource = AppActorCacheResource.customer(appUserId: "user_clock_rollback")
        let customer = AppActorCustomerInfo(appUserId: "user_clock_rollback")
        let data = try JSONEncoder().encode(customer)
        let futureVerifiedDate = Date().addingTimeInterval(20 * 60) // 20 min in the future (> 5 min maxClockBackwardDrift)
        let futureEntry = AppActorCacheEntry(
            data: data,
            eTag: "etag_future",
            cachedAt: futureVerifiedDate,
            verifiedAt: futureVerifiedDate,
            responseVerified: true,
            verificationResult: .verified
        )
        await diskStore.save(futureEntry, for: resource)

        let etagManager = AppActorETagManager(diskStore: diskStore, responseVerificationEnabled: true)
        let isFresh = await etagManager.isFresh(for: resource, ttl: 24 * 60 * 60)
        let withinGrace = await etagManager.isWithinOfflineGrace(for: resource, ttl: 3 * 24 * 60 * 60)

        XCTAssertFalse(isFresh, "Cache timestamps >5m ahead of current calibrated clock must not stay fresh")
        XCTAssertFalse(withinGrace, "Cache timestamps >5m ahead of current calibrated clock must not extend offline grace")
    }

    // MARK: - 6. Billing Grace Period Dynamic Active Status (F-01) & Keychain Resilience (F-05)

    func testGracePeriodEntitlementIsActiveUntilGracePeriodExpiresAt() {
        let now = Date()

        let activeGrace = AppActorEntitlementInfo(
            id: "pro",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-3600),
            subscriptionStatus: .gracePeriod,
            gracePeriodExpiresAt: now.addingTimeInterval(3600)
        )
        XCTAssertTrue(activeGrace.isActive(at: now))
        XCTAssertTrue(AppActorCustomerInfo(entitlements: ["pro": activeGrace]).hasActiveEntitlement("pro"))

        let expiredGrace = AppActorEntitlementInfo(
            id: "pro",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-7200),
            subscriptionStatus: .gracePeriod,
            gracePeriodExpiresAt: now.addingTimeInterval(-60)
        )
        XCTAssertFalse(expiredGrace.isActive(at: now))

        let fallbackGraceWithoutTimestamp = AppActorEntitlementInfo(
            id: "pro",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-3600),
            subscriptionStatus: .gracePeriod,
            gracePeriodExpiresAt: nil
        )
        XCTAssertTrue(fallbackGraceWithoutTimestamp.isActive(at: now))

        let inactiveGraceFlag = AppActorEntitlementInfo(
            id: "pro",
            isActive: false,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-3600),
            subscriptionStatus: .gracePeriod,
            gracePeriodExpiresAt: now.addingTimeInterval(3600)
        )
        XCTAssertFalse(inactiveGraceFlag.isActive(at: now))

        let billingRetryWithFutureGraceTimestamp = AppActorEntitlementInfo(
            id: "pro",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-3600),
            subscriptionStatus: .billingRetry,
            gracePeriodExpiresAt: now.addingTimeInterval(3600)
        )
        XCTAssertFalse(billingRetryWithFutureGraceTimestamp.isActive(at: now))
    }

    func testLockedKeychainPreservesEncryptedDiskCacheAndRecoversWhenUnlocked() async throws {
        final class MockKeychainStore: AppActorCacheKeychainStore, @unchecked Sendable {
            private let lock = NSLock()
            var isLocked = false
            var rawItem: Data?

            func readKey() -> AppActorCacheKeyReadResult {
                lock.withLock {
                    if isLocked { return .unavailable(errSecInteractionNotAllowed) }
                    guard let rawItem else { return .notFound }
                    guard rawItem.count == 32 else { return .corrupt }
                    return .found(SymmetricKey(data: rawItem))
                }
            }

            func writeKey(_ key: SymmetricKey) -> AppActorCacheKeyWriteResult {
                lock.withLock {
                    if isLocked { return .unavailable(errSecInteractionNotAllowed) }
                    if rawItem != nil { return .duplicateItem }
                    rawItem = key.withUnsafeBytes { Data($0) }
                    return .success
                }
            }

            func deleteKey() {
                lock.withLock { rawItem = nil }
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorLockedKeychainTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = MockKeychainStore()
        let engineUnlocked = AppActorCacheCryptoEngine(keychain: keychain)
        let storeUnlocked = AppActorCacheDiskStore(directory: dir, crypto: engineUnlocked)
        let resource = AppActorCacheResource.customer(appUserId: "user_locked_kc")
        let entry = AppActorCacheEntry(
            data: try JSONEncoder().encode(AppActorCustomerInfo(appUserId: "user_locked_kc")),
            eTag: "etag_kc",
            cachedAt: Date(),
            verifiedAt: Date(),
            responseVerified: true,
            verificationResult: .verified
        )
        await storeUnlocked.save(entry, for: resource)
        let fileURL = dir.appendingPathComponent("\(resource.cacheKey).cache")
        let originalBytes = try Data(contentsOf: fileURL)

        // Simulate cold launch while device Keychain is locked (errSecInteractionNotAllowed)
        keychain.isLocked = true
        let engineWhileLocked = AppActorCacheCryptoEngine(keychain: keychain)
        let storeWhileLocked = AppActorCacheDiskStore(directory: dir, crypto: engineWhileLocked)

        let lockedLoad = await storeWhileLocked.load(resource)
        XCTAssertNil(lockedLoad)
        await storeWhileLocked.clearAllUnverified()
        await storeWhileLocked.clearUnverifiedSaltRouteEntries()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Locked Keychain must never delete encrypted cache")

        // Attempting to write while locked must NOT overwrite the existing valid file with an ephemeral key
        let dummyEntry = AppActorCacheEntry(data: Data("{}".utf8), eTag: nil, cachedAt: Date(), verifiedAt: Date(), responseVerified: true, verificationResult: .verified)
        await storeWhileLocked.save(dummyEntry, for: resource)
        XCTAssertEqual(try Data(contentsOf: fileURL), originalBytes)

        // Unlock Keychain on the same engine instance -> recovers existing encrypted entry seamlessly
        keychain.isLocked = false
        let loaded = await storeWhileLocked.load(resource)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.eTag, "etag_kc")

        // Corrupt Keychain item length is replaced cleanly on next seal
        keychain.rawItem = Data([1, 2, 3, 4])
        let corruptRecoveryEngine = AppActorCacheCryptoEngine(keychain: keychain)
        let sealed = try XCTUnwrap(corruptRecoveryEngine.seal(Data("hello".utf8), cacheKey: "k"))
        XCTAssertEqual(corruptRecoveryEngine.open(sealed, cacheKey: "k"), Data("hello".utf8))
        XCTAssertEqual(keychain.rawItem?.count, 32)
    }

    // MARK: - 7. Queued Non-Consumable Offline Entitlement Fencing

    @MainActor
    func testQueuedNonConsumableEntitlementIsProtectedAgainstEarlierFreeGetAndConsumableGrantsNone() async throws {
        let user = "d4_queued_user"
        let sdk = AppActor.shared
        await sdk.reset()

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("d4-queued-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d4_queued", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let manager = try XCTUnwrap(sdk.customerManager)
        let freeSnapshot = AppActorCustomerInfo(entitlements: [:], appUserId: user)

        let started = AsyncSignal()
        let release = AsyncSignal()
        client.getCustomerHandler = { _, _ in
            await started.signal()
            await release.wait()
            return .fresh(freeSnapshot, eTag: "etag_free", requestId: "req_free", signatureVerified: true)
        }

        let inflightFreeGet = Task { try await sdk.getCustomerInfo() }
        await started.wait()

        // Simulate `.queued` non-consumable purchase mutation (epoch bump + verified-on-device entitlement).
        sdk.paymentContext.customerMutationGeneration &+= 1
        await manager.recordMutation(appUserId: user)
        let offlineNonConsumable = AppActorCustomerInfo(
            entitlements: ["lifetime": AppActorEntitlementInfo(id: "lifetime", isActive: true, productID: "com.app.lifetime")],
            snapshotDate: Date(),
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        await sdk.setCustomerInfoIfIdentityMatches(offlineNonConsumable, expectedAppUserId: user, isMutation: true)

        await release.signal()
        let returned = try await inflightFreeGet.value
        XCTAssertTrue(returned.hasActiveEntitlement("lifetime"), "Pre-queued Free GET must not return Free over offline verified entitlement")
        XCTAssertTrue(sdk.customerInfo.hasActiveEntitlement("lifetime"))
        XCTAssertTrue(sdk.customerInfo.isComputedOffline)
        // Consumable queued path passes no offlineInfo, leaving balances untouched (nil).
        XCTAssertNil(sdk.customerInfo.consumableBalances)
        XCTAssertNil(sdk.customerInfo.tokenBalance)
        await sdk.reset()
    }

    // MARK: - 8. Restore / Sync Reconciliation Consistency

    @MainActor
    func testRestoreReconciliationUpdatesMemoryListenersAndReturnsReconciledSnapshot() async throws {
        let user = "d5_restore_reconcile_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("d5-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d5_restore", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        sdk.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(
            appTransactionHandler: {
                AppActorSilentSyncAppTransaction(bundleId: "com.test", environment: "sandbox", jwsRepresentation: "jws_app_tx")
            }
        )

        var observedEntitlements: [Set<String>] = []
        sdk.onCustomerInfoChanged = { info in
            observedEntitlements.append(info.activeEntitlementKeys)
        }

        let baseTime = Date()
        let concurrentSnapshot = AppActorCustomerInfo(
            entitlements: ["concurrent": AppActorEntitlementInfo(id: "concurrent", isActive: true, productID: "com.app.a")],
            snapshotDate: baseTime,
            appUserId: user,
            verification: .verified
        )
        let reconciledSnapshot = AppActorCustomerInfo(
            entitlements: ["reconciled": AppActorEntitlementInfo(id: "reconciled", isActive: true, productID: "com.app.b")],
            snapshotDate: baseTime.addingTimeInterval(5),
            appUserId: user,
            verification: .verified
        )

        client.postRestoreHandler = { _ in
            await MainActor.run {
                sdk.paymentContext.customerMutationGeneration &+= 1
                sdk.customerInfo = concurrentSnapshot
            }
            return AppActorRestoreResult(
                customerInfo: AppActorCustomerInfo(entitlements: [:], appUserId: user),
                restoredCount: 0,
                transferred: false,
                recordedTransactionIds: [],
                requestId: "req_d5_restore",
                customerETag: nil,
                signatureVerified: true
            )
        }
        client.getCustomerHandler = { _, _ in
            .fresh(reconciledSnapshot, eTag: "etag_reconciled", requestId: "req_reconciled", signatureVerified: true)
        }

        let returned = try await sdk.restorePurchases()
        XCTAssertEqual(returned, sdk.customerInfo)
        XCTAssertEqual(returned.activeEntitlementKeys, ["reconciled"])
        XCTAssertEqual(observedEntitlements.last, ["reconciled"])
        await sdk.reset()
    }

    @MainActor
    func testSyncPurchasesReconciliationDoesNotDowngradeNewerMutationDuringForcedGet() async throws {
        let user = "d5_sync_reconcile_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("d5-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d5_sync", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        sdk.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: {
                AppActorSilentSyncTransaction(
                    transactionId: "tx_d5_sync",
                    originalTransactionId: "orig_d5_sync",
                    productId: "com.app.pro",
                    bundleId: "com.test",
                    environment: "sandbox",
                    storefront: "USA",
                    jwsRepresentation: "jws_d5_sync"
                )
            }
        )

        var observedEntitlements: [Set<String>] = []
        sdk.onCustomerInfoChanged = { info in
            observedEntitlements.append(info.activeEntitlementKeys)
        }

        let baseTime = Date()
        let mutation1 = AppActorCustomerInfo(
            entitlements: ["mut1": AppActorEntitlementInfo(id: "mut1", isActive: true, productID: "com.app.1")],
            snapshotDate: baseTime,
            appUserId: user,
            verification: .verified
        )
        let staleGet = AppActorCustomerInfo(
            entitlements: ["stale_get": AppActorEntitlementInfo(id: "stale_get", isActive: true, productID: "com.app.stale")],
            snapshotDate: baseTime.addingTimeInterval(2),
            appUserId: user,
            verification: .verified
        )
        let mutation2Newer = AppActorCustomerInfo(
            entitlements: ["mut2_newer": AppActorEntitlementInfo(id: "mut2_newer", isActive: true, productID: "com.app.2")],
            snapshotDate: baseTime.addingTimeInterval(4),
            appUserId: user,
            verification: .verified
        )

        client.postReceiptHandler = { _ in
            await MainActor.run {
                sdk.paymentContext.customerMutationGeneration &+= 1
                sdk.customerInfo = mutation1
            }
            return AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(entitlements: [:]),
                requestId: "req_d5_post",
                signatureVerified: true
            )
        }
        client.getCustomerHandler = { _, _ in
            await MainActor.run {
                sdk.paymentContext.customerMutationGeneration &+= 1
                sdk.customerInfo = mutation2Newer
            }
            return .fresh(staleGet, eTag: "etag_stale", requestId: "req_stale_get", signatureVerified: true)
        }

        let returned = try await sdk.syncPurchases()
        XCTAssertEqual(returned, sdk.customerInfo)
        XCTAssertEqual(returned.activeEntitlementKeys, ["mut2_newer"])
        XCTAssertFalse(observedEntitlements.contains(["stale_get"]))
        await sdk.reset()
    }

    // MARK: - 9. Rich Offline Entitlements & Queued 304/200 Preservation

    private static func makeQueueItem(
        key: String,
        transactionId: String,
        appUserId: String,
        productId: String = "com.app.pro",
        isConsumable: Bool? = false,
        revoked: Bool = false,
        nextRetryAt: Date = Date().addingTimeInterval(3600)
    ) -> AppActorPaymentQueueItem {
        let jws: String
        if revoked {
            let payload = Data(#"{"revocationDate":1735689600000}"#.utf8)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            jws = "hdr.\(payload).sig"
        } else {
            jws = "jws_\(transactionId)"
        }
        return AppActorPaymentQueueItem(
            key: key,
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: transactionId,
            jws: jws,
            signedAppTransactionInfo: nil,
            appUserId: appUserId,
            productId: productId,
            isConsumable: isConsumable,
            originalTransactionId: transactionId,
            storefront: "USA",
            offeringId: nil,
            packageId: nil,
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: nextRetryAt,
            firstSeenAt: Date(),
            lastSeenAt: Date(),
            lastError: nil,
            sources: [.purchase],
            claimedAt: nil
        )
    }

    func testDerivedOfflineEntitlementsPopulateRichMetadataAndExpireDynamically() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-rich-offline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        await etagManager.storeFresh(
            AppActorOfferingsResponseDTO(
                currentOffering: nil,
                offerings: [],
                productEntitlements: [
                    "com.app.monthly": ["pro"],
                    "com.app.annual": ["pro"],
                    "com.app.lifetime": ["vip"]
                ]
            ),
            for: .offerings,
            eTag: "off_d6"
        )

        let now = Date()
        let purchaseDate = now.addingTimeInterval(-86400)
        let earlierExpiry = now.addingTimeInterval(1800)
        let laterExpiry = now.addingTimeInterval(3600)
        let checker = MockStoreKitEntitlementChecker()
        checker.activeTransactionsHandler = {
            [
                AppActorOfflineStoreKitEntitlement(
                    productId: "com.app.monthly",
                    originalPurchaseDate: purchaseDate,
                    expirationDate: earlierExpiry,
                    ownershipType: .purchased,
                    periodType: .trial,
                    isSandbox: true,
                    isSubscription: true
                ),
                AppActorOfflineStoreKitEntitlement(
                    productId: "com.app.annual",
                    originalPurchaseDate: purchaseDate,
                    expirationDate: laterExpiry,
                    ownershipType: .familyShared,
                    periodType: .intro,
                    isSandbox: false,
                    isSubscription: true
                ),
                AppActorOfflineStoreKitEntitlement(
                    productId: "com.app.lifetime",
                    originalPurchaseDate: purchaseDate,
                    expirationDate: nil,
                    ownershipType: .purchased,
                    periodType: .lifetime,
                    isSandbox: true,
                    isSubscription: false
                )
            ]
        }

        let manager = AppActorCustomerManager(
            client: MockPaymentClient(),
            etagManager: etagManager,
            entitlementChecker: checker
        )
        let derived = await manager.derivedOfflineEntitlementsFromStoreKit(appUserId: "d6_rich_user")
        let pro = try XCTUnwrap(derived["pro"])
        XCTAssertEqual(pro.productID, "com.app.annual", "Latest expiration should win among expiring subscriptions")
        XCTAssertEqual(pro.originalPurchaseDate, purchaseDate)
        XCTAssertEqual(pro.expirationDate, laterExpiry)
        XCTAssertEqual(pro.ownershipType, .familyShared)
        XCTAssertEqual(pro.periodType, .intro)
        XCTAssertEqual(pro.store, .appStore)
        XCTAssertEqual(pro.isSandbox, false)
        XCTAssertEqual(pro.subscriptionStatus, .active)
        XCTAssertFalse(pro.willRenew)
        XCTAssertTrue(pro.isActive(at: now))
        XCTAssertFalse(pro.isActive(at: laterExpiry.addingTimeInterval(1)))

        let vip = try XCTUnwrap(derived["vip"])
        XCTAssertEqual(vip.productID, "com.app.lifetime")
        XCTAssertEqual(vip.periodType, .lifetime)
        XCTAssertNil(vip.expirationDate)
        XCTAssertNil(vip.subscriptionStatus)
        XCTAssertTrue(vip.isSandbox == true)
        XCTAssertTrue(vip.isActive(at: laterExpiry.addingTimeInterval(86400)))
    }

    @MainActor
    func testQueuedPurchaseMergePreservesExistingAppleMetadataAndAppliesNewerExpiration() async throws {
        let user = "d6_queued_merge_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-queued-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let checker = MockStoreKitEntitlementChecker()
        checker.productIds = ["com.app.monthly"] // Bare fallback skeleton (no expiration/metadata)
        let manager = AppActorCustomerManager(client: client, etagManager: etagManager, entitlementChecker: checker)
        sdk.configureForTesting(
            config: AppActorPaymentConfiguration(apiKey: "pk_test_d6_merge", appUserId: user),
            client: client,
            storage: storage,
            etagManager: etagManager,
            customerManager: manager
        )
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: ["com.app.monthly": ["pro"]],
                oneTimeProductKinds: [:]
            ),
            for: .offlineProductCatalog,
            eTag: "off_merge"
        )

        let now = Date()
        let origPurchase = now.addingTimeInterval(-3600)
        let existingExpiry = now.addingTimeInterval(86400)
        sdk.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.app.monthly",
                    originalPurchaseDate: origPurchase,
                    expirationDate: existingExpiry,
                    ownershipType: .purchased,
                    periodType: .normal,
                    willRenew: true,
                    subscriptionStatus: .active,
                    store: .appStore,
                    isSandbox: true
                )
            ],
            appUserId: user,
            verification: .verified
        )

        // Bare fallback must NOT wipe existing rich Apple metadata.
        let preservedCandidate = await sdk.queuedPurchaseOfflineCustomerInfo(appUserId: user)
        let preserved = try XCTUnwrap(preservedCandidate)
        let preservedPro = try XCTUnwrap(preserved.entitlements["pro"])
        XCTAssertEqual(preservedPro.productID, "com.app.monthly")
        XCTAssertEqual(preservedPro.expirationDate, existingExpiry)
        XCTAssertEqual(preservedPro.originalPurchaseDate, origPurchase)
        XCTAssertEqual(preservedPro.store, .appStore)
        XCTAssertTrue(preservedPro.willRenew)

        // Genuinely newer StoreKit transaction expiration updates with real SK2 metadata.
        let newerExpiry = now.addingTimeInterval(7 * 86400)
        let newerTx = AppActorOfflineStoreKitEntitlement(
            productId: "com.app.monthly",
            originalPurchaseDate: origPurchase,
            expirationDate: newerExpiry,
            ownershipType: .familyShared,
            periodType: .normal,
            isSandbox: false,
            isSubscription: true
        )
        let updatedCandidate = await sdk.queuedPurchaseOfflineCustomerInfo(appUserId: user, queuedTransaction: newerTx)
        let updated = try XCTUnwrap(updatedCandidate)
        let updatedPro = try XCTUnwrap(updated.entitlements["pro"])
        XCTAssertEqual(updatedPro.expirationDate, newerExpiry)
        XCTAssertEqual(updatedPro.ownershipType, .familyShared)
        XCTAssertEqual(updatedPro.isSandbox, false)
        XCTAssertEqual(updatedPro.store, .appStore)
        await sdk.reset()
    }

    @MainActor
    func testQueuedNonConsumablePreservedOn304And200FreeUntilReceiptSettles() async throws {
        let user = "d6_pending_304_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-304-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d6_304", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let manager = try XCTUnwrap(sdk.customerManager)
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore

        let freeSnapshot = AppActorCustomerInfo(entitlements: [:], appUserId: user, requestDate: Date(), verification: .verified)
        await manager.seedCache(info: freeSnapshot, eTag: "etag-free", appUserId: user, verified: true)

        let queuedPremium = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "com.app.pro",
                    expirationDate: Date().addingTimeInterval(3600),
                    periodType: .normal,
                    store: .appStore
                )
            ],
            snapshotDate: Date(),
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        await sdk.setCustomerInfoIfIdentityMatches(queuedPremium, expectedAppUserId: user, isMutation: true)

        // Pending non-consumable receipt keeps queued Premium alive across 304 and 200 Free.
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_nc", transactionId: "tx_nc", appUserId: user))

        client.getCustomerHandler = { _, eTag in
            XCTAssertEqual(eTag, "etag-free")
            return .notModified(eTag: nil, requestId: "req_304_free")
        }
        let after304 = try await sdk.getCustomerInfo()
        XCTAssertTrue(after304.hasActiveEntitlement("premium"))
        XCTAssertTrue(sdk.customerInfo.hasActiveEntitlement("premium"))
        let freshAfter304 = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(freshAfter304, "304 Free must invalidate cache freshness while non-consumable receipt is pending")

        client.getCustomerHandler = { _, _ in
            .fresh(freeSnapshot, eTag: "etag-free-2", requestId: "req_200_free", signatureVerified: true)
        }
        let after200Free = try await sdk.getCustomerInfo()
        XCTAssertTrue(after200Free.hasActiveEntitlement("premium"))
        XCTAssertTrue(sdk.customerInfo.hasActiveEntitlement("premium"))
        let freshAfter200 = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(freshAfter200, "200 Free must invalidate cache freshness while non-consumable receipt is pending")

        // Server 200 Premium (e.g. Apple S2S webhook) cleanly supersedes offline state even while queued.
        let serverPremium = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true, productID: "com.app.pro", store: .appStore)],
            appUserId: user,
            requestDate: Date().addingTimeInterval(5),
            verification: .verified
        )
        client.getCustomerHandler = { _, _ in
            .fresh(serverPremium, eTag: "etag-premium", requestId: "req_200_prem", signatureVerified: true)
        }
        let afterServerPremium = try await sdk.getCustomerInfo()
        XCTAssertTrue(afterServerPremium.hasActiveEntitlement("premium"))
        XCTAssertFalse(afterServerPremium.isComputedOffline)
        XCTAssertFalse(sdk.customerInfo.isComputedOffline)

        // Restore offline state, remove pending receipt -> server Free now cleanly supersedes.
        await sdk.setCustomerInfoIfIdentityMatches(queuedPremium, expectedAppUserId: user, isMutation: true)
        queueStore.remove(key: "apple:tx_nc")
        client.getCustomerHandler = { _, _ in
            .fresh(freeSnapshot, eTag: "etag-free-settled", requestId: "req_settled", signatureVerified: true)
        }
        let afterSettled = try await sdk.getCustomerInfo()
        XCTAssertFalse(afterSettled.hasActiveEntitlement("premium"))
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("premium"))
        XCTAssertFalse(sdk.customerInfo.isComputedOffline)
        await sdk.reset()
    }

    @MainActor
    func testConsumableAndRevokedPendingReceiptsDoNotBlockServerFree() async throws {
        let user = "d6_cons_rev_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-cons-rev-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d6_cons_rev", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let manager = try XCTUnwrap(sdk.customerManager)
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore

        let freeSnapshot = AppActorCustomerInfo(entitlements: [:], appUserId: user, requestDate: Date(), verification: .verified)
        let offlinePremium = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true, productID: "com.app.pro", store: .appStore)],
            snapshotDate: Date(),
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )

        // Sub-case 1: pending consumable + 304 Free
        await manager.seedCache(info: freeSnapshot, eTag: "etag-free-c", appUserId: user, verified: true)
        await sdk.setCustomerInfoIfIdentityMatches(offlinePremium, expectedAppUserId: user, isMutation: true)
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_cons", transactionId: "tx_cons", appUserId: user, isConsumable: true))
        client.getCustomerHandler = { _, _ in
            .notModified(eTag: nil, requestId: "req_304_cons")
        }
        let afterConsumable304 = try await sdk.getCustomerInfo()
        XCTAssertFalse(afterConsumable304.hasActiveEntitlement("premium"))
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("premium"))

        // Sub-case 2: pending revoked receipt + 200 Free
        queueStore.remove(key: "apple:tx_cons")
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_rev", transactionId: "tx_rev", appUserId: user, revoked: true))
        await sdk.setCustomerInfoIfIdentityMatches(offlinePremium, expectedAppUserId: user, isMutation: true)
        client.getCustomerHandler = { _, _ in
            .fresh(freeSnapshot, eTag: "etag-free-r", requestId: "req_200_rev", signatureVerified: true)
        }
        let afterRevoked200 = try await sdk.getCustomerInfo()
        XCTAssertFalse(afterRevoked200.hasActiveEntitlement("premium"))
        XCTAssertFalse(sdk.customerInfo.hasActiveEntitlement("premium"))
        await sdk.reset()
    }

    // MARK: - 10. Offline Entitlement & Reconciliation Fixes

    @MainActor
    func testPendingAppleReceiptDoesNotResurrectRevokedStripeOrUnrelatedNonSubscriptions() async throws {
        let user = "d6_fix_scope_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-fix-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d6_scope", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let etagManager = try XCTUnwrap(sdk.paymentETagManager)
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: ["ios:com.app.b": ["ent_b"]],
                oneTimeProductKinds: ["ios:com.app.b": .nonConsumable]
            ),
            for: .offlineProductCatalog,
            eTag: "cat_scope"
        )
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore

        let now = Date()
        let queuedMixed = AppActorCustomerInfo(
            entitlements: [
                "ent_a": AppActorEntitlementInfo(
                    id: "ent_a",
                    isActive: true,
                    productID: "stripe_pro",
                    expirationDate: now.addingTimeInterval(3600),
                    store: .stripe
                ),
                "ent_b": AppActorEntitlementInfo(
                    id: "ent_b",
                    isActive: true,
                    productID: "com.app.b",
                    expirationDate: nil,
                    periodType: .lifetime,
                    store: .appStore
                )
            ],
            nonSubscriptions: [
                "com.app.other": [AppActorNonSubscription(productIdentifier: "com.app.other", store: .appStore, isConsumable: false)],
                "com.app.b": [AppActorNonSubscription(productIdentifier: "com.app.b", store: .appStore, isConsumable: false)]
            ],
            snapshotDate: now,
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        await sdk.setCustomerInfoIfIdentityMatches(queuedMixed, expectedAppUserId: user, isMutation: true)
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_b", transactionId: "tx_b", appUserId: user, productId: "com.app.b"))

        let serverFree = AppActorCustomerInfo(entitlements: [:], appUserId: user, requestDate: now, verification: .verified)
        client.getCustomerHandler = { _, _ in
            .fresh(serverFree, eTag: "etag_scope_free", requestId: "req_scope", signatureVerified: true)
        }

        let resolved = try await sdk.getCustomerInfo()
        XCTAssertFalse(resolved.hasActiveEntitlement("ent_a"), "Revoked Stripe entitlement A must not be resurrected by pending Apple receipt B")
        XCTAssertTrue(resolved.hasActiveEntitlement("ent_b"))
        XCTAssertNil(resolved.nonSubscriptions["com.app.other"])
        XCTAssertNotNil(resolved.nonSubscriptions["com.app.b"])
        await sdk.reset()
    }

    @MainActor
    func testSyncConcurrentMutationReconcilePreservesQueuedAppleEntitlementAndResetsFreshness() async throws {
        let user = "d6_fix_reconcile_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-fix-reconcile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d6_reconcile", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let manager = try XCTUnwrap(sdk.customerManager)
        let etagManager = try XCTUnwrap(sdk.paymentETagManager)
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: ["ios:com.app.pro": ["premium"]],
                oneTimeProductKinds: [:]
            ),
            for: .offlineProductCatalog,
            eTag: "cat_reconcile"
        )
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore
        sdk.storeKitSilentSyncFetcher = MockStoreKitSilentSyncFetcher(
            firstVerifiedTransactionHandler: {
                AppActorSilentSyncTransaction(
                    transactionId: "tx_sync_rec",
                    originalTransactionId: "orig_sync_rec",
                    productId: "com.app.pro",
                    bundleId: "com.test",
                    environment: "sandbox",
                    storefront: "USA",
                    jwsRepresentation: "jws_sync_rec"
                )
            }
        )

        let now = Date()
        let queuedOffline = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "com.app.pro",
                    expirationDate: now.addingTimeInterval(3600),
                    store: .appStore
                )
            ],
            snapshotDate: now,
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        let serverFree = AppActorCustomerInfo(
            entitlements: [:],
            snapshotDate: now.addingTimeInterval(1),
            appUserId: user,
            requestDate: now.addingTimeInterval(1),
            verification: .verified
        )
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_queued_rec", transactionId: "tx_queued_rec", appUserId: user, productId: "com.app.pro"))

        client.postReceiptHandler = { _ in
            await MainActor.run {
                sdk.paymentContext.customerMutationGeneration &+= 1
                sdk.customerInfo = queuedOffline
            }
            return AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(entitlements: [:]),
                requestId: "req_rec_post",
                signatureVerified: true
            )
        }
        client.getCustomerHandler = { _, _ in
            .fresh(serverFree, eTag: "etag_rec_free", requestId: "req_rec_get", signatureVerified: true)
        }

        let returned = try await sdk.syncPurchases()
        XCTAssertTrue(returned.hasActiveEntitlement("premium"))
        XCTAssertTrue(sdk.customerInfo.hasActiveEntitlement("premium"))
        let isFresh = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(isFresh, "Cache freshness must be reset when reconcile preserves queued entitlement")
        await sdk.reset()
    }

    func testResolvePeriodTypeClassifiesNonRenewableNonConsumableAndIntroOffers() {
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .nonRenewable,
                offerType: nil,
                offerPaymentModeRaw: nil
            ),
            .normal
        )
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .nonConsumable,
                offerType: nil,
                offerPaymentModeRaw: nil
            ),
            .lifetime
        )
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .autoRenewable,
                offerType: .introductory,
                offerPaymentModeRaw: "FREE_TRIAL"
            ),
            .trial
        )
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .autoRenewable,
                offerType: .introductory,
                offerPaymentModeRaw: "PAY_AS_YOU_GO"
            ),
            .intro
        )
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .autoRenewable,
                offerType: .introductory,
                offerPaymentModeRaw: "PAY_UP_FRONT"
            ),
            .intro
        )
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .autoRenewable,
                offerType: .introductory,
                offerPaymentModeRaw: nil,
                price: Decimal(string: "0.99")
            ),
            .intro
        )
        XCTAssertEqual(
            AppActorOfflineStoreKitEntitlement.resolvePeriodType(
                productType: .autoRenewable,
                offerType: .introductory,
                offerPaymentModeRaw: nil,
                price: Decimal.zero
            ),
            .trial
        )
    }

    @MainActor
    func testQueuedPurchaseMergeProtectsLifetimeAndExpiringSubscriptions() async throws {
        let user = "d6_fix_lifetime_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-fix-lifetime-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let manager = AppActorCustomerManager(client: client, etagManager: etagManager, entitlementChecker: MockStoreKitEntitlementChecker())
        sdk.configureForTesting(
            config: AppActorPaymentConfiguration(apiKey: "pk_test_d6_lifetime", appUserId: user),
            client: client,
            storage: storage,
            etagManager: etagManager,
            customerManager: manager
        )
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: [
                    "com.app.monthly": ["pro"],
                    "com.app.season": ["pro"]
                ],
                oneTimeProductKinds: [:]
            ),
            for: .offlineProductCatalog,
            eTag: "cat_lifetime"
        )

        let now = Date()
        let existingExpiry = now.addingTimeInterval(86400)
        // Active lifetime must NOT be overwritten by a queued expiring monthly subscription.
        sdk.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.app.lifetime",
                    expirationDate: nil,
                    periodType: .lifetime,
                    store: .appStore
                )
            ],
            appUserId: user,
            verification: .verified
        )
        let monthlyTx = AppActorOfflineStoreKitEntitlement(
            productId: "com.app.monthly",
            expirationDate: existingExpiry,
            periodType: .normal,
            isSubscription: true
        )
        let afterMonthly = await sdk.queuedPurchaseOfflineCustomerInfo(appUserId: user, queuedTransaction: monthlyTx)
        XCTAssertEqual(afterMonthly?.entitlements["pro"]?.productID, "com.app.lifetime")
        XCTAssertEqual(afterMonthly?.entitlements["pro"]?.periodType, .lifetime)
        XCTAssertNil(afterMonthly?.entitlements["pro"]?.expirationDate)

        // Active expiring subscription must NOT be overwritten by a .nonRenewable (expirationDate == nil, periodType == .normal).
        sdk.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.app.monthly",
                    expirationDate: existingExpiry,
                    periodType: .normal,
                    subscriptionStatus: .active,
                    store: .appStore
                )
            ],
            appUserId: user,
            verification: .verified
        )
        let nonRenewableTx = AppActorOfflineStoreKitEntitlement(
            productId: "com.app.season",
            expirationDate: nil,
            periodType: .normal,
            isSubscription: true
        )
        let afterNonRenewable = await sdk.queuedPurchaseOfflineCustomerInfo(appUserId: user, queuedTransaction: nonRenewableTx)
        XCTAssertEqual(afterNonRenewable?.entitlements["pro"]?.productID, "com.app.monthly")
        XCTAssertEqual(afterNonRenewable?.entitlements["pro"]?.expirationDate, existingExpiry)
        await sdk.reset()
    }

    @MainActor
    func testLegacyUnknownConsumableAndUnmappedPendingItemDoNotBlockServerFree() async throws {
        let user = "d6_fix_legacy_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-fix-legacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d6_legacy", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let etagManager = try XCTUnwrap(sdk.paymentETagManager)
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: ["ios:com.app.pro": ["premium"]],
                oneTimeProductKinds: ["ios:com.app.coins": .consumable]
            ),
            for: .offlineProductCatalog,
            eTag: "cat_legacy"
        )
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore

        let now = Date()
        let offlinePremium = AppActorCustomerInfo(
            entitlements: ["premium": AppActorEntitlementInfo(id: "premium", isActive: true, productID: "com.app.pro", store: .appStore)],
            snapshotDate: now,
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        let serverFree = AppActorCustomerInfo(entitlements: [:], appUserId: user, requestDate: now, verification: .verified)
        client.getCustomerHandler = { _, _ in
            .fresh(serverFree, eTag: "etag_legacy_free", requestId: "req_legacy", signatureVerified: true)
        }

        // Legacy nil isConsumable for a known consumable product must not block server Free.
        await sdk.setCustomerInfoIfIdentityMatches(offlinePremium, expectedAppUserId: user, isMutation: true)
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_legacy_coins", transactionId: "tx_legacy_coins", appUserId: user, productId: "com.app.coins", isConsumable: nil))
        let afterCoins = try await sdk.getCustomerInfo()
        XCTAssertFalse(afterCoins.hasActiveEntitlement("premium"))

        // Legacy nil isConsumable for an unmapped product must not block server Free.
        queueStore.remove(key: "apple:tx_legacy_coins")
        await sdk.setCustomerInfoIfIdentityMatches(offlinePremium, expectedAppUserId: user, isMutation: true)
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_legacy_unknown", transactionId: "tx_legacy_unknown", appUserId: user, productId: "com.app.unmapped", isConsumable: nil))
        let afterUnmapped = try await sdk.getCustomerInfo()
        XCTAssertFalse(afterUnmapped.hasActiveEntitlement("premium"))
        await sdk.reset()
    }

    @MainActor
    func testExpiredExtraTransactionsIgnoredAndResetClearsRevocationsAndPurchaseFlag() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d6-fix-exp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: ["com.app.expired": ["pro"]],
                oneTimeProductKinds: [:]
            ),
            for: .offlineProductCatalog,
            eTag: "cat_exp"
        )
        let manager = AppActorCustomerManager(
            client: MockPaymentClient(),
            etagManager: etagManager,
            entitlementChecker: MockStoreKitEntitlementChecker()
        )
        let expiredTx = AppActorOfflineStoreKitEntitlement(
            productId: "com.app.expired",
            expirationDate: Date().addingTimeInterval(-60),
            periodType: .normal,
            isSubscription: true
        )
        let derived = await manager.derivedOfflineEntitlementsFromStoreKit(appUserId: "d6_exp_user", extraTransactions: [expiredTx])
        XCTAssertTrue(derived.isEmpty, "Expired extraTransactions must be excluded")

        let sdk = AppActor.shared
        await sdk.reset()
        sdk.paymentContext.unresolvedVerifiedAppleRevocations["d6_exp_user"] = [
            AppActorSilentSyncTransaction(
                transactionId: "tx_r",
                originalTransactionId: "orig_r",
                productId: "com.app.pro",
                bundleId: "com.test",
                environment: "sandbox",
                storefront: "USA",
                jwsRepresentation: "jws_r"
            )
        ]
        sdk.paymentContext.isPurchaseInProgress = true
        await sdk.reset()
        XCTAssertTrue(sdk.paymentContext.unresolvedVerifiedAppleRevocations.isEmpty)
        XCTAssertFalse(sdk.paymentContext.isPurchaseInProgress)
    }

    // MARK: - 11. Offline Queued Entitlement Polish

    @MainActor
    func testSameEntitlementKeyQueuedUpgradePreservedUntilServerCatchesUp() async throws {
        let user = "d1_7_upgrade_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d1-7-upgrade-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        try sdk.configureInternal(
            AppActorPaymentConfiguration(apiKey: "pk_test_d1_7_upgrade", appUserId: user),
            testClient: client,
            baseStorage: storage,
            directory: dir
        )
        let manager = try XCTUnwrap(sdk.customerManager)
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore

        let now = Date()
        let day1 = now.addingTimeInterval(86400)
        let day365 = now.addingTimeInterval(365 * 86400)

        let staleServerMonthly = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "pro_monthly",
                    expirationDate: day1,
                    periodType: .normal,
                    subscriptionStatus: .active,
                    store: .appStore
                )
            ],
            appUserId: user,
            requestDate: now,
            verification: .verified
        )
        await manager.seedCache(info: staleServerMonthly, eTag: "etag-monthly", appUserId: user, verified: true)

        let queuedYearly = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "pro_yearly",
                    expirationDate: day365,
                    periodType: .normal,
                    subscriptionStatus: .active,
                    store: .appStore
                )
            ],
            snapshotDate: now,
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        await sdk.setCustomerInfoIfIdentityMatches(queuedYearly, expectedAppUserId: user, isMutation: true)
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_yearly", transactionId: "tx_yearly", appUserId: user, productId: "pro_yearly"))

        client.getCustomerHandler = { _, _ in
            .notModified(eTag: nil, requestId: "req_304_monthly")
        }
        let after304 = try await sdk.getCustomerInfo()
        XCTAssertEqual(after304.entitlements["premium"]?.productID, "pro_yearly")
        XCTAssertEqual(after304.entitlements["premium"]?.expirationDate, day365)
        XCTAssertTrue(after304.isComputedOffline)
        let freshAfter304 = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(freshAfter304)

        client.getCustomerHandler = { _, _ in
            .fresh(staleServerMonthly, eTag: "etag-monthly-2", requestId: "req_200_monthly", signatureVerified: true)
        }
        let after200Stale = try await sdk.getCustomerInfo()
        XCTAssertEqual(after200Stale.entitlements["premium"]?.productID, "pro_yearly")
        XCTAssertEqual(after200Stale.entitlements["premium"]?.expirationDate, day365)
        XCTAssertTrue(after200Stale.isComputedOffline)
        let freshAfter200 = await manager.isCustomerCacheFresh(appUserId: user)
        XCTAssertFalse(freshAfter200)

        let serverYearly = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "pro_yearly",
                    expirationDate: day365,
                    periodType: .normal,
                    subscriptionStatus: .active,
                    store: .appStore
                )
            ],
            appUserId: user,
            requestDate: now.addingTimeInterval(2),
            verification: .verified
        )
        client.getCustomerHandler = { _, _ in
            .fresh(serverYearly, eTag: "etag-yearly", requestId: "req_200_yearly", signatureVerified: true)
        }
        let afterServerYearly = try await sdk.getCustomerInfo()
        XCTAssertEqual(afterServerYearly.entitlements["premium"]?.productID, "pro_yearly")
        XCTAssertEqual(afterServerYearly.entitlements["premium"]?.expirationDate, day365)
        XCTAssertFalse(afterServerYearly.isComputedOffline)

        // Queued lifetime beats expiring server grant until server confirms lifetime.
        let queuedLifetime = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "pro_lifetime",
                    expirationDate: nil,
                    periodType: .lifetime,
                    store: .appStore
                )
            ],
            snapshotDate: now.addingTimeInterval(3),
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        await sdk.setCustomerInfoIfIdentityMatches(queuedLifetime, expectedAppUserId: user, isMutation: true)
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_life", transactionId: "tx_life", appUserId: user, productId: "pro_lifetime"))
        client.getCustomerHandler = { _, _ in
            .fresh(staleServerMonthly, eTag: "etag-monthly-3", requestId: "req_200_monthly_3", signatureVerified: true)
        }
        let afterLifetimePending = try await sdk.getCustomerInfo()
        XCTAssertEqual(afterLifetimePending.entitlements["premium"]?.productID, "pro_lifetime")
        XCTAssertEqual(afterLifetimePending.entitlements["premium"]?.periodType, .lifetime)
        XCTAssertTrue(afterLifetimePending.isComputedOffline)

        let serverLifetime = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "pro_lifetime",
                    expirationDate: nil,
                    periodType: .lifetime,
                    store: .appStore
                )
            ],
            appUserId: user,
            requestDate: now.addingTimeInterval(4),
            verification: .verified
        )
        client.getCustomerHandler = { _, _ in
            .fresh(serverLifetime, eTag: "etag-lifetime", requestId: "req_200_life", signatureVerified: true)
        }
        let afterServerLifetime = try await sdk.getCustomerInfo()
        XCTAssertEqual(afterServerLifetime.entitlements["premium"]?.productID, "pro_lifetime")
        XCTAssertEqual(afterServerLifetime.entitlements["premium"]?.periodType, .lifetime)
        XCTAssertFalse(afterServerLifetime.isComputedOffline)
        await sdk.reset()
    }

    @MainActor
    func testRevokedStripeWithPendingAppleReceiptRequiresActiveStoreKitEvidence() async throws {
        let user = "d1_7_stripe_user"
        let sdk = AppActor.shared
        await sdk.reset()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d1-7-stripe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = MockPaymentClient()
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId(user)
        let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
        let checker = MockStoreKitEntitlementChecker()
        let manager = AppActorCustomerManager(client: client, etagManager: etagManager, entitlementChecker: checker)
        sdk.configureForTesting(
            config: AppActorPaymentConfiguration(apiKey: "pk_test_d1_7_stripe", appUserId: user),
            client: client,
            storage: storage,
            etagManager: etagManager,
            customerManager: manager
        )
        await etagManager.storeFresh(
            AppActorOfflineProductCatalog(
                productEntitlements: ["ios:com.app.pro": ["premium"]],
                oneTimeProductKinds: [:]
            ),
            for: .offlineProductCatalog,
            eTag: "cat_d1_7_stripe"
        )
        let queueStore = InMemoryPaymentQueueStore()
        let processor = AppActorPaymentProcessor(store: queueStore, client: client)
        sdk.paymentProcessor = processor
        sdk.paymentQueueStore = queueStore
        queueStore.upsert(Self.makeQueueItem(key: "apple:tx_apple_pro", transactionId: "tx_apple_pro", appUserId: user, productId: "com.app.pro"))

        let now = Date()
        let stripeQueued = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "stripe_pro",
                    expirationDate: now.addingTimeInterval(3600),
                    store: .stripe
                )
            ],
            snapshotDate: now,
            appUserId: user,
            isComputedOffline: true,
            verification: .verifiedOnDevice
        )
        let serverFree = AppActorCustomerInfo(entitlements: [:], appUserId: user, requestDate: now, verification: .verified)
        client.getCustomerHandler = { _, _ in
            .fresh(serverFree, eTag: "etag_free", requestId: "req_free", signatureVerified: true)
        }

        // Empty StoreKit: must NOT synthesize an undated active Apple entitlement.
        await sdk.setCustomerInfoIfIdentityMatches(stripeQueued, expectedAppUserId: user, isMutation: true)
        let withoutSK = try await sdk.getCustomerInfo()
        XCTAssertFalse(withoutSK.hasActiveEntitlement("premium"))
        XCTAssertFalse(withoutSK.isComputedOffline)

        // Active StoreKit transaction: preserves verified Apple entitlement with its real expirationDate.
        let realExpiry = now.addingTimeInterval(30 * 86400)
        checker.activeTransactionsHandler = {
            [
                AppActorOfflineStoreKitEntitlement(
                    productId: "com.app.pro",
                    originalPurchaseDate: now.addingTimeInterval(-60),
                    expirationDate: realExpiry,
                    ownershipType: .purchased,
                    periodType: .normal,
                    isSandbox: true,
                    isSubscription: true
                )
            ]
        }
        await sdk.setCustomerInfoIfIdentityMatches(stripeQueued, expectedAppUserId: user, isMutation: true)
        let withSK = try await sdk.getCustomerInfo()
        let preserved = try XCTUnwrap(withSK.entitlements["premium"])
        XCTAssertTrue(preserved.isActive)
        XCTAssertEqual(preserved.store, .appStore)
        XCTAssertEqual(preserved.productID, "com.app.pro")
        XCTAssertEqual(preserved.expirationDate, realExpiry)
        XCTAssertTrue(withSK.isComputedOffline)
        await sdk.reset()
    }

    @MainActor
    func testOfflineSnapshotPerformsSingleStoreKitScanAcrossLaunchFallbackAndQueuedPurchase() async throws {
        let user = "d1_7_scan_user"
        let sdk = AppActor.shared
        let client = MockPaymentClient()

        func configureFresh(apiKey: String, checker: MockStoreKitEntitlementChecker) async -> (URL, InMemoryPaymentStorage) {
            await sdk.reset()
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("d1-7-scan-\(UUID().uuidString)", isDirectory: true)
            let storage = InMemoryPaymentStorage()
            storage.setAppUserId(user)
            let etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: dir))
            await etagManager.storeFresh(
                AppActorOfflineProductCatalog(
                    productEntitlements: ["ios:com.app.pro": ["premium"]],
                    oneTimeProductKinds: [:]
                ),
                for: .offlineProductCatalog,
                eTag: "cat_scan"
            )
            let manager = AppActorCustomerManager(client: client, etagManager: etagManager, entitlementChecker: checker)
            sdk.configureForTesting(
                config: AppActorPaymentConfiguration(apiKey: apiKey, appUserId: user),
                client: client,
                storage: storage,
                etagManager: etagManager,
                customerManager: manager
            )
            return (dir, storage)
        }

        let activeTx = AppActorOfflineStoreKitEntitlement(
            productId: "com.app.pro",
            originalPurchaseDate: Date().addingTimeInterval(-60),
            expirationDate: Date().addingTimeInterval(86400),
            ownershipType: .purchased,
            periodType: .normal,
            isSandbox: true,
            isSubscription: true
        )

        // 1. Launch seed cache miss with empty StoreKit -> 1 scan.
        let emptyChecker = MockStoreKitEntitlementChecker()
        let (dir1, _) = await configureFresh(apiKey: "pk_test_scan_1", checker: emptyChecker)
        defer { try? FileManager.default.removeItem(at: dir1) }
        await sdk.seedCustomerInfoFromCacheOnLaunch()
        XCTAssertEqual(emptyChecker.capturedExpectedTokens.count, 1)

        // 2. Launch seed cache miss with active StoreKit entitlement -> 1 scan.
        let activeLaunchChecker = MockStoreKitEntitlementChecker()
        activeLaunchChecker.activeTransactionsHandler = { [activeTx] }
        let (dir2, _) = await configureFresh(apiKey: "pk_test_scan_2", checker: activeLaunchChecker)
        defer { try? FileManager.default.removeItem(at: dir2) }
        await sdk.seedCustomerInfoFromCacheOnLaunch()
        XCTAssertEqual(activeLaunchChecker.capturedExpectedTokens.count, 1)
        XCTAssertTrue(sdk.customerInfo.hasActiveEntitlement("premium"))

        // 3. getCustomerInfo() transient failure fallback -> 1 scan.
        let fallbackChecker = MockStoreKitEntitlementChecker()
        fallbackChecker.activeTransactionsHandler = { [activeTx] }
        let (dir3, _) = await configureFresh(apiKey: "pk_test_scan_3", checker: fallbackChecker)
        defer { try? FileManager.default.removeItem(at: dir3) }
        client.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        let fallbackInfo = try await sdk.getCustomerInfo()
        XCTAssertEqual(fallbackChecker.capturedExpectedTokens.count, 1)
        XCTAssertTrue(fallbackInfo.hasActiveEntitlement("premium"))

        // 4. queuedPurchaseOfflineCustomerInfo(...) -> 1 scan.
        let queuedChecker = MockStoreKitEntitlementChecker()
        queuedChecker.activeTransactionsHandler = { [activeTx] }
        let (dir4, _) = await configureFresh(apiKey: "pk_test_scan_4", checker: queuedChecker)
        defer { try? FileManager.default.removeItem(at: dir4) }
        let queuedInfo = await sdk.queuedPurchaseOfflineCustomerInfo(appUserId: user, queuedTransaction: activeTx)
        XCTAssertEqual(queuedChecker.capturedExpectedTokens.count, 1)
        XCTAssertTrue(queuedInfo?.hasActiveEntitlement("premium") == true)
        await sdk.reset()
    }
}
