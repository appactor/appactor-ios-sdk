import Foundation

/// All errors that AppActor can throw.
///
/// This is a rich error type with structured metadata. Use `kind` to categorize
/// the error and metadata fields (`httpStatus`, `code`, `message`, etc.) for details.
public struct AppActorError: Error, Sendable, LocalizedError {

    /// Category of the error.
    public enum Kind: String, Sendable {
        /// SDK not configured. Call AppActor.configure() first.
        case notConfigured
        /// configure() was called more than once.
        case alreadyConfigured
        /// Client-side validation failure.
        case validation
        /// A feature is not available on the current platform.
        case notAvailable
        /// Network connectivity or timeout.
        case network
        /// Failed to decode server response.
        case decoding
        /// Server returned a non-2xx response.
        case server
        /// All StoreKit products for offerings were missing from the App Store, or StoreKit
        /// couldn't load them (code `STOREKIT_PRODUCTS_UNAVAILABLE`).
        case storeKitProductsMissing
        /// Customer not found (404 from server).
        case customerNotFound
        /// StoreKit purchase call itself failed (user-facing StoreKit error).
        case purchaseFailed
        /// Receipt post to server permanently failed (server rejected or no customer info).
        case receiptPostFailed
        /// Purchase succeeded at StoreKit level but server validation is pending.
        /// The receipt is queued for automatic retry. This is a transient condition.
        case receiptQueuedForRetry
        /// A purchase is already in progress.
        case purchaseAlreadyInProgress
        /// The product is not available in the user's storefront.
        case productNotAvailableInStorefront
        /// Response signature verification failed (tampered or forged response).
        case signatureVerificationFailed
        /// Response signature timestamp is outside the acceptable drift window.
        case signatureTimestampOutOfRange
        /// Server did not include a response signature when one was expected.
        case signatureMissing
        /// The nonce echoed by the server does not match the one sent in the request.
        case nonceMismatch
        /// v2: Intermediate key's root certification is invalid.
        case intermediateCertInvalid
        /// v2: Intermediate signing key has expired.
        case intermediateKeyExpired
        /// An offer parameter was invalid (identifier, price, signature, or missing).
        case invalidOffer
        /// The user is not eligible for the specified offer.
        case purchaseIneligible
    }

    public let kind: Kind
    public let httpStatus: Int?
    public let code: String?
    public let message: String?
    public let details: String?
    public let requestId: String?
    public let underlying: Error?
    /// Rate-limit scope (`ip`, `app`, `route`). Nil for non-rate-limit errors.
    public let scope: String?
    /// Server-suggested retry delay in seconds. Nil when the server doesn't provide one.
    public let retryAfterSeconds: Double?
    /// Whether the HTTP response carrying a server error passed cryptographic signature verification.
    public let isSignatureVerified: Bool

    init(
        kind: Kind,
        httpStatus: Int?,
        code: String?,
        message: String?,
        details: String?,
        requestId: String?,
        underlying: Error?,
        scope: String?,
        retryAfterSeconds: Double?,
        isSignatureVerified: Bool = false
    ) {
        self.kind = kind
        self.httpStatus = httpStatus
        self.code = code
        self.message = message
        self.details = details
        self.requestId = requestId
        self.underlying = underlying
        self.scope = scope
        self.retryAfterSeconds = retryAfterSeconds
        self.isSignatureVerified = isSignatureVerified
    }

    public var errorDescription: String? {
        switch kind {
        case .notConfigured:
            return "[AppActor] SDK is not configured. Call AppActor.configure() first."
        case .alreadyConfigured:
            return "[AppActor] SDK is already configured. configure() can only be called once."
        case .validation:
            return "[AppActor] Validation: \(message ?? "invalid input")"
        case .notAvailable:
            return "[AppActor] Feature not available: \(message ?? "unknown")"
        case .network:
            let detail = underlying?.localizedDescription ?? message ?? "unknown"
            return "[AppActor] Network error: \(detail)"
        case .decoding:
            let detail = underlying?.localizedDescription ?? "unknown"
            return "[AppActor] Decoding error: \(detail)"
        case .server:
            let status = httpStatus.map { "\($0)" } ?? "?"
            let serverCode = code ?? "UNKNOWN"
            let msg = message ?? "no details"
            return "[AppActor] Server error \(status) (\(serverCode)): \(msg)"
        case .storeKitProductsMissing:
            let msg = message ?? "none of the configured product IDs were found in the App Store"
            return "[AppActor] StoreKit products missing: \(msg)"
        case .customerNotFound:
            let userId = message ?? "unknown"
            return "[AppActor] Customer not found: \(userId)"
        case .purchaseFailed:
            let detail = underlying?.localizedDescription ?? message ?? "unknown error"
            return "[AppActor] Purchase failed: \(detail)"
        case .receiptPostFailed:
            var desc = "[AppActor] Receipt post failed"
            if let code { desc += " (\(code))" }
            desc += ": \(message ?? "unknown error")"
            if let requestId { desc += " [ref: \(requestId)]" }
            return desc
        case .receiptQueuedForRetry:
            return "[AppActor] Purchase succeeded but server validation is pending. Receipt is queued for automatic retry."
        case .purchaseAlreadyInProgress:
            return "[AppActor] A purchase is already in progress. Wait for it to complete before starting another."
        case .productNotAvailableInStorefront:
            return "[AppActor] Product is not available in the current storefront."
        case .signatureVerificationFailed:
            return "[AppActor] Response signature verification failed — response may have been tampered with."
        case .signatureTimestampOutOfRange:
            return "[AppActor] Response signature timestamp is outside the acceptable window."
        case .signatureMissing:
            return "[AppActor] Server did not include an expected response signature."
        case .nonceMismatch:
            return "[AppActor] Response nonce does not match the sent request nonce."
        case .intermediateCertInvalid:
            return "[AppActor] Intermediate signing key certification is invalid — possible key compromise."
        case .intermediateKeyExpired:
            return "[AppActor] Intermediate signing key has expired — server may need key rotation."
        case .invalidOffer:
            return "[AppActor] Purchase failed: invalid offer parameters."
        case .purchaseIneligible:
            return "[AppActor] Purchase failed: user is not eligible for this offer."
        }
    }

    // MARK: - Transient Classification

    /// Whether this error is transient and the operation may succeed on retry.
    /// Transient: network errors, `receiptQueuedForRetry`, clock-skewed signature windows,
    /// 408 Request Timeout, 429 rate limits, 5xx server errors, and unsigned 4xx responses.
    /// Permanent payload rejections (`isPermanentClientError`): verified `400`, non-merge `409`, `413`, `422`.
    var isTransient: Bool {
        switch kind {
        case .network, .receiptQueuedForRetry, .signatureTimestampOutOfRange:
            return true
        case .server:
            guard let status = httpStatus else { return false }
            if status == 429 || status == 408 || status >= 500 {
                return true
            }
            if (400..<500).contains(status) && !isSignatureVerified {
                return true
            }
            return false
        default:
            return false
        }
    }

    /// Whether this error represents a response signature / timestamp / nonce failure.
    var isSignatureError: Bool {
        switch kind {
        case .signatureVerificationFailed,
             .signatureTimestampOutOfRange,
             .signatureMissing,
             .nonceMismatch,
             .intermediateCertInvalid,
             .intermediateKeyExpired:
            return true
        default:
            return false
        }
    }

    /// Whether the request never reached the server or failed transitently at transport/proxy layer:
    /// the cases managers answer from their disk cache.
    var isNetworkOrServerError: Bool {
        if kind == .network || kind == .signatureTimestampOutOfRange {
            return true
        }
        guard kind == .server, let status = httpStatus else { return false }
        if status == 408 || status == 429 || status >= 500 {
            return true
        }
        return (400..<500).contains(status) && !isSignatureVerified
    }

    /// Whether the server rejected the request payload itself (400, 409, 413, 422), so the
    /// same payload will never be accepted. Auth and routing errors (401, 403, 404) are not
    /// payload rejections: they recover once the configuration is fixed.
    var isRejectedPayload: Bool {
        guard kind == .server, let status = httpStatus else { return false }
        return [400, 409, 413, 422].contains(status)
    }

    /// The server's 409 for a login that met another identity merge in progress, which it asks
    /// the SDK to retry.
    var isConcurrentIdentityMergeConflict: Bool {
        kind == .server && httpStatus == 409
            && message?.range(of: "Concurrent identity merge in progress", options: .caseInsensitive) != nil
    }

    /// Whether this is a verified permanent payload rejection (`400`, non-merge `409`, `413`, `422`).
    /// Auth/routing 4xx errors (`401`, `403`, `404`), unsigned 4xx responses, and `408`/`429` remain retryable.
    var isPermanentClientError: Bool {
        isSignatureVerified && isRejectedPayload && !isConcurrentIdentityMergeConflict
    }

    /// Receipt POST-specific 4xx codes that should be treated as transient until
    /// the backend has finished establishing the local identity.
    var isRetryableReceiptClientError: Bool {
        guard isPermanentClientError else { return false }
        switch code {
        case "USER_NOT_FOUND", "PROFILE_NOT_READY", "IDENTITY_NOT_PROPAGATED":
            return true
        default:
            return false
        }
    }

    // MARK: - Convenience Factories

    /// Internal helper for errors without HTTP/server metadata.
    /// Reduces 9-param init boilerplate for client-side errors.
    static func clientError(
        kind: Kind,
        code: String? = nil,
        message: String? = nil,
        requestId: String? = nil,
        underlying: Error? = nil
    ) -> AppActorError {
        AppActorError(
            kind: kind, httpStatus: nil, code: code,
            message: message, details: nil, requestId: requestId,
            underlying: underlying, scope: nil, retryAfterSeconds: nil
        )
    }

    /// SDK not configured.
    public static let notConfigured = clientError(kind: .notConfigured)

    /// Feature not available on current platform.
    public static func notAvailable(_ reason: String) -> AppActorError {
        .clientError(kind: .notAvailable, message: reason)
    }

    static func validationError(_ message: String) -> AppActorError {
        .clientError(kind: .validation, code: "VALIDATION_ERROR", message: message)
    }

    static func offeringsCacheMiss() -> AppActorError {
        .clientError(
            kind: .validation,
            code: "OFFERINGS_CACHE_MISS",
            message: "No locale-compatible cached offerings are available."
        )
    }

    static func networkError(_ error: Error) -> AppActorError {
        .clientError(kind: .network, message: error.localizedDescription, underlying: error)
    }

    static func decodingError(_ error: Error, requestId: String?) -> AppActorError {
        .clientError(kind: .decoding, message: error.localizedDescription, requestId: requestId, underlying: error)
    }

    static func serverError(
        httpStatus: Int,
        code: String?,
        message: String?,
        details: String?,
        requestId: String?,
        scope: String? = nil,
        retryAfterSeconds: Double? = nil,
        isSignatureVerified: Bool = true
    ) -> AppActorError {
        AppActorError(
            kind: .server, httpStatus: httpStatus, code: code,
            message: message, details: details,
            requestId: requestId, underlying: nil,
            scope: scope, retryAfterSeconds: retryAfterSeconds,
            isSignatureVerified: isSignatureVerified
        )
    }

    static func storeKitProductsMissing(requestedIds: Set<String>) -> AppActorError {
        let ids = requestedIds.sorted().joined(separator: ", ")
        return .clientError(
            kind: .storeKitProductsMissing,
            code: "STOREKIT_PRODUCTS_MISSING",
            message: "None of the requested product IDs were found: \(ids)"
        )
    }

    static func customerNotFound(appUserId: String, requestId: String?) -> AppActorError {
        AppActorError(
            kind: .customerNotFound, httpStatus: 404,
            code: "CUSTOMER_NOT_FOUND",
            message: appUserId, details: nil,
            requestId: requestId, underlying: nil,
            scope: nil, retryAfterSeconds: nil
        )
    }

    static func receiptPostFailed(_ message: String, underlying: Error? = nil) -> AppActorError {
        .clientError(kind: .receiptPostFailed, code: "RECEIPT_POST_FAILED", message: message, underlying: underlying)
    }

    static let purchaseAlreadyInProgress = clientError(
        kind: .purchaseAlreadyInProgress,
        code: "PURCHASE_IN_PROGRESS",
        message: "A purchase is already in progress"
    )

    /// A read that the SDK's own state changes (an identity switch, an entitlement change)
    /// kept cancelling. Transient, as on Android: the next call runs for the new state.
    static let stateChangedDuringOperation = clientError(
        kind: .network,
        code: "STATE_CHANGED",
        message: "State changed while performing the operation. Please retry."
    )

    static func signatureError(_ kind: Kind, requestId: String? = nil) -> AppActorError {
        .clientError(kind: kind, code: "SIGNATURE_\(kind.rawValue.uppercased())", requestId: requestId)
    }
}
