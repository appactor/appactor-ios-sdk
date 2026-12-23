import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Provider seam for opt-in vendor identifier reads.
protocol AppActorDeviceIdentifierProvider: Sendable {
    func vendorIDFV() async -> String?
}

struct SystemDeviceIdentifierProvider: AppActorDeviceIdentifierProvider {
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
