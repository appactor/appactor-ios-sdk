import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif

// MARK: - Payment Identity Extension

extension AppActor {

    // MARK: - Configuration

    /// Configures the AppActor Payment module synchronously for one-line setup in `App.init()`
    /// or `application(_:didFinishLaunchingWithOptions:)`, launching network and StoreKit startup
    /// in the background.
    ///
    /// When protected data is already available and the SDK is idle, local setup finishes
    /// synchronously so `isConfigured`, `appUserId`, and `isAnonymous` are usable on the next
    /// line. Invalid configuration logs an error and leaves the SDK `.idle`.
    /// Before first unlock after a reboot (or while a cancelled startup is reverting), setup is
    /// deferred to a background task until stored state can be read safely.
    public static func configure(
        apiKey: String,
        appUserId: String? = nil,
        options: AppActorOptions = .init()
    ) {
        let configureEntryStart = CFAbsoluteTimeGetCurrent()
        let config = AppActorPaymentConfiguration(
            apiKey: apiKey,
            baseURL: AppActorPaymentConfiguration.defaultBaseURL,
            headerMode: .bearer,
            appUserId: appUserId,
            options: options
        )
        if let validationError = config.validationError {
            Log.sdk.error("configure() failed: \(validationError.localizedDescription)")
            return
        }
        let resets = shared.paymentContext.resetCount
        let isReverting = shared.paymentLifecycle == .configured
            && (shared.paymentContext.isRevertingStartup || (shared.paymentContext.startupTask?.isCancelled ?? false))
        guard AppActorProtectedData.isAvailable(), !isReverting else {
            Task { @MainActor in
                guard shared.paymentContext.resetCount == resets else { return }
                do {
                    try await AppActor.configure(apiKey: apiKey, appUserId: appUserId, options: options)
                } catch {
                    Log.sdk.error("configure() failed: \(error.localizedDescription)")
                }
            }
            return
        }
        guard shared.paymentLifecycle == .idle else {
            switch shared.paymentLifecycle {
            case .configured:
                Log.sdk.warn("configure() called while already configured — ignored. Call reset() first.")
            case .resetting:
                Log.sdk.warn("configure() called during reset() — ignored. Wait for reset to complete.")
            case .idle:
                break
            }
            return
        }

        AppActorProtectedData.recordFirstUnlockProbe()
        let base = AppActorUserDefaultsPaymentStorage()
        let storage = AppActorProjectStorage(base: base, apiKey: config.apiKey)
        if !storage.unverifiedSaltRouteCachePurged {
            let directory = storage.projectDirectory(root: nil)?.appendingPathComponent("http-cache-v2")
            AppActorCacheDiskStore.clearUnverifiedSaltRouteEntriesSync(directory: directory)
            storage.setUnverifiedSaltRouteCachePurged()
        }
        do {
            guard try shared.configureInternal(config, baseStorage: base) else { return }
        } catch {
            Log.sdk.error("configure() failed: \(error.localizedDescription)")
            return
        }
        let session = shared.sessionGeneration
        // Eagerly persist project-scoped noBackup core installId on real configure().
        _ = shared.paymentContext.installIdStore?.installId
        let configureMs = shared.ms(since: configureEntryStart)
        shared.paymentContext.startupConfigureMs = configureMs
        shared.scheduleStartup(session: session)
        Log.sdk.debug("✅ configure() returned synchronously: \(configureMs) ms")
    }

    /// Configures the AppActor Payment module and launches background bootstrap without blocking on the network.
    ///
    /// Performs local setup (storage, client, managers), establishes or restores `appUserId`,
    /// warms disk/StoreKit caches synchronously (zero network calls), and starts the background
    /// bootstrap sequence (`Transaction.updates` watcher → offerings warm-up → unfinished sweep →
    /// receipt drain + customer refresh → subscription status sync).
    ///
    /// If the app is launched before the first unlock after a reboot and no stored identity
    /// can be read, this call waits until the device is unlocked so a new anonymous ID is not
    /// minted prematurely.
    ///
    /// - Throws: An `AppActorError` for invalid local configuration. Startup runs in the background.
    public static func configure(
        apiKey: String,
        appUserId: String? = nil,
        options: AppActorOptions = .init()
    ) async throws {
        let configureEntryStart = CFAbsoluteTimeGetCurrent()
        let config = AppActorPaymentConfiguration(
            apiKey: apiKey,
            baseURL: AppActorPaymentConfiguration.defaultBaseURL,
            headerMode: .bearer,
            appUserId: appUserId,
            options: options
        )
        // Invalid calls must fail even before the first unlock, without touching the cache.
        if let validationError = config.validationError {
            throw validationError
        }
        // Both the legacy ownership marker and the identity can be unreadable before unlock.
        let resets = shared.paymentContext.resetCount
        let protectedDataStart = CFAbsoluteTimeGetCurrent()
        await AppActorProtectedData.waitUntilAvailable()
        Log.sdk.debug("  ⏱ configure/protectedDataWait: \(shared.ms(since: protectedDataStart)) ms")
        guard !Task.isCancelled, shared.paymentContext.resetCount == resets else { return }
        AppActorProtectedData.recordFirstUnlockProbe()
        try await shared.configureAndStart(config, entryStart: configureEntryStart)
    }

    /// Configures local SDK state and starts the background bootstrap sequence.
    func configureAndStart(
        _ config: AppActorPaymentConfiguration,
        testClient: (any AppActorPaymentClientProtocol)? = nil,
        entryStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) async throws {
        let resets = paymentContext.resetCount
        while paymentLifecycle == .configured,
              paymentContext.isRevertingStartup || (paymentContext.startupTask?.isCancelled ?? false) {
            await waitForStartupToSettle()
            if Task.isCancelled { return }
        }
        guard paymentContext.resetCount == resets else {
            Log.sdk.warn("configure() waited out a startup that reset() ended — ignored. Call configure() again.")
            return
        }
        if let error = config.validationError { throw error }
        let localSetupStart = CFAbsoluteTimeGetCurrent()
        let base = AppActorUserDefaultsPaymentStorage()
        if paymentLifecycle == .idle {
            let storage = AppActorProjectStorage(base: base, apiKey: config.apiKey)
            if !storage.unverifiedSaltRouteCachePurged {
                let directory = storage.projectDirectory(root: nil)?.appendingPathComponent("http-cache-v2")
                await AppActorCacheDiskStore(directory: directory).clearUnverifiedSaltRouteEntries()
                guard !Task.isCancelled, paymentContext.resetCount == resets, paymentLifecycle == .idle else { return }
                storage.setUnverifiedSaltRouteCachePurged()
            }
        }
        guard !Task.isCancelled, try configureInternal(config, testClient: testClient, baseStorage: base) else { return }
        Log.sdk.debug("  ⏱ configure/localSetup: \(ms(since: localSetupStart)) ms")

        let session = sessionGeneration
        // Eagerly persist project-scoped noBackup core installId on real configure().
        _ = paymentContext.installIdStore?.installId
        let sessionPrepStart = CFAbsoluteTimeGetCurrent()
        let prepared = await prepareSessionIfNeeded(session: session)
        Log.sdk.debug("  ⏱ configure/sessionPrep: \(ms(since: sessionPrepStart)) ms")
        guard prepared else {
            if isSessionCurrent(session), Task.isCancelled {
                await revertLifecycleIfCancelled(session: session)
                if sessionGeneration == session { settleStartup() }
            }
            return
        }

        guard isSessionCurrent(session) else { return }
        guard !Task.isCancelled else {
            await revertLifecycleIfCancelled(session: session)
            if sessionGeneration == session { settleStartup() }
            return
        }

        let configureMs = ms(since: entryStart)
        paymentContext.startupConfigureMs = configureMs
        scheduleStartup(session: session)
        Log.sdk.debug("✅ configure() returned: \(configureMs) ms")
    }

    func scheduleStartup(session: UInt64) {
        // Reserve the first fetch before either configure overload returns to its caller.
        paymentContext.launchCustomerUserID = launchIdentifyUserID
        paymentContext.startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.isSessionCurrent(session) else {
                await self.revertLifecycleIfCancelled(session: session)
                if self.sessionGeneration == session { self.settleStartup() }
                return
            }
            await self.runStartupSequence()
        }
    }

    /// Returns `true` if configuration succeeded, `false` if guards rejected it.
    @discardableResult
    func configureInternal(
        _ config: AppActorPaymentConfiguration,
        testClient: (any AppActorPaymentClientProtocol)? = nil,
        baseStorage: any AppActorPaymentStorage = AppActorUserDefaultsPaymentStorage(),
        directory: URL? = nil
    ) throws -> Bool {
        if let validationError = config.validationError {
            throw validationError
        }

        // Guard: state machine — only transition from .idle → .configured
        switch paymentLifecycle {
        case .configured:
            Log.sdk.warn("configure() called while already configured — ignored. Call reset() first.")
            return false
        case .resetting:
            Log.sdk.warn("configure() called during reset() — ignored. Wait for reset to complete.")
            return false
        case .idle:
            break // OK — proceed
        }

        paymentLifecycle = .configured
        // Set by this session's startup only: a configure() arriving before then must wait
        // (see configureAndStart).
        isBootstrapComplete = false

        // If payment options specify a log level, escalate (never downgrade).
        if let paymentLevel = config.options.logLevel, paymentLevel > AppActorLogger.level {
            AppActorLogger.level = paymentLevel
        }

        let storage = AppActorProjectStorage.open(base: baseStorage, apiKey: config.apiKey)
        let projectRoot = directory
        let directory = storage.projectDirectory(root: projectRoot)
        if let previous = paymentConfig, previous.apiKey != config.apiKey {
            paymentContext.customerInfoSource = .seed
            paymentContext.customerInfoSourceUserId = nil
            customerInfo = .empty
            paymentRemoteConfigs = nil
            paymentOfferings = nil
            paymentContext.baseOfferings = nil
        }
        _ = storage.asaInstallDate
        let identityTokenProvider = config.options.identityTokenProvider ?? paymentContext.identityTokenProvider
        self.paymentContext.identityTokenProvider = identityTokenProvider
        let client: any AppActorPaymentClientProtocol = testClient ?? AppActorPaymentClient(
            baseURL: config.baseURL,
            apiKey: config.apiKey,
            headerMode: config.headerMode,
            identityTokenProvider: identityTokenProvider
        )
        if testClient != nil {
            client.setIdentityTokenProvider(identityTokenProvider)
        }

        self.paymentConfig = config
        self.paymentStorage = storage
        self.paymentClient = client

        let installIdStore = AppActorInstallIdStore(apiKey: config.apiKey, baseDirectory: projectRoot)
        paymentContext.installIdStore = installIdStore
        AppActorPaymentContext._installIdStore = installIdStore

        // Centralized ETag + response cache manager (shared by all managers).
        // Passes the verification mode so cached entries track whether they were
        // stored under verified responses — enables safe cache invalidation when
        // the verification mode is escalated (off→on).
        let etagManager = AppActorETagManager(
            diskStore: AppActorCacheDiskStore(directory: directory?.appendingPathComponent("http-cache-v2")),
            responseVerificationEnabled: true
        )
        self.paymentETagManager = etagManager

        // Initialize offerings manager
        self.offeringsManager = AppActorOfferingsManager(
            client: client,
            etagManager: etagManager,
            onRevalidation: { [weak self] manager, offerings in
                guard let self, self.offeringsManager === manager else { return }
                self.paymentContext.baseOfferings = offerings
                self.paymentOfferings = offerings
            },
            fallbackDTO: paymentContext.fallbackOfferingsDTO
        )

        // Initialize customer manager
        self.customerManager = AppActorCustomerManager(
            client: client,
            etagManager: etagManager,
            entitlementChecker: AppActorStoreKitEntitlementChecker(storage: storage)
        )

        // Initialize remote config manager
        self.remoteConfigManager = AppActorRemoteConfigManager(
            client: client, etagManager: etagManager,
            onRevalidation: { [weak self] manager, user, configs in
                guard let self, self.remoteConfigManager === manager,
                      self.paymentStorage?.currentAppUserId == user else { return }
                self.paymentRemoteConfigs = configs
            }
        )

        // Initialize payment pipeline
        let queueStore = AppActorAtomicJSONQueueStore(directory: directory)
        let processor = makePaymentProcessor(store: queueStore, client: client)
        let silentSyncFetcher = AppActorStoreKitSilentSyncFetcher()
        // Establish the canonical local identity synchronously so configure()
        // returns with appUserId/isAnonymous immediately usable.
        let previousAppUserId = storage.currentAppUserId
        let resolvedAppUserId = storage.resolveAppUserIdWithOrigin(explicit: config.appUserId)
        let freshlyMintedAnonymousId: String? = resolvedAppUserId.didMintAnonymous
            ? resolvedAppUserId.appUserId
            : nil
        let integrationQueueDir = directory ?? AppActorAtomicJSONQueueStore.defaultDirectory
        let seededInstallId = AppActorIntegrationContextManager.seedCachedInstallId(in: storage)
        AppActorPaymentContext._integrationInstallId = seededInstallId
        let integrationManager = AppActorIntegrationContextManager(
            apiKey: config.apiKey,
            environmentOverride: config.options.integrationEnvironment,
            storage: storage,
            client: client,
            queueBlobStore: FileIntegrationQueueBlobStore(directory: integrationQueueDir),
            silentSyncFetcher: silentSyncFetcher,
            freshlyMintedAnonymousAppUserId: freshlyMintedAnonymousId
        )
        self.integrationContextManager = integrationManager
        self.paymentQueueStore = queueStore
        self.paymentProcessor = processor
        self.transactionWatcher = AppActorTransactionWatcher(
            processor: processor,
            storage: storage,
            silentSyncFetcher: silentSyncFetcher,
            projectRoot: projectRoot,
            integrationInstallIdProvider: { AppActorPaymentContext._integrationInstallId }
        )
        self.storeKitSilentSyncFetcher = silentSyncFetcher
        self.subscriptionStatusSyncCoordinator = AppActorSubscriptionStatusSyncCoordinator(storage: storage)

        self.customerAttributesManager.updateDependencies(
            storage: storage, client: client, previousAppUserId: previousAppUserId
        )
        // A cancelled startup reverts without clearing what its session published, which a retry
        // for the same user keeps. Another user must not see it, nor have their launch seed
        // skipped or their caches cleared against the previous user's entitlements. The published
        // snapshot can also belong to another user than the stored one: a logIn that reset()
        // or a revert cut off after its identity switch.
        let publishedAppUserId = customerInfo.appUserId
        if storage.currentAppUserId != previousAppUserId
            || (publishedAppUserId != nil && publishedAppUserId != storage.currentAppUserId) {
            paymentContext.customerInfoSource = .seed
            paymentContext.customerInfoSourceUserId = nil
            customerInfo = .empty
            paymentRemoteConfigs = nil
        }
        storage.ensureAppAccountToken()
        storage.clearLegacyIdentityState()

        self.asaManager = nil

        // Watcher setup and bootstrap are awaited in runStartupSequence(),
        // which configureAndStart() calls after configureInternal().
        // ASA runs as a separate fire-and-forget task.

        // Register app lifecycle observers for offerings TTL
        registerLifecycleObservers()
        refreshCachedScreensConfigurationSnapshot()

        Log.sdk.info("📦 AppActor v\(AppActorSDK.version) configured (key: \(config.apiKeyHint))")
        return true
    }

    /// Registers NotificationCenter observers for background/foreground transitions across
    /// both iOS/tvOS (UIKit) and macOS (AppKit). Removes any previous observers first.
    func registerLifecycleObservers() {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers = []

        var registered: [NSObjectProtocol] = []

        #if canImport(UIKit) && !os(watchOS)
        let bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidEnterBackground()
            }
        }
        let fgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidBecomeActive()
            }
        }
        registered.append(contentsOf: [bgObserver, fgObserver])
        #elseif canImport(AppKit) && !targetEnvironment(macCatalyst)
        let bgObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidEnterBackground()
            }
        }
        let fgObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidBecomeActive()
            }
        }
        registered.append(contentsOf: [bgObserver, fgObserver])
        #endif

        lifecycleObservers = registered
    }

    private func handleDidEnterBackground() {
        if let manager = offeringsManager {
            Task { await manager.setBackground(true) }
        }
        stalenessTimerTask?.cancel()
        stalenessTimerTask = nil
        Log.sdk.debug("App entered background — offerings TTL set to 24h, staleness timer stopped")
    }

    func handleDidBecomeActive() {
        guard paymentLifecycle == .configured, isBootstrapComplete else { return }
        if let manager = offeringsManager {
            Task { await manager.setBackground(false) }
        }
        let superseded = foregroundTask
        superseded?.cancel()
        foregroundTask = Task { @MainActor [weak self] in
            _ = await superseded?.value
            guard let self, !Task.isCancelled, self.paymentLifecycle == .configured else { return }
            await self.runForegroundMaintenance()
        }
        Log.sdk.debug("App became active — offerings TTL set to 5m, running foreground sync")
        startStalenessTimer()
    }

    /// Starts (or restarts) the periodic staleness timer for long foreground sessions.
    /// Ensures customer info doesn't stay stale indefinitely when the app
    /// remains in foreground without backgrounding. The background observer stops it.
    func startStalenessTimer() {
        stalenessTimerTask?.cancel()
        stalenessTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000) // 5 min
                guard let self, !Task.isCancelled,
                      self.paymentLifecycle == .configured,
                      self.isBootstrapComplete else { break }
                guard let manager = self.customerManager,
                      let userId = self.paymentStorage?.currentAppUserId else { continue }
                let fresh = await manager.isCustomerCacheFresh(appUserId: userId)
                let needsRefresh: Bool
                if !fresh {
                    needsRefresh = true
                } else {
                    needsRefresh = (await self.paymentProcessor?.pendingCount() ?? 0) > 0
                }
                if needsRefresh {
                    _ = try? await self.getCustomerInfo()
                    Log.sdk.debug("Staleness timer: customer cache refreshed")
                }
            }
        }
    }

    /// Runs the foreground maintenance sequence shared by lifecycle notifications
    /// and tests that need to validate foreground behavior without UIKit/AppKit hooks.
    func runForegroundMaintenance(force: Bool = false) async {
        guard !paymentContext.isForegroundMaintenanceInFlight else { return }
        paymentContext.isForegroundMaintenanceInFlight = true
        defer { paymentContext.isForegroundMaintenanceInFlight = false }

        guard !Task.isCancelled, paymentLifecycle == .configured else { return }
        let session = sessionGeneration
        await notifyIfEntitlementsExpiredInBackground()
        guard !Task.isCancelled, isSessionCurrent(session) else { return }
        if let user = paymentStorage?.currentAppUserId {
            scheduleAutomaticProfileContextSync(appUserId: user)
        }
        if let asaManager, asaTask == nil {
            startAttributionTask(asaManager)
        }

        let observedProcessor = self.paymentProcessor
        let drainObserverId = await observedProcessor?.beginDrainObservation()
        var drainObserverConsumed = false
        defer {
            if !drainObserverConsumed, let drainObserverId, let observedProcessor {
                Task { await observedProcessor.endDrainObservation(drainObserverId) }
            }
        }
        var hadPending = (await observedProcessor?.pendingCount() ?? 0) > 0
        // Throttled unfinished sweep on foreground return so missed/external transactions are surfaced
        if let watcher = self.transactionWatcher {
            await watcher.sweepUnfinishedIfNeeded(
                minimumInterval: force ? 0 : AppActorTransactionWatcher.foregroundSweepCooldown
            )
        }
        guard !Task.isCancelled else { return }

        if !hadPending {
            hadPending = (await observedProcessor?.pendingCount() ?? 0) > 0
        }
        // Drain pending receipts on foreground
        let drainSummary: AppActorQueueDrainSummary?
        if let processor = observedProcessor {
            if let appUserId = paymentStorage?.currentAppUserId {
                await processor.reassignUnpostedItemsWithRejectedAppUserId(to: appUserId)
            }
            drainObserverConsumed = true
            drainSummary = await processor.drainAllWithSummary(observerId: drainObserverId)
        } else {
            drainObserverConsumed = true
            drainSummary = nil
        }
        guard !Task.isCancelled else { return }

        // Sync StoreKit subscription status and revocation changes.
        let lifecycleSyncNeedsRefresh = await syncSubscriptionStatusesOnLifecycle(force: force)
        guard !Task.isCancelled else { return }

        await profileContextSyncTask?.value
        guard !Task.isCancelled else { return }
        try? await flushPendingCustomerAttributeWritesForAllUsers()
        guard !Task.isCancelled else { return }

        // Customer polling never defers pending receipt work.
        if let userId = self.paymentStorage?.currentAppUserId {
            if let _ = await freshCustomerInfoIfAutoRefreshSkippable(
                hadPending: hadPending,
                drainSummary: drainSummary,
                userId: userId,
                session: session,
                lifecycleSyncNeedsRefresh: lifecycleSyncNeedsRefresh
            ) {
                Log.sdk.debug("Foreground: customer cache fresh — skipped refresh")
            } else {
                _ = try? await self.getCustomerInfo()
                Log.sdk.debug("Foreground: customer cache stale — refreshed")
            }
        }
    }

    func freshCustomerInfoIfAutoRefreshSkippable(
        hadPending: Bool,
        drainSummary: AppActorQueueDrainSummary?,
        userId: String,
        session: UInt64,
        lifecycleSyncNeedsRefresh: Bool = false
    ) async -> AppActorCustomerInfo? {
        guard !lifecycleSyncNeedsRefresh,
              let manager = customerManager,
              isSessionCurrent(session),
              paymentStorage?.currentAppUserId == userId,
              (drainSummary?.remainingPendingCount ?? 0) == 0,
              (await paymentProcessor?.pendingCount() ?? 0) == 0,
              !(drainSummary?.hadFailuresOrRetries ?? false),
              !(drainSummary?.hadRevocations ?? false),
              (!hadPending && (drainSummary?.processedCount ?? 0) == 0)
                  || drainSummary?.coversCompleteCustomerState(for: userId) == true,
              await manager.isCustomerCacheFresh(appUserId: userId),
              let cached = await manager.cachedInfo(appUserId: userId),
              !cached.isComputedOffline,
              !customerInfo.isComputedOffline,
              isSessionCurrent(session),
              paymentStorage?.currentAppUserId == userId else {
            return nil
        }
        return cached
    }

    func notifyIfEntitlementsExpiredInBackground() async {
        let currentActiveKeys = customerInfo.activeEntitlementKeys
        guard let appUserId = customerInfo.appUserId,
              currentActiveKeys != paymentContext.lastObservedActiveEntitlementKeys else {
            return
        }
        paymentContext.lastObservedActiveEntitlementKeys = currentActiveKeys
        refreshCachedScreensConfigurationSnapshot()
        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        self.paymentRemoteConfigs = nil
        if let remoteConfigManager {
            await remoteConfigManager.clearCache(appUserId: appUserId)
            guard isSessionCurrent(session), paymentContext.identityGeneration == identity else { return }
        }
        guard isSessionCurrent(session),
              paymentContext.identityGeneration == identity,
              customerInfo.appUserId == appUserId else { return }
        objectWillChange.send()
        onCustomerInfoChanged?(customerInfo)
        paymentContext.yieldCustomerInfo(customerInfo)
    }

    private func applyVerifiedAppleRevocationsIfIdentityCurrent(
        revokedTransactions: [AppActorSilentSyncTransaction],
        appUserId: String,
        session: UInt64
    ) async {
        guard !revokedTransactions.isEmpty,
              isSessionCurrent(session),
              let storage = paymentStorage,
              storage.currentAppUserId == appUserId else {
            return
        }
        var merged = paymentContext.unresolvedVerifiedAppleRevocations[appUserId] ?? []
        var seenIds = Set(merged.map(\.transactionId))
        for tx in revokedTransactions where seenIds.insert(tx.transactionId).inserted {
            merged.append(tx)
        }
        paymentContext.unresolvedVerifiedAppleRevocations[appUserId] = merged
        guard customerInfo.appUserId == appUserId else {
            return
        }
        let activeAppleIds = await customerManager?.activeAppleProductIds(expectedAppAccountToken: storage.appAccountToken) ?? []
        let productEntitlements = await resolveProductEntitlementMapping(serverInfo: nil)
        guard isSessionCurrent(session),
              paymentStorage?.currentAppUserId == appUserId,
              customerInfo.appUserId == appUserId,
              let adjusted = customerInfo.applyingVerifiedAppleRevocations(
                  revokedTransactions: revokedTransactions,
                  activeAppleProductIds: activeAppleIds,
                  productEntitlements: productEntitlements
              ) else {
            return
        }
        await customerManager?.recordMutation(appUserId: appUserId)
        guard isSessionCurrent(session),
              paymentStorage?.currentAppUserId == appUserId,
              customerInfo.appUserId == appUserId else {
            return
        }
        paymentContext.customerMutationGeneration &+= 1
        await setCustomerInfoIfIdentityMatches(adjusted, expectedAppUserId: appUserId, isMutation: true)
    }

    @discardableResult
    func syncSubscriptionStatusesOnLifecycle(force: Bool = false) async -> Bool {
        guard paymentLifecycle == .configured,
              let coordinator = subscriptionStatusSyncCoordinator,
              let client = paymentClient,
              let customerManager,
              let silentSyncFetcher = storeKitSilentSyncFetcher,
              let storage = paymentStorage,
              let appUserId = storage.currentAppUserId else {
            return false
        }
        let session = sessionGeneration
        let startMutationGen = paymentContext.customerMutationGeneration
        let startDiskEpoch = await customerManager.mutationGeneration(for: appUserId)
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
            return false
        }
        let offeringsSnapshot = paymentOfferings ?? paymentContext.baseOfferings
        let knownGroupIds = Set(
            (offeringsSnapshot?.all.values.flatMap(\.packages).compactMap(\.subscriptionGroupId)) ?? []
        )
        let outcome = await coordinator.syncOutcomeIfNeeded(
            appUserId: appUserId,
            expectedAppAccountToken: storage.appAccountToken,
            knownGroupIds: knownGroupIds,
            silentSyncFetcher: silentSyncFetcher,
            client: client,
            processor: paymentProcessor,
            customerManager: customerManager,
            force: force,
            expectedBaseEpoch: startDiskEpoch,
            isIdentityCurrent: { @MainActor [weak self] in
                guard let self else { return false }
                return self.isSessionCurrent(session) && self.paymentStorage?.currentAppUserId == appUserId
            },
            shouldCommitCustomerInfo: { @MainActor [weak self] in
                guard let self else { return false }
                return self.isSessionCurrent(session)
                    && self.paymentStorage?.currentAppUserId == appUserId
                    && self.paymentContext.customerMutationGeneration == startMutationGen
            },
            onTransientRevocationDetected: { [weak self] revokedTransactions in
                guard let self else { return }
                await self.applyVerifiedAppleRevocationsIfIdentityCurrent(
                    revokedTransactions: revokedTransactions,
                    appUserId: appUserId,
                    session: session
                )
            }
        )
        if !outcome.settledRevokedTransactionIds.isEmpty,
           isSessionCurrent(session),
           paymentStorage?.currentAppUserId == appUserId {
            pruneUnresolvedVerifiedAppleRevocations(
                appUserId: appUserId,
                settledTransactionIds: outcome.settledRevokedTransactionIds
            )
        }
        if let updated = outcome.updatedCustomerInfo {
            guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
                return false
            }
            if paymentContext.customerMutationGeneration != startMutationGen {
                return true
            }
            paymentContext.customerMutationGeneration &+= 1
            let accepted = await setCustomerInfoIfIdentityMatches(updated, expectedAppUserId: appUserId, isMutation: true)
            return outcome.needsCustomerRefresh || !accepted
        }
        return outcome.needsCustomerRefresh
    }

}
