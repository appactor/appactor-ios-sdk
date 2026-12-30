import XCTest
@testable @_spi(AppActorScreens) import AppActor

final class AppActorScreensSnapshotBridgeTests: XCTestCase {
    override func tearDown() async throws {
        await AppActor.shared.reset()
        AppActor.clearCachedScreensConfigurationSnapshot()
    }

    @MainActor
    func testCachedSnapshotUpdatesOnConfigureCustomerInfoAndClearsOnReset() async throws {
        let storage = InMemorySnapshotStorage()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_snapshot_bridge_001",
            baseURL: URL(string: "https://api.example.com")!,
            headerMode: .bearer,
            appUserId: "user-initial"
        )
        let configured = try AppActor.shared.configureInternal(config, baseStorage: storage)
        XCTAssertTrue(configured)

        // Read synchronously from a background thread (zero @MainActor hop / deadlock).
        let bgSnapshot = await Task.detached {
            AppActor.shared.cachedScreensConfigurationSnapshot()
        }.value

        XCTAssertEqual(bgSnapshot?.apiKey, "pk_test_snapshot_bridge_001")
        XCTAssertEqual(bgSnapshot?.appUserId, "user-initial")
        XCTAssertTrue(bgSnapshot?.activeEntitlementKeys.isEmpty ?? false)

        // Simulate entitlement update via customerInfo mutation.
        let updatedInfo = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "prod.pro",
                    originalPurchaseDate: Date(),
                    expirationDate: Date().addingTimeInterval(3600),
                    periodType: .normal,
                    willRenew: true,
                    store: .appStore
                )
            ],
            appUserId: "user-initial"
        )
        AppActor.shared.customerInfo = updatedInfo

        let refreshed = await Task.detached {
            AppActor.shared.cachedScreensConfigurationSnapshot()
        }.value
        XCTAssertEqual(refreshed?.activeEntitlementKeys, Set(["pro"]))

        // Simulate pending customer attribute write updating the cached snapshot off-MainActor.
        try AppActor.shared.customerAttributesManager.enqueueAttributes(
            appUserId: "user-initial",
            attributes: ["tier": .string("gold")]
        )
        let withAttrs = await Task.detached {
            AppActor.shared.cachedScreensConfigurationSnapshot()
        }.value
        XCTAssertEqual(withAttrs?.pendingCustomerAttributes["tier"], .string("gold"))

        // Reset clears cached snapshot immediately.
        await AppActor.shared.reset()
        let cleared = await Task.detached {
            AppActor.shared.cachedScreensConfigurationSnapshot()
        }.value
        XCTAssertNil(cleared)
    }

    @MainActor
    func testSnapshotRecomputesExpiryAndRejectsIdentityMismatchAndClearsOnLogout() async throws {
        let storage = InMemorySnapshotStorage()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_snapshot_bridge_002",
            baseURL: URL(string: "https://api.example.com")!,
            headerMode: .bearer,
            appUserId: "user-auth"
        )
        _ = try AppActor.shared.configureInternal(config, baseStorage: storage)

        // Short-lived entitlement expires without requiring a manual snapshot write.
        let expiringInfo = AppActorCustomerInfo(
            entitlements: [
                "short": AppActorEntitlementInfo(
                    id: "short",
                    isActive: true,
                    productID: "prod.short",
                    originalPurchaseDate: AppActorClock.calibratedNow(),
                    expirationDate: AppActorClock.calibratedNow().addingTimeInterval(0.15),
                    periodType: .normal,
                    willRenew: false,
                    store: .appStore
                )
            ],
            appUserId: "user-auth"
        )
        AppActor.shared.customerInfo = expiringInfo
        XCTAssertEqual(AppActor.shared.cachedScreensConfigurationSnapshot()?.activeEntitlementKeys, Set(["short"]))

        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(AppActor.shared.cachedScreensConfigurationSnapshot()?.activeEntitlementKeys.isEmpty ?? false)

        // Mismatched customerInfo.appUserId must never publish stale entitlements under the stored identity.
        AppActor.shared.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "stale": AppActorEntitlementInfo(
                    id: "stale",
                    isActive: true,
                    productID: "prod.stale",
                    originalPurchaseDate: AppActorClock.calibratedNow(),
                    expirationDate: AppActorClock.calibratedNow().addingTimeInterval(3600),
                    periodType: .normal,
                    willRenew: true,
                    store: .appStore
                )
            ],
            appUserId: "other-user"
        )
        XCTAssertNil(AppActor.shared.screensConfigurationSnapshot())
        XCTAssertNil(AppActor.shared.cachedScreensConfigurationSnapshot())

        // Re-align customerInfo with current user, then logOut -> new anonymous identity has zero stale entitlements.
        AppActor.shared.customerInfo = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "prod.pro",
                    originalPurchaseDate: AppActorClock.calibratedNow(),
                    expirationDate: AppActorClock.calibratedNow().addingTimeInterval(3600),
                    periodType: .normal,
                    willRenew: true,
                    store: .appStore
                )
            ],
            appUserId: "user-auth"
        )
        XCTAssertEqual(AppActor.shared.cachedScreensConfigurationSnapshot()?.activeEntitlementKeys, Set(["pro"]))

        try await AppActor.shared.logOut()
        let postLogout = AppActor.shared.cachedScreensConfigurationSnapshot()
        XCTAssertNotNil(postLogout)
        XCTAssertNotEqual(postLogout?.appUserId, "user-auth")
        XCTAssertTrue(postLogout?.activeEntitlementKeys.isEmpty ?? false)
    }
}

private final class InMemorySnapshotStorage: AppActorPaymentStorage, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()

    func string(forKey key: String) -> String? {
        lock.withLock { values[key] }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock {
            if let value { values[key] = value } else { values.removeValue(forKey: key) }
        }
    }

    func remove(forKey key: String) {
        _ = lock.withLock { values.removeValue(forKey: key) }
    }

    func allKeys() -> [String] {
        lock.withLock { Array(values.keys) }
    }
}
