import CoreGraphics
import SwiftUI
import XCTest
@testable @_spi(AppActorScreens) import AppActor
@testable @_spi(AppActorScreens) import AppActorScreens
@testable import AppActorUI

final class ButtonOffsetDismissAndAutoDismissTests: XCTestCase {
    @MainActor
    func testButtonOffsetAppliesOutsideButtonAndOptionalInSurfaceModifier() throws {
        let buttonNode = ScreenNode(
            type: "Button",
            id: "close-btn",
            child: ScreenNode(
                type: "Container",
                properties: [
                    "width": .double(40),
                    "height": .double(40),
                    "background": .object(["color": .string("#FF0000")]),
                ]
            ),
            properties: [
                "offsetX": .double(30),
                "offsetY": .double(50),
                "width": .double(40),
                "height": .double(40),
                "background": .object(["color": .string("#FF0000")]),
                "testTag": .string("close-btn"),
                "onTap": .object(["type": .string("close")]),
            ]
        )
        let style = ScreenSurfaceStyle.parse(from: buttonNode)
        XCTAssertEqual(style.offsetX, 30)
        XCTAssertEqual(style.offsetY, 50)
        XCTAssertTrue(ScreenSurfaceModifier(style: style).applyOffset)
        XCTAssertFalse(ScreenSurfaceModifier(style: style, applyOffset: false).applyOffset)

        let unoffsetImage = try renderImage(
            ZStack(alignment: .topLeading) {
                Color.clear
                Color.red.frame(width: 40, height: 40).screenSurface(style, applyOffset: false)
            }
            .frame(width: 160, height: 160)
        )
        XCTAssertGreaterThan(pixelAlpha(in: unoffsetImage, x: 20, y: 20), 200)
        XCTAssertEqual(pixelAlpha(in: unoffsetImage, x: 50, y: 70), 0)

        let offsetImage = try renderImage(
            ZStack(alignment: .topLeading) {
                Color.clear
                Color.red.frame(width: 40, height: 40).screenSurface(style, applyOffset: true)
            }
            .frame(width: 160, height: 160)
        )
        XCTAssertEqual(pixelAlpha(in: offsetImage, x: 20, y: 20), 0)
        XCTAssertGreaterThan(pixelAlpha(in: offsetImage, x: 50, y: 70), 200)

        let session = try ScreenPresentationSession(flow: Self.makeFlow())
        let buttonImage = try renderImage(
            ZStack(alignment: .topLeading) {
                Color.clear
                ScreenButtonView(
                    node: buttonNode,
                    session: session,
                    screenId: "home",
                    path: "body",
                    stableId: "close-btn"
                )
            }
            .frame(width: 160, height: 160)
        )
        // Applied exactly once outside Button: opaque at (50, 70), empty at (20, 20) and double-offset (80, 120).
        XCTAssertEqual(pixelAlpha(in: buttonImage, x: 20, y: 20), 0)
        XCTAssertGreaterThan(pixelAlpha(in: buttonImage, x: 50, y: 70), 200)
        XCTAssertEqual(pixelAlpha(in: buttonImage, x: 80, y: 120), 0)
    }

    @MainActor
    func testAppActorUIDismissAndIsPresentingIdempotent() async throws {
        let ui = AppActorUI(configurationProvider: { nil })
        XCTAssertFalse(ui.isPresenting)

        var events: [ScreenEvent] = []
        let session = try ScreenPresentationSession(flow: Self.makeFlow(), onEvent: { events.append($0) })
        ui.trackActiveSession(session)
        XCTAssertTrue(ui.isPresenting)

        await ui.dismiss()
        XCTAssertTrue(session.isDismissed)
        XCTAssertFalse(ui.isPresenting)
        XCTAssertEqual(events, [.dismissed])

        await ui.dismiss()
        XCTAssertFalse(ui.isPresenting)
        XCTAssertEqual(events, [.dismissed])
    }

    @MainActor
    func testDismissOnPurchaseMatrixAndEventOrdering() async throws {
        let pkg = Self.makeAnnualPackage()
        let terms = try XCTUnwrap(AppActorScreenPackageTerms.from(package: pkg))
        let tx = AppActorPurchaseInfo(
            store: .appStore,
            productId: "prod_annual",
            transactionId: "tx_1",
            originalTransactionId: "otx_1",
            purchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
            isSandbox: true,
            quantity: 1
        )
        let emptyInfo = Self.makeCustomerInfo(entitlements: [])
        let activeInfo = Self.makeCustomerInfo(entitlements: ["pro"])

        func makeSession(
            dismissOnPurchase: Bool,
            purchaseResult: @escaping @Sendable () throws -> AppActorPurchaseResult,
            restoreResult: @escaping @Sendable () throws -> AppActorCustomerInfo = { emptyInfo },
            onEvent: @escaping @MainActor (ScreenEvent) -> Void
        ) throws -> ScreenPresentationSession {
            let client = ScreenCheckoutClient(
                resolvePackage: { _, key in key == "annual" ? pkg : nil },
                fetchFreshTerms: { ScreenFreshCheckoutPayload(package: $0, terms: terms) },
                executePurchase: { _, _ in try purchaseResult() },
                restorePurchases: { try restoreResult() }
            )
            let session = try ScreenPresentationSession(
                flow: Self.makeFlow(),
                checkoutClient: client,
                dismissOnPurchase: dismissOnPurchase,
                onEvent: onEvent
            )
            session.recordDisplayedPackageTerms(offeringKey: nil, packageKey: "annual", terms: terms)
            return session
        }

        // Auto-dismiss on .purchase(.success), .purchase(.queued), and .restore(.success(count > 0)) with event emitted first.
        var successEvents: [ScreenEvent] = []
        let successSession = try makeSession(
            dismissOnPurchase: true,
            purchaseResult: { .success(customerInfo: activeInfo, purchaseInfo: tx) },
            onEvent: { successEvents.append($0) }
        )
        successSession.setChoiceSelection("goal", values: ["learn"])
        successSession.dismissPresenter = {
            XCTAssertEqual(successEvents.last, .answersCollected(["goal": "learn"]))
        }
        await successSession.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertTrue(successSession.isDismissed)
        XCTAssertEqual(successEvents, [
            .purchase(.init(
                status: .success, packageKey: "annual", productId: "prod_annual",
                transactionId: "tx_1", activeEntitlementKeys: ["pro"]
            )),
            .answersCollected(["goal": "learn"]),
            .dismissed
        ])

        var queuedEvents: [ScreenEvent] = []
        let queuedSession = try makeSession(
            dismissOnPurchase: true,
            purchaseResult: { .queued(customerInfo: nil, purchaseInfo: tx) },
            onEvent: { queuedEvents.append($0) }
        )
        await queuedSession.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertTrue(queuedSession.isDismissed)
        XCTAssertEqual(queuedEvents, [
            .purchase(.init(status: .queued, packageKey: "annual", productId: "prod_annual", transactionId: "tx_1")),
            .dismissed
        ])

        var restoreEvents: [ScreenEvent] = []
        let restoreSession = try makeSession(
            dismissOnPurchase: true,
            purchaseResult: { .cancelled },
            restoreResult: { activeInfo },
            onEvent: { restoreEvents.append($0) }
        )
        await restoreSession.performRestore()
        XCTAssertTrue(restoreSession.isDismissed)
        XCTAssertEqual(restoreEvents, [.restore(.init(status: .success, activeEntitlementKeys: ["pro"])), .dismissed])

        // Keep open on .cancelled, .pending, .failed, and .restore(.success(0)).
        let stayOpenPurchaseResults: [@Sendable () throws -> AppActorPurchaseResult] = [
            { .cancelled },
            { .pending },
            { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]) },
        ]
        for resultClosure in stayOpenPurchaseResults {
            let session = try makeSession(dismissOnPurchase: true, purchaseResult: resultClosure, onEvent: { _ in })
            await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
            XCTAssertFalse(session.isDismissed)
        }

        let zeroRestoreSession = try makeSession(
            dismissOnPurchase: true,
            purchaseResult: { .cancelled },
            restoreResult: { emptyInfo },
            onEvent: { _ in }
        )
        await zeroRestoreSession.performRestore()
        XCTAssertFalse(zeroRestoreSession.isDismissed)

        // dismissOnPurchase: false keeps session open for both .purchase(.success) and .restore(.success(1)).
        let optOutSession = try makeSession(
            dismissOnPurchase: false,
            purchaseResult: { .success(customerInfo: activeInfo, purchaseInfo: tx) },
            restoreResult: { activeInfo },
            onEvent: { _ in }
        )
        await optOutSession.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertFalse(optOutSession.isDismissed)
        await optOutSession.performRestore()
        XCTAssertFalse(optOutSession.isDismissed)
    }

    @MainActor
    func testGlobalOnEventOrderPlacementPreviewAndPostDismissCleanup() async throws {
        let ui = AppActorUI(configurationProvider: { nil })
        var log: [String] = []
        ui.onEvent = { placementKey, event in
            log.append("global:\(placementKey ?? "nil"):\(event)")
        }

        // Placement session with per-call onEvent: local fires first, global fires second with placementKey.
        let placementSession = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            onEvent: { event in log.append("local:\(event)") },
            placementKey: "onboarding_paywall",
            globalEventHandler: { [weak ui] key, event in ui?.onEvent?(key, event) }
        )
        placementSession.emitEvent(.presented)
        XCTAssertEqual(log, [
            "local:presented",
            "global:onboarding_paywall:presented",
        ])

        // AppActorUI.reset() must NOT clear global onEvent.
        ui.reset()
        XCTAssertNotNil(ui.onEvent)

        // Preview session with onEvent: nil still fires global with nil placementKey.
        log.removeAll()
        let previewSession = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            onEvent: nil,
            placementKey: nil,
            globalEventHandler: { [weak ui] key, event in ui?.onEvent?(key, event) }
        )
        previewSession.emitEvent(.presented)
        XCTAssertEqual(log, ["global:nil:presented"])

        // Post-dismiss cleanup emits .dismissed to local then global and clears closures so later emits are no-ops.
        log.removeAll()
        var localCallbacks = 0
        var dismissedCalls = 0
        placementSession.onDismissed = {
            dismissedCalls += 1
            log.append("onDismissed")
        }
        placementSession.onPurchaseOutcome = { _ in localCallbacks += 1 }
        placementSession.onRestoreOutcome = { _ in localCallbacks += 1 }
        placementSession.onCustomActionResult = { _ in localCallbacks += 1 }

        await placementSession.dismiss()
        XCTAssertEqual(dismissedCalls, 1)
        XCTAssertEqual(log, [
            "onDismissed",
            "local:dismissed",
            "global:onboarding_paywall:dismissed",
        ])
        XCTAssertNil(placementSession.onDismissed)
        XCTAssertNil(placementSession.onEvent)
        XCTAssertNil(placementSession.globalEventHandler)
        XCTAssertNil(placementSession.onPurchaseOutcome)
        XCTAssertNil(placementSession.onRestoreOutcome)
        XCTAssertNil(placementSession.onCustomActionResult)

        log.removeAll()
        placementSession.emitEvent(.presented)
        XCTAssertTrue(log.isEmpty)
        XCTAssertEqual(localCallbacks, 0)
    }

    #if os(iOS) && canImport(UIKit)
    @MainActor
    func testAppActorScreenViewControllerBackgroundStatusBarAndNoRetainCycle() {
        weak var weakVC: AppActorScreenViewController?
        autoreleasepool {
            let vc = AppActorScreenViewController(placementKey: "paywall")
            weakVC = vc
            vc.view.backgroundColor = .black
            vc.loadViewIfNeeded()
            XCTAssertEqual(vc.view.backgroundColor, .black)
            XCTAssertEqual(vc.preferredStatusBarStyle, .default)

            vc.applyStatusBarStyle("light")
            XCTAssertEqual(vc.preferredStatusBarStyle, .lightContent)

            vc.applyStatusBarStyle("dark")
            XCTAssertEqual(vc.preferredStatusBarStyle, .darkContent)

            vc.applyStatusBarStyle(nil)
            XCTAssertEqual(vc.preferredStatusBarStyle, .default)
        }
        XCTAssertNil(weakVC)
    }
    #endif

    // MARK: - Helpers

    @MainActor
    private func renderImage<V: View>(_ view: V) throws -> CGImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return try XCTUnwrap(renderer.cgImage)
    }

    private func pixelAlpha(in image: CGImage, x: Int, y: Int) -> UInt8 {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return 0
        }
        // Flip coordinate origin to top-left so (x, y) matches SwiftUI coordinates.
        context.translateBy(x: CGFloat(-x), y: CGFloat(y - image.height + 1))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixel[3]
    }

    private static func makeFlow() -> ResolvedFlow {
        ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "offset-dismiss-flow",
            language: "en",
            direction: .ltr,
            entry: "home",
            screens: [ResolvedScreen(id: "home", presentation: .fullscreen)]
        )
    }

    private static func makeAnnualPackage() -> AppActorPackage {
        AppActorPackage(
            id: "pkg-annual",
            lookupKey: "annual",
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "prod_annual",
            storeProductId: "prod_annual",
            localizedPriceString: "$49.99",
            offeringId: "off-1",
            displayName: "Annual Pro",
            metadata: nil,
            position: 0,
            price: Decimal(string: "49.99")!,
            currencyCode: "USD",
            productType: "subscription",
            productName: "Annual Pro",
            productDescription: nil,
            subscriptionPeriod: AppActorSubscriptionPeriod(value: 1, unit: .year),
            introductoryOffer: nil,
            isEligibleForIntroOffer: false
        )
    }

    private static func makeCustomerInfo(entitlements: [String]) -> AppActorCustomerInfo {
        let map = Dictionary(uniqueKeysWithValues: entitlements.map { key in
            (key, AppActorEntitlementInfo(
                id: key,
                isActive: true,
                productID: "prod_annual",
                ownershipType: .purchased,
                periodType: .normal,
                willRenew: true,
                store: .appStore,
                isSandbox: true
            ))
        })
        return AppActorCustomerInfo(
            entitlements: map,
            snapshotDate: Date(timeIntervalSince1970: 1_700_000_000),
            appUserId: "user-1",
            requestDate: Date(timeIntervalSince1970: 1_700_000_000),
            verification: .notRequested
        )
    }
}
