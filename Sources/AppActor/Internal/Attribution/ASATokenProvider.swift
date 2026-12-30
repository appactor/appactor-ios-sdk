import Foundation

// MARK: - Token Result

/// Result of attempting to fetch an ASA attribution token.
enum AppActorASATokenResult: Sendable {
    /// Token obtained successfully.
    case token(String)
    /// Platform doesn't support AdServices (macOS, watchOS, Simulator).
    /// Attribution should be marked as completed (organic).
    case unavailable
    /// Transient error (AdServices framework failure).
    /// Attribution should NOT be marked as completed — retry on next launch.
    case error(Error)
}

// MARK: - Protocol

/// Abstraction over `AAAttribution.attributionToken()` for testability.
///
/// The live implementation uses the AdServices framework on iOS.
/// Returns `.unavailable` on unsupported platforms (macOS, watchOS, Simulator, etc.).
protocol AppActorASATokenProviderProtocol: Sendable {
    /// Returns the ASA attribution token result.
    func attributionToken() async -> AppActorASATokenResult
}

// MARK: - Live Implementation

/// Production token provider using Apple's AdServices framework.
///
/// - iOS (physical device): calls `AAAttribution.attributionToken()`
/// - Simulator and all other platforms: returns `.unavailable`
final class AppActorASALiveTokenProvider: AppActorASATokenProviderProtocol, Sendable {

    /// Maximum number of token fetch attempts before returning error.
    private static let maxRetries = 2
    /// Delay between retry attempts (1 second).
    private static let retryDelay: UInt64 = 1_000_000_000 // 1s in nanoseconds

    func attributionToken() async -> AppActorASATokenResult {
        guard !Task.isCancelled else {
            Log.attribution.debug("Token fetch cancelled")
            return .error(CancellationError())
        }

        #if targetEnvironment(simulator)
        // Simulator doesn't support AdServices at runtime — return immediately.
        Log.attribution.debug("Simulator detected, skipping attribution token fetch")
        return .unavailable
        #elseif canImport(AdServices) && os(iOS)
        var lastError: Error?
        for attempt in 1...Self.maxRetries {
            guard !Task.isCancelled else {
                Log.attribution.debug("Token fetch cancelled")
                return .error(CancellationError())
            }

            do {
                let token = try AAAttribution.attributionToken()
                return .token(token)
            } catch is CancellationError {
                Log.attribution.debug("Token fetch cancelled")
                return .error(CancellationError())
            } catch {
                lastError = error
                if attempt < Self.maxRetries {
                    Log.attribution.warn("Token fetch attempt \(attempt)/\(Self.maxRetries) failed: \(error.localizedDescription), retrying in 1s…")
                    do {
                        try await Task.sleep(nanoseconds: Self.retryDelay)
                    } catch {
                        // Propagate sleep cancellation rather than masking it with lastError.
                        Log.attribution.debug("Token retry cancelled during sleep")
                        return .error(error)
                    }
                }
            }
        }
        guard let finalError = lastError else {
            return .error(NSError(domain: "AppActorASA", code: -1, userInfo: [NSLocalizedDescriptionKey: "Token fetch failed with unknown error"]))
        }
        Log.attribution.warn("Failed to get attribution token after \(Self.maxRetries) attempts: \(finalError.localizedDescription)")
        return .error(finalError)
        #else
        Log.attribution.debug("AdServices not available on this platform, skipping attribution")
        return .unavailable
        #endif
    }
}

// MARK: - AdServices Import

#if canImport(AdServices) && os(iOS)
import AdServices
#endif
