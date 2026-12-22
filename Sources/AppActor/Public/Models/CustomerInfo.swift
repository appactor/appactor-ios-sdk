import Foundation

/// Single source of truth for a user's entitlement and purchase state.
///
/// `AppActorCustomerInfo` is an immutable snapshot — every state change produces
/// a brand-new instance to avoid partial-update bugs.
///
/// Works in **both modes**:
/// - **Local mode:** `entitlements` populated from StoreKit 2; `subscriptions`,
///   `nonSubscriptions` are empty dicts; `consumableBalances` is populated;
///   payment-mode fields (`appUserId`, `requestDate`, etc.) are `nil`.
/// - **Payment mode:** All fields populated from server; `consumableBalances` is `nil`.
public struct AppActorCustomerInfo: Sendable, Codable, Equatable {

    // MARK: - Universal Fields

    /// All entitlements keyed by their identifier.
    public let entitlements: [String: AppActorEntitlementInfo]

    /// All subscriptions keyed by an opaque subscription key.
    /// iOS keys are typically `ios:{productId}` while Android may use compound keys.
    public let subscriptions: [String: AppActorSubscriptionInfo]

    /// Non-subscription purchases keyed by backend-defined grouping keys.
    public let nonSubscriptions: [String: [AppActorNonSubscription]]

    /// Consumable balances keyed by product ID. `nil` in payment mode.
    public let consumableBalances: [String: Int]?

    /// Token balance reported by the payment backend. `nil` in local mode and
    /// when token support is disabled on the server.
    public let tokenBalance: AppActorTokenBalance?

    /// When this snapshot was generated.
    public let snapshotDate: Date

    // MARK: - Payment-mode Fields (nil in local mode)

    /// The server-assigned user ID. `nil` in local mode.
    public let appUserId: String?

    /// The server request ID for this snapshot. `nil` in local mode.
    public let requestId: String?

    /// The server request date. `nil` in local mode.
    public let requestDate: Date?

    /// When the user was first seen by the server. `nil` in local mode.
    public let firstSeen: Date?

    /// When the user was last seen by the server. `nil` in local mode.
    public let lastSeen: Date?

    /// The management URL for subscription management. `nil` in local mode.
    public let managementUrl: String?

    /// Stores that currently hold an active duplicate subscription alongside another store
    /// (for example `["app_store", "stripe"]`). `nil` when there are no duplicate active
    /// subscriptions across stores.
    public let duplicateSubscriptionStores: [String]?

    /// `true` when entitlements were derived locally from StoreKit transactions
    /// rather than confirmed by the server. The next `getCustomerInfo()` call
    /// will replace this with server-authoritative data.
    public let isComputedOffline: Bool

    /// How this snapshot's data was verified.
    /// - `.verified`: server response signature passed Ed25519 verification.
    /// - `.verifiedOnDevice`: entitlements derived from StoreKit 2 verified transactions.
    /// - `.notRequested`: verification was not performed.
    /// - `.failed`: verification was attempted but failed.
    public let verification: AppActorVerificationResult

    /// Mapping of product IDs to entitlement keys they grant.
    /// Populated from offerings cache, NOT from the customer endpoint.
    /// Remains `nil` when constructed from server customer responses.
    public let productEntitlements: [String: [String]]?

    // MARK: - Computed Helpers

    /// All currently active entitlements.
    public var activeEntitlements: [String: AppActorEntitlementInfo] {
        entitlements.filter { $0.value.isActive }
    }

    /// Set of active entitlement keys for quick lookups.
    public var activeEntitlementKeys: Set<String> {
        Set(activeEntitlements.keys)
    }

    /// Returns `true` if the given entitlement key is currently active.
    public func hasActiveEntitlement(_ key: String) -> Bool {
        entitlements[key]?.isActive == true
    }

    /// Compatibility alias for `requestDate`.
    public var requestDateParsed: Date? { requestDate }

    /// Compatibility alias for `firstSeen`.
    public var firstSeenDate: Date? { firstSeen }

    /// Compatibility alias for `lastSeen`.
    public var lastSeenDate: Date? { lastSeen }

    /// Returns a copy with the given verification result.
    func withVerification(_ result: AppActorVerificationResult) -> AppActorCustomerInfo {
        AppActorCustomerInfo(
            entitlements: entitlements, subscriptions: subscriptions,
            nonSubscriptions: nonSubscriptions, consumableBalances: consumableBalances,
            tokenBalance: tokenBalance, snapshotDate: snapshotDate,
            appUserId: appUserId, requestId: requestId, requestDate: requestDate,
            firstSeen: firstSeen, lastSeen: lastSeen, managementUrl: managementUrl,
            duplicateSubscriptionStores: duplicateSubscriptionStores,
            isComputedOffline: isComputedOffline, verification: result,
            productEntitlements: productEntitlements
        )
    }

    /// Returns `true` when any entitlement or subscription changes active state between `cachedAt` and `now`.
    func hasCrossedTimeBoundary(between cachedAt: Date, and now: Date) -> Bool {
        guard now > cachedAt else { return false }
        if entitlements.values.contains(where: { $0.isActive(at: cachedAt) != $0.isActive(at: now) }) {
            return true
        }
        if subscriptions.values.contains(where: { $0.isActive(at: cachedAt) != $0.isActive(at: now) }) {
            return true
        }
        return false
    }

    /// Returns an offline-computed copy with matching `.appStore` entitlements/subscriptions revoked.
    /// Never revokes non-Apple entitlements (`.stripe`, `.promotional`, `.playStore`, `.unknown`, `nil`)
    /// or entitlements still backed by another active Apple product or non-Apple duplicate store.
    func applyingVerifiedAppleRevocations(
        revokedProductIds: Set<String>,
        activeAppleProductIds: Set<String> = [],
        productEntitlements: [String: [String]] = [:]
    ) -> AppActorCustomerInfo? {
        guard !revokedProductIds.isEmpty else { return nil }
        return applyVerifiedAppleRevocationsInternal(
            revokedProductIds: revokedProductIds,
            revokedTransactions: nil,
            activeAppleProductIds: activeAppleProductIds,
            productEntitlements: productEntitlements
        )
    }

    func applyingVerifiedAppleRevocations(
        revokedTransactions: [AppActorSilentSyncTransaction],
        activeAppleProductIds: Set<String> = [],
        productEntitlements: [String: [String]] = [:]
    ) -> AppActorCustomerInfo? {
        guard !revokedTransactions.isEmpty else { return nil }
        let revokedProductIds = Set(revokedTransactions.map(\.productId))
        return applyVerifiedAppleRevocationsInternal(
            revokedProductIds: revokedProductIds,
            revokedTransactions: revokedTransactions,
            activeAppleProductIds: activeAppleProductIds,
            productEntitlements: productEntitlements
        )
    }

    private func applyVerifiedAppleRevocationsInternal(
        revokedProductIds: Set<String>,
        revokedTransactions: [AppActorSilentSyncTransaction]?,
        activeAppleProductIds: Set<String>,
        productEntitlements: [String: [String]]
    ) -> AppActorCustomerInfo? {
        let hasNonAppleDuplicateStore = (duplicateSubscriptionStores ?? []).contains {
            $0 != AppActorStore.appStore.rawValue
        }
        var nonAppleCoveredEntitlements = Set<String>()
        for subscription in subscriptions.values
        where subscription.isActive && subscription.store != nil && subscription.store != .appStore {
            let mapped = productEntitlements[subscription.subscriptionKey]
                ?? productEntitlements[subscription.productIdentifier]
                ?? []
            nonAppleCoveredEntitlements.formUnion(mapped)
        }
        // Do not subtract `revokedProductIds`: StoreKitEntitlementChecker already excludes revoked,
        // upgraded, and expired transactions, so presence here means a newer active transaction exists.
        let activeEntitlementIdsFromActiveAppleProducts = Set(
            activeAppleProductIds.flatMap { productId in
                productEntitlements["ios:\(productId)"] ?? productEntitlements[productId] ?? []
            }
        )

        func matchesRevokedChain(_ subscription: AppActorSubscriptionInfo) -> Bool {
            guard let revokedTransactions else {
                return revokedProductIds.contains(subscription.productIdentifier)
            }
            guard !activeAppleProductIds.contains(subscription.productIdentifier) else {
                return false
            }
            let candidates = revokedTransactions.filter { $0.productId == subscription.productIdentifier }
            guard !candidates.isEmpty else { return false }
            if subscription.latestTransactionId == nil && subscription.originalTransactionId == nil {
                return true
            }
            return candidates.contains { tx in
                if let latestId = subscription.latestTransactionId, !latestId.isEmpty, tx.transactionId == latestId {
                    return true
                }
                if let origId = subscription.originalTransactionId, !origId.isEmpty, tx.originalTransactionId == origId {
                    return true
                }
                return false
            }
        }

        var nextEntitlements = entitlements
        var nextSubscriptions = subscriptions
        var didChange = false

        for (key, entitlement) in entitlements {
            guard entitlement.isActive,
                  entitlement.store == .appStore,
                  let productID = entitlement.productID,
                  revokedProductIds.contains(productID),
                  !activeAppleProductIds.contains(productID),
                  !activeEntitlementIdsFromActiveAppleProducts.contains(key) else {
                continue
            }
            let protectedByNonApple = nonAppleCoveredEntitlements.contains(key)
                || (nonAppleCoveredEntitlements.isEmpty && hasNonAppleDuplicateStore)
            if protectedByNonApple {
                continue
            }
            if revokedTransactions != nil {
                let appleSubsForProduct = subscriptions.values.filter {
                    $0.isActive && $0.store == .appStore && $0.productIdentifier == productID
                }
                if !appleSubsForProduct.isEmpty && !appleSubsForProduct.contains(where: matchesRevokedChain) {
                    continue
                }
            }
            nextEntitlements[key] = AppActorEntitlementInfo(
                id: entitlement.id,
                isActive: false,
                productID: entitlement.productID,
                originalPurchaseDate: entitlement.originalPurchaseDate,
                expirationDate: entitlement.expirationDate,
                ownershipType: entitlement.ownershipType,
                periodType: entitlement.periodType,
                willRenew: false,
                subscriptionStatus: .revoked,
                store: entitlement.store,
                basePlanId: entitlement.basePlanId,
                offerId: entitlement.offerId,
                isSandbox: entitlement.isSandbox,
                cancellationReason: entitlement.cancellationReason,
                gracePeriodExpiresAt: entitlement.gracePeriodExpiresAt,
                billingIssueDetectedAt: entitlement.billingIssueDetectedAt,
                unsubscribeDetectedAt: entitlement.unsubscribeDetectedAt,
                renewedAt: entitlement.renewedAt,
                startsAt: entitlement.startsAt,
                grantedBy: entitlement.grantedBy,
                activePromotionalOfferType: entitlement.activePromotionalOfferType,
                activePromotionalOfferId: entitlement.activePromotionalOfferId
            )
            didChange = true
        }

        for (key, subscription) in subscriptions {
            guard subscription.isActive,
                  subscription.store == .appStore,
                  !activeAppleProductIds.contains(subscription.productIdentifier),
                  matchesRevokedChain(subscription) else {
                continue
            }
            nextSubscriptions[key] = AppActorSubscriptionInfo(
                subscriptionKey: subscription.subscriptionKey,
                productIdentifier: subscription.productIdentifier,
                basePlanId: subscription.basePlanId,
                offerId: subscription.offerId,
                isActive: false,
                expiresDate: subscription.expiresDate,
                purchaseDate: subscription.purchaseDate,
                startsAt: subscription.startsAt,
                periodType: subscription.periodType,
                store: subscription.store,
                status: "revoked",
                autoRenew: false,
                isSandbox: subscription.isSandbox,
                gracePeriodExpiresAt: subscription.gracePeriodExpiresAt,
                unsubscribeDetectedAt: subscription.unsubscribeDetectedAt,
                cancellationReason: subscription.cancellationReason,
                renewedAt: subscription.renewedAt,
                originalTransactionId: subscription.originalTransactionId,
                latestTransactionId: subscription.latestTransactionId,
                activePromotionalOfferType: subscription.activePromotionalOfferType,
                activePromotionalOfferId: subscription.activePromotionalOfferId
            )
            didChange = true
        }

        guard didChange else { return nil }
        return AppActorCustomerInfo(
            entitlements: nextEntitlements,
            subscriptions: nextSubscriptions,
            nonSubscriptions: nonSubscriptions,
            consumableBalances: consumableBalances,
            tokenBalance: tokenBalance,
            snapshotDate: snapshotDate,
            appUserId: appUserId,
            requestId: requestId,
            requestDate: requestDate,
            firstSeen: firstSeen,
            lastSeen: lastSeen,
            managementUrl: managementUrl,
            duplicateSubscriptionStores: duplicateSubscriptionStores,
            isComputedOffline: true,
            verification: .verifiedOnDevice,
            productEntitlements: self.productEntitlements
        )
    }

    // MARK: - Empty

    /// An empty `AppActorCustomerInfo` with no active purchases.
    /// Uses `Date.distantPast` as sentinel so all `.empty` instances are `Equatable`.
    public static let empty = AppActorCustomerInfo(
        entitlements: [:],
        subscriptions: [:],
        nonSubscriptions: [:],
        consumableBalances: nil,
        tokenBalance: nil,
        snapshotDate: .distantPast,
        appUserId: nil,
        requestId: nil,
        requestDate: nil,
        firstSeen: nil,
        lastSeen: nil,
        managementUrl: nil,
        duplicateSubscriptionStores: nil,
        productEntitlements: nil
    )

    // MARK: - Initializer

    public init(
        entitlements: [String: AppActorEntitlementInfo] = [:],
        subscriptions: [String: AppActorSubscriptionInfo] = [:],
        nonSubscriptions: [String: [AppActorNonSubscription]] = [:],
        consumableBalances: [String: Int]? = nil,
        tokenBalance: AppActorTokenBalance? = nil,
        snapshotDate: Date = Date(),
        appUserId: String? = nil,
        requestId: String? = nil,
        requestDate: Date? = nil,
        firstSeen: Date? = nil,
        lastSeen: Date? = nil,
        managementUrl: String? = nil,
        duplicateSubscriptionStores: [String]? = nil,
        isComputedOffline: Bool = false,
        verification: AppActorVerificationResult = .notRequested,
        productEntitlements: [String: [String]]? = nil
    ) {
        self.entitlements = entitlements
        self.subscriptions = subscriptions
        self.nonSubscriptions = nonSubscriptions
        self.consumableBalances = consumableBalances
        self.tokenBalance = tokenBalance
        self.snapshotDate = snapshotDate
        self.appUserId = appUserId
        self.requestId = requestId
        self.requestDate = requestDate
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.managementUrl = managementUrl
        self.duplicateSubscriptionStores = duplicateSubscriptionStores
        self.isComputedOffline = isComputedOffline
        self.verification = verification
        self.productEntitlements = productEntitlements
    }

    // MARK: - Defensive Decodable

    private enum CodingKeys: String, CodingKey {
        case entitlements, subscriptions, nonSubscriptions
        case consumableBalances, tokenBalance, snapshotDate
        case appUserId, requestId
        case requestDate, firstSeen, lastSeen, managementUrl, duplicateSubscriptionStores
        case isComputedOffline, verification, productEntitlements, activeEntitlementKeys
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Entitlements: try dict first (canonical new shape), then array fallback (old payment-mode shape).
        if let dict = try? container.decodeIfPresent([String: AppActorEntitlementInfo].self, forKey: .entitlements) {
            self.entitlements = dict
        } else if let lossy = try? container.decodeIfPresent(LossyDecodableArray<_LegacyEntitlement>.self, forKey: .entitlements) {
            // Old array format: each item has an "id" field — build dict keyed by id.
            var dict: [String: AppActorEntitlementInfo] = [:]
            for item in lossy.elements {
                dict[item.id] = item.info
            }
            self.entitlements = dict
        } else {
            self.entitlements = [:]
        }

        // Subscriptions: try dict first, then array fallback.
        if let dict = try? container.decodeIfPresent([String: AppActorSubscriptionInfo].self, forKey: .subscriptions) {
            self.subscriptions = dict
        } else if let lossy = try? container.decodeIfPresent(LossyDecodableArray<AppActorSubscriptionInfo>.self, forKey: .subscriptions) {
            var dict: [String: AppActorSubscriptionInfo] = [:]
            for item in lossy.elements {
                dict[item.subscriptionKey] = item
            }
            self.subscriptions = dict
        } else {
            self.subscriptions = [:]
        }

        // NonSubscriptions: try dict first, then flat array fallback.
        if let dict = try? container.decodeIfPresent([String: [AppActorNonSubscription]].self, forKey: .nonSubscriptions) {
            self.nonSubscriptions = dict
        } else if let lossy = try? container.decodeIfPresent(LossyDecodableArray<AppActorNonSubscription>.self, forKey: .nonSubscriptions) {
            var dict: [String: [AppActorNonSubscription]] = [:]
            for item in lossy.elements {
                dict[item.productIdentifier, default: []].append(item)
            }
            self.nonSubscriptions = dict
        } else {
            self.nonSubscriptions = [:]
        }

        self.consumableBalances = try? container.decodeIfPresent([String: Int].self, forKey: .consumableBalances)
        self.tokenBalance = try? container.decodeIfPresent(AppActorTokenBalance.self, forKey: .tokenBalance)
        self.snapshotDate = container.customerDate(forKey: .snapshotDate) ?? Date()
        self.appUserId = try? container.decodeIfPresent(String.self, forKey: .appUserId)
        self.requestId = try? container.decodeIfPresent(String.self, forKey: .requestId)
        self.requestDate = container.customerDate(forKey: .requestDate)
        self.firstSeen = container.customerDate(forKey: .firstSeen)
        self.lastSeen = container.customerDate(forKey: .lastSeen)
        self.managementUrl = try? container.decodeIfPresent(String.self, forKey: .managementUrl)
        self.duplicateSubscriptionStores = try? container.decodeIfPresent([String].self, forKey: .duplicateSubscriptionStores)
        self.isComputedOffline = false  // Transient in-memory state — always false when decoded
        self.verification = (try? container.decodeIfPresent(AppActorVerificationResult.self, forKey: .verification)) ?? .notRequested
        self.productEntitlements = try? container.decodeIfPresent([String: [String]].self, forKey: .productEntitlements)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entitlements, forKey: .entitlements)
        try container.encode(subscriptions, forKey: .subscriptions)
        try container.encode(nonSubscriptions, forKey: .nonSubscriptions)
        try container.encodeIfPresent(consumableBalances, forKey: .consumableBalances)
        try container.encodeIfPresent(tokenBalance, forKey: .tokenBalance)
        try container.encode(snapshotDate, forKey: .snapshotDate)
        try container.encodeIfPresent(appUserId, forKey: .appUserId)
        try container.encodeIfPresent(requestId, forKey: .requestId)
        try container.encodeIfPresent(requestDate, forKey: .requestDate)
        try container.encodeIfPresent(firstSeen, forKey: .firstSeen)
        try container.encodeIfPresent(lastSeen, forKey: .lastSeen)
        try container.encodeIfPresent(managementUrl, forKey: .managementUrl)
        try container.encodeIfPresent(duplicateSubscriptionStores, forKey: .duplicateSubscriptionStores)
        try container.encode(isComputedOffline, forKey: .isComputedOffline)
        try container.encode(verification, forKey: .verification)
        try container.encodeIfPresent(productEntitlements, forKey: .productEntitlements)
        try container.encode(activeEntitlementKeys, forKey: .activeEntitlementKeys)
    }
}

// MARK: - Legacy Array Decode Helper

/// Helper for decoding old array-shaped entitlements (used in backward-compat decode path).
/// Old format: array of `{ id: "premium", isActive: true, ... }`.
private struct _LegacyEntitlement: Decodable {
    let id: String
    let info: AppActorEntitlementInfo

    init(from decoder: Decoder) throws {
        // Decode the id separately to use as key
        let container = try decoder.container(keyedBy: _LegacyEntitlementCodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        // Decode the full AppActorEntitlementInfo from the same payload
        self.info = try AppActorEntitlementInfo(from: decoder)
    }

    private enum _LegacyEntitlementCodingKeys: String, CodingKey {
        case id
    }
}

// MARK: - Lossy Array Decoding

/// Wrapper that decodes each element individually, skipping malformed items
/// instead of failing the entire array. Critical for payment data where one
/// bad entitlement/subscription must not erase all valid ones.
private struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [Element] = []
        var skipped = 0
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                result.append(element)
            } else {
                // Skip the malformed element by advancing the container
                _ = try? container.decode(AppActorAnyCodableSkip.self)
                skipped += 1
            }
        }
        if skipped > 0 {
            Log.customer.warn("LossyDecodableArray<\(Element.self)>: skipped \(skipped) malformed item(s)")
        }
        elements = result
    }
}

/// Accepts any JSON value to advance the unkeyed container past a bad element.
private struct AppActorAnyCodableSkip: Decodable {
    init(from decoder: Decoder) throws {
        _ = try? decoder.singleValueContainer()
    }
}

// MARK: - Date Parser

extension KeyedDecodingContainer {
    /// Older caches stored ISO-8601 strings. Also honor the decoder's Date strategy.
    func customerDate(forKey key: Key) -> Date? {
        if let string = try? decode(String.self, forKey: key),
           let date = AppActorCustomerDateParser.date(from: string) {
            return date
        }
        return try? decode(Date.self, forKey: key)
    }
}

enum AppActorCustomerDateParser {
    private static var formatter: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    private static var fallback: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    static func date(from string: String) -> Date? {
        formatter.date(from: string) ?? fallback.date(from: string)
    }
}

// MARK: - Fetch Result

/// Result type for conditional GET on customer endpoint.
enum AppActorCustomerFetchResult: Sendable {
    /// Fresh data from the server.
    case fresh(AppActorCustomerInfo, eTag: String?, requestId: String?, signatureVerified: Bool)
    /// Server returned 304 — cached data is still valid.
    case notModified(eTag: String?, requestId: String?)
}
