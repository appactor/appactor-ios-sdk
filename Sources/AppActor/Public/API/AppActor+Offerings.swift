import Foundation

// MARK: - Payment Offerings Public API

extension AppActor {

    /// Returns server-driven offerings enriched with StoreKit products.
    ///
    /// A verified, locale-compatible disk cache can supply the first result while stale data
    /// refreshes in the background. In-memory results stay fresh for five minutes in the
    /// foreground and 24 hours in the background. Concurrent network requests coalesce.
    /// Prices are available before introductory eligibility finishes. To display a trial,
    /// await ``AppActorPackage/checkIntroOfferEligibility()`` on the displayed package.
    ///
    /// - Returns: The resolved `AppActorOfferings` with StoreKit-enriched products.
    /// - Throws: `AppActorError` on network, decode, or StoreKit failures.
    public func offerings() async throws -> AppActorOfferings {
        guard paymentLifecycle == .configured else {
            throw AppActorError.notConfigured
        }
        guard let manager = offeringsManager else {
            throw AppActorError.notConfigured
        }
        let session = sessionGeneration
        let eligGenBefore = paymentContext.introEligibilityInvalidationGeneration
        var baseOfferings: AppActorOfferings
        do {
            baseOfferings = try await manager.getOfferings()
        } catch let error where !(error is AppActorError) && !(error is CancellationError) {
            // StoreKit's own error, from loading the products.
            throw AppActorError.fromProductLookupError(error)
        }
        guard isSessionCurrent(session) else {
            throw AppActorError.notConfigured
        }
        if paymentContext.introEligibilityInvalidationGeneration != eligGenBefore {
            let eligGenRetry = paymentContext.introEligibilityInvalidationGeneration
            do {
                baseOfferings = try await manager.getOfferings()
            } catch let error where !(error is AppActorError) && !(error is CancellationError) {
                throw AppActorError.fromProductLookupError(error)
            }
            guard isSessionCurrent(session) else {
                throw AppActorError.notConfigured
            }
            if paymentContext.introEligibilityInvalidationGeneration != eligGenRetry {
                baseOfferings = baseOfferings.clearingIntroOfferEligibility()
            }
        }
        self.paymentContext.baseOfferings = baseOfferings
        let eligGenAfterFetch = paymentContext.introEligibilityInvalidationGeneration
        let expectedAppUserId = paymentStorage?.currentAppUserId
        let assignments = await resolveAssignmentsForOfferingOverride()
        guard isSessionCurrent(session) else {
            throw AppActorError.notConfigured
        }
        if paymentContext.introEligibilityInvalidationGeneration != eligGenAfterFetch {
            baseOfferings = baseOfferings.clearingIntroOfferEligibility()
            self.paymentContext.baseOfferings = baseOfferings
        }
        let guardedAssignments = paymentStorage?.currentAppUserId == expectedAppUserId ? assignments : [:]
        let result = applyingExperimentOfferingOverride(
            to: baseOfferings,
            using: guardedAssignments,
            reportExposure: true,
            expectedAppUserId: expectedAppUserId
        )
        self.paymentOfferings = result
        if let rid = await manager.requestId {
            paymentStorage?.setLastRequestId(rid)
        }
        if paymentContext.introEligibilityInvalidationGeneration != eligGenAfterFetch {
            return result.clearingIntroOfferEligibility()
        }
        return result
    }

    /// Strips cached intro-offer eligibility immediately from in-memory public offerings and
    /// invalidates `OfferingsManager`'s enriched memory cache without cancelling active HTTP stages.
    @MainActor
    func invalidateIntroOfferEligibility(forSession session: UInt64? = nil) async {
        if let session, !isSessionCurrent(session) { return }
        paymentContext.introEligibilityInvalidationGeneration &+= 1
        if let base = paymentContext.baseOfferings {
            paymentContext.baseOfferings = base.clearingIntroOfferEligibility()
        }
        if let current = paymentOfferings {
            paymentOfferings = current.clearingIntroOfferEligibility()
        }
        let manager = offeringsManager
        await manager?.invalidateEnrichedIntroEligibility()
    }

    /// Fetches offerings (see ``offerings()``) and returns the one with the given
    /// ``AppActorOffering/offeringKey``, or `nil` if the app has no such offering.
    ///
    /// ```swift
    /// if let onboarding = try await AppActor.shared.offering("onboarding") {
    ///     try await AppActor.shared.purchase(package: onboarding.annual!)
    /// }
    /// ```
    public func offering(_ offeringKey: String) async throws -> AppActorOffering? {
        try await offerings().offering(offeringKey)
    }

    /// Returns the most recently cached offerings without making a network call: the last
    /// ``offerings()`` result, or those `configure()` loaded before any call.
    /// Returns `nil` if offerings have not been fetched yet.
    public nonisolated var cachedOfferings: AppActorOfferings? {
        AppActorPaymentContext._offerings
    }

    /// Sets a bundled JSON file as fallback offerings for first-launch offline scenarios.
    ///
    /// When the network fetch fails and no disk cache exists, the SDK will use this
    /// fallback DTO to display offerings. The fallback still goes through StoreKit
    /// product enrichment, so only products available in the App Store will appear.
    ///
    /// Can be called before or after `configure()`.
    ///
    /// - Parameter fileURL: Local URL to a JSON file holding the offerings: a saved
    ///   `GET /v1/payment/offerings` body, or its `data` object.
    public func setFallbackOfferings(from fileURL: URL) async throws {
        let data = try Data(contentsOf: fileURL)
        try await setFallbackOfferings(jsonData: data)
    }

    /// Sets raw JSON data as fallback offerings for first-launch offline scenarios.
    ///
    /// - Parameter jsonData: JSON holding the offerings: a saved `GET /v1/payment/offerings` body
    ///   (`{"data": {…}}`, the shape Android takes too), or its `data` object.
    /// - Throws: `AppActorError` with `.decoding` kind if the JSON holds no offerings.
    public func setFallbackOfferings(jsonData: Data) async throws {
        let dto: AppActorOfferingsResponseDTO
        do {
            dto = try JSONDecoder().decode(FallbackOfferingsFile.self, from: jsonData).dto
        } catch {
            throw AppActorError.decodingError(error, requestId: nil)
        }
        paymentContext.fallbackOfferingsDTO = dto
        // If manager already exists (configure already called), push immediately
        if let manager = offeringsManager {
            await manager.setFallbackOfferings(dto: dto)
        }
    }
}

/// A fallback offerings file: the endpoint's body, or the `data` object inside it.
struct FallbackOfferingsFile: Decodable {
    let dto: AppActorOfferingsResponseDTO

    private enum CodingKeys: String, CodingKey {
        case data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dto = container.contains(.data)
            ? try container.decode(AppActorOfferingsResponseDTO.self, forKey: .data)
            : try AppActorOfferingsResponseDTO(from: decoder)
    }
}

// MARK: - Payment State Accessors (delegating to PaymentContext)

extension AppActor {
    var offeringsManager: AppActorOfferingsManager? {
        get { paymentContext.offeringsManager }
        set { paymentContext.offeringsManager = newValue }
    }

    var paymentOfferings: AppActorOfferings? {
        get { cachedOfferings }
        set { AppActorPaymentContext._offerings = newValue }
    }
}
