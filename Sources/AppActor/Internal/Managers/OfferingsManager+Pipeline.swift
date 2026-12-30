import Foundation
import StoreKit

extension AppActorOfferingsManager {
    // MARK: - Pipeline

    func executePipeline(generation: UInt64) async throws -> AppActorOfferings {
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

    func fetchNetworkStageCoalesced(generation: UInt64) async throws -> NetworkStagePayload {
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

        switch result {
        case .fresh(let dto, let eTag, let requestId, let signatureVerified):
            Log.offerings.debug("  ⏱ offerings/api: \(apiMs) ms (200 fresh)")
            let verification = AppActorVerificationResult.from(signatureVerified: signatureVerified)
            await storeFreshPayload(dto, eTag: eTag, verified: signatureVerified, metadata: metadata)
            guard cacheGeneration == generation else { throw CancellationError() }
            lastRequestId = requestId
            return NetworkStagePayload(dto: dto, cacheDate: dateProvider(), eTag: eTag, verification: verification)

        case .notModified(let eTag, let requestId):
            Log.offerings.debug("  ⏱ offerings/api: \(apiMs) ms (304 not modified)")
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
                lastStoreKitFetchMs = 0
                Log.offerings.debug("Offerings not modified (304), using in-memory cache")
                Log.offerings.debug("  ⏱ offerings/storekit: 0 ms (memory cache hit)")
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
    func storeOfflineCatalog(of dto: AppActorOfferingsResponseDTO, verified: Bool) async {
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
    func startEnrichmentTaskIfNeeded(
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

    func clearIntroChecks() {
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
            lastStoreKitFetchMs = 0
            Log.offerings.debug("  ⏱ offerings/storekit: \(Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)) ms (products: 0 ms, build: 0 ms, 0 product(s))")
            return AppActorOfferings(current: nil, all: [:], productEntitlements: dto.productEntitlements, verification: verification)
        }

        // Bulk fetch from StoreKit
        let productsStart = CFAbsoluteTimeGetCurrent()
        let productMap = try await productFetcher.fetchProducts(for: activeIds)
        let productsMs = Int((CFAbsoluteTimeGetCurrent() - productsStart) * 1000)
        lastStoreKitFetchMs = productsMs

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
        Log.offerings.debug("  ⏱ offerings/storekit: \(totalMs) ms (products: \(productsMs) ms, build: \(modelBuildMs) ms, \(activeIds.count) product(s))")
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
                    if missingIds.isEmpty {
                        Log.offerings.warn("Offering '\(offeringDTO.id)': skipping package '\(packageDTO.packageType)' — no iOS StoreKit product configured")
                    } else {
                        Log.offerings.warn("Offering '\(offeringDTO.id)': skipping package '\(packageDTO.packageType)' — StoreKit product(s) not found: \(missingIds.joined(separator: ", "))")
                    }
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
                if missingProductIds.isEmpty {
                    Log.offerings.warn("Offering '\(offeringDTO.id)' dropped — no active packages have an iOS StoreKit product configured")
                } else {
                    Log.offerings.warn("Offering '\(offeringDTO.id)' dropped — all packages have missing StoreKit products: \(missingProductIds.joined(separator: ", "))")
                }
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

    func loadCachedPayload() async -> (value: CachedPayload, eTag: String?, cachedAt: Date, verification: AppActorVerificationResult, metadata: ResponseMetadata?)? {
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

    /// Loads offerings from the bundled fallback DTO using `.distantPast` so it is immediately stale.
    func loadFromFallbackDTO(generation: UInt64? = nil) async -> AppActorOfferings? {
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
