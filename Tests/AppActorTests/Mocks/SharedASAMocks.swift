import Foundation
@testable import AppActor

/// Mock ASA token provider for testing.
final class MockASATokenProvider: AppActorASATokenProviderProtocol, @unchecked Sendable {
    var tokenResult: AppActorASATokenResult = .token("mock-attribution-token-1234567890")

    func attributionToken() async -> AppActorASATokenResult {
        tokenResult
    }
}
