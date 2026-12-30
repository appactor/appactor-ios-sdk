import Foundation

/// A receipt queued for server-side validation via `PaymentProcessor`.
///
/// Each item tracks its processing phase, retry metadata, and origin sources.
/// The `key` serves as a globally unique idempotency key in the format
/// `"apple:<transactionId>"`.
struct AppActorPaymentQueueItem: Codable, Sendable {

    // MARK: - Identity

    /// Idempotency key: `"apple:<transactionId>"`.
    let key: String

    /// The app's bundle identifier.
    let bundleId: String

    /// `"sandbox"`, `"production"`, or `"unknown"` when no reliable signal is available.
    let environment: String

    /// The StoreKit transaction ID (UInt64 encoded as String).
    let transactionId: String

    // MARK: - Payload

    /// The JWS-signed transaction info. Updated on re-enqueue if a newer JWS is available.
    var jws: String

    /// Optional AppTransaction JWS used to enrich receipt posts with app-level metadata.
    var signedAppTransactionInfo: String?

    /// The app user ID associated with this receipt for server posting.
    ///
    /// Purchase-originated items preserve the user captured at purchase time across
    /// later sweep/current-identity re-enqueues. Background-only items may still
    /// migrate to the current identity to avoid stale-user queue gates after relaunch.
    var appUserId: String

    /// Whether the server accepts the item's app user ID. It doesn't for one an older SDK stored:
    /// such an item waits for `reassignUnpostedItemsWithRejectedAppUserId` instead of being
    /// posted, refused and finished with the purchase never recorded.
    var hasPostableAppUserId: Bool {
        AppActorPaymentValidation.isValidAppUserId(appUserId)
    }

    /// The product identifier.
    let productId: String

    /// Whether the product is a consumable IAP (`nil` for items persisted before this field was added).
    var isConsumable: Bool? = nil

    /// The original transaction ID for subscription renewals.
    let originalTransactionId: String?

    /// ISO 3166-1 alpha-3 storefront code, if available.
    let storefront: String?

    // MARK: - Purchase Context (Analytics Attribution)

    /// The offering that contained the purchased package. `nil` for non-package purchases
    /// (direct `Product` purchase, restore, sweep) or items persisted before this field was added.
    /// Mutable so `mergeFrom` can adopt non-nil context from a richer incoming item.
    var offeringId: String?

    /// The canonical backend package identifier. `nil` for non-package purchases
    /// or items persisted before this field was added.
    var packageId: String?

    /// Bounded, PII-free screen attribution context.
    /// Optional so older queued JSON records without this key decode cleanly as `nil`.
    var screenContext: AppActorScreenContext? = nil

    /// Whether this item carries screen attribution either directly or via `clientPurchaseContext`.
    var hasScreenContext: Bool {
        screenContext != nil || clientPurchaseContext?.screenContext != nil
    }

    /// Additive SDK context sent to the backend for purchase classification.
    /// Persisted with the queue item so retries keep the original attempt time/id.
    var clientPurchaseContext: AppActorClientPurchaseContext? = nil

    /// Optional non-blocking integration install reference read synchronously from memory.
    var integrationInstallId: String? = nil

    // MARK: - Phase State Machine

    /// Current processing phase.
    var phase: Phase

    /// Number of POST attempts made.
    var attemptCount: Int

    /// When the next retry should be attempted.
    var nextRetryAt: Date

    /// When this item was first created.
    let firstSeenAt: Date

    /// When this item was last updated (enqueue, retry, etc.).
    var lastSeenAt: Date

    /// The last error message, if any.
    var lastError: String?

    /// Which code paths enqueued this item.
    var sources: Set<Source>

    /// Stable billing/classification intent captured when the item was first queued.
    /// Kept separate from `sources`, which may grow when the same transaction is observed again.
    var sourceIntent: SourceIntent? = nil

    /// When this item was claimed for processing. Used for stale claim detection.
    var claimedAt: Date?

    // MARK: - Phase Enum

    /// Processing phases for the payment queue state machine.
    enum Phase: String, Codable, Sendable {
        /// Ready for POST (or waiting for backoff to expire).
        case needsPost
        /// Claimed and currently being POSTed.
        case posting
        /// POST succeeded or permanently rejected; transaction needs `.finish()`.
        case needsFinish
        /// Terminal item kept only for diagnostics after a permanent/decode-mismatch failure.
        case deadLettered

        /// Unknown phases from older queue records are retried as `.needsPost` so a single
        /// unrecognized value never makes the queue file unreadable.
        init(from decoder: Decoder) throws {
            let rawValue = try decoder.singleValueContainer().decode(String.self)
            self = Phase(rawValue: rawValue) ?? .needsPost
        }
    }

    // MARK: - Source Enum

    /// Origin of the queue item — tracks which code path enqueued it.
    enum Source: String, Codable, Sendable {
        /// Enqueued from an explicit `purchase()` call.
        case purchase
        /// Enqueued from `Transaction.updates` listener.
        case transactionUpdates
        /// Enqueued from `restorePurchases()` / `scanCurrentEntitlements()`.
        case restore
        /// Enqueued from `sweepUnfinished()` at app launch.
        case sweep
    }

    enum SourceIntent: String, Codable, Sendable {
        case purchase
        case restore
        case sync
        case queue

        fileprivate var priority: Int {
            switch self {
            case .queue:
                return 0
            case .sync:
                return 1
            case .restore:
                return 2
            case .purchase:
                return 3
            }
        }
    }

    static func inferredSourceIntent(from sources: Set<Source>) -> SourceIntent {
        if sources.contains(.purchase) {
            return .purchase
        }
        if sources.contains(.restore) { return .restore }
        if sources.contains(.sweep) { return .sync }
        if sources.contains(.transactionUpdates) { return .queue }
        return .purchase
    }

    static func resolvedSourceIntent(stored: SourceIntent?, sources: Set<Source>) -> SourceIntent {
        let inferred = inferredSourceIntent(from: sources)
        guard let stored else { return inferred }
        if stored == .purchase && !sources.contains(.purchase) {
            return inferred
        }
        return stored
    }

    // MARK: - Key Construction

    /// Idempotency key: `"apple:<transactionId>"`.
    static func makeKey(transactionId: String) -> String {
        "apple:\(transactionId)"
    }

    /// Builds a user-scoped posted-ledger key so switching users on the same device
    /// never suppresses posts or restores for another account.
    static func makeLedgerKey(appUserId: String, transactionId: String, isRevoked: Bool = false) -> String {
        let base = "\(appUserId):apple:\(transactionId)"
        return isRevoked ? "\(base):revoked" : base
    }

    /// The posted-ledger key for what this item would tell the server, scoped by `appUserId`.
    var ledgerKey: String {
        Self.makeLedgerKey(appUserId: appUserId, transactionId: transactionId, isRevoked: isRevokedInJWS)
    }

    var revocationLedgerKey: String {
        Self.makeLedgerKey(appUserId: appUserId, transactionId: transactionId, isRevoked: true)
    }

    private var isRevokedInJWS: Bool {
        AppActorASATransactionSupport.decodeJWSPayload(jws)?["revocationDate"] is NSNumber
    }

    // MARK: - Merge

    /// Merges an incoming item (e.g. from sweepUnfinished re-enqueue) into this existing item.
    /// Updates JWS and sources; resets dead-lettered items for a fresh retry cycle.
    mutating func mergeFrom(_ incoming: AppActorPaymentQueueItem) {
        jws = incoming.jws
        if signedAppTransactionInfo == nil { signedAppTransactionInfo = incoming.signedAppTransactionInfo }
        let previousSources = sources
        let existingIntent = Self.resolvedSourceIntent(stored: sourceIntent, sources: previousSources)
        let incomingIntent = Self.resolvedSourceIntent(stored: incoming.sourceIntent, sources: incoming.sources)
        let shouldAdoptIncomingAppUserId = shouldAdoptAppUserId(from: incoming)
        sources = sources.union(incoming.sources)
        sourceIntent = incomingIntent.priority > existingIntent.priority ? incomingIntent : existingIntent
        lastSeenAt = incoming.lastSeenAt
        // Prefer non-nil purchase context from the richer source (e.g. purchase flow
        // re-enqueuing an item that arrived earlier via sweep with nil context).
        if isConsumable == nil { isConsumable = incoming.isConsumable }
        if offeringId == nil { offeringId = incoming.offeringId }
        if packageId == nil { packageId = incoming.packageId }
        if screenContext == nil { screenContext = incoming.screenContext }
        if integrationInstallId == nil { integrationInstallId = incoming.integrationInstallId }
        if shouldAdoptClientPurchaseContext(from: incoming.clientPurchaseContext) {
            clientPurchaseContext = incoming.clientPurchaseContext
        }

        if shouldAdoptIncomingAppUserId {
            appUserId = incoming.appUserId
            nextRetryAt = min(nextRetryAt, incoming.nextRetryAt)
            claimedAt = nil
        }

        if phase == .deadLettered {
            phase = .needsPost
            attemptCount = 0
            nextRetryAt = incoming.nextRetryAt
            claimedAt = nil
        }
    }

    private func shouldAdoptClientPurchaseContext(from incoming: AppActorClientPurchaseContext?) -> Bool {
        guard let incoming else { return false }
        guard let existing = clientPurchaseContext else { return true }
        if incoming.hasPurchaseAttempt && !existing.hasPurchaseAttempt { return true }
        if incoming.clientDeliverySource == .purchaseFlow && existing.clientDeliverySource != .purchaseFlow { return true }
        return false
    }

    private func shouldAdoptAppUserId(from incoming: AppActorPaymentQueueItem) -> Bool {
        guard appUserId != incoming.appUserId, phase != .posting, phase != .needsFinish else {
            return false
        }

        let existingHasPurchaseBinding = Self.hasCapturedPurchaseBinding(
            context: clientPurchaseContext,
            offeringId: offeringId,
            packageId: packageId
        )

        // Preserve the original purchase-user binding once a purchase flow has
        // captured it. Otherwise, allow newer observations to refresh stale
        // background identities so the queue can still make progress after login.
        return !existingHasPurchaseBinding
    }

    private static func hasCapturedPurchaseBinding(
        context: AppActorClientPurchaseContext?,
        offeringId: String?,
        packageId: String?
    ) -> Bool {
        if context?.hasPurchaseAttempt == true { return true }
        if context?.clientDeliverySource == .purchaseFlow { return true }
        if context?.screenContext != nil { return true }
        if offeringId != nil || packageId != nil { return true }
        return false
    }
}

extension AppActorPaymentQueueItem.Source {
    var defaultClientDeliverySource: AppActorClientDeliverySource {
        switch self {
        case .purchase:
            return .purchaseFlow
        case .transactionUpdates:
            return .transactionUpdates
        case .restore:
            return .currentEntitlements
        case .sweep:
            return .unfinished
        }
    }
}
