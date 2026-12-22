import XCTest
@testable import AppActor

final class CustomerInfoTests: XCTestCase {

    func testGraceDeadlineControlsBothModels() {
        let now = Date()
        let past = now.addingTimeInterval(-3600)
        let future = now.addingTimeInterval(3600)
        let cases: [(Date, Date?, Bool, Bool)] = [
            (past, future, true, true), (past, past, true, false),
            (future, past, true, true), (past, nil, true, true), (past, nil, false, false)
        ]
        for (expiry, grace, granted, active) in cases {
            let entitlement = AppActorEntitlementInfo(
                id: "pro", isActive: granted, expirationDate: expiry,
                subscriptionStatus: .gracePeriod, gracePeriodExpiresAt: grace
            )
            let subscription = AppActorSubscriptionInfo(
                productIdentifier: "monthly", isActive: granted, expiresDate: expiry,
                status: "grace", gracePeriodExpiresAt: grace
            )
            XCTAssertEqual(entitlement.isActive(at: now), active)
            XCTAssertEqual(subscription.isActive(at: now), active)
        }
    }

    func testServerRenewalAndPromotionalOwnershipSurviveCacheRoundTrip() throws {
        let data = Data("""
        {"entitlements":{
          "lifetime":{"isActive":true,"periodType":"lifetime","willRenew":false},
          "promo":{"isActive":true,"ownershipType":"promotional","willRenew":false},
          "prepaid":{"isActive":true,"basePlanId":"prepaid","will_renew":false},
          "renewing":{"isActive":true,"unsubscribeDetectedAt":"2026-01-01T00:00:00Z","willRenew":true},
          "legacy":{"isActive":true}
        },"nonSubscriptions":{"coins":[{"basePlanId":"pack"}]}}
        """.utf8)
        let dto = try JSONDecoder().decode(AppActorCustomerDTO.self, from: data)
        let info = AppActorCustomerInfo(dto: dto, appUserId: "test", requestDate: nil)
        let encoded = try JSONEncoder().encode(info)
        let cached = try JSONDecoder().decode(AppActorCustomerInfo.self, from: encoded)
        for key in ["lifetime", "promo", "prepaid"] {
            XCTAssertEqual(cached.entitlements[key]?.willRenew, false, key)
        }
        XCTAssertEqual(cached.entitlements["renewing"]?.willRenew, true)
        XCTAssertEqual(cached.entitlements["legacy"]?.willRenew, true)
        XCTAssertEqual(cached.entitlements["promo"]?.ownershipType.rawValue, "promotional")
        let purchase = try XCTUnwrap(cached.nonSubscriptions["coins"]?.first)
        XCTAssertEqual(purchase.basePlanId, "pack")
    }

    // MARK: - Empty CustomerInfo

    func testEmptyCustomerInfo() {
        let info = AppActorCustomerInfo.empty
        XCTAssertTrue(info.entitlements.isEmpty)
        XCTAssertTrue(info.activeEntitlementKeys.isEmpty)
        XCTAssertNil(info.consumableBalances)
        XCTAssertNil(info.tokenBalance)
        XCTAssertNil(info.entitlements["premium"])
    }

    // MARK: - Entitlement Check

    func testEntitlementAccess() {
        let info = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(id: "premium", isActive: true, productID: "com.test.monthly"),
                "pro": AppActorEntitlementInfo(id: "pro", isActive: false)
            ],
            subscriptions: [:],
            nonSubscriptions: [:],
            consumableBalances: nil,
            snapshotDate: Date()
        )

        XCTAssertTrue(info.entitlements["premium"]?.isActive == true)
        XCTAssertFalse(info.entitlements["pro"]?.isActive == true)
        XCTAssertNil(info.entitlements["nonexistent"])
    }

    // MARK: - Entitlement Lookup

    func testEntitlementLookup() {
        let info = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "com.test.monthly",
                    periodType: .monthly,
                    willRenew: true
                )
            ],
            subscriptions: [:],
            nonSubscriptions: [:],
            consumableBalances: nil,
            snapshotDate: Date()
        )

        let ent = info.entitlements["premium"]
        XCTAssertNotNil(ent)
        XCTAssertTrue(ent!.isActive)
        XCTAssertEqual(ent!.productID, "com.test.monthly")
        XCTAssertEqual(ent!.periodType, .monthly)
        XCTAssertTrue(ent!.willRenew)

        XCTAssertNil(info.entitlements["nonexistent"])
    }

    // MARK: - Codable Roundtrip

    func testCodableRoundtrip() throws {
        let original = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "com.test.annual",
                    originalPurchaseDate: Date(timeIntervalSince1970: 1700000000),
                    expirationDate: Date(timeIntervalSince1970: 4_098_297_600),
                    ownershipType: .purchased,
                    periodType: .annual,
                    willRenew: true,
                    subscriptionStatus: .active
                )
            ],
            subscriptions: [:],
            nonSubscriptions: [:],
            consumableBalances: ["com.test.coins": 42],
            tokenBalance: AppActorTokenBalance(renewable: 500, nonRenewable: 200),
            snapshotDate: Date(timeIntervalSince1970: 1700000000)
        )

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AppActorCustomerInfo.self, from: data)

        XCTAssertEqual(decoded.entitlements.count, original.entitlements.count)
        XCTAssertTrue(decoded.entitlements["premium"]?.isActive == true)
        XCTAssertEqual(decoded.consumableBalances?["com.test.coins"], 42)
        XCTAssertEqual(decoded.tokenBalance?.renewable, 500)
        XCTAssertEqual(decoded.tokenBalance?.nonRenewable, 200)
        XCTAssertEqual(decoded.tokenBalance?.total, 700)

        let decodedEnt = decoded.entitlements["premium"]!
        XCTAssertEqual(decodedEnt.productID, "com.test.annual")
        XCTAssertEqual(decodedEnt.ownershipType, .purchased)
        XCTAssertEqual(decodedEnt.periodType, .annual)
        XCTAssertTrue(decodedEnt.willRenew)
        XCTAssertEqual(decodedEnt.subscriptionStatus, .active)
    }

    func testTokenBalanceInitComputesTotalWhenOmitted() {
        let balance = AppActorTokenBalance(renewable: 120, nonRenewable: 30)
        XCTAssertEqual(balance.renewable, 120)
        XCTAssertEqual(balance.nonRenewable, 30)
        XCTAssertEqual(balance.total, 150)
    }

    func testCodableRoundtripSubscriptionStatusNil() throws {
        // Simulate loading an old persisted snapshot without subscriptionStatus
        let jsonString = """
        {
            "id": "premium",
            "isActive": true,
            "ownershipType": "purchased",
            "periodType": "annual",
            "willRenew": false
        }
        """
        let data = jsonString.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppActorEntitlementInfo.self, from: data)
        XCTAssertNil(decoded.subscriptionStatus, "Old JSON without subscriptionStatus should decode as nil")
        XCTAssertFalse(decoded.isInGracePeriod)
        XCTAssertFalse(decoded.isInPaymentRetry)
        XCTAssertFalse(decoded.isRevoked)
    }

    // MARK: - EntitlementInfo Properties

    func testEntitlementInfoDefaults() {
        let info = AppActorEntitlementInfo(id: "test")
        XCTAssertFalse(info.isActive)
        XCTAssertNil(info.productID)
        XCTAssertNil(info.originalPurchaseDate)
        XCTAssertNil(info.expirationDate)
        XCTAssertEqual(info.ownershipType, .purchased)
        XCTAssertEqual(info.periodType, .unknown)
        XCTAssertFalse(info.willRenew)
        XCTAssertNil(info.subscriptionStatus)
        XCTAssertFalse(info.isInGracePeriod)
        XCTAssertFalse(info.isInPaymentRetry)
        XCTAssertFalse(info.isRevoked)
    }

    func testEntitlementInfoGracePeriod() {
        let info = AppActorEntitlementInfo(
            id: "premium",
            isActive: true,
            productID: "com.test.monthly",
            subscriptionStatus: .gracePeriod
        )
        XCTAssertTrue(info.isActive)
        XCTAssertTrue(info.isInGracePeriod)
    }

    func testEntitlementInfoRevoked() {
        let info = AppActorEntitlementInfo(
            id: "premium",
            isActive: false,
            productID: "com.test.monthly",
            subscriptionStatus: .revoked
        )
        XCTAssertFalse(info.isActive)
        XCTAssertTrue(info.isRevoked)
    }

    func testEntitlementInfoBillingRetry() {
        let info = AppActorEntitlementInfo(
            id: "premium",
            isActive: false,
            productID: "com.test.monthly",
            subscriptionStatus: .billingRetry
        )
        XCTAssertFalse(info.isActive)
        XCTAssertTrue(info.isInPaymentRetry)
        XCTAssertEqual(info.subscriptionStatus, .billingRetry)
    }

    func testEntitlementInfoFamilyShared() {
        let info = AppActorEntitlementInfo(
            id: "premium",
            isActive: true,
            productID: "com.test.annual",
            ownershipType: .familyShared
        )
        XCTAssertEqual(info.ownershipType, .familyShared)
    }

    // MARK: - activeEntitlementKeys

    func testActiveEntitlementKeys() {
        let info = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(id: "premium", isActive: true, productID: "com.test.monthly"),
                "pro": AppActorEntitlementInfo(id: "pro", isActive: false),
                "lifetime": AppActorEntitlementInfo(id: "lifetime", isActive: true, productID: "com.test.lifetime")
            ],
            subscriptions: [:],
            nonSubscriptions: [:],
            snapshotDate: Date()
        )

        XCTAssertEqual(info.activeEntitlementKeys.count, 2)
        XCTAssertTrue(info.activeEntitlementKeys.contains("premium"))
        XCTAssertTrue(info.activeEntitlementKeys.contains("lifetime"))
        XCTAssertFalse(info.activeEntitlementKeys.contains("pro"))
    }

    // MARK: - hasActiveEntitlement

    func testHasActiveEntitlement() {
        let info = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(id: "premium", isActive: true),
                "pro": AppActorEntitlementInfo(id: "pro", isActive: false)
            ],
            snapshotDate: Date()
        )

        XCTAssertTrue(info.hasActiveEntitlement("premium"))
        XCTAssertFalse(info.hasActiveEntitlement("pro"))
        XCTAssertFalse(info.hasActiveEntitlement("nonexistent"))
    }

    // MARK: - Payment-mode status mapping (ios-2)

    func testServerStatusMapsOntoEntitlementHelpers() {
        let grace = AppActorEntitlementInfo(
            id: "premium",
            dto: AppActorEntitlementDTO(isActive: true, productId: "com.app.monthly", status: "grace")
        )
        XCTAssertEqual(grace.subscriptionStatus, .gracePeriod)
        XCTAssertTrue(grace.isInGracePeriod)
        XCTAssertFalse(grace.isInPaymentRetry)
        XCTAssertFalse(grace.isRevoked)

        let billingRetry = AppActorEntitlementInfo(
            id: "premium",
            dto: AppActorEntitlementDTO(isActive: false, productId: "com.app.monthly", status: "billing_retry")
        )
        XCTAssertEqual(billingRetry.subscriptionStatus, .billingRetry)
        XCTAssertTrue(billingRetry.isInPaymentRetry)
        XCTAssertFalse(billingRetry.isInGracePeriod)

        let revoked = AppActorEntitlementInfo(
            id: "premium",
            dto: AppActorEntitlementDTO(isActive: false, productId: "com.app.monthly", status: "revoked")
        )
        XCTAssertEqual(revoked.subscriptionStatus, .revoked)
        XCTAssertTrue(revoked.isRevoked)

        let active = AppActorEntitlementInfo(
            id: "premium",
            dto: AppActorEntitlementDTO(isActive: true, productId: "com.app.monthly", status: "active")
        )
        XCTAssertEqual(active.subscriptionStatus, .active)
        XCTAssertFalse(active.isInGracePeriod)
        XCTAssertFalse(active.isInPaymentRetry)
        XCTAssertFalse(active.isRevoked)

        // No server status → nil enum, helpers stay false (unchanged behavior).
        let none = AppActorEntitlementInfo(
            id: "premium",
            dto: AppActorEntitlementDTO(isActive: true, productId: "com.app.monthly", status: nil)
        )
        XCTAssertNil(none.subscriptionStatus)
        XCTAssertFalse(none.isInGracePeriod)

        // Unrecognized non-empty status → .unknown defensive fallback.
        let weird = AppActorEntitlementInfo(
            id: "premium",
            dto: AppActorEntitlementDTO(isActive: true, productId: "com.app.monthly", status: "something_new")
        )
        XCTAssertEqual(weird.subscriptionStatus, .unknown)
    }

    // MARK: - Strict collection decode (ios-16)

    func testEntitlementsShapeDriftThrowsInsteadOfSilentlyDropping() {
        // A value-type drift (isActive sent as a string) must fail loudly so
        // callers keep cached entitlements rather than treating the user as
        // having none.
        let json = """
        {
            "entitlements": { "premium": { "isActive": "yes", "productId": "com.app.monthly" } },
            "subscriptions": {},
            "nonSubscriptions": {}
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try JSONDecoder().decode(AppActorCustomerDTO.self, from: json)) { error in
            XCTAssertTrue(error is DecodingError, "Shape drift should surface as a DecodingError")
        }
    }

    func testEntitlementsShapeDriftThrowsThroughResponseEnvelope() {
        // Real production path: PaymentClient decodes the envelope, not the bare
        // customer DTO. The envelope wraps the customer decode in `try?`, so on
        // drift it falls through to a thrown `keyNotFound` — still a DecodingError,
        // so PaymentClient.getCustomer fails loudly and the caller keeps cache.
        let json = """
        {
            "requestDate": "2026-02-14T22:42:17.027Z",
            "customer": {
                "entitlements": { "premium": { "isActive": "yes" } },
                "subscriptions": {},
                "nonSubscriptions": {}
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try JSONDecoder().decode(AppActorCustomerResponseDTO.self, from: json)) { error in
            XCTAssertTrue(error is DecodingError, "Shape drift must propagate as a DecodingError through the envelope")
        }
    }

    func testWellFormedEmptyCollectionsStillDecode() throws {
        let json = """
        { "entitlements": {}, "subscriptions": {}, "nonSubscriptions": {} }
        """.data(using: .utf8)!

        let dto = try JSONDecoder().decode(AppActorCustomerDTO.self, from: json)
        XCTAssertEqual(dto.entitlements?.count, 0)
        XCTAssertEqual(dto.subscriptions?.count, 0)
        XCTAssertEqual(dto.nonSubscriptions?.count, 0)
    }

    func testMissingCollectionsDecodeAsNil() throws {
        let json = "{}".data(using: .utf8)!
        let dto = try JSONDecoder().decode(AppActorCustomerDTO.self, from: json)
        XCTAssertNil(dto.entitlements)
        XCTAssertNil(dto.subscriptions)
        XCTAssertNil(dto.nonSubscriptions)
    }

    // MARK: - I-E10b: The server's family_shared

    func testFamilySharedOwnershipFromTheServerMapsToFamilyShared() throws {
        let json = #"{"id":"premium","isActive":true,"ownershipType":"family_shared"}"#
        let dto = try JSONDecoder().decode(AppActorEntitlementDTO.self, from: Data(json.utf8))

        XCTAssertEqual(AppActorEntitlementInfo(id: "premium", dto: dto).ownershipType, .familyShared)
        XCTAssertEqual(try JSONDecoder().decode(AppActorOwnershipType.self, from: Data(#""family_shared""#.utf8)), .familyShared)
        XCTAssertEqual(try JSONDecoder().decode(AppActorOwnershipType.self, from: Data(#""familyShared""#.utf8)), .familyShared)
    }

    // MARK: - Dalga 4: Time Boundaries & Scoped Apple Revocations

    func testHasCrossedTimeBoundaryDetectsExpirationAndGraceForEntitlementsAndSubscriptions() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        let expiring = AppActorCustomerInfo(entitlements: [
            "pro": AppActorEntitlementInfo(
                id: "pro",
                isActive: true,
                expirationDate: base.addingTimeInterval(30)
            )
        ])
        XCTAssertFalse(expiring.hasCrossedTimeBoundary(between: base, and: base.addingTimeInterval(15)))
        XCTAssertTrue(expiring.hasCrossedTimeBoundary(between: base, and: base.addingTimeInterval(45)))

        let graceSub = AppActorCustomerInfo(subscriptions: [
            "ios:pro": AppActorSubscriptionInfo(
                subscriptionKey: "ios:pro",
                productIdentifier: "pro",
                isActive: true,
                expiresDate: base.addingTimeInterval(-10),
                store: .appStore,
                status: "grace_period",
                gracePeriodExpiresAt: base.addingTimeInterval(30)
            )
        ])
        XCTAssertFalse(graceSub.hasCrossedTimeBoundary(between: base, and: base.addingTimeInterval(20)))
        XCTAssertTrue(graceSub.hasCrossedTimeBoundary(between: base, and: base.addingTimeInterval(40)))
    }

    func testApplyingVerifiedAppleRevocationsIsStrictlyScoped() {
        let future = Date().addingTimeInterval(86_400)
        let info = AppActorCustomerInfo(
            entitlements: [
                "apple_pro": AppActorEntitlementInfo(id: "apple_pro", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .appStore),
                "stripe_pro": AppActorEntitlementInfo(id: "stripe_pro", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .stripe),
                "promo_pro": AppActorEntitlementInfo(id: "promo_pro", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .promotional),
                "play_pro": AppActorEntitlementInfo(id: "play_pro", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .playStore),
                "shared_apple": AppActorEntitlementInfo(id: "shared_apple", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .appStore)
            ],
            subscriptions: [
                "ios:ios.pro.monthly": AppActorSubscriptionInfo(
                    subscriptionKey: "ios:ios.pro.monthly",
                    productIdentifier: "ios.pro.monthly",
                    isActive: true,
                    expiresDate: future,
                    store: .appStore,
                    status: "active"
                )
            ],
            appUserId: "u_rev",
            verification: .verified
        )

        let revoked = info.applyingVerifiedAppleRevocations(
            revokedProductIds: ["ios.pro.monthly"],
            activeAppleProductIds: ["ios.pro.annual"],
            productEntitlements: ["ios:ios.pro.annual": ["shared_apple"]]
        )
        XCTAssertNotNil(revoked)
        XCTAssertTrue(revoked?.isComputedOffline == true)
        XCTAssertEqual(revoked?.verification, .verifiedOnDevice)
        XCTAssertFalse(revoked?.entitlements["apple_pro"]?.isActive == true)
        XCTAssertEqual(revoked?.entitlements["apple_pro"]?.subscriptionStatus, .revoked)
        XCTAssertFalse(revoked?.subscriptions["ios:ios.pro.monthly"]?.isActive == true)
        XCTAssertEqual(revoked?.subscriptions["ios:ios.pro.monthly"]?.status, "revoked")
        // Non-Apple and alternate-Apple-backed entitlements stay active
        XCTAssertTrue(revoked?.entitlements["stripe_pro"]?.isActive == true)
        XCTAssertTrue(revoked?.entitlements["promo_pro"]?.isActive == true)
        XCTAssertTrue(revoked?.entitlements["play_pro"]?.isActive == true)
        XCTAssertTrue(revoked?.entitlements["shared_apple"]?.isActive == true)

        // Duplicate non-Apple store keeps Apple-labeled entitlement active
        let withDuplicate = AppActorCustomerInfo(
            entitlements: [
                "apple_pro": AppActorEntitlementInfo(id: "apple_pro", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .appStore)
            ],
            subscriptions: [
                "ios:ios.pro.monthly": AppActorSubscriptionInfo(
                    subscriptionKey: "ios:ios.pro.monthly",
                    productIdentifier: "ios.pro.monthly",
                    isActive: true,
                    expiresDate: future,
                    store: .appStore,
                    status: "active"
                )
            ],
            appUserId: "u_dup",
            duplicateSubscriptionStores: ["app_store", "stripe"]
        )
        let dupRevoked = withDuplicate.applyingVerifiedAppleRevocations(revokedProductIds: ["ios.pro.monthly"])
        XCTAssertTrue(dupRevoked?.entitlements["apple_pro"]?.isActive == true)
        XCTAssertFalse(dupRevoked?.subscriptions["ios:ios.pro.monthly"]?.isActive == true)
    }

    func testHistoricalRefundAndUnrelatedStripeSubscriptionDoNotOverRevoke() {
        let future = Date().addingTimeInterval(86_400)
        let oldRefund = AppActorSilentSyncTransaction(
            transactionId: "tx_old_refund",
            originalTransactionId: "orig_old_chain",
            productId: "ios.pro.monthly",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_old"
        )
        let activeChainInfo = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(
                    id: "premium",
                    isActive: true,
                    productID: "ios.pro.monthly",
                    expirationDate: future,
                    store: .appStore
                )
            ],
            subscriptions: [
                "ios:ios.pro.monthly": AppActorSubscriptionInfo(
                    subscriptionKey: "ios:ios.pro.monthly",
                    productIdentifier: "ios.pro.monthly",
                    isActive: true,
                    expiresDate: future,
                    store: .appStore,
                    status: "active",
                    originalTransactionId: "orig_new_chain",
                    latestTransactionId: "tx_new_active"
                )
            ],
            appUserId: "u_hist"
        )

        // Active SKU in StoreKit keeps entitlement & subscription active despite historical refund.
        XCTAssertNil(activeChainInfo.applyingVerifiedAppleRevocations(
            revokedTransactions: [oldRefund],
            activeAppleProductIds: ["ios.pro.monthly"],
            productEntitlements: ["ios:ios.pro.monthly": ["premium"]]
        ))
        // Different transaction chain also prevents revoking the newer subscription/entitlement.
        XCTAssertNil(activeChainInfo.applyingVerifiedAppleRevocations(
            revokedTransactions: [oldRefund],
            activeAppleProductIds: [],
            productEntitlements: ["ios:ios.pro.monthly": ["premium"]]
        ))

        // Unrelated active Stripe subscription ("storage") must not protect Apple-only "premium".
        let mixedStores = AppActorCustomerInfo(
            entitlements: [
                "premium": AppActorEntitlementInfo(id: "premium", isActive: true, productID: "ios.pro.monthly", expirationDate: future, store: .appStore),
                "storage": AppActorEntitlementInfo(id: "storage", isActive: true, productID: "stripe_storage", expirationDate: future, store: .stripe)
            ],
            subscriptions: [
                "ios:ios.pro.monthly": AppActorSubscriptionInfo(
                    subscriptionKey: "ios:ios.pro.monthly",
                    productIdentifier: "ios.pro.monthly",
                    isActive: true,
                    expiresDate: future,
                    store: .appStore,
                    status: "active",
                    originalTransactionId: "orig_rev",
                    latestTransactionId: "tx_rev"
                ),
                "stripe:sub_storage": AppActorSubscriptionInfo(
                    subscriptionKey: "stripe:sub_storage",
                    productIdentifier: "stripe_storage",
                    isActive: true,
                    expiresDate: future,
                    store: .stripe,
                    status: "active"
                )
            ],
            appUserId: "u_mixed",
            duplicateSubscriptionStores: ["app_store", "stripe"]
        )
        let matchingRefund = AppActorSilentSyncTransaction(
            transactionId: "tx_rev",
            originalTransactionId: "orig_rev",
            productId: "ios.pro.monthly",
            bundleId: "com.test",
            environment: "sandbox",
            storefront: "USA",
            jwsRepresentation: "jws_rev"
        )
        let adjusted = mixedStores.applyingVerifiedAppleRevocations(
            revokedTransactions: [matchingRefund],
            activeAppleProductIds: [],
            productEntitlements: [
                "ios:ios.pro.monthly": ["premium"],
                "stripe_storage": ["storage"]
            ]
        )
        XCTAssertFalse(adjusted?.entitlements["premium"]?.isActive == true)
        XCTAssertFalse(adjusted?.subscriptions["ios:ios.pro.monthly"]?.isActive == true)
        XCTAssertTrue(adjusted?.entitlements["storage"]?.isActive == true)
        XCTAssertTrue(adjusted?.subscriptions["stripe:sub_storage"]?.isActive == true)
    }
}
