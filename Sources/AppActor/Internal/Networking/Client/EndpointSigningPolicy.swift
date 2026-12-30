import Foundation

/// Selects the response-signing mode required for a request path.
@_spi(AppActorScreens)
public enum EndpointSigningPolicy {
    case nonceRequired
    case nonceFree
    case unsigned

    /// Returns the policy for a given request path.
    public static func forPath(_ path: String) -> EndpointSigningPolicy {
        if path == "/v1/telemetry/batch" {
            return .unsigned
        }
        if path.hasPrefix(PublicCatalog.prefix) || path.hasPrefix("/v1/payment/offerings") || path.hasPrefix("/v1/remote-config") {
            return .nonceFree
        }
        return .nonceRequired
    }

    public var needsNonce: Bool { self == .nonceRequired }
}
