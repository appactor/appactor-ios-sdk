import SwiftUI
import AppActor

public extension View {
    /// Intercepts incoming URLs, redeems valid AppActor web-purchase redemption links,
    /// and delivers the result on the main actor. Non-redemption URLs are ignored.
    ///
    /// When `matching` is `nil`, only URLs containing an explicit `redemption_token` parameter
    /// or whose lowercased host or path component is `redeem` or `redeem_web_purchase` are redeemed.
    func onWebPurchaseRedemption(
        matching: (@Sendable (URL) -> Bool)? = nil,
        perform onResult: @escaping @MainActor (AppActorWebPurchaseRedemptionResult) -> Void
    ) -> some View {
        onOpenURL { url in
            guard let redemption = AppActorWebPurchaseRedemptionMatcher.parse(url, matching: matching) else { return }
            Task { @MainActor in
                let result = await AppActor.shared.redeemWebPurchase(redemption)
                onResult(result)
            }
        }
    }

    /// Checks whether the current customer holds `requiredEntitlement` and, if not, prepares
    /// and presents `placementKey` once per view lifecycle.
    func presentScreenIfNeeded(
        placementKey: String,
        requiredEntitlement: String,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil,
        onError: (@MainActor (ScreenError) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        modifier(
            PresentScreenIfNeededModifier(
                placementKey: placementKey,
                requiredEntitlement: requiredEntitlement,
                attributes: attributes,
                deadline: deadline,
                dismissOnPurchase: dismissOnPurchase,
                onEvent: onEvent,
                onError: onError,
                onDismiss: onDismiss
            )
        )
    }
}

enum AppActorWebPurchaseRedemptionMatcher {
    private static let allowedTargets: Set<String> = ["redeem", "redeem_web_purchase"]

    static func parse(
        _ url: URL,
        matching: (@Sendable (URL) -> Bool)? = nil
    ) -> AppActorWebPurchaseRedemption? {
        if let matching {
            guard matching(url) else { return nil }
        } else {
            guard isDefaultRedemptionURL(url) else { return nil }
        }
        return AppActor.parseAsWebPurchaseRedemption(url)
    }

    static func isDefaultRedemptionURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        if let host = components.host?.lowercased(), allowedTargets.contains(host) {
            return true
        }
        if components.path.split(separator: "/").contains(where: { allowedTargets.contains($0.lowercased()) }) {
            return true
        }
        if let fragment = components.percentEncodedFragment,
           fragment.split(separator: "&", omittingEmptySubsequences: true).contains(where: { pair in
               let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
               guard parts.count == 2 else { return false }
               let rawKey = String(parts[0]).removingPercentEncoding ?? String(parts[0])
               return rawKey == "redemption_token"
           }) {
            return true
        }
        if let items = components.queryItems,
           items.contains(where: { $0.name == "redemption_token" }) {
            return true
        }
        return false
    }
}

struct PresentScreenIfNeededModifier: ViewModifier {
    let placementKey: String
    let requiredEntitlement: String
    let attributes: [String: AppActorAttributeValue]
    let deadline: TimeInterval?
    let dismissOnPurchase: Bool
    let onEvent: (@MainActor (ScreenEvent) -> Void)?
    let onError: (@MainActor (ScreenError) -> Void)?
    let onDismiss: (() -> Void)?

    @State private var session: ScreenPresentationSession?
    @State private var evaluatedTaskKey: String?

    func body(content: Content) -> some View {
        let taskId = "\(placementKey):\(requiredEntitlement)"
        content
            .appActorScreen(session: $session, onDismiss: onDismiss)
            .task(id: taskId) {
                guard evaluatedTaskKey != taskId else { return }
                let prepared = await Self.evaluateAndPrepare(
                    placementKey: placementKey,
                    requiredEntitlement: requiredEntitlement,
                    attributes: attributes,
                    deadline: deadline,
                    dismissOnPurchase: dismissOnPurchase,
                    onEvent: onEvent,
                    onError: onError
                )
                guard !Task.isCancelled else {
                    if let prepared {
                        await prepared.cancelIfUnexposed()
                    }
                    return
                }
                evaluatedTaskKey = taskId
                if let prepared {
                    session = prepared
                }
            }
    }

    @MainActor
    static func evaluateAndPrepare(
        placementKey: String,
        requiredEntitlement: String,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil,
        onError: (@MainActor (ScreenError) -> Void)? = nil,
        sdk: AppActor = .shared,
        ui: AppActorUI? = nil
    ) async -> ScreenPresentationSession? {
        let resolvedUI = ui ?? .shared
        if sdk.customerInfo.hasActiveEntitlement(requiredEntitlement) {
            return nil
        }
        if sdk.isConfigured {
            _ = try? await sdk.getCustomerInfo()
            guard !Task.isCancelled else { return nil }
            if sdk.customerInfo.hasActiveEntitlement(requiredEntitlement) {
                return nil
            }
        }
        guard !Task.isCancelled else { return nil }
        let result = await resolvedUI.preparePlacementSession(
            placementKey,
            attributes: attributes.jsonDictionary,
            deadline: deadline,
            dismissOnPurchase: dismissOnPurchase,
            onEvent: onEvent
        )
        guard !Task.isCancelled else {
            if case .success(let prepared) = result {
                await prepared.cancelIfUnexposed()
            }
            return nil
        }
        switch result {
        case .success(let prepared):
            return prepared
        case .failure(let error):
            onError?(error.uiError)
            return nil
        }
    }
}
