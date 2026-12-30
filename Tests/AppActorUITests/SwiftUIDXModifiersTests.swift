import XCTest
import os
@testable import AppActor
@testable import AppActorUI

final class SwiftUIDXModifiersTests: XCTestCase {

    override func tearDown() async throws {
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    @MainActor
    func testPresentScreenIfNeededSkipsWhenEntitlementIsActive() async {
        let sdk = AppActor.shared
        let previousInfo = sdk.customerInfo
        defer { sdk.customerInfo = previousInfo }

        sdk.customerInfo = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
            appUserId: "usr_entitled"
        )

        var errorCalled = false
        let handle = await PresentScreenIfNeededModifier.evaluateAndPrepare(
            placementKey: "paywall",
            requiredEntitlement: "pro",
            onError: { _ in errorCalled = true },
            sdk: sdk,
            ui: AppActorUI.shared
        )

        XCTAssertNil(handle)
        XCTAssertFalse(errorCalled, "Active entitlement must skip preparePlacement completely")
    }

    @MainActor
    func testPresentScreenIfNeededRefreshesCustomerInfoEvenWhenAppUserIdPresent() async {
        let sdk = AppActor.shared
        let client = StubCustomerRefreshClient { appUserId in
            .fresh(
                AppActorCustomerInfo(
                    entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
                    appUserId: appUserId
                ),
                eTag: nil,
                requestId: "req_web_refresh",
                signatureVerified: true
            )
        }
        let storage = StubPaymentStorage(initial: [AppActorPaymentStorageKey.appUserId: "usr_free_web"])
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_ui_dx",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        sdk.configureForTesting(config: config, client: client, storage: storage)
        sdk.customerInfo = AppActorCustomerInfo(appUserId: "usr_free_web")

        var errorCalled = false
        let handle = await PresentScreenIfNeededModifier.evaluateAndPrepare(
            placementKey: "paywall",
            requiredEntitlement: "pro",
            onError: { _ in errorCalled = true },
            sdk: sdk,
            ui: AppActorUI.shared
        )

        XCTAssertEqual(client.getCustomerCallCount, 1)
        XCTAssertNil(handle)
        XCTAssertFalse(errorCalled)
    }

    @MainActor
    func testPresentScreenIfNeededSuppressesErrorWhenCancelledMidFlight() async {
        let sdk = AppActor.shared
        let started = expectation(description: "getCustomer started")
        started.assertForOverFulfill = false
        let client = StubCustomerRefreshClient { appUserId in
            started.fulfill()
            try? await Task.sleep(nanoseconds: 150_000_000)
            return .fresh(
                AppActorCustomerInfo(appUserId: appUserId),
                eTag: nil,
                requestId: "req_cancelled",
                signatureVerified: true
            )
        }
        let storage = StubPaymentStorage(initial: [AppActorPaymentStorageKey.appUserId: "usr_cancel_mid"])
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_ui_dx_cancel",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        sdk.configureForTesting(config: config, client: client, storage: storage)
        sdk.customerInfo = AppActorCustomerInfo(appUserId: "usr_cancel_mid")

        var errorCalled = false
        let task = Task { @MainActor in
            await PresentScreenIfNeededModifier.evaluateAndPrepare(
                placementKey: "paywall",
                requiredEntitlement: "pro",
                onError: { _ in errorCalled = true },
                sdk: sdk,
                ui: AppActorUI.shared
            )
        }
        await fulfillment(of: [started], timeout: 2.0)
        task.cancel()
        let handle = await task.value

        XCTAssertNil(handle)
        XCTAssertFalse(errorCalled)
    }

    func testOnWebPurchaseRedemptionDefaultPredicateAndCustomMatching() {
        let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_"

        // Default predicate matches explicit redemption hosts, paths, and redemption_token keys.
        XCTAssertEqual(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "https://go.example.com/redeem#token=\(token)")!)?.token,
            token
        )
        XCTAssertEqual(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "myapp://redeem#token=\(token)")!)?.token,
            token
        )
        XCTAssertEqual(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "myapp://redeem_web_purchase?token=\(token)")!)?.token,
            token
        )
        XCTAssertEqual(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "https://myapp.com/open?redemption_token=\(token)")!)?.token,
            token
        )
        XCTAssertEqual(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "https://myapp.com/open#redemption_token=\(token)")!)?.token,
            token
        )

        // Default predicate rejects unrelated app deep links carrying ?token= or #token=.
        XCTAssertNil(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "myapp://reset-password?token=secret")!)
        )
        XCTAssertNil(
            AppActorWebPurchaseRedemptionMatcher.parse(URL(string: "https://myapp.com/auth/callback?token=xyz")!)
        )

        // Custom matching overrides default predicate.
        let customMatcher: @Sendable (URL) -> Bool = { $0.path.hasPrefix("/custom-claim") }
        XCTAssertEqual(
            AppActorWebPurchaseRedemptionMatcher.parse(
                URL(string: "https://myapp.com/custom-claim?token=\(token)")!,
                matching: customMatcher
            )?.token,
            token
        )
        XCTAssertNil(
            AppActorWebPurchaseRedemptionMatcher.parse(
                URL(string: "https://myapp.com/other?redemption_token=\(token)")!,
                matching: customMatcher
            )
        )
    }
}

private final class StubPaymentStorage: AppActorPaymentStorage, @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<[String: String]>

    init(initial: [String: String] = [:]) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func string(forKey key: String) -> String? { state.withLock { $0[key] } }
    func set(_ value: String?, forKey key: String) { state.withLock { $0[key] = value } }
    func remove(forKey key: String) { _ = state.withLock { $0.removeValue(forKey: key) } }
    func allKeys() -> [String] { state.withLock { Array($0.keys) } }
}

private final class StubCustomerRefreshClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    private let handler: @Sendable (String) async throws -> AppActorCustomerFetchResult
    private let counter = OSAllocatedUnfairLock(initialState: 0)

    init(handler: @escaping @Sendable (String) async throws -> AppActorCustomerFetchResult) {
        self.handler = handler
    }

    var getCustomerCallCount: Int { counter.withLock { $0 } }

    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        counter.withLock { $0 += 1 }
        return try await handler(appUserId)
    }

    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult { fatalError("unused") }
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult { fatalError("unused") }
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult { fatalError("unused") }
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse { fatalError("unused") }
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult { fatalError("unused") }
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse { fatalError("unused") }
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult { fatalError("unused") }
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult { fatalError("unused") }
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO { fatalError("unused") }
    func createIntegrationSession(appUserId: String, request: IntegrationSessionCreateRequest) async throws -> IntegrationSessionResponseDTO { fatalError("unused") }
    func getIntegrationContext(appUserId: String, installId: String, installProof: String) async throws -> IntegrationContextStateResponseDTO { fatalError("unused") }
    func postIntegrationContext(appUserId: String, request: IntegrationContextWriteRequest, installProof: String) async throws -> IntegrationContextWriteResponseDTO { fatalError("unused") }
    func postLogout(_ request: IntegrationLogoutRequest, installProof: String) async throws -> AppActorMutationResult { fatalError("unused") }
}
