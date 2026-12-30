import Foundation
import StoreKit
import AppActorScreens
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

/// Payload delivered to `ScreenActionRouting` when a user taps a control or `AutoNavigate` fires.
struct ScreenActionEvent: Sendable, Equatable {
    let action: [String: JSONValue]
    let sourceNodeId: String?
    let screenId: String

    init(action: [String: JSONValue], sourceNodeId: String?, screenId: String) {
        self.action = action
        self.sourceNodeId = sourceNodeId
        self.screenId = screenId
    }

    var type: String? {
        action["type"]?.stringValue
    }
}

/// Extension seam allowing custom routing over built-in actions, checkout, state, and external URLs.
@MainActor
protocol ScreenActionRouting: AnyObject {
    func dispatch(_ action: JSONValue, sourceNodeId: String?) async
}

/// Full built-in router handling navigation, sheets, selection, state mutations, carousels,
/// HTTPS `openUrl`/`deepLink`, fresh-price `purchase`, `restore`, haptics, and custom actions.
@MainActor
final class DefaultScreenActionRouter: ScreenActionRouting {
    private weak var session: ScreenPresentationSession?
    private let fallbackHandler: (@MainActor (ScreenActionEvent) async -> Void)?
    private let offerCodePresenter: (@MainActor () async -> Bool)?
    private let manageSubscriptionsPresenter: (@MainActor () async -> Bool)?
    private var isStoreSheetInFlight = false

    init(
        session: ScreenPresentationSession,
        fallbackHandler: (@MainActor (ScreenActionEvent) async -> Void)? = nil,
        offerCodePresenter: (@MainActor () async -> Bool)? = nil,
        manageSubscriptionsPresenter: (@MainActor () async -> Bool)? = nil
    ) {
        self.session = session
        self.fallbackHandler = fallbackHandler
        self.offerCodePresenter = offerCodePresenter
        self.manageSubscriptionsPresenter = manageSubscriptionsPresenter
    }

    func dispatch(_ action: JSONValue, sourceNodeId: String?) async {
        await dispatch(action, sourceNodeId: sourceNodeId, gatesAlreadyValidated: false)
    }

    func dispatch(_ action: JSONValue, sourceNodeId: String?, gatesAlreadyValidated: Bool) async {
        guard let session else { return }
        guard let actionDict = action.objectValue,
              let actionType = actionDict["type"]?.stringValue,
              !actionType.isEmpty else {
            return
        }

        // Only `close` is accepted while store work (`purchase` / `restore`) is under way.
        if session.isStoreActionInFlight && actionType != "close" {
            return
        }

        let currentScreenId = session.activeScreen?.id ?? session.flow.entry
        session.recordLastAction("\(actionType)\(actionDict["screen"]?.stringValue.map { " -> \($0)" } ?? "")")

        switch actionType {
        case "navigate", "openSheet", "dismissSheet", "back", "close":
            _ = await session.performNavigationAction(actionDict, gatesAlreadyValidated: gatesAlreadyValidated)
        case "select", "selectPackage":
            if let key = actionDict["package"]?.stringValue ?? actionDict["packageKey"]?.stringValue {
                session.selectPackage(
                    offeringKey: actionDict["offering"]?.stringValue,
                    packageKey: key
                )
            }
        case "setState":
            if let name = actionDict["name"]?.stringValue, let raw = actionDict["value"] {
                if let boolValue = raw.boolValue {
                    try? session.setStateVar(name, value: .bool(boolValue))
                } else if let doubleValue = raw.doubleValue {
                    try? session.setStateVar(name, value: .number(doubleValue))
                } else if let stringValue = raw.stringValue {
                    try? session.setStateVar(name, value: .string(stringValue))
                }
            }
        case "nextPage", "previousPage":
            let target = actionDict["carousel"]?.stringValue ?? actionDict["target"]?.stringValue
            _ = session.handleCarouselAction(type: actionType, carouselId: target)
        case "openUrl":
            _ = await session.performExternalURL(
                urlString: actionDict["url"]?.stringValue,
                isDeepLink: false,
                sourceNodeId: sourceNodeId
            )
        case "deepLink":
            _ = await session.performExternalURL(
                urlString: actionDict["url"]?.stringValue,
                isDeepLink: true,
                sourceNodeId: sourceNodeId
            )
        case "purchase":
            await session.performPurchase(actionDict: actionDict, sourceNodeId: sourceNodeId)
        case "restore":
            await session.performRestore(sourceNodeId: sourceNodeId)
        case "customAction", "action", "onAction":
            if let sourceNodeId, session.inFlightNodeIds.contains(sourceNodeId) {
                break
            }
            let originatingGeneration = session.screenGeneration
            let actionName = (actionDict["name"]?.stringValue ?? actionDict["action"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let params: [String: JSONValue] = {
                if let explicit = actionDict["params"]?.objectValue {
                    return explicit
                }
                return actionDict.filter { $0.key != "type" && $0.key != "name" && $0.key != "action" }
            }()
            let handled = await session.performCustomAction(
                name: actionName,
                params: params,
                sourceNodeId: sourceNodeId
            )
            if !handled {
                if !session.isDismissed && !actionName.isEmpty {
                    let payload = Self.extractCustomActionPayload(from: actionDict)
                    session.recordLastAction("customAction \(actionName)")
                    session.emitEvent(.customAction(name: actionName, payload: payload))
                }
                let event = ScreenActionEvent(action: actionDict, sourceNodeId: sourceNodeId, screenId: currentScreenId)
                await fallbackHandler?(event)
            }
            await performPostActionNavigation(
                actionDict: actionDict,
                session: session,
                originatingGeneration: originatingGeneration
            )
        case "requestPermission":
            // Runtime permission adapter removed; keep forward-compatible no-op that honors post-action navigation.
            if let sourceNodeId, session.inFlightNodeIds.contains(sourceNodeId) {
                break
            }
            let originatingGeneration = session.screenGeneration
            await performPostActionNavigation(
                actionDict: actionDict,
                session: session,
                originatingGeneration: originatingGeneration
            )
        case "requestReview":
            let originatingGeneration = session.screenGeneration
            await requestReviewIfAvailable(session: session)
            await performPostActionNavigation(
                actionDict: actionDict,
                session: session,
                originatingGeneration: originatingGeneration
            )
        case "haptic":
            ScreenHaptics.trigger(actionDict["haptic"]?.stringValue ?? actionDict["style"]?.stringValue)
        case "redeemOfferCode":
            guard !session.isDismissed, !isStoreSheetInFlight else { break }
            isStoreSheetInFlight = true
            if let sourceNodeId { session.inFlightNodeIds.insert(sourceNodeId) }
            defer {
                isStoreSheetInFlight = false
                if let sourceNodeId { session.inFlightNodeIds.remove(sourceNodeId) }
            }
            let presented: Bool
            if let offerCodePresenter {
                presented = await offerCodePresenter()
            } else {
                presented = await presentOfferCodeSheetIfAvailable()
            }
            if !presented {
                guard !session.isDismissed else { break }
                session.emitEvent(.offerCodeRedemptionRequested)
                let event = ScreenActionEvent(action: actionDict, sourceNodeId: sourceNodeId, screenId: currentScreenId)
                await fallbackHandler?(event)
            }
        case "manageSubscriptions":
            guard !session.isDismissed, !isStoreSheetInFlight else { break }
            isStoreSheetInFlight = true
            if let sourceNodeId { session.inFlightNodeIds.insert(sourceNodeId) }
            defer {
                isStoreSheetInFlight = false
                if let sourceNodeId { session.inFlightNodeIds.remove(sourceNodeId) }
            }
            let presented: Bool
            if let manageSubscriptionsPresenter {
                presented = await manageSubscriptionsPresenter()
            } else {
                presented = await showManageSubscriptionsIfAvailable()
            }
            if !presented {
                guard !session.isDismissed else { break }
                session.emitEvent(.manageSubscriptionsRequested)
                let event = ScreenActionEvent(action: actionDict, sourceNodeId: sourceNodeId, screenId: currentScreenId)
                await fallbackHandler?(event)
            }
        default:
            let event = ScreenActionEvent(
                action: actionDict,
                sourceNodeId: sourceNodeId,
                screenId: currentScreenId
            )
            await fallbackHandler?(event)
        }
    }

    private func performPostActionNavigation(
        actionDict: [String: JSONValue],
        session: ScreenPresentationSession,
        originatingGeneration: UInt64
    ) async {
        guard !session.isDismissed,
              session.screenGeneration == originatingGeneration else {
            return
        }
        let targetScreen = actionDict["screen"]?.stringValue
        let targetFlow = actionDict["flow"]?.stringValue
        guard targetScreen != nil || targetFlow != nil else {
            return
        }
        var navDict: [String: JSONValue] = [
            "type": .string("navigate"),
            "stack": .string(actionDict["stack"]?.stringValue ?? "push")
        ]
        if let targetScreen {
            navDict["screen"] = .string(targetScreen)
        }
        if let targetFlow {
            navDict["flow"] = .string(targetFlow)
        }
        _ = await session.performNavigationAction(navDict, gatesAlreadyValidated: true)
    }

    private func requestReviewIfAvailable(session: ScreenPresentationSession) async {
        if let reviewRequester = session.reviewRequester {
            await reviewRequester()
            return
        }
        #if os(iOS) && canImport(UIKit)
        guard let scene = activeWindowScene() else { return }
        AppStore.requestReview(in: scene)
        #endif
    }

    private func presentOfferCodeSheetIfAvailable() async -> Bool {
        #if os(iOS) && canImport(UIKit)
        guard let scene = activeWindowScene() else { return false }
        do {
            try await AppStore.presentOfferCodeRedeemSheet(in: scene)
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    private func showManageSubscriptionsIfAvailable() async -> Bool {
        #if os(iOS) && canImport(UIKit)
        guard let scene = activeWindowScene() else { return false }
        do {
            try await AppStore.showManageSubscriptions(in: scene)
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    private static func extractCustomActionPayload(from actionDict: [String: JSONValue]) -> String? {
        guard let value = actionDict["payload"] else { return nil }
        switch value {
        case .null:
            return nil
        case .string(let string):
            return string
        case .int(let int):
            return String(int)
        case .double(let double):
            return String(double)
        case .bool(let bool):
            return bool ? "true" : "false"
        case .array, .object:
            guard let data = try? JSONEncoder().encode(value) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    #if os(iOS) && canImport(UIKit)
    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
    }
    #endif
}
