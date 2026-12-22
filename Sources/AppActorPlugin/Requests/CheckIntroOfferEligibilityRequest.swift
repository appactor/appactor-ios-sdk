import Foundation
import AppActor

struct CheckIntroOfferEligibilityRequest: AppActorPluginRequest {
    static let method = "check_intro_offer_eligibility"

    let packageId: String
    let offeringId: String?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        guard let offerings = AppActor.shared.cachedOfferings else {
            return .encoding(false)
        }

        let package: AppActorPackage?
        if let offeringId,
           let offering = offerings.offering(id: offeringId) ?? offerings.offering(offeringId) {
            package = offering.packages.first { $0.id == packageId }
        } else {
            package = offerings.all.values.flatMap(\.packages).first { $0.id == packageId }
        }

        guard let package else {
            return .encoding(false)
        }

        return .encoding(await package.checkIntroOfferEligibility())
    }
}
