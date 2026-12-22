import Foundation

// MARK: - Experiments (A/B Testing) Public API

extension AppActor {

    /// Resolves the user's standing in an experiment (context-cached batch, network evaluate on miss,
    /// encrypted disk fallback offline).
    ///
    /// Never `nil`: when the user is not in the experiment the result reports
    /// `isEnrolled == false`, `variantKey == nil`, and every typed getter returns its default.
    /// If enrolled with an explicit exposure requirement (`exposureMode == "explicit"`,
    /// `shouldReportExposure == true`, and not holdout), a deduplicated exposure event is
    /// reported asynchronously in the background.
    public func experiment(_ experimentKey: String) async throws -> AppActorExperiment {
        AppActorExperiment(
            experimentKey: experimentKey,
            assignment: try await getExperimentAssignment(experimentKey: experimentKey)
        )
    }

    /// Evaluates all experiments (`POST /v1/experiments/evaluate`) during bootstrap and applies any
    /// offering target override onto ``cachedOfferings`` without emitting premature exposures.
    func refreshExperimentsForBootstrap() async throws {
        let assignments = try await guardedRead { appUserId in
            guard let manager = self.experimentManager, let appUserId else {
                throw AppActorError.notConfigured
            }
            let batch = try await manager.evaluateAll(
                appUserId: appUserId,
                appVersion: AppActorAutoDeviceInfo.appVersion,
                country: Self.experimentDeviceCountryCode,
                activeEntitlementKeys: self.customerInfo.activeEntitlementKeys
            )
            return (batch, await manager.lastRequestId)
        } publish: { batch in
            self.paymentCachedExperiments = batch
        }
        await applyExperimentOverrideToCachedOfferings(using: assignments)
    }

    /// Fetches the raw assignment for the given key from the current evaluation batch.
    ///
    /// Prefer ``experiment(_:)``, which wraps this in a non-optional ``AppActorExperiment``
    /// with typed accessors.
    public func getExperimentAssignment(
        experimentKey: String
    ) async throws -> AppActorExperimentAssignment? {
        let result: (assignment: AppActorExperimentAssignment?, batch: [String: AppActorExperimentAssignment], appUserId: String?) = try await guardedRead { appUserId in
            guard let manager = self.experimentManager, let appUserId else { throw AppActorError.notConfigured }
            let batch = try await manager.evaluateAll(
                appUserId: appUserId,
                appVersion: AppActorAutoDeviceInfo.appVersion,
                country: Self.experimentDeviceCountryCode,
                activeEntitlementKeys: self.customerInfo.activeEntitlementKeys
            )
            return ((batch[experimentKey], batch, appUserId), await manager.lastRequestId)
        } publish: { resolved in
            self.paymentCachedExperiments = resolved.batch
        }
        if let assignment = result.assignment {
            scheduleAutoExposureReportIfNeeded(assignment, expectedAppUserId: result.appUserId)
        }
        return result.assignment
    }

    /// Reports a cached explicit assignment without evaluating or enrolling the user.
    /// Returns false on a cache miss, a holdout, a duplicate, or a failed delivery.
    /// Transient delivery failures are queued for retry.
    @discardableResult
    public func trackExposure(experimentKey: String) async throws -> Bool {
        guard !experimentKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppActorError.validationError("experimentKey must not be blank")
        }
        guard paymentLifecycle == .configured, let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else { throw AppActorError.notConfigured }
        let session = sessionGeneration
        let batch = await manager.loadCachedBatch(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode,
            activeEntitlementKeys: customerInfo.activeEntitlementKeys
        )
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId,
              let assignment = batch?[experimentKey] else { return false }
        return try await manager.reportExposureIfNeeded(assignment: assignment, appUserId: appUserId)
    }

    /// Reports an explicit assignment for the current user, once per enrollment.
    /// Returns false if skipped or delivery fails. Transient failures are queued for retry.
    @discardableResult
    public func trackExposure(assignment: AppActorExperimentAssignment) async throws -> Bool {
        guard paymentLifecycle == .configured, let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else { throw AppActorError.notConfigured }
        return try await manager.reportExposureIfNeeded(assignment: assignment, appUserId: appUserId)
    }

    // MARK: - Internal Integration Helpers

    /// Warm-loads cached experiment assignments from disk synchronously at configure time (zero network).
    func seedExperimentsFromCacheOnLaunch() async {
        guard paymentLifecycle == .configured,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            return
        }
        if let batch = await manager.seedFromDiskCache(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode,
            activeEntitlementKeys: customerInfo.activeEntitlementKeys
        ), experimentManager === manager, paymentStorage?.currentAppUserId == appUserId {
            self.paymentCachedExperiments = batch
        }
    }

    /// Resolves assignments for ``offerings()`` override while honoring the experiment cache lifetime
    /// and falling back safely to cached/disk assignments if evaluation fails transiently.
    func resolveAssignmentsForOfferingOverride() async -> [String: AppActorExperimentAssignment] {
        let session = sessionGeneration
        guard paymentLifecycle == .configured,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            return [:]
        }
        if let evaluated = try? await manager.evaluateAll(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode,
            activeEntitlementKeys: customerInfo.activeEntitlementKeys
        ) {
            guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
                return [:]
            }
            self.paymentCachedExperiments = evaluated
            return evaluated
        }
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
            return [:]
        }
        if let cached = await manager.loadCachedBatch(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode,
            activeEntitlementKeys: customerInfo.activeEntitlementKeys
        ) {
            guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
                return [:]
            }
            self.paymentCachedExperiments = cached
            return cached
        }
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
            return [:]
        }
        // The manager rejected the cached batch (expired or incompatible).
        paymentCachedExperiments = [:]
        return [:]
    }

    /// Applies any active offering target override from `assignments` onto `offerings`.
    /// Set `reportExposure` to `true` only from user-facing paywall/offerings reads; bootstrap
    /// and background refreshes must pass `false` so preloading does not inflate exposures.
    func applyingExperimentOfferingOverride(
        to offerings: AppActorOfferings,
        using assignments: [String: AppActorExperimentAssignment]? = nil,
        reportExposure: Bool = false,
        expectedAppUserId: String? = nil
    ) -> AppActorOfferings {
        let resolvedAssignments = assignments ?? paymentCachedExperiments
        switch AppActorExperimentManager.resolvedOfferingOverride(in: resolvedAssignments) {
        case .suppress:
            return AppActorOfferings(current: nil, all: [:], productEntitlements: offerings.productEntitlements,
                                     verification: offerings.verification)
        case .override(let offeringId, let assignment):
            guard offerings.offering(id: offeringId) != nil else { return offerings }
            if reportExposure {
                scheduleAutoExposureReportIfNeeded(
                    assignment,
                    expectedAppUserId: expectedAppUserId ?? paymentStorage?.currentAppUserId
                )
            }
            return offerings.applyingExperimentOfferingOverride(targetOfferingId: offeringId)
        case .none:
            return offerings
        }
    }

    func applyExperimentOverrideToCachedOfferings(using assignments: [String: AppActorExperimentAssignment]) async {
        let session = sessionGeneration
        let expectedAppUserId = paymentStorage?.currentAppUserId
        let unmodifiedBase: AppActorOfferings?
        if let cachedBase = await offeringsManager?.cached {
            unmodifiedBase = cachedBase
        } else {
            unmodifiedBase = paymentContext.baseOfferings ?? paymentOfferings
        }
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == expectedAppUserId else { return }
        guard let base = unmodifiedBase else { return }
        if paymentContext.baseOfferings == nil {
            paymentContext.baseOfferings = base
        }
        self.paymentOfferings = applyingExperimentOfferingOverride(to: base, using: assignments, reportExposure: false)
    }

    func autoReportExposureIfNeeded(
        _ assignment: AppActorExperimentAssignment,
        expectedAppUserId: String? = nil
    ) async {
        guard paymentLifecycle == .configured,
              assignment.needsExplicitExposureReport,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            return
        }
        if let expectedAppUserId, appUserId != expectedAppUserId {
            return
        }
        _ = try? await manager.reportExposureIfNeeded(assignment: assignment, appUserId: appUserId)
    }

    private func scheduleAutoExposureReportIfNeeded(
        _ assignment: AppActorExperimentAssignment,
        expectedAppUserId: String?
    ) {
        guard assignment.needsExplicitExposureReport else { return }
        let session = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isSessionCurrent(session) else { return }
            await self.autoReportExposureIfNeeded(assignment, expectedAppUserId: expectedAppUserId)
        }
    }

    private static var experimentDeviceCountryCode: String? {
        Locale.current.region?.identifier
    }
}

// MARK: - Payment State Accessors (delegating to PaymentContext)

extension AppActor {
    var experimentManager: AppActorExperimentManager? {
        get { paymentContext.experimentManager }
        set { paymentContext.experimentManager = newValue }
    }

    var paymentCachedExperiments: [String: AppActorExperimentAssignment] {
        get { paymentContext.cachedExperiments }
        set { paymentContext.cachedExperiments = newValue }
    }
}
