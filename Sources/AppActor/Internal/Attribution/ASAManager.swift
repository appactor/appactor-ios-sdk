import Foundation

/// Coordinates server-authoritative Apple Search Ads attribution tracking.
///
/// Manages one-time install attribution via `AAAttribution.attributionToken()` +
/// `POST /v1/asa/attribution`. Apple AdServices resolution and purchase attribution
/// are handled server-side.
///
/// Created when `enableAppleSearchAdsTracking()` is called.
/// Lifecycle is managed by `AppActor+Payment.swift`.
///
/// Actor isolation guarantees:
/// - No data races on mutable state (`isPerformingAttribution`)
/// - Re-entrancy guard prevents overlapping calls at `await` suspension points
actor AppActorASAManager {

    struct KeychainBridge: Sendable {
        let firstInstallOnDevice: @Sendable () -> Bool
        let firstInstallOnAccount: @Sendable () -> Bool
        let markAttributionCompleted: @Sendable () -> Void

        static let live = KeychainBridge(
            firstInstallOnDevice: { AppActorASAKeychainHelper.firstInstallOnDevice },
            firstInstallOnAccount: { AppActorASAKeychainHelper.firstInstallOnAccount },
            markAttributionCompleted: { AppActorASAKeychainHelper.markAttributionCompleted() }
        )
    }

    private let client: any AppActorPaymentClientProtocol
    private let storage: any AppActorPaymentStorage
    private let tokenProvider: any AppActorASATokenProviderProtocol
    private let options: AppActorASAOptions
    private let sdkVersion: String
    private let keychain: KeychainBridge
    private let sleep: @Sendable (UInt64) async throws -> Void

    /// Maximum attribution retry attempts for transient failures.
    private static let maxAttributionAttempts = 3

    /// Re-entrancy guard to prevent overlapping calls.
    /// Actor isolation ensures check-and-set is atomic (no `await` between guard and flag set).
    private var isPerformingAttribution = false

    /// Set by `invalidate()` when the owning SDK session resets so in-flight calls
    /// never persist completion or install-date state after `reset()` wipes storage.
    private var isInvalidated = false

    private var isCancelledOrInvalidated: Bool {
        isInvalidated || Task.isCancelled
    }

    init(
        client: any AppActorPaymentClientProtocol,
        storage: any AppActorPaymentStorage,
        tokenProvider: any AppActorASATokenProviderProtocol = AppActorASALiveTokenProvider(),
        options: AppActorASAOptions,
        sdkVersion: String,
        keychain: KeychainBridge = .live,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.client = client
        self.storage = storage
        self.tokenProvider = tokenProvider
        self.options = options
        self.sdkVersion = sdkVersion
        self.keychain = keychain
        self.sleep = sleep
    }

    /// Marks this manager invalidated so any suspended attribution call exits without writing
    /// to storage or Keychain after `AppActor.reset()`.
    func invalidate() {
        isInvalidated = true
    }

    // MARK: - Attribution

    /// Performs ASA attribution if not already completed for this install.
    ///
    /// Flow:
    /// 1. Get attribution token from AdServices (`AAAttribution.attributionToken()`).
    /// 2. Validate a local app user ID exists.
    /// 3. Build request with token + device/install metadata (`firstInstallOnDevice`, `firstInstallOnAccount`, `installDate`).
    /// 4. POST `/v1/asa/attribution` with backoff retry for transient failures (`5xx`, `429`, network):
    ///    - On HTTP 200 with `status == "ok"` (`attributed`, `organic`, or `unresolved`) → mark completed.
    ///    - On permanent backend failure (`isPermanentClientError`) → mark completed to avoid infinite retries.
    ///    - On token provider error or exhausted transient retries → defer to next launch.
    @discardableResult
    func performAttributionIfNeeded() async -> AppActorASAAttributionResult? {
        guard !isCancelledOrInvalidated else { return nil }

        // [M1] Re-entrancy guard: prevents duplicate POSTs if called concurrently
        guard !isPerformingAttribution else {
            if options.debugMode {
                Log.attribution.debug("Attribution already in-flight, skipping.")
            }
            return nil
        }
        isPerformingAttribution = true
        defer { isPerformingAttribution = false }

        guard !storage.asaAttributionCompleted else {
            Log.attribution.info("Attribution already completed, skipping.")
            return nil
        }

        // 1. Get attribution token (tri-state: token / unavailable / error)
        let tokenResult = await tokenProvider.attributionToken()
        guard !isCancelledOrInvalidated else {
            Log.attribution.debug("Attribution cancelled/invalidated after token fetch.")
            return nil
        }

        let token: String
        switch tokenResult {
        case .token(let t):
            token = t
        case .unavailable:
            // Platform doesn't support ASA → mark organic
            Log.attribution.info("No attribution token available (unsupported platform), marking as completed (organic).")
            guard persistAttributionCompleted() else { return nil }
            return nil
        case .error(let error):
            if error is CancellationError || isCancelledOrInvalidated {
                Log.attribution.debug("Attribution token fetch cancelled.")
                return nil
            }
            // Transient AdServices error → do NOT mark completed, retry on next launch
            Log.attribution.warn("Attribution token fetch error, deferring to next launch: \(error.localizedDescription)")
            return nil
        }

        if options.debugMode {
            Log.attribution.debug("Got attribution token.")
        }

        // 2. Require only a local app user ID under the RC-style identity model.
        guard !isCancelledOrInvalidated else { return nil }
        guard let userId = storage.currentAppUserId else {
            Log.attribution.info("App user ID unavailable, deferring ASA attribution.")
            return nil
        }

        // 3. Build request once — userId is captured once and NOT re-read during retries.
        let request = AppActorASAAttributionRequest(
            userId: userId,
            attributionToken: token,
            osVersion: AppActorAutoDeviceInfo.osVersion,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            libVersion: sdkVersion,
            firstInstallOnDevice: keychain.firstInstallOnDevice(),
            firstInstallOnAccount: keychain.firstInstallOnAccount(),
            installDate: storage.asaInstallDate
        )

        if options.debugMode {
            let firstInstallOnDevice = request.firstInstallOnDevice.map(String.init(describing:)) ?? "n/a"
            let firstInstallOnAccount = request.firstInstallOnAccount.map(String.init(describing:)) ?? "n/a"
            Log.attribution.debug("→ POST /v1/asa/attribution | tokenPresent: true, osVersion: \(request.osVersion ?? "n/a"), appVersion: \(request.appVersion ?? "n/a"), libVersion: \(request.libVersion ?? "n/a"), firstInstallOnDevice: \(firstInstallOnDevice), firstInstallOnAccount: \(firstInstallOnAccount), installDate: \(request.installDate ?? "n/a")")
        }

        // 4. POST with retry for transient failures
        var lastRetryAfter: TimeInterval? = nil
        for attempt in 0..<Self.maxAttributionAttempts {
            guard !isCancelledOrInvalidated else {
                Log.attribution.debug("Attribution cancelled or invalidated.")
                return nil
            }

            if attempt > 0 {
                let delay = Self.backoffDelay(attempt: attempt, retryAfter: lastRetryAfter)
                lastRetryAfter = nil // consumed
                if options.debugMode {
                    Log.attribution.debug("Attribution retry \(attempt)/\(Self.maxAttributionAttempts - 1) after \(String(format: "%.1f", delay))s")
                }
                do {
                    try await sleep(UInt64(delay * 1_000_000_000))
                } catch {
                    Log.attribution.debug("Attribution cancelled during backoff.")
                    return nil
                }
                guard !isCancelledOrInvalidated else {
                    Log.attribution.debug("Attribution cancelled/invalidated after backoff.")
                    return nil
                }
            }

            do {
                let response = try await client.postASAAttribution(request)
                guard !isCancelledOrInvalidated else {
                    Log.attribution.debug("Attribution cancelled/invalidated after POST.")
                    return nil
                }

                Log.attribution.info("← 200 /v1/asa/attribution | status: \(response.status), attributionStatus: \(response.attribution.attributionStatus)")

                guard response.status == "ok" else {
                    Log.attribution.warn("Attribution response status: \(response.status), treating as transient error.")
                    continue
                }

                // Backend handles Apple resolution (including async retries for `unresolved`),
                // so any `status == "ok"` completes the client's attribution upload.
                guard persistAttributionCompleted() else { return nil }
                let result = AppActorASAAttributionResult(dto: response.attribution)
                Log.attribution.info("Attribution completed: \(result.attributionStatus)")
                return result

            } catch let error as AppActorError {
                guard !isCancelledOrInvalidated else {
                    Log.attribution.debug("Attribution cancelled/invalidated during error handling.")
                    return nil
                }
                Log.attribution.error("← ERROR /v1/asa/attribution | HTTP \(error.httpStatus ?? 0), kind: \(error.kind), message: \(error.localizedDescription)")
                // Only mark completed on definitive 4xx client errors (not 429)
                if error.isPermanentClientError {
                    Log.attribution.error("Attribution permanent error (\(error.httpStatus ?? 0)): \(error.localizedDescription)")
                    _ = persistAttributionCompleted()
                    return nil
                }

                // Capture server retryAfter for next backoff
                lastRetryAfter = error.retryAfterSeconds

                // Transient (network, 5xx, 429, decoding, signature) — retry
                Log.attribution.warn("Attribution transient error (attempt \(attempt + 1)): \(error.localizedDescription)")
                continue

            } catch is CancellationError {
                Log.attribution.debug("Attribution cancelled.")
                return nil
            } catch let urlError as URLError where urlError.code == .cancelled {
                Log.attribution.debug("Attribution cancelled (URLError).")
                return nil
            } catch {
                guard !isCancelledOrInvalidated else {
                    Log.attribution.debug("Attribution cancelled/invalidated during error handling.")
                    return nil
                }
                // Unknown error — treat as transient
                Log.attribution.warn("Attribution error (attempt \(attempt + 1)): \(error.localizedDescription)")
                continue
            }
        }

        // All retries exhausted — do NOT mark completed, will retry on next bootstrap/foreground
        Log.attribution.warn("Attribution failed after \(Self.maxAttributionAttempts) attempts, will retry on next launch.")
        return nil
    }

    private func persistAttributionCompleted() -> Bool {
        guard !isCancelledOrInvalidated else { return false }
        storage.setAsaAttributionCompleted(true)
        keychain.markAttributionCompleted()
        return true
    }

    // MARK: - Diagnostics

    /// Returns a point-in-time snapshot of all ASA state for debugging.
    func diagnostics() -> AppActorASADiagnostics {
        AppActorASADiagnostics(
            attributionCompleted: storage.asaAttributionCompleted,
            pendingPurchaseEventCount: 0,
            debugMode: options.debugMode
        )
    }

    // MARK: - Backoff

    /// Maximum backoff delay (caps both computed and server-provided retryAfter).
    private static let maxBackoffDelay: TimeInterval = 120.0

    /// Exponential backoff with jitter for retry attempts.
    /// Honors server-provided retryAfter when available and larger than computed backoff,
    /// capped at `maxBackoffDelay`.
    private static func backoffDelay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let base = min(pow(2.0, Double(attempt)), 30.0)
        let jitter = Double.random(in: 0..<base)
        let computed = base + jitter
        if let retryAfter, retryAfter > computed {
            return min(retryAfter, maxBackoffDelay)
        }
        return computed
    }
}
