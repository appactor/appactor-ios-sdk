import Foundation

extension AppActor {
    // MARK: - Identity Token Provider

    /// Configures or clears the provider ID token (JWT) callback used for authenticated requests
    /// and JWT-based ``logInWithIdentityToken()``.
    ///
    /// Pass `nil` to clear the provider and fall back to API-key-only authentication.
    public func setIdentityTokenProvider(_ provider: AppActorIdentityTokenProvider?) {
        paymentContext.identityTokenProvider = provider
        paymentClient?.setIdentityTokenProvider(provider)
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

    /// Logs in using the configured `identityTokenProvider` JWT without specifying a manual app user ID.
    /// The server verifies the token and returns the canonical `appUserId` (matching Web direct purchases).
    @discardableResult
    public func logInWithIdentityToken() async throws -> AppActorCustomerInfo {
        try await withIdentityTransition { transition, storage in
            guard let client = paymentClient else { throw AppActorError.notConfigured }
            guard let provider = paymentContext.identityTokenProvider else {
                throw AppActorError.validationError("logInWithIdentityToken() requires an identityTokenProvider to be configured.")
            }
            guard let prefetchedToken = try await AppActorPaymentClient.fetchInitialIdentityToken(
                using: provider,
                path: "/v1/payment/login"
            ) else {
                throw AppActorError.validationError("logInWithIdentityToken() requires identityTokenProvider to return a non-empty token.")
            }
            try transition.check()
            return try await performLogin(
                nil,
                prefetchedIdentityToken: prefetchedToken,
                client: client,
                storage: storage,
                transition: transition
            )
        }
    }

    private func performLogin(
        _ newAppUserId: String?,
        prefetchedIdentityToken: String? = nil,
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

        try await prepareIdentityTransition(currentId, transition: transition)
        try transition.check()
        let loginResult = try await client.login(request, prefetchedIdentityToken: prefetchedIdentityToken)
        try transition.check()

        // The previous user's caches go only now that the login succeeded; a failed one leaves
        // them as they were. They go before the switch, so nothing reads them under the new ID,
        // and before the seed, which a logIn to the ID already in use would otherwise lose.
        // Captured so that a reset() during these awaits can't point them at the next session.
        let etagMgr = paymentETagManager
        let rcManager = remoteConfigManager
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
        }

        // Track request_id
        storage.setLastRequestId(loginResult.requestId)

        // Overwrite local identity; invalidate the cached screens snapshot until customerInfo agrees.
        transition.advance()
        storage.setAppUserId(loginResult.appUserId)
        Self.clearCachedScreensConfigurationSnapshot()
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
        refreshCachedScreensConfigurationSnapshot()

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
        // Cannot log out an anonymous user; prevents creating orphan anonymous users on the server.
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
        if !currentId.isEmpty {
            await integrationContextManager?.handleLogout(appUserId: currentId)
            try transition.check()
            storage.setAutomaticProfileContextFingerprint(nil, appUserId: currentId)
            AppActorSubscriptionStatusSyncCoordinator.clearFingerprints(storage: storage, appUserId: currentId)
        }
        self.paymentRemoteConfigs = nil
        paymentContext.unresolvedVerifiedAppleRevocations.removeAll()
        if let base = paymentContext.baseOfferings {
            self.paymentOfferings = base
        }

        // Rotate appAccountToken for the new local identity.
        storage.clearAppAccountToken()

        transition.advance()
        let newAnonymousAppUserId = storage.generateAnonymousAppUserId()
        Self.clearCachedScreensConfigurationSnapshot()
        await integrationContextManager?.setFreshlyMintedAnonymousAppUserId(newAnonymousAppUserId)
        try transition.check()

        storage.ensureAppAccountToken()
        storage.clearLegacyIdentityState()
        storage.setFoldedAnonymousAppUser(nil)
        paymentContext.customerInfoSource = .seed
        paymentContext.customerInfoSourceUserId = nil
        self.customerInfo = .empty
        refreshCachedScreensConfigurationSnapshot()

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
        let outgoingApiKey = paymentConfig?.apiKey

        // Remove lifecycle observers before any suspension point.
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers = []

        // Cancel and await tracked tasks and shared in-flight manager fetches.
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

        // Clear persisted and in-memory state.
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
            storage.remove(forKey: AppActorPaymentStorageKey.knownCustomerAttributes)
            storage.remove(forKey: AppActorPaymentStorageKey.pendingPurchaseContexts)
            storage.remove(forKey: AppActorPaymentStorageKey.foldedAnonymousAppUser)
            storage.remove(forKey: AppActorPaymentStorageKey.integrationInstallId)
            storage.remove(forKey: AppActorPaymentStorageKey.integrationMetadata)
            storage.clearLegacyIdentityState()
        }

        await integrationContextManager?.reset()
        integrationContextManager = nil
        AppActorPaymentContext._integrationInstallId = nil
        // Core installId stays persisted on disk (project-scoped, device-scoped, noBackup).
        paymentContext.installIdStore = nil
        AppActorPaymentContext._installIdStore = nil

        await paymentETagManager?.clearAll()
        await offeringsManager?.clearCache()

        customerInfo = .empty
        paymentContext.identityTokenProvider = nil
        paymentClient?.setIdentityTokenProvider(nil)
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
        paymentContext.startupConfigureMs = 0
        paymentRemoteConfigs = nil
        paymentETagManager = nil

        offeringsManager = nil
        customerManager = nil
        remoteConfigManager = nil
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
        await Self.resetScreensState(apiKey: outgoingApiKey)
        AppActorClock.reset()

        // Transition lifecycle back to idle.
        isBootstrapComplete = false
        paymentLifecycle = .idle

        Log.sdk.info("Payment reset — call configure() to reconfigure")
    }

    // MARK: - Accessors

    /// Whether the SDK is currently configured. Synchronous, no `await` needed.
    public nonisolated var isConfigured: Bool {
        AppActorPaymentContext._lifecycle == .configured
    }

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

    /// The project-scoped, backup-excluded device `installId` for internal SDK modules.
    @_spi(AppActorInternal)
    public nonisolated var installId: String? {
        guard AppActorPaymentContext._lifecycle == .configured else { return nil }
        return AppActorPaymentContext._installIdStore?.installId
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
            sdk.finishLaunchCustomer(.failure(AppActorError.stateChangedDuringOperation))
            sdk.paymentContext.queuedLaunchReceipt = nil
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
