import XCTest
@testable import AppActor

final class PaymentStorageTests: XCTestCase {
    @MainActor
    func testPreparingStorageCannotClaimAnUpgradeBeforeConfiguration() async throws {
        storage.setAppUserId("appactor-anon-original")
        let before = defaults.dictionaryRepresentation()
        let preview = AppActorProjectStorage(base: storage, apiKey: "pk_cancelled")
        XCTAssertNil(preview.projectDirectory(root: nil))
        XCTAssertTrue(NSDictionary(dictionary: before).isEqual(to: defaults.dictionaryRepresentation()))
        let config = AppActorPaymentConfiguration(apiKey: "pk_active")
        let sdk = AppActor.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(try sdk.configureInternal(config, testClient: MockPaymentClient(), baseStorage: storage, directory: root))
        XCTAssertEqual(sdk.paymentStorage?.currentAppUserId, "appactor-anon-original")
        await sdk.reset()
    }

    @MainActor
    func testFirstProjectClaimsLegacyIdentityAndReceiptAndSwitchIsReversible() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = storage.generateAnonymousAppUserId()
        let originalToken = storage.ensureAppAccountToken()
        let installDate = storage.asaInstallDate
        storage.setAsaAttributionCompleted(true)
        let oldQueue = AppActorAtomicJSONQueueStore(directory: root)
        oldQueue.upsert(.fixture(key: "apple:original", appUserId: legacy))
        oldQueue.markPosted(key: "apple:paid")

        let sdk = AppActor.shared
        func open(_ key: String) throws -> any AppActorPaymentStorage {
            // Stop before bootstrap, like a process exit. An explicit reset wipes that project.
            sdk.paymentLifecycle = .idle
            let config = AppActorPaymentConfiguration(apiKey: key, baseURL: URL(string: "https://example.com")!)
            XCTAssertTrue(try sdk.configureInternal(config, testClient: MockPaymentClient(), baseStorage: storage, directory: root))
            return try XCTUnwrap(sdk.paymentStorage)
        }
        let a = try open("pk_A")
        XCTAssertEqual(a.currentAppUserId, legacy)
        XCTAssertEqual(a.appAccountToken, originalToken)
        XCTAssertEqual(a.asaInstallDate, installDate)
        XCTAssertTrue(a.asaAttributionCompleted)
        XCTAssertEqual(sdk.paymentQueueStore?.snapshot().first?.appUserId, legacy)
        a.setFoldedAnonymousAppUser((legacy, "alice-A"))
        a.bindLoginToken(from: legacy, to: "alice-A")
        a.setAppUserId("alice-A")
        let keys = [AppActorPaymentStorageKey.pendingPurchaseContexts, AppActorPaymentStorageKey.reportedExperimentExposures,
                    "sk2_sub_status_sync_alice", AppActorPaymentStorageKey.lastRequestId]
        for key in keys { a.set("from-A", forKey: key) }
        let resources: [AppActorCacheResource] = [.offerings, .offlineProductCatalog, .customer(appUserId: "alice-A"),
            .remoteConfigs(appUserId: nil), .experiments(appUserId: "alice-A")]
        for resource in resources {
            await sdk.paymentETagManager?.storeFresh("A", for: resource, eTag: "tag-A", verified: true)
        }
        let b = try open("pk_B")
        XCTAssertTrue(b.isCurrentAppUserIdAnonymous)
        XCTAssertNotEqual(b.appAccountToken, a.appAccountToken)
        XCTAssertNil(b.foldedAnonymousAppUser)
        XCTAssertFalse(b.asaAttributionCompleted)
        for key in keys { XCTAssertNil(b.string(forKey: key)) }
        XCTAssertEqual(sdk.paymentQueueStore?.pendingCount(), 0)
        let watcher = try XCTUnwrap(sdk.transactionWatcher)
        for source in [AppActorPaymentQueueItem.Source.sweep, .transactionUpdates] {
            let observeA = await watcher.shouldObserve(transactionId: "original", source: source)
            let observeB = await watcher.shouldObserve(transactionId: "unrelated", source: source)
            XCTAssertFalse(observeA)
            XCTAssertTrue(observeB)
        }
        let explicit = await watcher.shouldObserve(transactionId: "original", source: .restore)
        XCTAssertTrue(explicit)
        XCTAssertEqual(sdk.paymentQueueStore?.isPosted(key: "apple:paid"), false)
        for resource in resources {
            let tag = await sdk.paymentETagManager?.eTag(for: resource)
            XCTAssertNil(tag)
        }
        await sdk.reset()
        let restored = try open("pk_A")
        XCTAssertEqual(restored.currentAppUserId, "alice-A")
        XCTAssertEqual(restored.previousTokens(for: restored.appAccountToken), [originalToken])
        XCTAssertEqual(restored.foldedAnonymousAppUser?.anonymousId, legacy)
        XCTAssertEqual(restored.asaInstallDate, installDate)
        XCTAssertTrue(restored.asaAttributionCompleted)
        XCTAssertEqual(sdk.paymentQueueStore?.snapshot().first?.appUserId, legacy)
        XCTAssertEqual(sdk.paymentQueueStore?.isPosted(key: "apple:paid"), true)
        for resource in resources {
            let tag = await sdk.paymentETagManager?.eTag(for: resource)
            XCTAssertEqual(tag, "tag-A")
        }
        await sdk.reset()
    }


    private var defaults: UserDefaults!
    private var storage: AppActorUserDefaultsPaymentStorage!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "com.appactor.payment.tests")!
        defaults.removePersistentDomain(forName: "com.appactor.payment.tests")
        storage = AppActorUserDefaultsPaymentStorage(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "com.appactor.payment.tests")
        super.tearDown()
    }

    func testColdLaunchUsesOnlyItsProjectQueueAndDeliveryFingerprints() async throws {
        let client = MockPaymentClient()
        let orphan = AppActorCustomerAttributesManager(storage: storage)
        try orphan.enqueueAttributes(appUserId: "ownerless", attributes: ["tier": "legacy"])
        let first = AppActorProjectStorage.open(base: storage, apiKey: "pk_first")
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
        let a = AppActorCustomerAttributesManager(storage: first)
        try a.enqueueAttributes(appUserId: "same", attributes: ["tier": "private"])
        first.setAutomaticProfileContextFingerprint("profile-a", appUserId: "same")

        func reopen(_ key: String) -> AppActorProjectStorage {
            AppActorProjectStorage.open(base: AppActorUserDefaultsPaymentStorage(defaults: defaults), apiKey: key)
        }
        let second = reopen("pk_second")
        let b = AppActorCustomerAttributesManager(storage: second, client: client)
        XCTAssertTrue(b.pendingUserIds().isEmpty)
        XCTAssertNil(second.automaticProfileContextFingerprint(appUserId: "same"))
        try await b.flush(appUserId: "same")
        XCTAssertTrue(client.patchAttributesCalls.isEmpty)
        b.resetToDefaultStorage(clearQueue: true)
        let again = reopen("pk_first")
        let relaunched = AppActorCustomerAttributesManager(storage: again, client: client)
        XCTAssertEqual(relaunched.pendingUserIds(), ["same"])
        XCTAssertEqual(again.automaticProfileContextFingerprint(appUserId: "same"), "profile-a")
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.contains("pk_first") })
        try await relaunched.flush(appUserId: "same")
        XCTAssertEqual(client.patchAttributesCalls.first?.request.attributes["tier"], .string("private"))
    }

    func testPreconfigureWritesAreStagedOnlyForThisLaunch() throws {
        storage.setAppUserId("same")
        let manager = AppActorCustomerAttributesManager()
        try manager.enqueueAttributes(appUserId: "same", attributes: ["new": "staged"])
        let first = AppActorProjectStorage.open(base: storage, apiKey: "pk_first")
        let queued = AppActorCustomerAttributesManager(storage: first)
        try queued.enqueueAttributes(appUserId: "same", attributes: ["old": "offline"])
        manager.updateDependencies(storage: first, client: MockPaymentClient())
        XCTAssertEqual(manager.pendingBucket(appUserId: "same")?.attributes, ["old": "offline", "new": "staged"])
        let second = AppActorProjectStorage.open(base: storage, apiKey: "pk_second")
        manager.updateDependencies(storage: second, client: MockPaymentClient())
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
    }

    @MainActor
    func testFirstConfigureTransfersOnlyNewlyMintedAnonymousWritesToExplicitUser() async throws {
        let isAvailable = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = isAvailable }
        AppActorProtectedData.isAvailable = { true }

        let sdk = AppActor.shared
        let manager = AppActorCustomerAttributesManager(stagingStorage: storage)
        let original = sdk.customerAttributesManager
        defer { sdk.paymentContext.customerAttributesManager = original }
        sdk.paymentContext.customerAttributesManager = manager
        let client = MockPaymentClient()
        try await sdk.setAttribute("plan", value: "pro")
        try await sdk.setEmail("alice@example.com")
        let anonymous = try XCTUnwrap(storage.currentAppUserId)
        XCTAssertTrue(storage.isCurrentAppUserIdAnonymous)
        XCTAssertEqual(manager.pendingUserIds(), [anonymous])
        let config = AppActorPaymentConfiguration(apiKey: "pk_first", appUserId: "alice")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(try sdk.configureInternal(config, testClient: client, baseStorage: storage, directory: root))
        XCTAssertEqual(manager.pendingUserIds(), ["alice"])
        try await manager.flush(appUserId: "alice")
        XCTAssertEqual(client.patchAttributesCalls.first?.appUserId, "alice")
        XCTAssertEqual(client.patchAttributesCalls.first?.request.attributes["plan"], .string("pro"))
        XCTAssertEqual(client.patchAttributesCalls.first?.request.attributes[AppActorAttributeKey.email], .string("alice@example.com"))
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
        await sdk.reset()
    }

    func testPreviouslyStoredAnonymousIdentityCannotTransferStagedWrites() throws {
        let anonymous = storage.generateAnonymousAppUserId()
        let manager = AppActorCustomerAttributesManager(stagingStorage: storage)
        try manager.enqueueAttributes(appUserId: manager.ensureAppUserId(), attributes: ["tier": "private"])
        let project = AppActorProjectStorage.open(base: storage, apiKey: "pk_first")
        project.resolveAppUserId(explicit: "alice")
        manager.updateDependencies(storage: project, client: MockPaymentClient(), previousAppUserId: anonymous)
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
    }

    func testStagedWritesCannotFollowAStoredIdentityToAnotherAccount() async throws {
        let manager = AppActorCustomerAttributesManager()
        let client = MockPaymentClient()
        try manager.enqueueAttributes(appUserId: "alice", attributes: ["tier": "private"])
        storage.setAppUserId("bob")
        let second = AppActorProjectStorage.open(base: storage, apiKey: "pk_second")
        manager.updateDependencies(storage: second, client: client)
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
        for id in ["alice", "bob"] { try await manager.flush(appUserId: id) }
        XCTAssertTrue(client.patchAttributesCalls.isEmpty)
    }

    func testStagedAndOfflineQueuesMergeWithinCapsEvictingOldest() throws {
        storage.setAppUserId("same")
        let project = AppActorProjectStorage.open(base: storage, apiKey: "pk_full")
        let queued = AppActorCustomerAttributesManager(storage: project)
        let full = Dictionary(uniqueKeysWithValues: (0..<100).map { ("field_\($0)", AppActorAttributeValue.bool(false)) })
        try queued.enqueueAttributes(appUserId: "same", attributes: full)
        let manager = AppActorCustomerAttributesManager()
        try manager.enqueueAttributes(appUserId: "same", attributes: ["newest": .string("value")], unsetKeys: ["removed_key"])
        manager.updateDependencies(storage: project, client: MockPaymentClient())
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "same"))
        XCTAssertEqual(bucket.attributes.count + bucket.unsetAttributeKeys.count, 100)
        XCTAssertEqual(bucket.attributes["newest"], .string("value"))
        XCTAssertEqual(bucket.unsetAttributeKeys, ["removed_key"])
        try manager.enqueueAttributes(appUserId: "same", attributes: ["newest": .string("updated")])
        XCTAssertEqual(manager.pendingBucket(appUserId: "same")?.attributes["newest"], .string("updated"))
    }

    func testOpenScrubsLegacyDeviceFingerprintsAndQueuesAcrossAllProjectScopes() throws {
        let scopeA = AppActorCacheResource.apiKeyHash("pk_scope_a")
        let scopeB = AppActorCacheResource.apiKeyHash("pk_scope_b")
        let queueKeyA = "appactor_\(scopeA)_\(AppActorPaymentStorageKey.customerAttributesQueue)"
        let queueKeyB = "appactor_\(scopeB)_\(AppActorPaymentStorageKey.customerAttributesQueue)"
        let legacyDeviceUnscoped = AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix + "user_1"
        let legacyDeviceScopedA = "appactor_\(scopeA)_\(AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix)user_1"
        let legacyDeviceScopedB = "appactor_\(scopeB)_\(AppActorPaymentStorageKey.legacyDeviceIdentifiersFingerprintPrefix)user_2"
        let profileFpA = "appactor_\(scopeA)_\(AppActorPaymentStorageKey.automaticProfileContextFingerprintPrefix)user_1"

        storage.set("{\"buckets\":{\"legacy\":{\"attributes\":{\"$idfa\":\"11111111-2222-3333-4444-555555555555\"}}}}",
                    forKey: AppActorPaymentStorageKey.customerAttributesQueue)
        storage.set("fp_unscoped", forKey: legacyDeviceUnscoped)
        storage.set("fp_a", forKey: legacyDeviceScopedA)
        storage.set("fp_b", forKey: legacyDeviceScopedB)
        storage.set("keep_profile_fp", forKey: profileFpA)
        storage.set("true", forKey: AppActorPaymentStorageKey.asaAttributionCompleted)
        storage.set("2026-12-01T00:00:00Z", forKey: AppActorPaymentStorageKey.asaInstallDate)

        // Scope A has mixed normal + legacy data; Scope B has ONLY legacy integration/attribution data.
        storage.set("""
        {
          "buckets": {
            "user_1": {
              "attributes": { "plan": "pro", "$idfa": "11111111-2222-3333-4444-555555555555", "$attConsentStatus": "authorized", "$apnsToken": "deadbeef" },
              "unsetAttributeKeys": ["old_key", "$idfa", "$tcString"],
              "integrationIdentifiers": { "gclid": "g_123" },
              "unsetIntegrationIdentifierKeys": ["idfa"],
              "attribution": { "provider": "deep_link", "campaign": "spring" },
              "updatedAt": 1700000000
            }
          },
          "idfaKeys": { "user_1": ["$idfa", "idfa"] },
          "deliveredAttributionUserIds": ["user_1"]
        }
        """, forKey: queueKeyA)
        storage.set("""
        {
          "buckets": {
            "user_2": {
              "attributes": { "$adUserData": false, "$fcmToken": "tok" },
              "unsetAttributeKeys": ["$apnsToken"],
              "integrationIdentifiers": { "appsflyer_id": "af_1" },
              "attribution": { "provider": "custom", "network": "meta" },
              "updatedAt": 1700000000
            }
          },
          "customAttributionSnapshots": { "user_2": { "provider": "custom" } }
        }
        """, forKey: queueKeyB)

        let openedA = AppActorProjectStorage.open(base: storage, apiKey: "pk_scope_a")

        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
        XCTAssertNil(storage.string(forKey: legacyDeviceUnscoped))
        XCTAssertNil(storage.string(forKey: legacyDeviceScopedA))
        XCTAssertNil(storage.string(forKey: legacyDeviceScopedB))
        XCTAssertEqual(storage.string(forKey: profileFpA), "keep_profile_fp")
        XCTAssertTrue(openedA.asaAttributionCompleted)
        XCTAssertEqual(openedA.asaInstallDate, "2026-12-01T00:00:00Z")

        // Scope B had only legacy data -> deleted completely even though scope A was opened.
        XCTAssertNil(storage.string(forKey: queueKeyB))

        // Scope A raw JSON on disk has zero legacy keys/fields left while preserving normal writes.
        let cleanedRawA = try XCTUnwrap(storage.string(forKey: queueKeyA))
        for forbidden in ["integrationIdentifiers", "unsetIntegrationIdentifierKeys", "attribution", "idfaKeys", "deliveredAttributionUserIds", "$idfa", "$attConsentStatus", "$apnsToken", "$tcString", "gclid"] {
            XCTAssertFalse(cleanedRawA.contains(forbidden), "Cleaned queue still contained \(forbidden)")
        }
        let managerA = AppActorCustomerAttributesManager(storage: openedA)
        let bucketA = try XCTUnwrap(managerA.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(bucketA.attributes, ["plan": .string("pro")])
        XCTAssertEqual(bucketA.unsetAttributeKeys, ["old_key"])
    }

    func testScrubLegacyStorageStrictlyPreservesHostAppLookalikeKeys() {
        let hostLookalikeKeys: [String: String] = [
            "host_backup_appactor_device_ids_fp_v1_user1": "host_backup_val",
            "appactor_misc_appactor_customer_attributes_queue_v1": "host_misc_queue_val",
            "appactor_1234_appactor_device_ids_fp_v1_user1": "host_short_scope_val",
            "appactor_0123456789ABCDEF_appactor_customer_attributes_queue_v1": "host_upper_hex_queue_val",
            "appactor_0123456789ABCDEF_appactor_device_ids_fp_v1_user1": "host_upper_hex_fp_val",
            "appactor_0123456789abcdef_other_key": "host_other_val",
            "appactor_0123456789abcdef_appactor_customer_attributes_queue_v1_extra": "host_extra_suffix_val",
            "appactor_0123456789abcdef0_appactor_customer_attributes_queue_v1": "host_17hex_val",
            "appactor_0123456789abcde_appactor_customer_attributes_queue_v1": "host_15hex_val",
            "appactor_0123456789abcdeg_appactor_device_ids_fp_v1_user1": "host_nonhex_val",
            "prefix_appactor_customer_attributes_queue_v1": "host_prefixed_unscoped_val",
        ]
        for (key, value) in hostLookalikeKeys {
            storage.set(value, forKey: key)
            XCTAssertFalse(
                AppActorPaymentStorageKey.isOwnedLegacyDeviceFingerprintKey(key),
                "Must not classify host key '\(key)' as SDK device fingerprint"
            )
            XCTAssertFalse(
                AppActorPaymentStorageKey.isOwnedScopedAttributesQueueKey(key),
                "Must not classify host key '\(key)' as SDK scoped queue"
            )
        }

        // Exact SDK-owned keys ARE matched and cleaned.
        let ownedUnscopedFp = "appactor_device_ids_fp_v1_user1"
        let ownedScopedFp = "appactor_0123456789abcdef_appactor_device_ids_fp_v1_user1"
        let ownedScopedQueue = "appactor_0123456789abcdef_appactor_customer_attributes_queue_v1"
        XCTAssertTrue(AppActorPaymentStorageKey.isOwnedLegacyDeviceFingerprintKey(ownedUnscopedFp))
        XCTAssertTrue(AppActorPaymentStorageKey.isOwnedLegacyDeviceFingerprintKey(ownedScopedFp))
        XCTAssertTrue(AppActorPaymentStorageKey.isOwnedScopedAttributesQueueKey(ownedScopedQueue))

        storage.set("owned_unscoped_fp", forKey: ownedUnscopedFp)
        storage.set("owned_scoped_fp", forKey: ownedScopedFp)
        storage.set(#"{"buckets":{"u":{"integrationIdentifiers":{"gclid":"g1"}}}}"#, forKey: ownedScopedQueue)

        let opened = AppActorProjectStorage.open(base: storage, apiKey: "pk_host_safety")
        let manager = AppActorCustomerAttributesManager(storage: opened)
        manager.updateDependencies(storage: opened, client: MockPaymentClient())

        XCTAssertNil(storage.string(forKey: ownedUnscopedFp))
        XCTAssertNil(storage.string(forKey: ownedScopedFp))
        XCTAssertNil(storage.string(forKey: ownedScopedQueue))

        for (key, expected) in hostLookalikeKeys {
            XCTAssertEqual(
                storage.string(forKey: key),
                expected,
                "Host app key '\(key)' must be preserved untouched"
            )
        }
    }

    // MARK: - App User ID

    func testCurrentAppUserIdIsNilInitially() {
        XCTAssertNil(storage.currentAppUserId)
    }

    func testGenerateAnonymousAppUserId() {
        let id = storage.generateAnonymousAppUserId()
        XCTAssertTrue(id.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, id)
    }

    func testAnonymousAppUserIdMatchesUUIDv4Format() {
        let id = storage.generateAnonymousAppUserId()

        // Must be exactly: appactor-anon-<lowercased-uuid>
        // UUID format: 8-4-4-4-12 hex chars
        let pattern = #"^appactor-anon-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(id.startIndex..<id.endIndex, in: id)
        let match = regex.firstMatch(in: id, range: range)

        XCTAssertNotNil(match, "Anon ID '\(id)' must match appactor-anon-<uuid-v4-lowercase>")
    }

    func testEnsureAppUserIdGeneratesIfMissing() {
        let id = storage.ensureAppUserId()
        XCTAssertTrue(id.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, id)
    }

    func testEnsureAppUserIdReturnsExisting() {
        storage.setAppUserId("user_123")
        let id = storage.ensureAppUserId()
        XCTAssertEqual(id, "user_123")
    }

    func testSetAppUserId() {
        storage.setAppUserId("custom_user")
        XCTAssertEqual(storage.currentAppUserId, "custom_user")
    }

    func testResolveAppUserIdPrefersExplicitValue() {
        let resolved = storage.resolveAppUserId(explicit: "custom_user")
        XCTAssertEqual(resolved, "custom_user")
        XCTAssertEqual(storage.currentAppUserId, "custom_user")
    }

    func testResolveAppUserIdTreatsWhitespaceExplicitValueAsMissingAndReusesCachedValue() {
        storage.setAppUserId("cached_user")

        let resolved = storage.resolveAppUserId(explicit: "   ")

        XCTAssertEqual(resolved, "cached_user")
        XCTAssertEqual(storage.currentAppUserId, "cached_user")
    }

    func testResolveAppUserIdTreatsWhitespaceExplicitValueAsMissingAndGeneratesAnonymousValue() {
        let resolved = storage.resolveAppUserId(explicit: "   ")

        XCTAssertTrue(resolved.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, resolved)
    }

    func testResolvingAPlaceholderKeepsTheAnonymousIdAndDropsASignedInOne() {
        let anonymous = storage.generateAnonymousAppUserId()
        let token = storage.ensureAppAccountToken()
        XCTAssertEqual(storage.resolveAppUserId(explicit: "null"), anonymous)
        XCTAssertEqual(storage.appAccountToken, token)

        storage.setAppUserId("user_42")
        let resolved = storage.resolveAppUserId(explicit: " Guest ")
        XCTAssertTrue(resolved.hasPrefix("appactor-anon-"))
        XCTAssertNotEqual(resolved, anonymous)
        XCTAssertEqual(storage.currentAppUserId, resolved)
        XCTAssertNil(storage.appAccountToken)
    }

    func testEnsureAppUserIdReplacesAStoredIdTheServerRejects() {
        storage.setAppUserId("guest")
        storage.ensureAppAccountToken()

        let id = storage.ensureAppUserId()

        XCTAssertTrue(id.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, id)
        XCTAssertNil(storage.appAccountToken)
    }

    func testPaymentConfigurationTreatsWhitespaceAppUserIdAsOmitted() {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_123", appUserId: "   ")

        XCTAssertNil(config.appUserId)
    }

    /// Blank as the server trims: U+FEFF goes, U+0085 stays (and is a valid ID there).
    func testBlankAppUserIdFollowsTheServerTrim() {
        XCTAssertNil(AppActorPaymentConfiguration(apiKey: "pk_test_123", appUserId: "\u{FEFF} ").appUserId)
        XCTAssertEqual(AppActorPaymentConfiguration(apiKey: "pk_test_123", appUserId: "\u{85}").appUserId, "\u{85}")
        XCTAssertEqual(storage.resolveAppUserId(explicit: "\u{85}"), "\u{85}")
    }

    // MARK: - Legacy Identity Cleanup

    func testClearLegacyIdentityStateRemovesLegacyKeys() {
        storage.set("legacy-server", forKey: AppActorPaymentStorageKey.legacyServerUserId)
        storage.set("1", forKey: AppActorPaymentStorageKey.legacyNeedsReidentify)

        storage.clearLegacyIdentityState()

        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyServerUserId))
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyNeedsReidentify))
    }

    // MARK: - appAccountToken per identity

    func testResolvingADifferentExplicitIdRotatesTheAppAccountToken() {
        storage.setAppUserId("user_a")
        let tokenA = storage.ensureAppAccountToken()

        storage.resolveAppUserId(explicit: "user_b")

        XCTAssertNil(storage.appAccountToken)
        XCTAssertNotEqual(storage.ensureAppAccountToken(), tokenA)
    }

    func testResolvingTheSameExplicitIdKeepsTheAppAccountToken() {
        storage.setAppUserId("user_a")
        let tokenA = storage.ensureAppAccountToken()

        storage.resolveAppUserId(explicit: "user_a")

        XCTAssertEqual(storage.appAccountToken, tokenA)
    }

    // MARK: - Last Request ID

    func testLastRequestIdIsNilInitially() {
        XCTAssertNil(storage.lastRequestId)
    }

    func testSetLastRequestId() {
        storage.setLastRequestId("req_abc123")
        XCTAssertEqual(storage.lastRequestId, "req_abc123")
    }

    // MARK: - Clear All

    func testClearAllKeepsLastRequestId() {
        storage.setAppUserId("user")
        storage.set("legacy-server", forKey: AppActorPaymentStorageKey.legacyServerUserId)
        storage.set("{}", forKey: AppActorPaymentStorageKey.pendingPurchaseContexts)
        storage.setLastRequestId("req_xyz")

        storage.clearAll()

        XCTAssertNil(storage.currentAppUserId)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyServerUserId))
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.pendingPurchaseContexts))
        XCTAssertEqual(storage.lastRequestId, "req_xyz", "lastRequestId should survive clearAll")
    }
}
