import Foundation
import StoreKit

/// Core actor that manages the offerings pipeline:
/// network fetch → StoreKit product enrichment → filtering → caching.
///
/// Features:
/// - **Single-flight**: concurrent `getOfferings()` calls coalesce into one network request.
/// - **Explicit fetch policy**: callers choose whether stale cache blocks for freshness or returns immediately while revalidating.
/// - **Disk cache**: persists DTO + locale metadata via the centralized ETagManager for cold-start; re-enriches on load.
actor AppActorOfferingsManager {

    private struct NetworkStagePayload {
        let dto: AppActorOfferingsResponseDTO?
        let cacheDate: Date?
        let eTag: String?
        let verification: AppActorVerificationResult
    }

    private struct EnrichmentTaskState {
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

    private let client: AppActorPaymentClientProtocol
    private let productFetcher: AppActorStoreKitProductFetcherProtocol
    private let etagManager: AppActorETagManager
    private let experiments: AppActorExperimentManager?
    private let onRevalidation: (@MainActor @Sendable (AppActorOfferingsManager, AppActorOfferings) -> Void)?
    private let dateProvider: @Sendable () -> Date
    private let introEligibilityChecker: @Sendable (String) async -> Bool
    private let storefrontIdProvider: @Sendable () async -> String?

    // MARK: - In-Memory State

    private var cachedOfferings: AppActorOfferings?
    private var cachedAt: Date?
    private var cachedLocales: [String] = []
    /// ETag of the payload `cachedOfferings` were built from. A 304 confirms them only for that
    /// ETag: a 200 whose enrichment failed leaves them on the previous payload while the disk
    /// already holds the new one and sends its ETag.
    private var cachedETag: String?
    private var cachedStorefrontId: String?
    private var lastRequestId: String?
    private var inFlightTask: Task<AppActorOfferings, Error>?
    private var networkStageTask: Task<NetworkStagePayload, Error>?
    private var enrichmentTaskState: EnrichmentTaskState?
    private enum IntroKey: Hashable {
        case group(String)
        case product(String)
    }
    private var introChecks: [IntroKey: AppActorIntroOfferCheck] = [:]
    private var revalidating = false
    private var isBackground: Bool = false
    /// Generation counter incremented strictly on teardown (`clearCache()` / `cancelInFlight()`).
    private var cacheGeneration: UInt64 = 0
    /// Generation counter incremented when intro-offer eligibility is invalidated without cancelling HTTP.
    private var eligibilityGeneration: UInt64 = 0
    /// Bundled fallback DTO for first-launch offline scenarios.
    private var fallbackDTO: AppActorOfferingsResponseDTO?

    // MARK: - Constants

    private static let foregroundTTL: TimeInterval = 5 * 60      // 5 minutes
    private static let backgroundTTL: TimeInterval = 24 * 60 * 60 // 24 hours
    private static let maxEnrichmentAttempts = 5

    // MARK: - Init

    init(
        client: AppActorPaymentClientProtocol,
        productFetcher: AppActorStoreKitProductFetcherProtocol = AppActorDefaultStoreKitProductFetcher(),
        etagManager: AppActorETagManager,
        experiments: AppActorExperimentManager? = nil,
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
        self.experiments = experiments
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
    private func currentPreferredLocales() -> [String] {
        Locale.preferredLanguages
    }

    private func isLocaleCompatible(_ locales: [String]) -> Bool {
        !locales.isEmpty && locales == currentPreferredLocales()
    }

    private static func storefrontsCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return true }
        return lhs == rhs
    }

    private func isStorefrontCompatible(current: String?) -> Bool {
        Self.storefrontsCompatible(cachedStorefrontId, current)
    }

    private func invalidateMemoryIfStorefrontChanged(_ currentStorefront: String?) {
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

    private func suitableInMemoryCache() -> AppActorOfferings? {
        guard let cached = cachedOfferings, cachedLocales == currentPreferredLocales() else { return nil }
        return cached
    }

    private func suitableInMemoryCache(storefrontId: String?) -> AppActorOfferings? {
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

    // MARK: - Pipeline

    private func executePipeline(generation: UInt64) async throws -> AppActorOfferings {
        let payload: NetworkStagePayload
        do {
            payload = try await fetchNetworkStageCoalesced(generation: generation)
        } catch let error as AppActorError where error.code == "CACHE_INCONSISTENCY" {
            Log.offerings.debug("Cache inconsistency on 304, trying fallback chain")
            if let fallback = await fallbackOfferings(generation: generation) { return fallback }
            throw error
        }

        if let dto = payload.dto, let cacheDate = payload.cacheDate {
            return try await awaitEnrichment(
                dto: dto, cacheDate: cacheDate, eTag: payload.eTag, generation: generation, verification: payload.verification
            )
        }

        if let fallback = await fallbackOfferings(generation: generation) {
            return fallback
        }

        throw AppActorError.serverError(
            httpStatus: 304,
            code: "CACHE_INCONSISTENCY",
            message: "Offerings API returned no fresh payload and no cache is available",
            details: nil,
            requestId: nil
        )
    }

    /// Returns the first available fallback: in-memory cache → disk cache → bundled fallback DTO.
    private func fallbackOfferings(generation: UInt64) async -> AppActorOfferings? {
        if let existing = suitableInMemoryCache() { return existing }
        if let disk = await loadFromDiskCache(generation: generation) { return disk }
        if let fallback = await loadFromFallbackDTO(generation: generation) { return fallback }
        return nil
    }

    private func fetchNetworkStageCoalesced(generation: UInt64) async throws -> NetworkStagePayload {
        // A cancelled caller (a prefetch cancelled before it ran) neither starts nor waits on the
        // shared task (see cancelInFlight()).
        try Task.checkCancellation()
        if let existing = networkStageTask {
            return try await existing.value
        }

        let task = Task<NetworkStagePayload, Error> { [weak self] in
            guard let self else { throw AppActorError.notConfigured }
            do {
                let result = try await self.executeNetworkStage(generation: generation)
                await self.setNetworkStageComplete(generation: generation)
                return result
            } catch {
                await self.setNetworkStageComplete(generation: generation)
                throw error
            }
        }

        networkStageTask = task
        return try await task.value
    }

    private func setNetworkStageComplete(generation: UInt64) {
        guard cacheGeneration == generation else { return }
        networkStageTask = nil
    }

    private func executeNetworkStage(generation: UInt64) async throws -> NetworkStagePayload {
        let entry = await loadCachedPayload()
        guard cacheGeneration == generation else { throw CancellationError() }
        let lastETag = entry.flatMap { isLocaleCompatible($0.value.preferredLocales) ? $0.eTag : nil }
        let digest = entry?.metadata?.bodySha256
        let httpStart = CFAbsoluteTimeGetCurrent()
        let (result, metadata) = try await client.fetchOfferings(eTag: lastETag, cachedBodySha256: digest)
        let apiMs = Int((CFAbsoluteTimeGetCurrent() - httpStart) * 1000)
        guard cacheGeneration == generation else { throw CancellationError() }
        await experiments?.observeCatalog(metadata.experiments)
        guard cacheGeneration == generation else { throw CancellationError() }

        switch result {
        case .fresh(let dto, let eTag, let requestId, let signatureVerified):
            Log.offerings.info("  ⏱ offerings/api: \(apiMs) ms (200 fresh)")
            let verification = AppActorVerificationResult.from(signatureVerified: signatureVerified)
            await storeFreshPayload(dto, eTag: eTag, verified: signatureVerified, metadata: metadata)
            guard cacheGeneration == generation else { throw CancellationError() }
            lastRequestId = requestId
            return NetworkStagePayload(dto: dto, cacheDate: dateProvider(), eTag: eTag, verification: verification)

        case .notModified(let eTag, let requestId):
            Log.offerings.info("  ⏱ offerings/api: \(apiMs) ms (304 not modified)")
            lastRequestId = requestId

            let currentStorefront = await storefrontIdProvider()
            guard cacheGeneration == generation else { throw CancellationError() }
            invalidateMemoryIfStorefrontChanged(currentStorefront)
            let eligGen = eligibilityGeneration
            if let cached = suitableInMemoryCache(storefrontId: currentStorefront),
               let cachedETag, let lastETag,
               AppActorETagManager.weakETagsMatch(cachedETag, lastETag) {
                _ = await etagManager.handleNotModified(
                    CachedPayload.self,
                    for: .offerings,
                    rotatedETag: eTag, metadata: metadata,
                    clearOnDecodeFailure: true
                )
                guard cacheGeneration == generation else { throw CancellationError() }
                if eligibilityGeneration == eligGen,
                   cachedOfferings != nil,
                   isStorefrontCompatible(current: currentStorefront) {
                    cachedAt = dateProvider()
                }
                Log.offerings.debug("Offerings not modified (304), using in-memory cache")
                Log.offerings.info("  ⏱ offerings/storekit: 0 ms (memory cache hit)")
                return NetworkStagePayload(dto: nil, cacheDate: nil, eTag: nil, verification: cached.verification)
            }

            let notModifiedResult = await etagManager.handleNotModified(
                CachedPayload.self,
                for: .offerings,
                rotatedETag: eTag, metadata: metadata,
                clearOnDecodeFailure: true
            )
            guard cacheGeneration == generation else { throw CancellationError() }
            if let notModifiedResult,
               isLocaleCompatible(notModifiedResult.value.preferredLocales) {
                await storeOfflineCatalog(of: notModifiedResult.value.dto, verified: notModifiedResult.verification == .verified)
                guard cacheGeneration == generation else { throw CancellationError() }
                return NetworkStagePayload(
                    dto: notModifiedResult.value.dto, cacheDate: dateProvider(), eTag: eTag ?? lastETag, verification: notModifiedResult.verification
                )
            }

            Log.offerings.debug("Cache miss on 304, refreshing offerings")
            let (retry, retryMetadata) = try await client.fetchOfferings(eTag: nil, cachedBodySha256: nil)
            guard cacheGeneration == generation else { throw CancellationError() }
            await experiments?.observeCatalog(retryMetadata.experiments)
            guard cacheGeneration == generation else { throw CancellationError() }
            guard case .fresh(let dto, let retryETag, let retryReqId, let retryVerified) = retry else {
                throw AppActorError.serverError(
                    httpStatus: 304,
                    code: "CACHE_INCONSISTENCY",
                    message: "Server returned 304 but local offerings cache is unavailable",
                    details: nil,
                    requestId: requestId
                )
            }

            let retryVerification = AppActorVerificationResult.from(signatureVerified: retryVerified)
            await storeFreshPayload(dto, eTag: retryETag, verified: retryVerified, metadata: retryMetadata)
            guard cacheGeneration == generation else { throw CancellationError() }
            lastRequestId = retryReqId
            return NetworkStagePayload(dto: dto, cacheDate: dateProvider(), eTag: retryETag, verification: retryVerification)
        }
    }

    /// Persists a fresh 200: the payload, and the offline product catalog derived from it.
    private func storeFreshPayload(_ dto: AppActorOfferingsResponseDTO, eTag: String?, verified: Bool, metadata: ResponseMetadata) async {
        let payload = CachedPayload(dto: dto, preferredLocales: currentPreferredLocales())
        await etagManager.storeFresh(payload, for: .offerings, eTag: eTag, verified: verified, metadata: metadata)
        await storeOfflineCatalog(of: dto, verified: verified)
    }

    /// The product→entitlement mapping offline entitlements read before the payload: rewritten
    /// from each payload the server serves or confirms, as on Android.
    private func storeOfflineCatalog(of dto: AppActorOfferingsResponseDTO, verified: Bool) async {
        await etagManager.storeFresh(dto.toOfflineProductCatalog(), for: .offlineProductCatalog, eTag: nil, verified: verified)
    }

    private func awaitEnrichment(
        dto: AppActorOfferingsResponseDTO,
        cacheDate: Date,
        eTag: String?,
        generation: UInt64,
        verification: AppActorVerificationResult = .notRequested
    ) async throws -> AppActorOfferings {
        for _ in 0..<Self.maxEnrichmentAttempts {
            guard cacheGeneration == generation else { throw CancellationError() }
            let eligGen = eligibilityGeneration
            let storefrontBefore = await storefrontIdProvider()
            guard cacheGeneration == generation else { throw CancellationError() }
            if eligibilityGeneration != eligGen { continue }
            guard let task = startEnrichmentTaskIfNeeded(
                dto: dto,
                cacheDate: cacheDate,
                eTag: eTag,
                generation: generation,
                verification: verification,
                storefrontId: storefrontBefore
            ) else {
                throw CancellationError()
            }
            do {
                let offerings = try await task.value
                guard cacheGeneration == generation else { throw CancellationError() }
                if eligibilityGeneration != eligGen { continue }
                let storefrontAfter = await storefrontIdProvider()
                guard cacheGeneration == generation else { throw CancellationError() }
                if eligibilityGeneration != eligGen { continue }
                if !Self.storefrontsCompatible(storefrontBefore, storefrontAfter) {
                    invalidateMemoryIfStorefrontChanged(storefrontAfter)
                    continue
                }
                return offerings
            } catch {
                guard cacheGeneration == generation else { throw CancellationError() }
                if eligibilityGeneration != eligGen { continue }
                throw error
            }
        }
        throw CancellationError()
    }

    @discardableResult
    private func startEnrichmentTaskIfNeeded(
        dto: AppActorOfferingsResponseDTO,
        cacheDate: Date,
        eTag: String?,
        generation: UInt64,
        verification: AppActorVerificationResult = .notRequested,
        storefrontId: String? = nil
    ) -> Task<AppActorOfferings, Error>? {
        guard cacheGeneration == generation else { return nil }
        let activeEligGen = eligibilityGeneration
        if let existing = enrichmentTaskState,
           existing.cacheGen == generation,
           existing.eligibilityGen == activeEligGen,
           Self.storefrontsCompatible(existing.storefrontId, storefrontId) {
            return existing.task
        }

        enrichmentTaskState?.task.cancel()
        let taskId = UUID()
        let task = Task<AppActorOfferings, Error> { [weak self] in
            guard let self else { throw AppActorError.notConfigured }
            let capturedStorefront: String?
            if let storefrontId {
                capturedStorefront = storefrontId
            } else {
                capturedStorefront = await self.storefrontIdProvider()
            }
            do {
                let offerings = try await self.enrich(dto: dto, verification: verification)
                let prepared = await self.finishEnrichment(
                    id: taskId,
                    result: .success(offerings),
                    cacheDate: cacheDate,
                    eTag: eTag,
                    cacheGen: generation,
                    eligibilityGen: activeEligGen,
                    storefrontId: capturedStorefront
                )
                return prepared ?? offerings
            } catch {
                _ = await self.finishEnrichment(
                    id: taskId,
                    result: .failure(error),
                    cacheDate: cacheDate,
                    eTag: eTag,
                    cacheGen: generation,
                    eligibilityGen: activeEligGen,
                    storefrontId: capturedStorefront
                )
                throw error
            }
        }

        enrichmentTaskState = EnrichmentTaskState(
            id: taskId,
            cacheGen: generation,
            eligibilityGen: activeEligGen,
            storefrontId: storefrontId,
            task: task
        )
        return task
    }

    private func finishEnrichment(
        id: UUID,
        result: Result<AppActorOfferings, Error>,
        cacheDate: Date,
        eTag: String?,
        cacheGen: UInt64,
        eligibilityGen: UInt64,
        storefrontId: String?
    ) async -> AppActorOfferings? {
        let currentStorefront: String?
        if case .success = result {
            currentStorefront = await storefrontIdProvider()
        } else {
            currentStorefront = nil
        }

        guard enrichmentTaskState?.id == id else { return nil }
        enrichmentTaskState = nil
        guard case .success(let offerings) = result else { return nil }
        if let storefrontId, let currentStorefront, storefrontId != currentStorefront {
            invalidateMemoryIfStorefrontChanged(currentStorefront)
            return nil
        }
        guard cacheGeneration == cacheGen, eligibilityGeneration == eligibilityGen else { return nil }
        let prepared = storeInMemory(offerings, cacheDate: cacheDate, eTag: eTag, storefrontId: currentStorefront ?? storefrontId)
        Log.offerings.info("🏷️ Offerings loaded: \(offerings.all.count) offering(s)")
        return prepared
    }

    private func storeInMemory(
        _ offerings: AppActorOfferings,
        cacheDate: Date,
        eTag: String?,
        storefrontId: String? = nil
    ) -> AppActorOfferings {
        let prepared = preparingIntroEligibility(for: offerings, storefrontId: storefrontId)
        cachedOfferings = prepared
        cachedAt = cacheDate
        cachedETag = eTag
        cachedLocales = Locale.preferredLanguages
        cachedStorefrontId = storefrontId
        return prepared
    }

    // MARK: - Enrichment

    /// StoreKit product metadata needed to enrich `AppActorPackageDTO` into `AppActorPackage`.
    /// Extracted as a value type so DTO → model enrichment can be unit-tested without
    /// fabricating StoreKit `Product` instances.
    struct EnrichedProductInfo: Sendable {
        let displayPrice: String
        let price: Decimal
        let currencyCode: String
        let displayName: String
        let description: String
        let subscriptionGroupId: String?
        let subscriptionPeriod: AppActorSubscriptionPeriod?
        let introductoryOffer: AppActorSubscriptionOffer?
        let isEligibleForIntroOffer: Bool
        let promotionalOffers: [AppActorSubscriptionOffer]
        let storeProduct: Product?

        init(
            displayPrice: String,
            price: Decimal,
            currencyCode: String,
            displayName: String,
            description: String,
            subscriptionGroupId: String? = nil,
            subscriptionPeriod: AppActorSubscriptionPeriod? = nil,
            introductoryOffer: AppActorSubscriptionOffer? = nil,
            isEligibleForIntroOffer: Bool = false,
            promotionalOffers: [AppActorSubscriptionOffer] = [],
            storeProduct: Product? = nil
        ) {
            self.displayPrice = displayPrice
            self.price = price
            self.currencyCode = currencyCode
            self.displayName = displayName
            self.description = description
            self.subscriptionGroupId = subscriptionGroupId
            self.subscriptionPeriod = subscriptionPeriod
            self.introductoryOffer = introductoryOffer
            self.isEligibleForIntroOffer = isEligibleForIntroOffer
            self.promotionalOffers = promotionalOffers
            self.storeProduct = storeProduct
        }

        init(product: Product) {
            let subscription = product.subscription
            self.init(
                displayPrice: product.displayPrice,
                price: product.price,
                currencyCode: product.priceFormatStyle.currencyCode,
                displayName: product.displayName,
                description: product.description,
                subscriptionGroupId: subscription?.subscriptionGroupID,
                subscriptionPeriod: subscription.map { AppActorSubscriptionPeriod(storeKitPeriod: $0.subscriptionPeriod) },
                introductoryOffer: subscription?.introductoryOffer.map { AppActorSubscriptionOffer(storeKitOffer: $0) },
                promotionalOffers: subscription?.promotionalOffers.map { AppActorSubscriptionOffer(storeKitOffer: $0) } ?? [],
                storeProduct: product
            )
        }
    }

    private func clearIntroChecks() {
        for check in introChecks.values { check.invalidate() }
        introChecks.removeAll()
    }

    /// Start only after the product result has passed the session and storefront checks.
    /// Prioritize the default offering without making other groups wait for it.
    func preparingIntroEligibility(for offerings: AppActorOfferings, storefrontId: String?) -> AppActorOfferings {
        if !isStorefrontCompatible(current: storefrontId) { clearIntroChecks() }
        let previous = introChecks
        introChecks.removeAll(keepingCapacity: true)
        let checker = introEligibilityChecker
        let storefront = storefrontIdProvider

        func prepare(_ package: AppActorPackage, priority: TaskPriority) -> AppActorPackage {
            guard package.introductoryOffer != nil else { return package }
            let key: IntroKey
            let check: @Sendable () async -> Bool
            if let group = package.subscriptionGroupId, !group.isEmpty {
                key = .group(group)
                check = { await checker(group) }
            } else if let product = package.storeProduct, let subscription = product.subscription {
                key = .product(product.id)
                check = { await subscription.isEligibleForIntroOffer }
            } else {
                return package
            }

            let shared = introChecks[key] ?? previous[key] ?? AppActorIntroOfferCheck(priority: priority) {
                guard await check(), !Task.isCancelled else { return false }
                return Self.storefrontsCompatible(storefrontId, await storefront())
            }
            introChecks[key] = shared
            var copy = package
            copy.introOfferCheck = shared
            return copy
        }

        let current = offerings.current?.mapPackages { prepare($0, priority: .utility) }
        let all = offerings.all.mapValues { offering in
            if let current, current.id == offering.id { return current }
            return offering.mapPackages { prepare($0, priority: .background) }
        }
        for (key, check) in previous where introChecks[key] == nil { check.invalidate() }
        return AppActorOfferings(current: current, all: all, productEntitlements: offerings.productEntitlements,
                                 verification: offerings.verification)
    }

    /// Extracts active App Store product IDs, bulk-fetches from StoreKit, builds public models.
    /// Drops packages/offerings that have zero products after enrichment.
    private func enrich(dto: AppActorOfferingsResponseDTO, verification: AppActorVerificationResult = .notRequested) async throws -> AppActorOfferings {
        let totalStart = CFAbsoluteTimeGetCurrent()
        let activeIds = dto.activeStoreProductIds

        guard !activeIds.isEmpty else {
            // Server returned offerings with no active App Store product IDs — valid empty config
            Log.offerings.info("  ⏱ offerings/storekit: \(Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)) ms (products: 0 ms, build: 0 ms, 0 product(s))")
            return AppActorOfferings(current: nil, all: [:], productEntitlements: dto.productEntitlements, verification: verification)
        }

        // Bulk fetch from StoreKit
        let productsStart = CFAbsoluteTimeGetCurrent()
        let productMap = try await productFetcher.fetchProducts(for: activeIds)
        let productsMs = Int((CFAbsoluteTimeGetCurrent() - productsStart) * 1000)

        let missingIds = activeIds.subtracting(Set(productMap.keys))
        if !missingIds.isEmpty {
            Log.offerings.warn("StoreKit products not found: \(missingIds.sorted().joined(separator: ", "))")
        }

        if productMap.isEmpty {
            Log.offerings.error("All StoreKit products missing — cannot build offerings. Missing IDs: \(activeIds.sorted().joined(separator: ", "))")
            throw AppActorError.storeKitProductsMissing(requestedIds: activeIds)
        }

        let buildStart = CFAbsoluteTimeGetCurrent()
        let productInfos = productMap.mapValues(EnrichedProductInfo.init(product:))
        let offerings = Self.buildOfferings(from: dto, products: productInfos, verification: verification)
        let modelBuildMs = Int((CFAbsoluteTimeGetCurrent() - buildStart) * 1000)
        let totalMs = Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)
        Log.offerings.info("  ⏱ offerings/storekit: \(totalMs) ms (products: \(productsMs) ms, build: \(modelBuildMs) ms, \(activeIds.count) product(s))")
        return offerings
    }

    /// Pure DTO + StoreKit metadata projection into public `AppActorOfferings`.
    static func buildOfferings(
        from dto: AppActorOfferingsResponseDTO,
        products productMap: [String: EnrichedProductInfo],
        verification: AppActorVerificationResult = .notRequested
    ) -> AppActorOfferings {
        // Build offerings, filtering out missing products
        var allOfferings: [String: AppActorOffering] = [:]
        var currentOffering: AppActorOffering?

        for offeringDTO in dto.offerings {
            var enrichedPackages: [AppActorPackage] = []

            for packageDTO in offeringDTO.packages where packageDTO.isActive {
                let appStoreRefs = packageDTO.products.filter { $0.store == .appStore }
                guard let productRef = appStoreRefs.first(where: {
                    let lookupId = $0.storeProductId ?? $0.productId
                    return productMap[lookupId] != nil
                }) else {
                    let missingIds = appStoreRefs.map { $0.storeProductId ?? $0.productId }
                    Log.offerings.warn("Offering '\(offeringDTO.id)': skipping package '\(packageDTO.packageType)' — StoreKit product(s) not found: \(missingIds.joined(separator: ", "))")
                    continue
                }

                let lookupId = productRef.storeProductId ?? productRef.productId
                guard let skProduct = productMap[lookupId] else {
                    continue
                }

                let pkgType = AppActorPackageType(serverString: packageDTO.packageType)
                let customIdentifier: String? = (pkgType == .custom) ? packageDTO.packageType : nil
                let packageId = packageDTO.id ?? "\(offeringDTO.id)_\(packageDTO.packageType)"

                enrichedPackages.append(AppActorPackage(
                    id: packageId,
                    lookupKey: packageDTO.lookupKey,
                    packageType: pkgType,
                    customTypeIdentifier: customIdentifier,
                    store: productRef.store,
                    productId: productRef.productId,
                    storeProductId: productRef.storeProductId,
                    basePlanId: productRef.basePlanId,
                    offerId: productRef.offerId,
                    localizedPriceString: skProduct.displayPrice,
                    offeringId: offeringDTO.id,
                    displayName: packageDTO.displayName,
                    metadata: packageDTO.metadata,
                    tokenAmount: packageDTO.tokenAmount,
                    position: packageDTO.position,
                    price: skProduct.price,
                    currencyCode: skProduct.currencyCode,
                    productType: productRef.productType,
                    productName: productRef.displayName ?? skProduct.displayName,
                    productDescription: skProduct.description,
                    subscriptionGroupId: skProduct.subscriptionGroupId,
                    subscriptionPeriod: skProduct.subscriptionPeriod,
                    introductoryOffer: skProduct.introductoryOffer,
                    isEligibleForIntroOffer: skProduct.isEligibleForIntroOffer,
                    promotionalOffers: skProduct.promotionalOffers,
                    storeProduct: skProduct.storeProduct
                ))
            }

            enrichedPackages.sort { ($0.position ?? 0) < ($1.position ?? 0) }

            guard !enrichedPackages.isEmpty else {
                let missingProductIds = offeringDTO.packages
                    .filter { $0.isActive }
                    .flatMap { package in
                        package.products
                            .filter { $0.store == .appStore }
                            .map { $0.storeProductId ?? $0.productId }
                    }
                Log.offerings.warn("Offering '\(offeringDTO.id)' dropped — all packages have missing StoreKit products: \(missingProductIds.joined(separator: ", "))")
                continue
            }

            let offering = AppActorOffering(
                id: offeringDTO.id,
                displayName: offeringDTO.displayName ?? offeringDTO.id,
                isCurrent: offeringDTO.isCurrent,
                lookupKey: offeringDTO.lookupKey,
                metadata: offeringDTO.metadata,
                packages: enrichedPackages
            )

            allOfferings[offering.offeringKey] = offering

            if offeringDTO.isCurrent {
                currentOffering = offering
            }
        }

        if currentOffering == nil, let serverCurrent = dto.currentOffering {
            let trimmedKey = serverCurrent.lookupKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let lookupKey = trimmedKey.isEmpty ? serverCurrent.id : trimmedKey
            currentOffering = allOfferings[lookupKey] ?? allOfferings.values.first { $0.id == serverCurrent.id }
        }

        return AppActorOfferings(current: currentOffering, all: allOfferings, productEntitlements: dto.productEntitlements, verification: verification)
    }

    // MARK: - Cold Start (Disk Cache)

    private func loadCachedPayload() async -> (value: CachedPayload, eTag: String?, cachedAt: Date, verification: AppActorVerificationResult, metadata: ResponseMetadata?)? {
        await etagManager.cached(CachedPayload.self, for: .offerings, clearOnDecodeFailure: true)
    }

    /// Attempts to load offerings from disk cache and enrich with StoreKit products.
    /// Returns `nil` if no cache or enrichment fails. Does not throw.
    func loadFromDiskCache(generation: UInt64? = nil) async -> AppActorOfferings? {
        guard let entry = await loadCachedPayload(),
              isLocaleCompatible(entry.value.preferredLocales) else {
            return nil
        }
        return await enrichAndCache(
            dto: entry.value.dto, cacheDate: entry.cachedAt, eTag: entry.eTag,
            context: "disk cache", generation: generation, verification: entry.verification
        )
    }

    /// Attempts to load offerings from the bundled fallback DTO and enrich with StoreKit products.
    /// Returns `nil` if no fallback DTO is set or enrichment fails. Does not throw.
    ///
    /// Uses `distantPast` as `cacheDate` so the result is immediately stale —
    /// the next `offerings()` call will attempt a fresh network fetch rather than
    /// serving the bundled fallback for the full TTL window.
    private func loadFromFallbackDTO(generation: UInt64? = nil) async -> AppActorOfferings? {
        guard let dto = fallbackDTO else { return nil }
        return await enrichAndCache(dto: dto, cacheDate: .distantPast, eTag: nil, context: "bundled fallback", generation: generation)
    }

    // MARK: - Enrichment Helpers

    /// Enriches a DTO with StoreKit products and caches the result.
    /// Returns `nil` if enrichment fails. Does not throw.
    /// When `generation` is provided, only writes in-memory state if generation still matches.
    private func enrichAndCache(
        dto: AppActorOfferingsResponseDTO,
        cacheDate: Date,
        eTag: String?,
        context: String,
        generation: UInt64? = nil,
        verification: AppActorVerificationResult = .notRequested
    ) async -> AppActorOfferings? {
        let eligGen = eligibilityGeneration
        let storefrontBefore = await storefrontIdProvider()
        do {
            let offerings = try await enrich(dto: dto, verification: verification)
            let currentStorefront = await storefrontIdProvider()
            guard generation == nil || cacheGeneration == generation else { return nil }
            await storeOfflineCatalog(of: dto, verified: verification == .verified)
            guard generation == nil || cacheGeneration == generation else { return nil }
            if eligibilityGeneration == eligGen,
               Self.storefrontsCompatible(storefrontBefore, currentStorefront) {
                let prepared = storeInMemory(offerings, cacheDate: cacheDate, eTag: eTag, storefrontId: currentStorefront ?? storefrontBefore)
                Log.offerings.debug("\(context): \(offerings.all.count) offering(s)")
                return prepared
            }
            if eligibilityGeneration != eligGen {
                return offerings.clearingIntroOfferEligibility()
            }
            return nil
        } catch {
            Log.offerings.debug("Enrichment failed (\(context)): \(error.localizedDescription)")
            return nil
        }
    }
}
