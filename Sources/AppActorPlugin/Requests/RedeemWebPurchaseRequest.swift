import Foundation
import AppActor

struct PluginWebPurchaseRedemptionResult: Encodable, Sendable {
    let result: String
    let customerInfo: PluginCustomerInfo?
    let error: AppActorPluginError?
}

struct RedeemWebPurchaseRequest: AppActorPluginRequest {
    static let method = "redeem_web_purchase"

    let url: String?
    let token: String?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        let redemption: AppActorWebPurchaseRedemption?
        if let url {
            redemption = URL(string: url).flatMap(AppActor.parseAsWebPurchaseRedemption)
        } else if let token {
            redemption = AppActorWebPurchaseRedemption(token: token)
        } else {
            throw AppActorPluginError(
                code: AppActorPluginError.decodingFailed,
                message: "Either 'url' or 'token' must be provided for '\(Self.method)'"
            )
        }

        guard let redemption else {
            return .encoding(PluginWebPurchaseRedemptionResult(
                result: "invalid_token",
                customerInfo: nil,
                error: nil
            ))
        }

        switch await AppActor.shared.redeemWebPurchase(redemption) {
        case .success(let info):
            return .encoding(PluginWebPurchaseRedemptionResult(
                result: "success",
                customerInfo: PluginCustomerInfo(from: info),
                error: nil
            ))
        case .invalidToken:
            return .encoding(PluginWebPurchaseRedemptionResult(
                result: "invalid_token",
                customerInfo: nil,
                error: nil
            ))
        case .expired:
            return .encoding(PluginWebPurchaseRedemptionResult(
                result: "expired",
                customerInfo: nil,
                error: nil
            ))
        case .alreadyOwned:
            return .encoding(PluginWebPurchaseRedemptionResult(
                result: "already_owned",
                customerInfo: nil,
                error: nil
            ))
        case .error(let appError):
            return .encoding(PluginWebPurchaseRedemptionResult(
                result: "error",
                customerInfo: nil,
                error: AppActorPluginError(from: appError)
            ))
        }
    }
}
