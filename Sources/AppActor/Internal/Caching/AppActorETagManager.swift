import Foundation

/// Centralized ETag and response cache manager.
///
/// Provides a single point of ETag storage, retrieval, and 304-handling logic
/// for all cacheable payment resources (offerings, customer).
///
/// When `responseVerificationEnabled` is `true`, cache entries with failed
/// verification are treated as untrusted and are not reused.
actor AppActorETagManager {

    private let diskStore: AppActorCacheDiskStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// Whether the current SDK configuration requires response signature verification.
    nonisolated let responseVerificationEnabled: Bool

    init(
        diskStore: AppActorCacheDiskStore = AppActorCacheDiskStore(),
        responseVerificationEnabled: Bool = false
    ) {
        self.diskStore = diskStore
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.responseVerificationEnabled = responseVerificationEnabled
    }

    // MARK: - ETag Retrieval

    /// Whether two ETags name the same entity once a `W/` prefix is dropped: the weak comparison
    /// the server uses (RFC 7232 §2.3.2).
    static func weakETagsMatch(_ lhs: String, _ rhs: String) -> Bool {
        func opaqueTag(_ tag: String) -> Substring {
            tag.hasPrefix("W/") ? tag.dropFirst(2) : Substring(tag)
        }
        return opaqueTag(lhs) == opaqueTag(rhs)
    }

    /// Returns the stored ETag for the resource, or nil if none/forceRefresh.
    ///
    /// When response verification is enabled, ETags from failed-verification cache
    /// entries are not returned — this forces a fresh fetch instead of a 304.
    func eTag(for resource: AppActorCacheResource, forceRefresh: Bool = false) async -> String? {
        guard !forceRefresh else { return nil }
        guard let entry = await diskStore.load(resource) else { return nil }
        // Don't reuse ETag from failed verification — force fresh fetch.
        if responseVerificationEnabled && entry.resolvedVerification == .failed {
            return nil
        }
        return entry.eTag
    }

    func metadata(for resource: AppActorCacheResource) async -> ResponseMetadata? {
        await diskStore.load(resource)?.metadata
    }

    // MARK: - Store Fresh Response

    /// Stores a fresh 200 response. The value must be Encodable.
    ///
    /// - Parameter verified: Whether this specific response was cryptographically verified.
    ///   Defaults to `responseVerificationEnabled` — pass `false` explicitly when the
    ///   response signature was not checked.
    func storeFresh<T: Encodable>(_ value: T, for resource: AppActorCacheResource, eTag: String?, verified: Bool? = nil, metadata: ResponseMetadata? = nil) async {
        guard let data = try? encoder.encode(value) else { return }
        var entry = makeCacheEntry(data: data, eTag: eTag, verified: verified)
        entry.metadata = metadata
        await diskStore.save(entry, for: resource)
    }

    @discardableResult
    func storeCustomer(
        _ info: AppActorCustomerInfo,
        for resource: AppActorCacheResource,
        eTag: String?,
        verified: Bool,
        metadata: ResponseMetadata? = nil,
        source: AppActorCacheDiskStore.CustomerWriteSource = .seed,
        mutationEpoch: UInt64? = nil,
        expectedBaseEpoch: UInt64? = nil
    ) async -> Bool {
        guard let data = try? encoder.encode(info) else { return false }
        var entry = makeCacheEntry(data: data, eTag: eTag, verified: verified)
        entry.metadata = metadata
        return await diskStore.saveCustomer(
            info,
            entry: entry,
            for: resource,
            source: source,
            mutationEpoch: mutationEpoch,
            expectedBaseEpoch: expectedBaseEpoch
        )
    }

    /// Stores raw Data as a fresh 200 response.
    func storeFreshData(_ data: Data, for resource: AppActorCacheResource, eTag: String?, verified: Bool? = nil, metadata: ResponseMetadata? = nil) async {
        var entry = makeCacheEntry(data: data, eTag: eTag, verified: verified)
        entry.metadata = metadata
        await diskStore.save(entry, for: resource)
    }

    /// Creates a cache entry with correctly mapped verification status.
    ///
    /// - `verified == true`  → `.verified` (signature passed)
    /// - `verified == false` → `.notRequested` (signature not checked, NOT a failure)
    /// - `verified == nil`   → `nil` (verification wasn't relevant to the caller)
    private func makeCacheEntry(data: Data, eTag: String?, verified: Bool?) -> AppActorCacheEntry {
        let now = AppActorClock.calibratedNow()
        return AppActorCacheEntry(
            data: data,
            eTag: eTag,
            cachedAt: now,
            verifiedAt: now,
            responseVerified: verified ?? responseVerificationEnabled,
            verificationResult: verified.map { AppActorVerificationResult.from(signatureVerified: $0) }
        )
    }

    // MARK: - Handle 304 Not Modified

    enum NotModifiedOutcome<T: Sendable>: Sendable {
        case updated(value: T, verification: AppActorVerificationResult)
        case etagMismatch
        case missingOrCorrupt
    }

    /// Handles a 304 response: atomically updates timestamp and optional rotated ETag,
    /// then returns the cached value with its verification status. Returns nil if cache is missing
    /// or `expectedETag` no longer matches disk.
    func handleNotModified<T: Decodable & Sendable>(
        _ type: T.Type,
        for resource: AppActorCacheResource,
        rotatedETag: String? = nil,
        metadata: ResponseMetadata? = nil,
        expectedETag: String? = nil,
        clearOnDecodeFailure: Bool = false
    ) async -> (value: T, verification: AppActorVerificationResult)? {
        if case .updated(let value, let verification) = await handleNotModifiedResult(
            type,
            for: resource,
            rotatedETag: rotatedETag,
            metadata: metadata,
            expectedETag: expectedETag,
            clearOnDecodeFailure: clearOnDecodeFailure
        ) {
            return (value: value, verification: verification)
        }
        return nil
    }

    func handleNotModifiedResult<T: Decodable & Sendable>(
        _ type: T.Type,
        for resource: AppActorCacheResource,
        rotatedETag: String? = nil,
        metadata: ResponseMetadata? = nil,
        expectedETag: String? = nil,
        clearOnDecodeFailure: Bool = false
    ) async -> NotModifiedOutcome<T> {
        let result = await diskStore.updateTimestampAndLoadResult(
            for: resource,
            rotatedETag: rotatedETag,
            metadata: metadata,
            expectedETag: expectedETag
        )
        let entry: AppActorCacheEntry
        switch result {
        case .updated(let loaded):
            entry = loaded
        case .etagMismatch:
            return .etagMismatch
        case .missing:
            return .missingOrCorrupt
        }
        if responseVerificationEnabled && entry.resolvedVerification == .failed {
            return .missingOrCorrupt
        }
        guard let value = try? decoder.decode(T.self, from: entry.data) else {
            if clearOnDecodeFailure {
                await diskStore.clear(resource)
            }
            return .missingOrCorrupt
        }
        return .updated(value: value, verification: entry.resolvedVerification)
    }

    // MARK: - Read Cache

    /// Loads the cached value if available.
    ///
    /// When response verification is enabled, entries with failed verification are ignored.
    func cached<T: Decodable>(
        _ type: T.Type,
        for resource: AppActorCacheResource,
        clearOnDecodeFailure: Bool = false
    ) async -> (value: T, eTag: String?, cachedAt: Date, verification: AppActorVerificationResult, metadata: ResponseMetadata?)? {
        guard let entry = await diskStore.load(resource) else { return nil }
        if responseVerificationEnabled && entry.resolvedVerification == .failed { return nil }
        guard let value = try? decoder.decode(T.self, from: entry.data) else {
            if clearOnDecodeFailure {
                await diskStore.clear(resource)
            }
            return nil
        }
        return (value: value, eTag: entry.eTag, cachedAt: entry.cachedAt, verification: entry.resolvedVerification, metadata: entry.metadata)
    }

    /// Maximum backward clock drift (5 minutes) tolerated before freshness/grace checks reject entries
    /// whose timestamp appears to be from the future (clock rolled back).
    static let maxClockBackwardDrift: TimeInterval = 5 * 60

    /// Returns true if the resource has a cache entry fresher than the given TTL.
    func isFresh(for resource: AppActorCacheResource, ttl: TimeInterval) async -> Bool {
        guard let entry = await diskStore.load(resource) else { return false }
        if responseVerificationEnabled && entry.resolvedVerification == .failed { return false }
        let age = AppActorClock.calibratedNow().timeIntervalSince(entry.cachedAt)
        return age >= -Self.maxClockBackwardDrift && age < ttl
    }

    /// Returns true if the resource's last server verification timestamp is within the bounded
    /// offline grace window (`ttl`).
    func isWithinOfflineGrace(for resource: AppActorCacheResource, ttl: TimeInterval) async -> Bool {
        guard let entry = await diskStore.load(resource) else { return false }
        if responseVerificationEnabled && entry.resolvedVerification == .failed { return false }
        let age = AppActorClock.calibratedNow().timeIntervalSince(entry.resolvedVerifiedAt)
        return age >= -Self.maxClockBackwardDrift && age <= ttl
    }

    // MARK: - Verification-mode cache invalidation

    /// Removes all failed-verification cache entries from disk when verification is enabled.
    ///
    /// Scans every cached file and removes entries whose verification result is
    /// `.failed`. This covers both offerings and all per-user customer caches.
    func clearUnverifiedIfNeeded() async {
        guard responseVerificationEnabled else { return }
        await diskStore.clearAllUnverified()
    }

    // MARK: - Clear

    /// Resets the freshness timestamp without deleting the cached data or ETag.
    /// Next fetch will treat the cache as stale but still send `If-None-Match`
    /// for a potential 304 response (bandwidth-efficient retry).
    func resetFreshness(for resource: AppActorCacheResource) async {
        await diskStore.resetFreshness(for: resource)
    }

    /// Clears cache for a specific resource.
    func clear(_ resource: AppActorCacheResource) async {
        await diskStore.clear(resource)
    }

    /// Clears every remote config cache variant for a user/context prefix.
    func clearRemoteConfigs(appUserId: String?) async {
        await diskStore.clear(prefix: AppActorCacheResource.remoteConfigsPrefix(appUserId: appUserId))
    }

    /// Clears every experiment cache variant for a user/context prefix.
    func clearExperiments(appUserId: String) async {
        await diskStore.clear(prefix: AppActorCacheResource.experimentsPrefix(appUserId: appUserId))
    }

    /// Clears all cached data.
    func clearAll() async {
        await diskStore.clearAll()
    }
}
