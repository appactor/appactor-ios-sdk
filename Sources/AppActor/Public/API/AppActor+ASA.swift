import Foundation

// MARK: - ASA Public API

extension AppActor {

    // MARK: - Enable

    /// Enables Apple Search Ads attribution tracking.
    ///
    /// Must be called **after** `configure()` has returned. Calling before
    /// configuration throws ``AppActorError/notConfigured``.
    /// Attribution uses the current local app user ID immediately.
    /// Calling more than once is a no-op.
    ///
    /// The attribution task runs in the background and does **not** block this call.
    ///
    /// ```swift
    /// try await AppActor.configure(apiKey: "pk_YOUR_PUBLIC_API_KEY")
    /// try AppActor.shared.enableAppleSearchAdsTracking()
    /// ```
    ///
    /// - Parameter options: ASA configuration (optional; defaults perform server-authoritative install attribution).
    /// - Throws: ``AppActorError/notConfigured`` if the SDK is not configured.
    public func enableAppleSearchAdsTracking(options: AppActorASAOptions = .init()) throws {
        guard paymentLifecycle == .configured,
              let client = paymentClient, let storage = paymentStorage else {
            throw AppActorError.notConfigured
        }
        guard asaManager == nil else {
            Log.attribution.warn("enableAppleSearchAdsTracking() already enabled — ignored.")
            return
        }

        let manager = AppActorASAManager(
            client: client,
            storage: storage,
            options: options,
            sdkVersion: AppActorSDK.version
        )
        self.asaManager = manager
        Log.attribution.debug("📊 ASA tracking enabled (debugMode: \(options.debugMode))")

        startAttributionTask(manager)
    }

    func startAttributionTask(_ manager: AppActorASAManager) {
        asaTask = Task { @MainActor [weak self] in
            defer { if self?.asaManager === manager { self?.asaTask = nil } }
            guard !Task.isCancelled else { return }
            let asaStart = CFAbsoluteTimeGetCurrent()
            await manager.performAttributionIfNeeded()
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - asaStart) * 1000)
            Log.attribution.debug("  ⏱ ASA: \(elapsed) ms")
        }
    }

    // MARK: - Diagnostics

    /// Returns a point-in-time snapshot of all ASA (Apple Search Ads) state.
    ///
    /// Returns `nil` if ASA is not enabled.
    public func asaDiagnostics() async -> AppActorASADiagnostics? {
        guard let manager = asaManager else { return nil }
        return await manager.diagnostics()
    }

    // MARK: - Keychain State

    /// Whether this is the first install on this physical device (Keychain-based).
    ///
    /// Returns `true` if no Keychain entry exists (first launch after fresh install).
    /// Persists across uninstall/reinstall on the same device.
    public nonisolated var asaFirstInstallOnDevice: Bool {
        AppActorASAKeychainHelper.firstInstallOnDevice
    }

    /// Whether this is the first install on this Apple account (iCloud Keychain synced).
    ///
    /// Returns `true` if no Keychain entry exists.
    /// Syncs across devices on the same Apple account via iCloud Keychain.
    public nonisolated var asaFirstInstallOnAccount: Bool {
        AppActorASAKeychainHelper.firstInstallOnAccount
    }

}
