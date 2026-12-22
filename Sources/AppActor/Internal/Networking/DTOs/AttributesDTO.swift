import Foundation

struct AppActorSetAttributesRequest: Encodable, Sendable, Equatable {
    let attributes: [String: AppActorAttributeValue]
}

struct AppActorMutationResult: Sendable, Equatable {
    let requestId: String?
}
