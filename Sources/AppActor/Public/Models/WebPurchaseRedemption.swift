import Foundation

/// A parsed web-purchase redemption token (for example from a Stripe checkout
/// bounce URL containing `#token=<token>`).
///
/// The token is a bearer credential — never log ``token``.
public struct AppActorWebPurchaseRedemption: Sendable, Equatable {

    /// The redemption token extracted from the URL or passed directly.
    public let token: String

    /// Creates a redemption handle from a raw token.
    ///
    /// Returns `nil` if the token is empty or contains characters outside the
    /// URL-safe base64 alphabet (`A-Z`, `a-z`, `0-9`, `-`, `_`).
    public init?(token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 256,
              trimmed.utf8.allSatisfy(Self.isTokenByte) else {
            return nil
        }
        self.token = trimmed
    }

    /// Parses a redemption link URL.
    ///
    /// Checks the URL fragment first (the backend emits `#token=<token>` so the
    /// bearer credential is never sent in HTTP requests or referrer headers), then
    /// falls back to `token` or `redemption_token` query parameters.
    public static func parse(from url: URL) -> AppActorWebPurchaseRedemption? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        if let fragment = components.percentEncodedFragment,
           let token = parameterValue(in: fragment, keys: ["token", "redemption_token"]) {
            return AppActorWebPurchaseRedemption(token: token)
        }
        if let items = components.queryItems {
            for key in ["token", "redemption_token"] {
                if let value = items.first(where: { $0.name == key })?.value,
                   let redemption = AppActorWebPurchaseRedemption(token: value) {
                    return redemption
                }
            }
        }
        return nil
    }

    private static func parameterValue(in encodedPairs: String, keys: [String]) -> String? {
        var found: [String: String] = [:]
        for pair in encodedPairs.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let rawKey = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            guard keys.contains(rawKey) else { continue }
            let rawValue = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            if found[rawKey] == nil {
                found[rawKey] = rawValue
            }
        }
        for key in keys {
            if let value = found[key], !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // -
            || byte == 0x5F // _
    }
}

public extension URL {
    /// Extracts an ``AppActorWebPurchaseRedemption`` if this URL contains a valid
    /// web-purchase redemption token in its fragment or query string.
    var asWebPurchaseRedemption: AppActorWebPurchaseRedemption? {
        AppActorWebPurchaseRedemption.parse(from: self)
    }
}

/// Result of redeeming a web purchase token against `POST /v1/payment/redemptions/stripe`.
public enum AppActorWebPurchaseRedemptionResult: Sendable {
    /// Redemption succeeded. Contains the latest server-authoritative ``AppActorCustomerInfo``.
    case success(AppActorCustomerInfo)
    /// The token was rejected as missing, invalid, or already redeemed (`404`).
    case invalidToken
    /// The redemption token has expired (`404 redemption_token_expired`).
    case expired
    /// The purchase already belongs to another identified user (`409 already_owned`).
    case alreadyOwned
    /// A configuration, network, rate-limit, decoding, or server error occurred.
    case error(AppActorError)
}
