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
        experimentManager: AppActorExperimentManager? = nil,
        paymentQueueStore: AppActorPaymentQueueStoreProtocol? = nil,
        silentSyncFetcher: (any AppActorStoreKitSilentSyncFetcherProtocol)? = nil,
        integrationProofStore: (any AppActorIntegrationProofStore)? = nil,
        integrationQueueStore: (any AppActorIntegrationQueueBlobStore)? = nil,
        deviceIdentifierProvider: (any AppActorDeviceIdentifierProvider)? = nil
    ) {
        paymentLifecycle = .configured
        let storage = AppActorProjectStorage.open(base: storage, apiKey: config.apiKey)
        _ = storage.asaInstallDate
        let etagManager = etagManager ?? AppActorETagManager()
        self.paymentETagManager = etagManager

        self.paymentConfig = config
        self.paymentStorage = storage
        self.paymentClient = client
        self.experimentManager = experimentManager ?? AppActorExperimentManager(
            client: client,
            etagManager: etagManager,
            storage: storage,
            apiKey: config.apiKey
        )

        self.offeringsManager = offeringsManager ?? AppActorOfferingsManager(client: client, etagManager: etagManager, experiments: self.experimentManager)
        self.paymentOfferings = nil
        self.remoteConfigManager = remoteConfigManager ?? AppActorRemoteConfigManager(client: client, etagManager: etagManager, experiments: self.experimentManager)
        self.paymentRemoteConfigs = nil
        self.paymentCachedExperiments = [:]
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
        let resolvedAppUserId = storage.resolveAppUserId(explicit: config.appUserId)
        let freshlyMintedAnonymousId: String? = (resolvedAppUserId != previousAppUserId && storage.isCurrentAppUserIdAnonymous)
            ? resolvedAppUserId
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
