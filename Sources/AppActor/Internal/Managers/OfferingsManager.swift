import Foundation
import StoreKit

/// Manages the offerings pipeline: network fetch, StoreKit enrichment, coalescing, and caching.
actor AppActorOfferingsManager {

    struct NetworkStagePayload {
        let dto: AppActorOfferingsResponseDTO?
        let cacheDate: Date?
        let eTag: String?
        let verification: AppActorVerificationResult
    }

    struct EnrichmentTaskState {
        let id: UUID
        let cacheGen: UInt64
        let eligibilityGen: UInt64
        let storefrontId: String?
        let task: Task<AppActorOfferings, Error>
    }

    /// Stored in the shared ETag cache so offerings can remain locale-safe across app launches.
    struct CachedPayload: Codable, Sendable {
        /// Cache schema version. Bumped from unversioned v1 to v2 so upgraded apps never
        /// serve legacy keyless offerings caches after per-package `lookupKey` was added.
        static let currentSchemaVersion = 2

        let schemaVersion: Int
        let dto: AppActorOfferingsResponseDTO
        let preferredLocales: [String]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case preferredLocales
            case currentOffering
            case offerings
            case productEntitlements
        }

        init(
            dto: AppActorOfferingsResponseDTO,
            preferredLocales: [String],
            schemaVersion: Int = Self.currentSchemaVersion
        ) {
            self.schemaVersion = schemaVersion
            self.dto = dto
            self.preferredLocales = preferredLocales
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let version = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            guard let version, version == Self.currentSchemaVersion else {
                throw DecodingError.dataCorruptedError(
                    forKey: .schemaVersion,
                    in: container,
                    debugDescription: "Incompatible offerings cache schemaVersion: \(version.map(String.init) ?? "missing") (expected \(Self.currentSchemaVersion))"
                )
            }

            self.schemaVersion = version
            self.dto = AppActorOfferingsResponseDTO(
                currentOffering: try container.decodeIfPresent(AppActorOfferingDTO.self, forKey: .currentOffering),
                offerings: try container.decode([AppActorOfferingDTO].self, forKey: .offerings),
                productEntitlements: try container.decodeIfPresent([String: [String]].self, forKey: .productEntitlements)
            )
            self.preferredLocales = try container.decode([String].self, forKey: .preferredLocales)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encodeIfPresent(dto.currentOffering, forKey: .currentOffering)
            try container.encode(dto.offerings, forKey: .offerings)
            try container.encodeIfPresent(dto.productEntitlements, forKey: .productEntitlements)
            try container.encode(preferredLocales, forKey: .preferredLocales)
        }
    }

    // MARK: - Dependencies

    let client: AppActorPaymentClientProtocol
    let productFetcher: AppActorStoreKitProductFetcherProtocol
    let etagManager: AppActorETagManager
    private let onRevalidation: (@MainActor @Sendable (AppActorOfferingsManager, AppActorOfferings) -> Void)?
    let dateProvider: @Sendable () -> Date
    let introEligibilityChecker: @Sendable (String) async -> Bool
    let storefrontIdProvider: @Sendable () async -> String?

    // MARK: - In-Memory State

    var cachedOfferings: AppActorOfferings?
    var cachedAt: Date?
    var cachedLocales: [String] = []
    /// ETag of the payload `cachedOfferings` were built from. A 304 confirms them only for that
    /// ETag: a 200 whose enrichment failed leaves them on the previous payload while the disk
    /// already holds the new one and sends its ETag.
    var cachedETag: String?
    var cachedStorefrontId: String?
    var lastRequestId: String?
    var lastStoreKitFetchMs: Int = 0
    private var inFlightTask: Task<AppActorOfferings, Error>?
    var networkStageTask: Task<NetworkStagePayload, Error>?
    var enrichmentTaskState: EnrichmentTaskState?
    enum IntroKey: Hashable {
        case group(String)
        case product(String)
    }
    var introChecks: [IntroKey: AppActorIntroOfferCheck] = [:]
    private var revalidating = false
    private var isBackground: Bool = false
    /// Generation counter incremented strictly on teardown (`clearCache()` / `cancelInFlight()`).
    var cacheGeneration: UInt64 = 0
    /// Generation counter incremented when intro-offer eligibility is invalidated without cancelling HTTP.
    var eligibilityGeneration: UInt64 = 0
    /// Bundled fallback DTO for first-launch offline scenarios.
    var fallbackDTO: AppActorOfferingsResponseDTO?

    // MARK: - Constants

    private static let foregroundTTL: TimeInterval = 5 * 60      // 5 minutes
    private static let backgroundTTL: TimeInterval = 24 * 60 * 60 // 24 hours
    static let maxEnrichmentAttempts = 5

    // MARK: - Init

    init(
        client: AppActorPaymentClientProtocol,
        productFetcher: AppActorStoreKitProductFetcherProtocol = AppActorDefaultStoreKitProductFetcher(),
        etagManager: AppActorETagManager,
        onRevalidation: (@MainActor @Sendable (AppActorOfferingsManager, AppActorOfferings) -> Void)? = nil,
        dateProvider: @escaping @Sendable () -> Date = { AppActorClock.calibratedNow() },
        fallbackDTO: AppActorOfferingsResponseDTO? = nil,
        introEligibilityChecker: @escaping @Sendable (String) async -> Bool = { groupId in
            await Product.SubscriptionInfo.isEligibleForIntroOffer(for: groupId)
        },
        storefrontIdProvider: @escaping @Sendable () async -> String? = {
            await Storefront.current?.id
        }
    ) {
        self.client = client
        self.productFetcher = productFetcher
        self.etagManager = etagManager
        self.onRevalidation = onRevalidation
        self.dateProvider = dateProvider
        self.fallbackDTO = fallbackDTO
        self.introEligibilityChecker = introEligibilityChecker
        self.storefrontIdProvider = storefrontIdProvider
    }

    /// Sets a bundled fallback DTO for first-launch offline scenarios.
    func setFallbackOfferings(dto: AppActorOfferingsResponseDTO) {
        self.fallbackDTO = dto
    }

    // MARK: - Cache Freshness

    /// Returns `true` when the in-memory cache exists, is within TTL, and locale hasn't changed.
    func currentPreferredLocales() -> [String] {
        Locale.preferredLanguages
    }

    func isLocaleCompatible(_ locales: [String]) -> Bool {
        !locales.isEmpty && locales == currentPreferredLocales()
    }

    static func storefrontsCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return true }
        return lhs == rhs
    }

    func isStorefrontCompatible(current: String?) -> Bool {
        Self.storefrontsCompatible(cachedStorefrontId, current)
    }

    func invalidateMemoryIfStorefrontChanged(_ currentStorefront: String?) {
        if let state = enrichmentTaskState, !Self.storefrontsCompatible(state.storefrontId, currentStorefront) {
            state.task.cancel()
            enrichmentTaskState = nil
        }
        guard !isStorefrontCompatible(current: currentStorefront) else { return }
        clearIntroChecks()
        cachedOfferings = nil
        cachedAt = nil
        cachedLocales = []
        cachedETag = nil
        cachedStorefrontId = nil
        revalidating = false
    }

    func suitableInMemoryCache() -> AppActorOfferings? {
        guard let cached = cachedOfferings, cachedLocales == currentPreferredLocales() else { return nil }
        return cached
    }

    func suitableInMemoryCache(storefrontId: String?) -> AppActorOfferings? {
        guard isStorefrontCompatible(current: storefrontId) else { return nil }
        return suitableInMemoryCache()
    }

    private func isCacheFresh(storefrontId: String?) -> Bool {
        guard suitableInMemoryCache(storefrontId: storefrontId) != nil, let at = cachedAt else { return false }
        let ttl = isBackground ? Self.backgroundTTL : Self.foregroundTTL
        let age = dateProvider().timeIntervalSince(at)
        return age >= -AppActorETagManager.maxClockBackwardDrift && age < ttl
    }

    // MARK: - Public API

    /// Returns offerings, using a fresh in-memory cache when within TTL or fetching coalesced fresh data.
    func getOfferings(forceRefresh: Bool = false) async throws -> AppActorOfferings {
        if forceRefresh {
            if let existing = enrichmentTaskState {
                _ = try? await existing.task.value
            }
            return try await fetchCoalesced()
        }

        for _ in 0..<Self.maxEnrichmentAttempts {
            let generation = cacheGeneration
            let eligGen = eligibilityGeneration
            let currentStorefront = await storefrontIdProvider()
            guard cacheGeneration == generation else { throw CancellationError() }
            invalidateMemoryIfStorefrontChanged(currentStorefront)
            if eligibilityGeneration != eligGen { continue }

            // Fresh cache → return immediately
            if let cached = suitableInMemoryCache(storefrontId: currentStorefront), isCacheFresh(storefrontId: currentStorefront) || revalidating {
                return cached
            }

            if suitableInMemoryCache(storefrontId: currentStorefront) == nil,
               inFlightTask == nil,
               enrichmentTaskState == nil,
               let task = await startDiskEnrichment(storefrontId: currentStorefront) {
                do {
                    let result = try await task.value
                    guard cacheGeneration == generation else { throw CancellationError() }
                    if eligibilityGeneration != eligGen { continue }
                    let afterStorefront = await storefrontIdProvider()
                    guard cacheGeneration == generation else { throw CancellationError() }
                    if eligibilityGeneration != eligGen { continue }
                    if !Self.storefrontsCompatible(currentStorefront, afterStorefront) {
                        invalidateMemoryIfStorefrontChanged(afterStorefront)
                        continue
                    }
                    return result
                } catch {
                    guard cacheGeneration == generation else { throw CancellationError() }
                    if eligibilityGeneration != eligGen { continue }
                    throw error
                }
            }

            guard cacheGeneration == generation else { throw CancellationError() }
            if eligibilityGeneration != eligGen { continue }

            // A concurrent reader may have finished disk enrichment during the disk read.
            if let cached = suitableInMemoryCache(storefrontId: currentStorefront), isCacheFresh(storefrontId: currentStorefront) || revalidating {
                return cached
            }
            // Wait for any in-flight StoreKit enrichment (e.g., started during bootstrap)
            if let state = enrichmentTaskState {
                guard state.cacheGen == generation,
                      state.eligibilityGen == eligGen,
                      Self.storefrontsCompatible(state.storefrontId, currentStorefront) else {
                    state.task.cancel()
                    enrichmentTaskState = nil
                    continue
                }
                do {
                    let result = try await state.task.value
                    guard cacheGeneration == generation else { throw CancellationError() }
                    if eligibilityGeneration != eligGen { continue }
                    let afterStorefront = await storefrontIdProvider()
                    guard cacheGeneration == generation else { throw CancellationError() }
                    if eligibilityGeneration != eligGen { continue }
                    if !Self.storefrontsCompatible(currentStorefront, afterStorefront) {
                        invalidateMemoryIfStorefrontChanged(afterStorefront)
                        continue
                    }
                    return result
                } catch {
                    guard cacheGeneration == generation else { throw CancellationError() }
                    if eligibilityGeneration != eligGen { continue }
                    throw error
                }
            }

            return try await fetchCoalesced()
        }

        throw CancellationError()
    }

    /// Returns the current in-memory cached offerings, or `nil`.
    var cached: AppActorOfferings? { cachedOfferings }

    /// Seeds the fresh in-memory cache so tests can exercise `AppActor.offerings()` without
    /// hitting live StoreKit product lookups.
    func seedCachedOfferingsForTesting(_ offerings: AppActorOfferings, storefrontId: String? = nil) {
        self.cachedOfferings = offerings
        self.cachedAt = dateProvider()
        self.cachedLocales = currentPreferredLocales()
        self.cachedStorefrontId = storefrontId
    }

    /// The last `request_id` from an offerings response.
    var requestId: String? { lastRequestId }

    /// Resolves a single StoreKit product through the manager's injected fetcher.
    func storeKitProduct(for identifier: String) async throws -> Product? {
        let products = try await productFetcher.fetchProducts(for: [identifier])
        return products[identifier]
    }

    /// Toggle background mode (longer TTL).
    func setBackground(_ bg: Bool) {
        isBackground = bg
    }

    /// Clears both in-memory and disk caches.
    /// Cancels any in-flight fetch to prevent actor-reentrancy stale writes.
    func clearCache() async {
        cancelInFlight()
        cachedOfferings = nil
        cachedAt = nil
        cachedLocales = []
        cachedETag = nil
        cachedStorefrontId = nil
        lastStoreKitFetchMs = 0
        await etagManager.clear(.offerings)
        await etagManager.clear(.offlineProductCatalog)
    }

    /// Invalidates in-memory enriched offerings and any pre-change StoreKit enrichment task so the next
    /// read re-enriches from the preserved disk cache and queries fresh intro-offer eligibility
    /// from StoreKit. Active HTTP network stages and disk caches are intentionally kept intact.
    func invalidateEnrichedIntroEligibility() {
        eligibilityGeneration &+= 1
        clearIntroChecks()
        cachedOfferings = nil
        cachedAt = nil
        cachedLocales = []
        cachedETag = nil
        cachedStorefrontId = nil
        revalidating = false
        enrichmentTaskState?.task.cancel()
        enrichmentTaskState = nil
    }

    /// Cancels every fetch in flight, whoever started it, and moves the generation on so none of
    /// them writes its result. The fetches are unstructured tasks shared by every caller, so a
    /// caller's own cancellation never reaches them, and one a cancelled caller started would run
    /// to the end of its retry cycle with nobody to cancel it. Called by the owner of a teardown
    /// (reset(), a cancelled startup); every waiter gets a `CancellationError`.
    func cancelInFlight() {
        cacheGeneration &+= 1
        clearIntroChecks()
        revalidating = false
        inFlightTask?.cancel()
        networkStageTask?.cancel()
        enrichmentTaskState?.task.cancel()
        inFlightTask = nil
        networkStageTask = nil
        enrichmentTaskState = nil
    }

    func currentProductEntitlements() async -> [String: [String]] {
        if let cached = cachedOfferings?.productEntitlements, !cached.isEmpty {
            return cached
        }
        if let entry = await etagManager.cached(AppActorOfflineProductCatalog.self, for: .offlineProductCatalog),
           !entry.value.productEntitlements.isEmpty {
            return entry.value.productEntitlements
        }
        if let entry = await loadCachedPayload() {
            return entry.value.dto.productEntitlements ?? [:]
        }
        return [:]
    }

    func currentOneTimeProductKind(productId: String) async -> AppActorOfflineProductCatalog.OneTimeProductKind? {
        guard !productId.isEmpty else { return nil }
        if let entry = await etagManager.cached(AppActorOfflineProductCatalog.self, for: .offlineProductCatalog) {
            return entry.value.oneTimeProductKind(productId: productId)
        }
        if let entry = await loadCachedPayload() {
            return entry.value.dto.toOfflineProductCatalog().oneTimeProductKind(productId: productId)
        }
        return nil
    }

    /// Cold reads share StoreKit enrichment. A stale disk entry revalidates independently
    /// of the caller, after enrichment so a new 200 cannot join the old product lookup.
    private func startDiskEnrichment(storefrontId: String? = nil) async -> Task<AppActorOfferings, Error>? {
        let generation = cacheGeneration
        let eligGen = eligibilityGeneration
        guard let entry = await loadCachedPayload(),
              generation == cacheGeneration,
              eligGen == eligibilityGeneration,
              entry.verification == .verified,
              isLocaleCompatible(entry.value.preferredLocales) else { return nil }
        if let state = enrichmentTaskState,
           state.cacheGen == generation,
           state.eligibilityGen == eligGen,
           Self.storefrontsCompatible(state.storefrontId, storefrontId) {
            return state.task
        }
        if let inFlightTask { return inFlightTask }
        guard suitableInMemoryCache(storefrontId: storefrontId) == nil else { return nil }
        guard let task = startEnrichmentTaskIfNeeded(
            dto: entry.value.dto,
            cacheDate: entry.cachedAt,
            eTag: entry.eTag,
            generation: generation,
            verification: entry.verification,
            storefrontId: storefrontId
        ) else { return nil }
        let age = dateProvider().timeIntervalSince(entry.cachedAt)
        if age >= Self.foregroundTTL || age < -AppActorETagManager.maxClockBackwardDrift {
            revalidating = true
            Task {
                _ = try? await task.value
                guard generation == cacheGeneration else { return }
                let result = try? await fetchCoalesced()
                guard generation == cacheGeneration else { return }
                revalidating = false
                if let result { await onRevalidation?(self, result) }
            }
        }
        return task
    }

    func prefetchForBootstrap() async {
        let gen = cacheGeneration
        let initialStorefront = await storefrontIdProvider()
        guard cacheGeneration == gen else { return }
        invalidateMemoryIfStorefrontChanged(initialStorefront)
        if isCacheFresh(storefrontId: initialStorefront) || revalidating { return }
        let eligBeforeDisk = eligibilityGeneration
        if suitableInMemoryCache(storefrontId: initialStorefront) == nil,
           await startDiskEnrichment(storefrontId: initialStorefront) != nil { return }
        guard cacheGeneration == gen else { return }
        if eligibilityGeneration != eligBeforeDisk {
            let retryStorefront = await storefrontIdProvider()
            guard cacheGeneration == gen else { return }
            invalidateMemoryIfStorefrontChanged(retryStorefront)
            if suitableInMemoryCache(storefrontId: retryStorefront) == nil,
               await startDiskEnrichment(storefrontId: retryStorefront) != nil { return }
            guard cacheGeneration == gen else { return }
        }

        do {
            let payload = try await fetchNetworkStageCoalesced(generation: gen)
            guard cacheGeneration == gen else { return }
            guard let dto = payload.dto, let cacheDate = payload.cacheDate else { return }
            let storefront = await storefrontIdProvider()
            guard cacheGeneration == gen else { return }
            startEnrichmentTaskIfNeeded(
                dto: dto,
                cacheDate: cacheDate,
                eTag: payload.eTag,
                generation: gen,
                verification: payload.verification,
                storefrontId: storefront
            )
        } catch is CancellationError {
            return
        } catch let error as AppActorError where error.isNetworkOrServerError {
            guard cacheGeneration == gen else { return }
            if let entry = await loadCachedPayload(), isLocaleCompatible(entry.value.preferredLocales) {
                guard cacheGeneration == gen else { return }
                await storeOfflineCatalog(of: entry.value.dto, verified: entry.verification == .verified)
                guard cacheGeneration == gen else { return }
                let storefront = await storefrontIdProvider()
                guard cacheGeneration == gen else { return }
                startEnrichmentTaskIfNeeded(
                    dto: entry.value.dto,
                    cacheDate: entry.cachedAt,
                    eTag: entry.eTag,
                    generation: gen,
                    verification: entry.verification,
                    storefrontId: storefront
                )
            } else if let fallback = fallbackDTO {
                guard cacheGeneration == gen else { return }
                Log.offerings.debug("Bootstrap prefetch — using bundled fallback offerings")
                let storefront = await storefrontIdProvider()
                guard cacheGeneration == gen else { return }
                // Stale at once, as in loadFromFallbackDTO: the next offerings() call goes to the backend.
                startEnrichmentTaskIfNeeded(
                    dto: fallback,
                    cacheDate: .distantPast,
                    eTag: nil,
                    generation: gen,
                    storefrontId: storefront
                )
            }
        } catch {
            Log.offerings.debug("Bootstrap offerings prefetch failed: \(error.localizedDescription)")
        }
    }

    /// The offerings in memory once the enrichment in flight (the bootstrap prefetch's) settles.
    func settledOfferings() async -> AppActorOfferings? {
        for _ in 0..<Self.maxEnrichmentAttempts {
            let startCacheGen = cacheGeneration
            let startEligGen = eligibilityGeneration
            if let state = enrichmentTaskState {
                let taskCacheGen = state.cacheGen
                let taskEligGen = state.eligibilityGen
                let taskStorefrontId = state.storefrontId
                _ = try? await state.task.value
                guard cacheGeneration == taskCacheGen else { return nil }
                let currentStorefront = await storefrontIdProvider()
                guard cacheGeneration == taskCacheGen else { return nil }
                invalidateMemoryIfStorefrontChanged(currentStorefront)
                if eligibilityGeneration == taskEligGen,
                   Self.storefrontsCompatible(taskStorefrontId, currentStorefront) {
                    return suitableInMemoryCache(storefrontId: currentStorefront)
                }
                if enrichmentTaskState == nil {
                    _ = await startDiskEnrichment(storefrontId: currentStorefront)
                }
                continue
            }
            let currentStorefront = await storefrontIdProvider()
            guard cacheGeneration == startCacheGen else { return nil }
            invalidateMemoryIfStorefrontChanged(currentStorefront)
            if let cached = suitableInMemoryCache(storefrontId: currentStorefront) {
                return cached
            }
            if eligibilityGeneration != startEligGen {
                _ = await startDiskEnrichment(storefrontId: currentStorefront)
                continue
            }
            return nil
        }
        return nil
    }

    // MARK: - Single-Flight Coalescing

    private func fetchCoalesced() async throws -> AppActorOfferings {
        if let existing = inFlightTask {
            return try await existing.value
        }

        let gen = cacheGeneration
        let task = Task<AppActorOfferings, Error> { [weak self] in
            guard let self else { throw AppActorError.notConfigured }
            do {
                let result = try await self.executePipeline(generation: gen)
                await self.setInFlightComplete(generation: gen)
                return result
            } catch let error as AppActorError where error.isNetworkOrServerError {
                // Network / 5xx fallback chain: disk cache → bundled fallback → throw
                // Keep inFlightTask alive during recovery so concurrent callers coalesce
                if let cached = await self.loadFromDiskCache(generation: gen) {
                    await self.setInFlightComplete(generation: gen)
                    Log.offerings.debug("Network/5xx error — returning disk-cached offerings")
                    return cached
                }
                if let fallback = await self.loadFromFallbackDTO(generation: gen) {
                    await self.setInFlightComplete(generation: gen)
                    Log.offerings.debug("Network/5xx error — returning bundled fallback offerings")
                    return fallback
                }
                await self.setInFlightComplete(generation: gen)
                throw error
            } catch {
                await self.setInFlightComplete(generation: gen)
                throw error
            }
        }

        inFlightTask = task
        return try await task.value
    }

    /// Only clears inFlightTask if the generation matches (clearCache hasn't been called).
    private func setInFlightComplete(generation: UInt64) {
        guard cacheGeneration == generation else { return }
        inFlightTask = nil
    }

    private func clearLastRequestId(generation: UInt64) {
        guard cacheGeneration == generation else { return }
        lastRequestId = nil
    }

}
