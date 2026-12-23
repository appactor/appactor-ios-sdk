import Foundation

// MARK: - Integrations Public API

extension AppActor {

    /// Sets the consent decision for an integration identifier purpose.
    public func setIntegrationConsent(
        _ purpose: AppActorIntegrationConsentPurpose,
        decision: AppActorIntegrationConsentDecision
    ) async throws {
        let context = try captureIntegrationCallContext()
        try await context.manager.setConsent(
            purpose: purpose,
            decision: decision,
            appUserId: context.appUserId,
            isAnonymous: context.isAnonymous,
            isCurrent: context.isCurrent
        )
    }

    /// Sets a single developer-settable integration identifier.
    ///
    /// Requires prior granted consent for the identifier's purpose.
    public func setIntegrationIdentifier(
        _ identifier: AppActorIntegrationIdentifier,
        value: String
    ) async throws {
        try await setIntegrationIdentifiers([identifier: value])
    }

    /// Sets multiple developer-settable integration identifiers atomically in batches.
    ///
    /// Requires prior granted consent for each identifier's purpose.
    public func setIntegrationIdentifiers(
        _ identifiers: [AppActorIntegrationIdentifier: String]
    ) async throws {
        let context = try captureIntegrationCallContext()
        try await context.manager.setIdentifiers(
            identifiers,
            appUserId: context.appUserId,
            isAnonymous: context.isAnonymous,
            isCurrent: context.isCurrent
        )
    }

    /// Clears a developer-settable integration identifier.
    ///
    /// Does not require consent or a value.
    public func clearIntegrationIdentifier(
        _ identifier: AppActorIntegrationIdentifier
    ) async throws {
        let context = try captureIntegrationCallContext()
        try await context.manager.clearIdentifier(
            identifier,
            appUserId: context.appUserId,
            isAnonymous: context.isAnonymous,
            isCurrent: context.isCurrent
        )
    }

    /// Opt-in collection of eligible Apple device identifiers (`idfa` and `idfv`).
    ///
    /// Never prompts for ATT authorization. Reads `idfa` only when `advertising` consent
    /// is granted and ATT status is `.authorized`; reads `idfv` only when `attribution`
    /// consent is granted. No-op when neither identifier is eligible.
    ///
    /// Host apps calling this method with ATT authorized for ad-network tracking must declare
    /// `NSPrivacyTracking`, the relevant tracking domains, and App Store privacy nutrition labels
    /// in the host app's own privacy manifest.
    public func collectDeviceIdentifiers() async throws {
        let context = try captureIntegrationCallContext()
        try await context.manager.collectDeviceIdentifiers(
            appUserId: context.appUserId,
            isAnonymous: context.isAnonymous,
            isCurrent: context.isCurrent
        )
    }

    // MARK: - Internal Accessors

    var integrationContextManager: AppActorIntegrationContextManager? {
        get { paymentContext.integrationContextManager }
        set { paymentContext.integrationContextManager = newValue }
    }

    /// Pure non-blocking read of the cached `integrationInstallId` for receipt payloads.
    nonisolated func currentIntegrationInstallId() -> String? {
        AppActorPaymentContext._integrationInstallId
    }

    private func captureIntegrationCallContext() throws -> (
        manager: AppActorIntegrationContextManager,
        appUserId: String,
        isAnonymous: Bool,
        isCurrent: @Sendable () async -> Bool
    ) {
        guard paymentLifecycle == .configured,
              let manager = integrationContextManager,
              let storage = paymentStorage else {
            throw AppActorError.notConfigured
        }
        let appUserId = storage.ensureAppUserId()
        let isAnon = storage.isCurrentAppUserIdAnonymous
        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        let isCurrent: @Sendable () async -> Bool = { @MainActor [weak self] in
            guard let self else { return false }
            return self.isSessionCurrent(session)
                && self.paymentContext.identityGeneration == identity
                && self.paymentStorage?.currentAppUserId == appUserId
        }
        return (manager: manager, appUserId: appUserId, isAnonymous: isAnon, isCurrent: isCurrent)
    }
}
