import Foundation
import AppActor

/// Encodable wrapper for `AppActorExperimentTarget`.
struct PluginExperimentTarget: Encodable, Sendable {
    let type: String
    let offeringId: String?
    let screenRevisionId: String?
    let remoteConfigValueId: String?

    init(from target: AppActorExperimentTarget) {
        switch target {
        case .offering(let offeringId):
            self.type = "offering"
            self.offeringId = offeringId
            self.screenRevisionId = nil
            self.remoteConfigValueId = nil
        case .screen(let screenRevisionId):
            self.type = "screen"
            self.offeringId = nil
            self.screenRevisionId = screenRevisionId
            self.remoteConfigValueId = nil
        case .remoteConfig(let remoteConfigValueId):
            self.type = "remote_config"
            self.offeringId = nil
            self.screenRevisionId = nil
            self.remoteConfigValueId = remoteConfigValueId
        }
    }
}

/// Encodable wrapper for `AppActorExperimentAssignment`.
struct PluginExperimentAssignment: Encodable, Sendable {
    let experimentId: String
    let experimentKey: String
    let variantId: String
    let variantKey: String
    let payload: AppActorConfigValue
    let valueType: String
    let assignedAt: String
    let target: PluginExperimentTarget?
    let isHoldout: Bool
    let exposureMode: String?
    let shouldReportExposure: Bool
    let exposureToken: String?

    init(from assignment: AppActorExperimentAssignment) {
        self.experimentId = assignment.experimentId
        self.experimentKey = assignment.experimentKey
        self.variantId = assignment.variantId
        self.variantKey = assignment.variantKey
        self.payload = assignment.payload
        self.valueType = assignment.valueType.rawValue
        self.assignedAt = assignment.assignedAt
        self.target = assignment.target.map { PluginExperimentTarget(from: $0) }
        self.isHoldout = assignment.isHoldout
        self.exposureMode = assignment.exposureMode
        self.shouldReportExposure = assignment.shouldReportExposure
        self.exposureToken = assignment.exposureToken
    }
}
