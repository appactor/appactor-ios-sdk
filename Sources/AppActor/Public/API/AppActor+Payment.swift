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

    /// Configures the AppActor Payment module and launches background bootstrap without blocking on the network.
    ///
    /// Performs local setup (storage, client, managers), establishes or restores `appUserId`,
    /// warms disk/StoreKit caches synchronously (zero network calls), and starts the background
    /// bootstrap sequence (`Transaction.updates` watcher → offerings warm-up → unfinished sweep →
    /// receipt drain + customer refresh → subscription status sync → experiments evaluation).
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
        Log.sdk.info("  ⏱ configure/protectedDataWait: \(shared.ms(since: protectedDataStart)) ms")
        guard !Task.isCancelled, shared.paymentContext.resetCount == resets else { return }
        AppActorProtectedData.recordFirstUnlockProbe()
        try await shared.configureAndStart(config, entryStart: configureEntryStart)
    }

    /// Configures local SDK state and spawns the background startup sequence without blocking
    /// the caller on network timeouts.
    ///
    /// If an already-cancelled startup is currently tearing down back to `.idle`, this waits
    /// until the revert settles so a rapid SwiftUI `.task` restart is not dropped. Healthy
    /// concurrent startups are not waited on and hit the standard `.configured` guard.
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
        Log.sdk.info("  ⏱ configure/localSetup: \(ms(since: localSetupStart)) ms")

        let session = sessionGeneration
        let sessionPrepStart = CFAbsoluteTimeGetCurrent()
        let prepared = await prepareSessionIfNeeded(session: session)
        Log.sdk.info("  ⏱ configure/sessionPrep: \(ms(since: sessionPrepStart)) ms")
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

        paymentContext.startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStartupSequence()
        }
        Log.sdk.info("✅ configure() returned: \(ms(since: entryStart)) ms")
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
            paymentCachedExperiments = [:]
            paymentOfferings = nil
            paymentContext.baseOfferings = nil
        }
        _ = storage.asaInstallDate
        let client: any AppActorPaymentClientProtocol = testClient ?? AppActorPaymentClient(
            baseURL: config.baseURL,
            apiKey: config.apiKey,
            headerMode: config.headerMode
        )

        self.paymentConfig = config
        self.paymentStorage = storage
        self.paymentClient = client

        // Centralized ETag + response cache manager (shared by all managers).
        // Passes the verification mode so cached entries track whether they were
        // stored under verified responses — enables safe cache invalidation when
        // the verification mode is escalated (off→on).
        let etagManager = AppActorETagManager(
            diskStore: AppActorCacheDiskStore(directory: directory?.appendingPathComponent("http-cache-v2")),
            responseVerificationEnabled: true
        )
        self.paymentETagManager = etagManager

        // Initialize experiment manager
        self.experimentManager = AppActorExperimentManager(
            client: client,
            etagManager: etagManager,
            storage: storage,
            apiKey: config.apiKey,
            onInvalidation: { [weak self] manager in
                guard let self, self.experimentManager === manager else { return }
                self.paymentCachedExperiments = [:]
                if let base = self.paymentContext.baseOfferings { self.paymentOfferings = base }
            }
        )

        // Initialize offerings manager
        self.offeringsManager = AppActorOfferingsManager(
            client: client,
            etagManager: etagManager,
            experiments: experimentManager,
            onRevalidation: { [weak self] manager, offerings in
                guard let self, self.offeringsManager === manager else { return }
                self.paymentContext.baseOfferings = offerings
                self.paymentOfferings = self.applyingExperimentOfferingOverride(to: offerings, reportExposure: false)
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
            client: client, etagManager: etagManager, experiments: experimentManager,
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
            paymentCachedExperiments = [:]
        }
        storage.ensureAppAccountToken()
        storage.clearLegacyIdentityState()

        self.asaManager = nil

        // Watcher setup and bootstrap are awaited in runStartupSequence(),
        // which configureAndStart() calls after configureInternal().
        // ASA runs as a separate fire-and-forget task.

        // Register app lifecycle observers for offerings TTL
        registerLifecycleObservers()

        Log.sdk.info("📦 AppActor v\(AppActorSDK.version) configured (key: \(config.apiKeyHint), baseURL: \(config.baseURL.absoluteString))")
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

        // Inspect Product.SubscriptionInfo.status + signedRenewalInfo + revocations for webhook-less changes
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
            if !Task.isCancelled, paymentStorage?.currentAppUserId == userId {
                await experimentManager?.drainExposures(appUserId: userId)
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

    private func notifyIfEntitlementsExpiredInBackground() async {
        let currentActiveKeys = customerInfo.activeEntitlementKeys
        guard let appUserId = customerInfo.appUserId,
              currentActiveKeys != paymentContext.lastObservedActiveEntitlementKeys else {
            return
        }
        paymentContext.lastObservedActiveEntitlementKeys = currentActiveKeys
        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        self.paymentRemoteConfigs = nil
        self.paymentCachedExperiments = [:]
        if let remoteConfigManager {
            await remoteConfigManager.clearCache(appUserId: appUserId)
            guard isSessionCurrent(session), paymentContext.identityGeneration == identity else { return }
        }
        if let experimentManager {
            await experimentManager.clearCache(appUserId: appUserId)
            guard isSessionCurrent(session), paymentContext.identityGeneration == identity else { return }
        }
        guard isSessionCurrent(session),
              paymentContext.identityGeneration == identity,
              customerInfo.appUserId == appUserId else { return }
        objectWillChange.send()
        onCustomerInfoChanged?(customerInfo)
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

    // MARK: - Login

    /// Switches the identity to a new app user ID.
    ///
    /// Uses the stored local `current_app_user_id` directly.
    ///
    /// - Parameter newAppUserId: The new user identifier (e.g. your backend user ID).
    /// - Returns: The server-authoritative `AppActorCustomerInfo` with entitlements and subscriptions.
    /// - Throws: `AppActorError` on network or server failures (a login that meets another identity
    ///   merge in progress is retried first, as the server asks), or `.notConfigured` if
    ///   ``reset()`` runs before the login completes (the result is dropped).
    @discardableResult
    public func logIn(newAppUserId: String) async throws -> AppActorCustomerInfo {
        try await withIdentityTransition { transition, storage in
            guard let client = paymentClient else { throw AppActorError.notConfigured }
            try AppActorPaymentValidation.validateAppUserId(newAppUserId)
            return try await performLogin(newAppUserId, client: client, storage: storage, transition: transition)
        }
    }

    private func performLogin(
        _ newAppUserId: String,
        client: any AppActorPaymentClientProtocol,
        storage: any AppActorPaymentStorage,
        transition: IdentityTransition
    ) async throws -> AppActorCustomerInfo {
        let currentId = storage.ensureAppUserId()
        let isCurrentIdAnonymous = storage.isCurrentAppUserIdAnonymous

        let request = AppActorLoginRequest(
            currentAppUserId: currentId,
            newAppUserId: newAppUserId
        )

        let anonymousStickyToken: String? = isCurrentIdAnonymous
            ? await experimentManager?.stickyToken(for: currentId)
            : nil
        try transition.check()

        try await prepareIdentityTransition(currentId, transition: transition)
        try transition.check()
        let stickySnapshot = await experimentManager?.captureStickyGeneration()
        try transition.check()
        let loginResult = try await client.login(request, stickyToken: anonymousStickyToken)
        try transition.check()

        // The previous user's caches go only now that the login succeeded; a failed one leaves
        // them as they were. They go before the switch, so nothing reads them under the new ID,
        // and before the seed, which a logIn to the ID already in use would otherwise lose.
        // Captured so that a reset() during these awaits can't point them at the next session.
        let etagMgr = paymentETagManager
        let rcManager = remoteConfigManager
        let expManager = experimentManager
        foregroundTask?.cancel()
        await customerManager?.cancelInFlight()
        try transition.check()
        if isCurrentIdAnonymous || currentId != loginResult.appUserId {
            await invalidateIntroOfferEligibility(forSession: sessionGeneration)
            try transition.check()
        }
        await paymentProcessor?.clearPostedLedger(forAppUserId: currentId)
        try transition.check()
        await etagMgr?.clear(.customer(appUserId: currentId))
        await customerManager?.cancelInFlight()
        try transition.check()
        for appUserId in Set([currentId, loginResult.appUserId]) {
            await rcManager?.clearCache(appUserId: appUserId)
            try transition.check()
            // Always clear outgoing user's sticky token on anonymous fold or account switch;
            // keep an identified user's own token on same-user re-login, and keep target's
            // existing token until applying the login response below.
            let shouldClearSticky = (appUserId == currentId) && (isCurrentIdAnonymous || loginResult.appUserId != currentId)
            await expManager?.clearCache(appUserId: appUserId, clearStickyToken: shouldClearSticky)
            try transition.check()
        }
        if let stickySnapshot {
            // Legacy token-only handoff is limited to anonymous folds.
            let acceptToken = isCurrentIdAnonymous || loginResult.stickyAction == .replace
            await expManager?.applyStickyResponse(
                loginResult.stickyAction,
                token: acceptToken ? loginResult.experimentStickyToken : nil,
                for: loginResult.appUserId,
                expectedSnapshot: stickySnapshot,
                verified: loginResult.signatureVerified
            )
            try transition.check()
        }

        // Track request_id
        storage.setLastRequestId(loginResult.requestId)

        // Overwrite local identity
        transition.advance()
        storage.setAppUserId(loginResult.appUserId)
        if isCurrentIdAnonymous || currentId != loginResult.appUserId {
            await integrationContextManager?.handleIdentityChanged(
                previousUserId: currentId,
                newUserId: loginResult.appUserId
            )
            try transition.check()
        }
        // The server folds an anonymous user into the one logged in to and keeps its ID as an
        // alias (see foldedAnonymousAppUser, moveQueuedMutations).
        if isCurrentIdAnonymous && currentId != loginResult.appUserId {
            customerAttributesManager.moveQueuedMutations(from: currentId, to: loginResult.appUserId)
            storage.setFoldedAnonymousAppUser((anonymousId: currentId, into: loginResult.appUserId))
        }

        // A switch between identified accounts is not a server-side merge.
        if isCurrentIdAnonymous || currentId == loginResult.appUserId {
            storage.bindLoginToken(from: currentId, to: loginResult.appUserId)
        } else {
            storage.clearAppAccountToken()
            storage.ensureAppAccountToken()
        }
        self.paymentRemoteConfigs = nil
        self.paymentCachedExperiments = [:]
        if currentId != loginResult.appUserId {
            paymentContext.unresolvedVerifiedAppleRevocations.removeAll()
        } else {
            paymentContext.unresolvedVerifiedAppleRevocations.removeValue(forKey: currentId)
        }
        if let base = paymentContext.baseOfferings {
            self.paymentOfferings = base
        }

        let loginVerification = AppActorVerificationResult.from(signatureVerified: loginResult.signatureVerified)
        let verifiedLoginInfo = loginResult.customerInfo.withVerification(loginVerification)

        // Seed customer cache with the snapshot from login
        if let manager = customerManager {
            await manager.seedCacheFromMutation(info: verifiedLoginInfo, eTag: loginResult.customerETag, appUserId: loginResult.appUserId, verified: loginResult.signatureVerified)
            try transition.check()
        }

        paymentContext.customerMutationGeneration &+= 1
        await setCustomerInfoIfIdentityMatches(verifiedLoginInfo, expectedAppUserId: loginResult.appUserId, isMutation: true)
        try transition.check()

        Log.identity.debug("Logged in as \(String(loginResult.appUserId.prefix(8)))…")
        Log.identity.info("👤 Login complete")
        return verifiedLoginInfo
    }

    // MARK: - Logout

    /// Logs out the current user and resets to an anonymous identity.
    ///
    /// 1. Generates a new anonymous `app_user_id`.
    /// 2. Clears user-scoped caches.
    /// 3. Rotates the appAccountToken for the new local identity.
    ///
    /// No server logout request is sent and the SDK does not auto-identify the new
    /// anonymous user. The SDK best-effort syncs automatic profile context for the
    /// new local identity, while `customerInfo` is cleared immediately and will
    /// repopulate on the next explicit customer refresh or receipt-driven update.
    public func logOut() async throws {
        try await withIdentityTransition { transition, storage in
            try await performLogout(storage: storage, transition: transition)
        }
    }

    private func performLogout(storage: any AppActorPaymentStorage, transition: IdentityTransition) async throws {
        // Cannot logout an anonymous user — matches RevenueCat/Adapty behavior.
        // Prevents creating orphan anonymous users on the server.
        guard !isAnonymous else {
            throw AppActorError.validationError("logOut() called on an anonymous user. Use logIn() to switch identity.")
        }

        try await prepareIdentityTransition(storage.ensureAppUserId(), transition: transition)
        try transition.check()

        // Clear user-specific caches on identity switch.
        // Offerings are project-level and preserved across identity changes.
        let currentId = storage.currentAppUserId ?? ""
        // A customer or foreground fetch still in flight for this user would write their cache
        // or fingerprints back after the deletes below.
        let etagMgr = paymentETagManager
        let rcManager = remoteConfigManager
        let expManager = experimentManager
        foregroundTask?.cancel()
        await customerManager?.cancelInFlight()
        try transition.check()
        await invalidateIntroOfferEligibility(forSession: sessionGeneration)
        try transition.check()
        await paymentProcessor?.clearPostedLedger(forAppUserId: currentId.isEmpty ? nil : currentId)
        try transition.check()
        await etagMgr?.clear(.customer(appUserId: currentId))
        await customerManager?.cancelInFlight()
        try transition.check()
        await rcManager?.clearCache(appUserId: currentId)
        try transition.check()
        await expManager?.clearPendingExposures()
        await expManager?.clearCache(appUserId: currentId, clearStickyToken: true)
        try transition.check()
        if !currentId.isEmpty {
            await integrationContextManager?.handleLogout(appUserId: currentId)
            try transition.check()
            storage.setAutomaticProfileContextFingerprint(nil, appUserId: currentId)
            AppActorSubscriptionStatusSyncCoordinator.clearFingerprints(storage: storage, appUserId: currentId)
        }
        self.paymentRemoteConfigs = nil
        self.paymentCachedExperiments = [:]
        paymentContext.unresolvedVerifiedAppleRevocations.removeAll()
        if let base = paymentContext.baseOfferings {
            self.paymentOfferings = base
        }

        // Rotate appAccountToken for the new local identity.
        storage.clearAppAccountToken()

        transition.advance()
        let newAnonymousAppUserId = storage.generateAnonymousAppUserId()
        await integrationContextManager?.setFreshlyMintedAnonymousAppUserId(newAnonymousAppUserId)
        try transition.check()

        storage.ensureAppAccountToken()
        storage.clearLegacyIdentityState()
        storage.setFoldedAnonymousAppUser(nil)
        paymentContext.customerInfoSource = .seed
        paymentContext.customerInfoSourceUserId = nil
        self.customerInfo = .empty

        Log.identity.debug("Logged out. New anonymous ID: \(String((storage.currentAppUserId ?? "nil").prefix(8)))…")
        Log.identity.info("👤 Logout complete")
    }

    // MARK: - Reset

    /// Resets all payment state locally. **No server calls are made.**
    ///
    /// Clears:
    /// - Identity (`app_user_id`, `server_user_id`)
    /// - Disk cache (offerings + customer via ETagManager)
    /// - Last `request_id`
    /// - In-memory user, offerings, and managers
    ///
    /// After calling this, you must call ``AppActor.configure(apiKey:appUserId:options:)``
    /// again before using any payment API.
    ///
    /// This is a **stronger** reset than ``logOut()``, which only switches to an anonymous
    /// user. Use this to fully wipe SDK state (e.g. for a "Reset" button in a test app).
    public func reset() async {
        if let task = paymentContext.resetTask {
            await task.value
            return
        }
        paymentLifecycle = .resetting
        paymentContext.resetCount &+= 1
        let task = Task { @MainActor in
            await self.performReset()
            self.paymentContext.resetTask = nil
        }
        paymentContext.resetTask = task
        await task.value
    }

    private func performReset() async {

        // ── Phase 1: Synchronous — runs before any suspension point ──
        // Remove lifecycle observers FIRST to close the race window where
        // a foreground notification fires during the await phase below and
        // spawns a new Task that writes back stale state.
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers = []

        // ── Phase 2: Cancel + await all tracked tasks ──
        // The ASA task runs independently after configure completes.
        // The foreground task runs ASA retry + sweep + receipt drain + subscription sync + customer refresh.
        // Cancelling a tracked task doesn't reach the managers' shared fetches it may be waiting
        // on (see cancelInFlight()), so reset() cancels/invalidates those too, or the awaits below
        // would last until their retry cycle ends (about 96 s on a stalled network).
        asaTask?.cancel()
        foregroundTask?.cancel()
        paymentContext.startupTask?.cancel()
        stalenessTimerTask?.cancel()
        offeringsPrefetchTask?.cancel()
        profileContextSyncTask?.cancel()
        customerAttributesManager.cancelInFlight()
        await asaManager?.invalidate()
        await customerManager?.cancelInFlight()
        await offeringsManager?.cancelInFlight()
        await remoteConfigManager?.cancelInFlight()
        await asaTask?.value
        await foregroundTask?.value
        await paymentContext.startupTask?.value
        await stalenessTimerTask?.value
        await offeringsPrefetchTask?.value
        await profileContextSyncTask?.value
        asaTask = nil
        foregroundTask = nil
        paymentContext.startupTask = nil
        paymentContext.isRevertingStartup = false
        stalenessTimerTask = nil
        offeringsPrefetchTask = nil
        profileContextSyncTask = nil

        // Stop transaction watcher and payment processor explicitly.
        // The supervisor started them but stop() requires deterministic await.
        await transactionWatcher?.stop()
        await paymentProcessor?.stop()
        transactionWatcher = nil
        paymentProcessor = nil
        let queue = paymentQueueStore as? AppActorAtomicJSONQueueStore
        paymentQueueStore = nil
        onReceiptPipelineEvent = nil

        // Stop purchase intent watcher (iOS 16.4+)
        if #available(iOS 16.4, macOS 14.4, tvOS 16.4, watchOS 9.4, *) {
            if let watcher = purchaseIntentWatcher as? AppActorPurchaseIntentWatcher {
                await watcher.stop()
            }
        }
        purchaseIntentWatcher = nil
        pendingPurchaseIntents.removeAll()
        _onPurchaseIntent = nil
        paymentContext.pendingProductCounts.removeAll()
        paymentContext.deferredPurchaseHandler = nil

        // ── Phase 3: Clear persisted + in-memory state ──
        if let storage = paymentStorage {
            if let outgoingId = storage.currentAppUserId {
                storage.setAutomaticProfileContextFingerprint(nil, appUserId: outgoingId)
                AppActorSubscriptionStatusSyncCoordinator.clearFingerprints(storage: storage, appUserId: outgoingId)
            }
            storage.remove(forKey: AppActorPaymentStorageKey.appUserId)
            storage.remove(forKey: AppActorPaymentStorageKey.lastRequestId)
            storage.clearAppAccountToken()
            storage.setAsaAttributionCompleted(false)
            storage.remove(forKey: AppActorPaymentStorageKey.asaSentOriginalTransactionIds)
            storage.remove(forKey: AppActorPaymentStorageKey.asaInstallDate)
            storage.remove(forKey: AppActorPaymentStorageKey.asaTokenOnlyAttempts)
            storage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
            storage.remove(forKey: AppActorPaymentStorageKey.pendingPurchaseContexts)
            storage.remove(forKey: AppActorPaymentStorageKey.foldedAnonymousAppUser)
            storage.remove(forKey: AppActorPaymentStorageKey.reportedExperimentExposures)
            storage.remove(forKey: AppActorPaymentStorageKey.integrationInstallId)
            storage.remove(forKey: AppActorPaymentStorageKey.integrationMetadata)
            storage.clearLegacyIdentityState()
        }

        await integrationContextManager?.reset()
        integrationContextManager = nil
        AppActorPaymentContext._integrationInstallId = nil

        await experimentManager?.clearCache(appUserId: nil, clearStickyToken: true)
        await paymentETagManager?.clearAll()
        await offeringsManager?.clearCache()

        customerInfo = .empty
        paymentConfig = nil
        paymentClient = nil
        paymentStorage = nil
        paymentOfferings = nil
        paymentContext.baseOfferings = nil
        paymentContext.introEligibilityInvalidationGeneration = 0
        paymentContext.customerMutationGeneration = 0
        paymentContext.customerInfoSource = .seed
        paymentContext.customerInfoSourceUserId = nil
        paymentContext.lastObservedActiveEntitlementKeys = []
        paymentContext.unresolvedVerifiedAppleRevocations.removeAll()
        paymentContext.clearRedemptionRetryKeys()
        paymentContext.isPurchaseInProgress = false
        paymentContext.preparedSessionGeneration = nil
        paymentRemoteConfigs = nil
        paymentCachedExperiments = [:]
        paymentETagManager = nil

        offeringsManager = nil
        customerManager = nil
        remoteConfigManager = nil
        experimentManager = nil
        asaManager = nil
        subscriptionStatusSyncCoordinator = nil
        paymentContext.isForegroundMaintenanceInFlight = false
        customerAttributesManager.resetToDefaultStorage(clearQueue: true)

        queue?.deletePersistedFile()
        for legacyASAFile in ["asa_events.json", "appactor_asa_events.json"] {
            try? FileManager.default.removeItem(
                at: AppActorAtomicJSONQueueStore.defaultDirectory.appendingPathComponent(legacyASAFile)
            )
        }
        AppActorClock.reset()

        // ── Phase 4: State transition complete ──
        isBootstrapComplete = false
        paymentLifecycle = .idle

        Log.sdk.info("Payment reset — call configure() to reconfigure")
    }

    // MARK: - Accessors

    /// The current `app_user_id` when the SDK is configured. Synchronous, no `await` needed.
    public nonisolated var appUserId: String? {
        guard AppActorPaymentContext._lifecycle == .configured else { return nil }
        return AppActorPaymentContext._storage?.currentAppUserId
    }

    /// Whether the current identity is anonymous. Defaults to `true` while not configured.
    public nonisolated var isAnonymous: Bool {
        guard AppActorPaymentContext._lifecycle == .configured else { return true }
        guard let id = AppActorPaymentContext._storage?.currentAppUserId else { return true }
        return id.hasPrefix("appactor-anon-")
    }

    /// The `request_id` from the last server response, for debugging.
    var lastPaymentRequestId: String? {
        paymentStorage?.lastRequestId
    }
}

extension AppActor {
    @MainActor
    final class IdentityTransition {
        private unowned let sdk: AppActor
        private let session: UInt64
        private var identity: UInt64

        init(_ sdk: AppActor) {
            self.sdk = sdk
            session = sdk.sessionGeneration
            identity = sdk.paymentContext.identityGeneration
        }

        func check() throws {
            guard sdk.isSessionCurrent(session) else { throw AppActorError.notConfigured }
            guard sdk.paymentContext.identityGeneration == identity else {
                throw AppActorError.stateChangedDuringOperation
            }
        }

        /// Store reads must also stop during the cache clears before the ID rotates.
        func check(appUserId: String) throws {
            try check()
            guard !sdk.paymentContext.identityGate.busy, sdk.paymentStorage?.currentAppUserId == appUserId else {
                throw AppActorError.stateChangedDuringOperation
            }
        }

        func advance() {
            sdk.paymentContext.identityGeneration &+= 1
            identity = sdk.paymentContext.identityGeneration
        }
    }

}

private extension AppActor {
    func withIdentityTransition<Result: Sendable>(
        _ operation: (IdentityTransition, any AppActorPaymentStorage) async throws -> Result
    ) async throws -> Result {
        guard paymentLifecycle == .configured else { throw AppActorError.notConfigured }
        let session = sessionGeneration
        let gate = paymentContext.identityGate
        try await gate.acquire()
        defer { gate.release() }
        try Task.checkCancellation()
        guard isSessionCurrent(session), let storage = paymentStorage else { throw AppActorError.notConfigured }

        // Read the identity after acquiring the gate: the previous login may have changed it.
        let transition = IdentityTransition(self)
        let watcher = transactionWatcher
        await watcher?.beginIdentityTransition(appUserId: storage.ensureAppUserId())
        let result: Result
        do {
            try transition.check()
            result = try await operation(transition, storage)
            try transition.check()
        } catch {
            if watcher === transactionWatcher { await watcher?.endIdentityTransition() }
            throw error
        }
        await watcher?.endIdentityTransition()
        try transition.check()
        if let id = storage.currentAppUserId { scheduleAutomaticProfileContextSync(appUserId: id) }
        return result
    }

    func prepareIdentityTransition(_ currentId: String, transition: IdentityTransition) async throws {
        await paymentProcessor?.drainAll()
        try transition.check()
        try await flushCustomerAttributesBestEffortBeforeIdentityTransition(appUserId: currentId)
        try transition.check()
    }

    func flushCustomerAttributesBestEffortBeforeIdentityTransition(appUserId: String) async throws {
        do {
            try await customerAttributesManager.flush(appUserId: appUserId)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.customer.warn("Customer attribute flush failed during identity transition; continuing with queued mutations")
        }
    }
}

extension AppActor {
    func scheduleAutomaticProfileContextSync(appUserId: String) {
        profileContextSyncTask?.cancel()
        profileContextSyncTask = Task { [weak self] in
            guard let self else { return }
            await self.syncAutomaticProfileContextBestEffort(appUserId: appUserId)
        }
    }

    private func syncAutomaticProfileContextBestEffort(appUserId: String) async {
        guard !Task.isCancelled, paymentStorage?.currentAppUserId == appUserId else { return }
        do {
            try await collectAutomaticProfileContextIfCurrent(appUserId: appUserId)
        } catch is CancellationError {
            return
        } catch {
            Log.customer.warn(
                "Automatic profile context sync failed; continuing with queued retry: \(error.localizedDescription)"
            )
        }
    }
}
