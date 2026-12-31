import SwiftUI
import XCTest
import AppActor
import AppActorUI

/// Verifies the public `AppActorUI` contract compiles cleanly without `@testable` or `import AppActorScreens`.
final class PublicAPISurfaceTests: XCTestCase {
    @MainActor
    func testPublicContractCompilesWithoutAppActorScreens() async {
        let ui = AppActorUI.shared
        ui.configure(
            environment: .sandbox,
            appId: nil,
            fallbackScreens: [:]
        )
        ui.registerScreenAction(name: "contract.ping") { context in
            let _: String = context.name
            let _: String = context.screenId
            let _: [String: AppActorAttributeValue] = context.params
            let _: [String: AppActorAttributeValue] = context.answers
            return .completed(value: "pong")
        }
        ui.unregisterScreenAction(name: "contract.ping")

        ui.registerExternalURLHandler { _, _ in false }
        ui.registerExternalURLHandler(nil)

        let preloadResult: Result<Void, ScreenError> = await ui.preloadPlacement(
            "paywall",
            attributes: ["plan": .string("free"), "count": .number(1), "beta": .bool(true)],
            deadline: 1.0
        )
        _ = preloadResult

        let eventHandler: @MainActor (ScreenEvent) -> Void = { event in
            switch event {
            case .presented, .dismissed, .offerCodeRedemptionRequested, .manageSubscriptionsRequested:
                break
            case .answersCollected(let answers):
                let _: [String: AppActorAttributeValue] = answers
            case .purchase(let outcome):
                let _: ScreenPurchaseOutcome.Status = outcome.status
                let _: String? = outcome.packageKey
                let _: String? = outcome.productId
                let _: String? = outcome.transactionId
                let _: [String]? = outcome.activeEntitlementKeys
                let _: String? = outcome.code
                let _: String? = outcome.message
            case .restore(let outcome):
                let _: ScreenRestoreOutcome.Status = outcome.status
                let _: Int? = outcome.activeEntitlementCount
                let _: [String]? = outcome.activeEntitlementKeys
                let _: String? = outcome.code
                let _: String? = outcome.message
            case .customAction(let name, let payload):
                _ = (name, payload)
            case .customActionCompleted(let name, let value):
                _ = (name, value)
            case .customActionFailed(let name, let message):
                _ = (name, message)
            case .flowRequested(let flowId):
                _ = flowId
            }
        }

        let previousGlobalHandler = ui.onEvent
        ui.onEvent = { _, event in eventHandler(event) }
        defer { ui.onEvent = previousGlobalHandler }

        let _: Bool = ui.isPresenting
        await ui.dismiss()

        #if os(iOS)
        let screenVC = AppActorScreenViewController(
            placementKey: "paywall",
            attributes: ["tier": "pro"],
            deadline: 1.0,
            dismissOnPurchase: false,
            onEvent: eventHandler,
            onError: { _ in }
        )
        _ = screenVC

        let presentResult: Result<Void, ScreenError> = await ui.present(
            placementKey: "paywall",
            attributes: ["tier": "pro"],
            deadline: 1.0,
            dismissOnPurchase: false,
            onEvent: eventHandler
        )
        _ = presentResult

        let previewResult: Result<Void, ScreenError> = await ui.presentPreview(
            tokenOrURL: "https://api.appactor.test/v1/screens/preview",
            deadline: 1.0,
            dismissOnPurchase: true,
            onEvent: eventHandler
        )
        _ = previewResult
        #endif

        let sampleActions: [ScreenCustomActionResult] = [
            .completed(value: "ok"),
            .cancelled,
            .failed(message: "err"),
            .ignored,
            .denied,
            .restricted,
            .unavailable
        ]
        XCTAssertEqual(sampleActions.count, 7)
        let _: [ScreenEnvironment] = [.production, .sandbox]
        XCTAssertEqual(ScreenEnvironment.allCases.count, 2)
    }

    @MainActor
    func testSwiftUIViewModifierCompiles() {
        _ = AppActorScreenView(
            placementKey: "paywall",
            attributes: ["tier": "pro"],
            deadline: 1.0,
            dismissOnPurchase: false,
            onEvent: { _ in },
            onError: { _ in }
        )
        _ = Text("Host").presentScreenIfNeeded(
            placementKey: "paywall",
            requiredEntitlement: "pro",
            attributes: ["tier": "pro"],
            deadline: 1.0,
            dismissOnPurchase: false,
            onEvent: { _ in },
            onError: { _ in },
            onDismiss: {}
        )
        _ = Text("Host").onWebPurchaseRedemption { _ in }
    }
}
