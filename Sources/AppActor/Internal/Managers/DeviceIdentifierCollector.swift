import Foundation
#if canImport(AdSupport)
import AdSupport
#endif
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Provider seam for opt-in device identifier reads.
/// Never prompts for ATT authorization.
protocol AppActorDeviceIdentifierProvider: Sendable {
    func trackingAuthorizedIDFA() async -> String?
    func vendorIDFV() async -> String?
}

struct SystemDeviceIdentifierProvider: AppActorDeviceIdentifierProvider {
    func trackingAuthorizedIDFA() async -> String? {
        #if canImport(AdSupport) && canImport(AppTrackingTransparency)
        guard ATTrackingManager.trackingAuthorizationStatus == .authorized else {
            return nil
        }
        return AppActorIntegrationValidation.validatedDeviceUUID(
            ASIdentifierManager.shared().advertisingIdentifier.uuidString
        )
        #else
        return nil
        #endif
    }

    @MainActor
    func vendorIDFV() async -> String? {
        #if canImport(UIKit) && !os(watchOS)
        return AppActorIntegrationValidation.validatedDeviceUUID(
            UIDevice.current.identifierForVendor?.uuidString
        )
        #else
        return nil
        #endif
    }
}
