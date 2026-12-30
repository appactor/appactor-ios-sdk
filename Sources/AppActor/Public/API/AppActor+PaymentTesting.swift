import Foundation

// MARK: - Payment Testing Configuration

extension AppActor {

    /// Configures payment with a custom client (for testing).
    func configureForTesting(
        config: AppActorPaymentConfiguration,
        client: AppActorPaymentClientProtocol,
        storage: AppActorPaymentStorage,
        etagManager: AppActorETagManager? = nil,
        offeringsManager: AppActorOfferingsManager? = nil,
        customerManager: AppActorCustomerManager? = nil,
        remoteConfigManager: AppActorRemoteConfigManager? = nil,
        paymentQueueStore: AppActorPaymentQueueStoreProtocol? = nil,
        silentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)? = nil,
        integrationProofStore: (any AppActorIntegrationProofStore)? = nil,
        integrationQueueStore: (any AppActorIntegrationQueueBlobStore)? = nil,
        deviceIdentifierProvider: (any AppActorDeviceIdentifierProvider)? = nil,
        directory: URL? = nil
    ) {
        paymentLifecycle = .configured
        let storage = AppActorProjectStorage.open(base: storage, apiKey: config.apiKey)
        _ = storage.asaInstallDate
        let etagManager = etagManager ?? AppActorETagManager()
        self.paymentETagManager = etagManager

        self.paymentConfig = config
        self.paymentStorage = storage
        self.paymentClient = client
        self.paymentContext.identityTokenProvider = config.options.identityTokenProvider
        client.setIdentityTokenProvider(config.options.identityTokenProvider)
        let installIdStore = AppActorInstallIdStore(apiKey: config.apiKey, baseDirectory: directory)
        paymentContext.installIdStore = installIdStore
        AppActorPaymentContext._installIdStore = installIdStore

        self.offeringsManager = offeringsManager ?? AppActorOfferingsManager(client: client, etagManager: etagManager)
        self.paymentOfferings = nil
        self.remoteConfigManager = remoteConfigManager ?? AppActorRemoteConfigManager(client: client, etagManager: etagManager)
        self.paymentRemoteConfigs = nil
        self.customerManager = customerManager ?? AppActorCustomerManager(
            client: client,
            etagManager: etagManager,
            entitlementChecker: AppActorStoreKitEntitlementChecker(storage: storage)
        )

        // Payment pipeline for testing
        let queueStore = paymentQueueStore ?? AppActorAtomicJSONQueueStore()
        let processor = makePaymentProcessor(store: queueStore, client: client)
        let storeKitFetcher = silentSyncFetcher ?? AppActorStoreKitSilentSyncFetcher()
        // Tests skip bootstrap, so eagerly establish the local identity now.
        let previousAppUserId = storage.currentAppUserId
        let resolvedAppUserId = storage.resolveAppUserIdWithOrigin(explicit: config.appUserId)
        let freshlyMintedAnonymousId: String? = resolvedAppUserId.didMintAnonymous
            ? resolvedAppUserId.appUserId
            : nil
        let seededInstallId = AppActorIntegrationContextManager.seedCachedInstallId(in: storage)
        AppActorPaymentContext._integrationInstallId = seededInstallId
        self.integrationContextManager = AppActorIntegrationContextManager(
            apiKey: config.apiKey,
            environmentOverride: config.options.integrationEnvironment,
            storage: storage,
            client: client,
            proofStore: integrationProofStore,
            queueBlobStore: integrationQueueStore ?? InMemoryIntegrationQueueBlobStore(),
            silentSyncFetcher: storeKitFetcher,
            deviceIdentifierProvider: deviceIdentifierProvider ?? SystemDeviceIdentifierProvider(),
            freshlyMintedAnonymousAppUserId: freshlyMintedAnonymousId
        )
        self.paymentQueueStore = queueStore
        self.paymentProcessor = processor
        self.transactionWatcher = AppActorTransactionWatcher(
            processor: processor,
            storage: storage,
            silentSyncFetcher: storeKitFetcher,
            integrationInstallIdProvider: { AppActorPaymentContext._integrationInstallId }
        )
        self.storeKitSilentSyncFetcher = storeKitFetcher
        self.subscriptionStatusSyncCoordinator = AppActorSubscriptionStatusSyncCoordinator(storage: storage)

        self.asaManager = nil

        self.customerAttributesManager.updateDependencies(
            storage: storage, client: client, previousAppUserId: previousAppUserId
        )
        storage.ensureAppAccountToken()
        storage.clearLegacyIdentityState()
        self.isBootstrapComplete = true

        // Watcher setup and bootstrap handled by runStartupSequence().
        // Instance configureForTesting doesn't run startup — caller manages lifecycle.
    }

}
