import XCTest
import enum StoreKit.StoreKitError
import CryptoKit
import os
import zlib
@testable @_spi(AppActorScreens) import AppActor
@testable @_spi(AppActorScreens) import AppActorScreens
@testable @_spi(AppActorScreens) import AppActorUI

final class ScreenActionsAndCheckoutTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorB5Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - 1. Custom Actions, Post-Action Navigation & OAuth

    @MainActor
    func testCollectedAnswersIncludeVisitedAndActiveDefaultsUntilOverridden() async throws {
        let plan = ScreenNode(type: "ChoiceGroup", children: [
            ScreenNode(type: "Choice", properties: ["value": .string("pro"), "selectedByDefault": .bool(true)])
        ], properties: ["name": .string("plan"), "select": .string("one")])
        let preferences = ScreenNode(type: "Column", children: [
            ScreenNode(type: "Switch", properties: ["name": .string("alerts"), "defaultValue": .bool(true)]),
            ScreenNode(type: "Slider", properties: ["name": .string("score"), "defaultValue": .int(7), "step": .int(5)]),
            ScreenNode(type: "Picker", properties: [
                "name": .string("language"), "defaultValue": .string("tr"),
                "options": .array([.object(["value": .string("tr"), "label": .string("Türkçe")])])
            ])
        ])
        let session = try ScreenPresentationSession(flow: Self.makeFlow(screens: [
            ResolvedScreen(id: "home", body: ScreenBodySection(child: plan)),
            ResolvedScreen(id: "settings", body: ScreenBodySection(child: preferences))
        ]))
        XCTAssertEqual(session.collectedAnswers, ["plan": "pro"])
        await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("settings")])
        XCTAssertEqual(session.collectedAnswers, ["plan": "pro", "alerts": true, "score": 5, "language": "tr"])
        session.setSwitchValue(name: "alerts", stateVar: nil, value: false)
        XCTAssertEqual(session.collectedAnswers["alerts"], false)
        await session.handleNavigationAction(["type": .string("back")])
        XCTAssertEqual(session.collectedAnswers, ["plan": "pro", "alerts": false, "score": 5, "language": "tr"])
    }

    @MainActor
    func testNamedAnswersReachCustomActionAndDismissalOnceWithoutTelemetry() async throws {
        let queue = makeOfflineQueue()
        let session = try await makeFunnelSession(queue: queue)
        session.setVisible(true)
        _ = await session.commitFirstVisibleFrame()
        session.setTextFieldValue("email", value: "private@example.com")
        session.setChoiceSelection("topics", values: ["a", "b"])
        await session.dispatchAction(.object(["type": .string("navigate"), "screen": .string("B")]))
        session.stateStore.setSwitch("alerts", value: false)
        session.stateStore.setSlider("score", value: 0)
        session.stateStore.setPicker("language", value: "tr")
        session.stateStore.setLocalSwitch("temporary", value: true)
        session.stateStore.setAccordionExpanded("details", expanded: true)
        session.setTextFieldValue("cleared", value: "")
        let answers: [String: AppActorAttributeValue] = [
            "email": "private@example.com", "topics": .array(["a", "b"]),
            "alerts": false, "score": 0, "language": "tr"
        ]
        session.actionRegistry.registerScreenAction(name: "save") { context in
            XCTAssertEqual(context.answers, answers)
            XCTAssertTrue(context.params.isEmpty)
            return .completed()
        }
        var events: [ScreenEvent] = []
        session.onEvent = { events.append($0) }
        await session.dispatchAction(.object(["type": .string("customAction"), "name": .string("save")]))
        await session.dispatchAction(.object(["type": .string("close")]))
        await session.dismiss()
        XCTAssertEqual(events, [.customActionCompleted(name: "save", value: nil), .answersCollected(answers), .dismissed])
        let telemetry = await queue.queuedEvents()
        XCTAssertFalse(telemetry.isEmpty)
        let json = String(decoding: try JSONEncoder().encode(telemetry), as: UTF8.self)
        XCTAssertFalse(json.contains("private@example.com"))
        XCTAssertFalse(json.contains("answers"))
    }

    @MainActor
    func testCustomActionTimeoutLateSuppressionAndCorrelation() async throws {
        XCTAssertEqual(ScreenActionRegistry.defaultActionTimeout, .seconds(15))

        let registry = ScreenActionRegistry(actionTimeout: .milliseconds(60))
        let capturedContexts = OSAllocatedUnfairLock(initialState: [ScreenActionContext]())
        var completedResults: [ScreenCorrelatedActionResult] = []
        var capturedEvents: [ScreenEvent] = []

        registry.registerScreenAction(name: "slow") { context in
            capturedContexts.withLock { $0.append(context) }
            try? await Task.sleep(for: .milliseconds(250))
            return .completed(value: "late")
        }

        let flow = Self.makeFlow(screens: [
            ResolvedScreen(id: "home", presentation: .fullscreen),
            ResolvedScreen(id: "other", presentation: .fullscreen)
        ])
        let session = try ScreenPresentationSession(flow: flow, actionRegistry: registry)
        session.onCustomActionResult = { result in
            completedResults.append(result)
        }
        session.onEvent = { event in
            capturedEvents.append(event)
        }

        // Ordinary custom action times out cleanly and releases button in-flight guard.
        await session.dispatchAction(
            .object(["type": .string("customAction"), "name": .string("slow"), "screen": .string("other")]),
            sourceNodeId: "btn-slow"
        )
        XCTAssertEqual(session.activeScreen?.id, "home")
        XCTAssertFalse(session.inFlightNodeIds.contains("btn-slow"))
        XCTAssertEqual(session.lastCustomActionResult?.status, .failed)
        XCTAssertEqual(completedResults.count, 1)
        XCTAssertEqual(capturedContexts.withLock { $0.first?.name }, "slow")
        XCTAssertEqual(capturedEvents.count, 1)
        guard case .customActionFailed(let failedName, _) = capturedEvents.first else {
            return XCTFail("Expected customActionFailed event, got \(capturedEvents)")
        }
        XCTAssertEqual(failedName, "slow")

        // Wait for late handler result and ensure it is suppressed with zero second transition/callback.
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertEqual(session.activeScreen?.id, "home")
        XCTAssertEqual(completedResults.count, 1)
        XCTAssertEqual(capturedEvents.count, 1)
        XCTAssertEqual(session.lastCustomActionResult?.status, .failed)
        XCTAssertGreaterThanOrEqual(session.suppressedStaleActionCount, 1)

        // Mismatched presentationId / callId results must be strictly rejected.
        let beforeSuppressed = session.suppressedStaleActionCount
        let stalePresentation = ScreenCorrelatedActionResult(
            presentationId: "different-presentation",
            callId: "stale-call-1",
            actionName: "slow",
            status: .completed
        )
        XCTAssertFalse(session.completeCustomAction(stalePresentation))
        XCTAssertEqual(session.suppressedStaleActionCount, beforeSuppressed + 1)

        let staleCall = ScreenCorrelatedActionResult(
            presentationId: session.id,
            callId: "unknown-call",
            actionName: "slow",
            status: .completed
        )
        XCTAssertFalse(session.completeCustomAction(staleCall))
        XCTAssertEqual(session.suppressedStaleActionCount, beforeSuppressed + 2)
    }

    @MainActor
    func testCustomActionCancelledOnNavigationAndDismissal() async throws {
        let registry = ScreenActionRegistry(actionTimeout: .seconds(15))
        var callbackCount = 0

        registry.registerScreenAction(name: "navTest") { _ in
            try? await Task.sleep(for: .milliseconds(400))
            return .completed(value: "done")
        }

        let flow = Self.makeFlow(screens: [
            ResolvedScreen(id: "s1", presentation: .fullscreen),
            ResolvedScreen(id: "s2", presentation: .fullscreen)
        ])
        let session = try ScreenPresentationSession(flow: flow, actionRegistry: registry)
        session.onCustomActionResult = { _ in callbackCount += 1 }

        let task = Task { @MainActor in
            await session.dispatchAction(
                .object(["type": .string("customAction"), "name": .string("navTest")]),
                sourceNodeId: "btn-1"
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("s2")])
        await task.value

        XCTAssertEqual(session.activeScreen?.id, "s2")
        XCTAssertFalse(session.inFlightNodeIds.contains("btn-1"))
        XCTAssertEqual(callbackCount, 0)
        XCTAssertFalse(session.completeCustomAction(
            ScreenCorrelatedActionResult(
                presentationId: session.id,
                callId: "late-call",
                actionName: "navTest",
                status: .completed
            )
        ))

        await session.dismiss()
        XCTAssertTrue(session.isDismissed)
        XCTAssertFalse(session.completeCustomAction(
            ScreenCorrelatedActionResult(
                presentationId: session.id,
                callId: "late-call-after-dismiss",
                actionName: "navTest",
                status: .completed
            )
        ))
    }

    @MainActor
    func testOnlyCompletedCustomActionNavigatesAndRequestsFlows() async throws {
        let flow = Self.makeFlow(screens: [ResolvedScreen(id: "start"), ResolvedScreen(id: "next")])
        let cases: [(ScreenCustomActionResult, [ScreenEvent])] = [
            (.completed(value: "ok"), [.customActionCompleted(name: "sync", value: "ok")]),
            (.failed(message: "error"), [.customActionFailed(name: "sync", message: "error")]),
            (.cancelled, []), (.denied, []), (.restricted, []), (.unavailable, []), (.ignored, [])
        ]
        for (result, expectedEvents) in cases {
            let registry = ScreenActionRegistry()
            registry.registerScreenAction(name: "sync") { context in
                XCTAssertEqual(context.payload, "hello")
                XCTAssertEqual(context.params, ["payload": .string("hello")])
                return result
            }
            var events: [ScreenEvent] = []
            let session = try ScreenPresentationSession(
                flow: flow, actionRegistry: registry, onEvent: { events.append($0) }
            )
            let completed = result.actionStatus == .completed
            for target in ["flow", "screen"] {
                events.removeAll()
                await session.dispatchAction(.object([
                    "type": .string("customAction"), "name": .string("sync"),
                    "payload": .string("hello"), target: .string("next"), "stack": .string("push")
                ]), sourceNodeId: "custom-btn")
                XCTAssertEqual(session.lastCustomActionResult?.status, result.actionStatus)
                let flowEvents: [ScreenEvent] = completed && target == "flow" ? [.flowRequested(flowId: "next")] : []
                XCTAssertEqual(events, expectedEvents + flowEvents, "\(result), \(target)")
                let pushes = completed && target == "screen"
                XCTAssertEqual(session.navigationState.stack, pushes ? ["start", "next"] : ["start"], "\(result)")
            }
        }
    }

    @MainActor
    func testCustomActionPostActionNavigationGuards() async throws {
        let screens = [
            ResolvedScreen(id: "start", presentation: .fullscreen),
            ResolvedScreen(id: "next", presentation: .fullscreen)
        ]

        // customAction does NOT navigate if dismissed while pending.
        let dismissGate = AsyncGate()
        let dismissRegistry = ScreenActionRegistry()
        dismissRegistry.registerScreenAction(name: "waitDismiss") { _ in
            await dismissGate.wait()
            return .completed()
        }
        let dismissSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: screens),
            actionRegistry: dismissRegistry
        )
        let customTask = Task { @MainActor in
            await dismissSession.dispatchAction(.object([
                "type": .string("customAction"),
                "name": .string("waitDismiss"),
                "screen": .string("next")
            ]), sourceNodeId: "wait-btn")
        }
        await Task.yield()
        await dismissSession.dismiss()
        await dismissGate.open()
        await customTask.value
        XCTAssertTrue(dismissSession.isDismissed)
        XCTAssertEqual(dismissSession.navigationState.stack, ["start"])

        // Passive listeners and fallback handlers cannot authorize navigation.
        var events: [ScreenEvent] = []
        var fallbackFinished = false
        let fallbackSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: screens),
            fallbackActionHandler: { _ in fallbackFinished = true },
            onEvent: { events.append($0) }
        )
        await fallbackSession.dispatchAction(.object([
            "type": .string("customAction"),
            "name": .string("unregistered"),
            "screen": .string("next")
        ]), sourceNodeId: "fb-btn")
        XCTAssertTrue(fallbackFinished)
        XCTAssertEqual(events, [.customAction(name: "unregistered", payload: nil)])
        XCTAssertNil(fallbackSession.lastCustomActionResult)
        XCTAssertEqual(fallbackSession.activeScreen?.id, "start")
    }

    @MainActor
    func testCustomActionValidatesRequiredFieldsBeforeInvokingHandler() async throws {
        let gatedScreen = ResolvedScreen(
            id: "gated",
            presentation: .fullscreen,
            gates: [
                .object([
                    "kind": .string("field"), "name": .string("email"),
                    "inputType": .string("email"), "required": .bool(true)
                ]),
                .object([
                    "kind": .string("choice"),
                    "name": .string("goal"),
                    "values": .array([.string("a"), .string("b")]),
                    "default": .array([]),
                    "minAnswers": .int(1),
                    "label": .string("Goal")
                ])
            ]
        )
        let screens = [
            gatedScreen,
            ResolvedScreen(id: "next", presentation: .fullscreen)
        ]

        let customRegistry = ScreenActionRegistry()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        customRegistry.registerScreenAction(name: "sync") { _ in
            calls.withLock { $0 += 1 }
            return .completed()
        }
        var events: [ScreenEvent] = []
        let customSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: screens),
            actionRegistry: customRegistry,
            onEvent: { events.append($0) }
        )
        let action: JSONValue = .object([
            "type": .string("customAction"),
            "name": .string("sync"),
            "screen": .string("next")
        ])
        await customSession.dispatchAction(action)
        XCTAssertEqual(Set(customSession.validationErrors.keys), ["email", "goal"])
        XCTAssertEqual(customSession.activeScreen?.id, "gated")
        XCTAssertEqual(calls.withLock { $0 }, 0)

        customSession.setTextFieldValue("email", value: "user@example.com")
        await customSession.dispatchAction(.object([
            "type": .string("customAction"), "name": .string("sync"), "flow": .string("external")
        ]))
        XCTAssertNotNil(customSession.validationErrors["goal"])
        XCTAssertEqual(calls.withLock { $0 }, 0)
        XCTAssertTrue(events.isEmpty)

        customSession.setChoiceSelection("goal", values: ["a"])
        await customSession.dispatchAction(action)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(customSession.activeScreen?.id, "next")
        XCTAssertTrue(customSession.validationErrors.isEmpty)
    }

    @MainActor
    func testCustomActionWithoutTargetSkipsRequiredFieldValidation() async throws {
        let screen = ResolvedScreen(id: "gated", presentation: .fullscreen, gates: [
            .object([
                "kind": .string("field"), "name": .string("email"),
                "inputType": .string("email"), "required": .bool(true)
            ])
        ])
        let registry = ScreenActionRegistry()
        registry.registerScreenAction(name: "skip") { context in
            XCTAssertEqual(context.params["payload"], .string(#"{"step":1}"#))
            return .completed()
        }
        let session = try ScreenPresentationSession(flow: Self.makeFlow(screens: [screen]), actionRegistry: registry)

        await session.dispatchAction(.object([
            "type": .string("customAction"), "name": .string("skip"),
            "payload": .object(["step": .int(1)])
        ]))
        XCTAssertEqual(session.lastCustomActionResult?.status, .completed)
        XCTAssertTrue(session.validationErrors.isEmpty)
    }

    @MainActor
    func testOAuthBrowserReturnExcludedFrom15sTimeoutAndHttpsEnforced() async throws {
        let registry = ScreenActionRegistry(actionTimeout: .milliseconds(40))
        var openedURLs: [URL] = []

        registry.registerExternalURLHandler { url, _ in
            try? await Task.sleep(for: .milliseconds(120))
            openedURLs.append(url)
            return true
        }

        let session = try ScreenPresentationSession(flow: Self.makeFlow(), actionRegistry: registry)

        // Unsafe URLs are blocked strictly.
        let blockedHttp = await session.performExternalURL(urlString: "http://example.com", isDeepLink: false)
        let blockedJs = await session.performExternalURL(urlString: "javascript:alert(1)", isDeepLink: false)
        XCTAssertFalse(blockedHttp)
        XCTAssertFalse(blockedJs)
        XCTAssertTrue(openedURLs.isEmpty)

        // HTTPS OAuth/browser handoff takes 3x the ordinary custom action timeout and still succeeds.
        let openedHttps = await session.performExternalURL(urlString: "https://example.com/oauth", isDeepLink: false)
        XCTAssertTrue(openedHttps)
        XCTAssertEqual(openedURLs, [URL(string: "https://example.com/oauth")!])
    }

    @MainActor
    func testUnregisteredCustomActionEmitsDirectEventWhileRegisteredHandlerTakesPrecedence() async throws {
        let registry = ScreenActionRegistry()
        registry.registerScreenAction(name: "registered_action") { _ in
            .completed(value: "handled_by_registry")
        }

        var events: [ScreenEvent] = []
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            actionRegistry: registry,
            onEvent: { events.append($0) }
        )

        // Unregistered action with payload emits `.customAction` directly on `onEvent`.
        await session.dispatchAction(
            .object([
                "type": .string("customAction"),
                "name": .string("login_tapped"),
                "payload": .string("onboarding_cta"),
            ]),
            sourceNodeId: "btn-login"
        )
        // Unregistered action without payload emits `.customAction` with `nil` payload.
        await session.dispatchAction(
            .object([
                "type": .string("customAction"),
                "name": .string("skip_home"),
            ]),
            sourceNodeId: "btn-skip"
        )
        // Blank name does not emit.
        await session.dispatchAction(
            .object([
                "type": .string("customAction"),
                "name": .string("   "),
            ]),
            sourceNodeId: "btn-empty"
        )
        // Registered handler takes precedence and emits `.customActionCompleted`, never `.customAction`.
        await session.dispatchAction(
            .object([
                "type": .string("customAction"),
                "name": .string("registered_action"),
                "payload": .string("ignored_for_direct"),
            ]),
            sourceNodeId: "btn-registered"
        )

        XCTAssertEqual(events, [
            .customAction(name: "login_tapped", payload: "onboarding_cta"),
            .customAction(name: "skip_home", payload: nil),
            .customActionCompleted(name: "registered_action", value: "handled_by_registry"),
        ])

        // Dismissed session suppresses further direct `.customAction` events.
        await session.dismiss()
        let countAfterDismiss = events.count
        await session.dispatchAction(
            .object([
                "type": .string("customAction"),
                "name": .string("after_dismiss"),
            ]),
            sourceNodeId: "btn-after"
        )
        XCTAssertEqual(events.count, countAfterDismiss)
    }

    // MARK: - 2. Single Impression Strictly Once Across Backgrounding / Browser / Checkout

    func testSingleImpressionAcrossBackgroundBrowserAndCheckoutSheet() async throws {
        let env = try makePreparedHarness(environment: .production)
        let result = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let prepared) = result else {
            return XCTFail("Expected presentation success, got \(result)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: prepared.pack.jsonData)
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: prepared)
        }

        await MainActor.run { session.setVisible(true) }
        try await Task.sleep(nanoseconds: 50_000_000)

        // Simulate backgrounding + browser handoff + checkout sheet covering and returning.
        await MainActor.run {
            session.setBackgrounded(true)
            session.setCovered(true)
        }
        let whileCovered = await session.commitFirstVisibleFrame()
        XCTAssertFalse(whileCovered)

        await MainActor.run {
            session.setBackgrounded(false)
            session.setCovered(false)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let afterReturn = await session.commitFirstVisibleFrame()
        XCTAssertFalse(afterReturn)

        let count = await env.exposureCounter.count()
        XCTAssertEqual(count, 1)
        await session.dismiss()
    }

    // MARK: - 3. Fresh-Price Confirmation Gate & Double-Tap Guard

    @MainActor
    func testFreshPriceGateComparesPriceCurrencyAndOffersAndBlocksUntilConfirmed() async throws {
        let annual = Self.makePackage(
            id: "pkg-uuid-1",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD",
            introOffer: AppActorSubscriptionOffer(
                type: .introductory,
                paymentMode: .freeTrial,
                price: 0,
                localizedPriceString: "$0.00",
                period: AppActorSubscriptionPeriod(value: 7, unit: .day),
                periodCount: 1
            ),
            isEligibleForIntroOffer: true
        )

        var purchaseCalls = 0
        var liveTerms = AppActorScreenPackageTerms.from(package: annual)!

        let client = ScreenCheckoutClient(
            resolvePackage: { _, key in key == "annual" ? annual : nil },
            fetchFreshTerms: { pkg in
                ScreenFreshCheckoutPayload(package: pkg, terms: liveTerms)
            },
            executePurchase: { _, _ in
                purchaseCalls += 1
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )

        let session = try ScreenPresentationSession(flow: Self.makeFlow(), checkoutClient: client, dismissOnPurchase: false)
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "annual",
            terms: AppActorScreenPackageTerms.from(package: annual)
        )

        // 1) Unchanged live terms allow immediate purchase.
        await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertNil(session.pendingPriceChangeConfirmation)
        XCTAssertEqual(purchaseCalls, 1)
        XCTAssertEqual(session.lastPurchaseOutcome, .init(status: .success, packageKey: "annual", productId: "prod_annual", activeEntitlementKeys: []))

        // 2) Same package.id, different price -> blocks purchase until user confirms; cancel aborts.
        liveTerms = AppActorScreenPackageTerms(
            price: Decimal(string: "59.99")!,
            displayPrice: "$59.99",
            currencyCode: "USD",
            subscriptionPeriod: annual.subscriptionPeriod,
            introductoryOffer: annual.introductoryOffer,
            isEligibleForIntroOffer: true
        )
        await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertNotNil(session.pendingPriceChangeConfirmation)
        XCTAssertEqual(purchaseCalls, 1)
        session.cancelPendingPriceChange()
        XCTAssertEqual(purchaseCalls, 1)
        XCTAssertEqual(session.lastPurchaseOutcome, .init(status: .cancelled, packageKey: "annual", productId: "prod_annual"))

        // 3) Same package.id, different currency -> blocks purchase; confirm executes once.
        liveTerms = AppActorScreenPackageTerms(
            price: Decimal(string: "49.99")!,
            displayPrice: "€49.99",
            currencyCode: "EUR",
            subscriptionPeriod: annual.subscriptionPeriod,
            introductoryOffer: annual.introductoryOffer,
            isEligibleForIntroOffer: true
        )
        await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertNotNil(session.pendingPriceChangeConfirmation)
        XCTAssertEqual(purchaseCalls, 1)
        await session.confirmPendingPriceChange()
        XCTAssertEqual(purchaseCalls, 2)
        XCTAssertEqual(session.lastPurchaseOutcome, .init(status: .success, packageKey: "annual", productId: "prod_annual", activeEntitlementKeys: []))

        // 4) Same package.id/price/currency, lost intro trial eligibility -> blocks purchase until confirmed.
        liveTerms = AppActorScreenPackageTerms(
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD",
            subscriptionPeriod: annual.subscriptionPeriod,
            introductoryOffer: annual.introductoryOffer,
            isEligibleForIntroOffer: false
        )
        await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertNotNil(session.pendingPriceChangeConfirmation)
        XCTAssertEqual(purchaseCalls, 2)
        session.cancelPendingPriceChange()

        // 5) Same package.id/price/currency, changed promo offers -> blocks purchase until confirmed.
        liveTerms = AppActorScreenPackageTerms(
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD",
            subscriptionPeriod: annual.subscriptionPeriod,
            introductoryOffer: annual.introductoryOffer,
            isEligibleForIntroOffer: true,
            promotionalOffers: [
                AppActorSubscriptionOffer(
                    id: "winback_50",
                    type: .promotional,
                    paymentMode: .payUpFront,
                    price: Decimal(string: "24.99")!,
                    localizedPriceString: "$24.99",
                    period: AppActorSubscriptionPeriod(value: 1, unit: .year),
                    periodCount: 1
                )
            ]
        )
        XCTAssertFalse(ScreenCheckoutClient.termsMatch(displayed: AppActorScreenPackageTerms.from(package: annual), live: liveTerms))
    }

    @MainActor
    func testDoubleTapSingleFlightGuardAndStrictLookupKeyMatching() async throws {
        let pkg = Self.makePackage(
            id: "uuid-only-id",
            lookupKey: "annual_pro",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let offerings = AppActorOfferings(
            current: AppActorOffering(
                id: "off-1",
                displayName: "Main",
                isCurrent: true,
                lookupKey: "main",
                metadata: nil,
                packages: [pkg]
            ),
            all: [
                "main": AppActorOffering(
                    id: "off-1",
                    displayName: "Main",
                    isCurrent: true,
                    lookupKey: "main",
                    metadata: nil,
                    packages: [pkg]
                )
            ]
        )
        XCTAssertNotNil(ScreenCheckoutClient.lookupPackage(in: offerings, offeringKey: nil, packageKey: "annual_pro"))
        XCTAssertNil(ScreenCheckoutClient.lookupPackage(in: offerings, offeringKey: nil, packageKey: "uuid-only-id"))
        XCTAssertNil(ScreenCheckoutClient.lookupPackage(in: offerings, offeringKey: nil, packageKey: "prod_annual_pro"))

        var callCount = 0
        let client = ScreenCheckoutClient(
            resolvePackage: { offering, key in
                ScreenCheckoutClient.lookupPackage(in: offerings, offeringKey: offering, packageKey: key)
            },
            fetchFreshTerms: { p in
                try await Task.sleep(for: .milliseconds(80))
                return ScreenFreshCheckoutPayload(package: p, terms: AppActorScreenPackageTerms.from(package: p)!)
            },
            executePurchase: { _, _ in
                callCount += 1
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        let session = try ScreenPresentationSession(flow: Self.makeFlow(), checkoutClient: client, dismissOnPurchase: false)
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "annual_pro",
            terms: AppActorScreenPackageTerms.from(package: pkg)
        )

        async let first: Void = session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual_pro")])
        async let second: Void = session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual_pro")])
        _ = await (first, second)

        XCTAssertEqual(callCount, 1)
    }

    // MARK: - 4. Strict Outcome Separation

    func testPurchaseOutcomesStayStrictlyDistinctAndBypassDefaultCompletedNormalizer() {
        // Prove generic ActionResultNormalizer collapses unknown statuses like "queued"/"pending" to .completed.
        XCTAssertEqual(
            ActionResultNormalizer.finalizeOutcome(actionType: "purchase", outcome: .status("queued")).status,
            .completed
        )
        XCTAssertEqual(
            ActionResultNormalizer.finalizeOutcome(actionType: "purchase", outcome: .status("pending")).status,
            .completed
        )

        let info = Self.emptyCustomerInfo(activeEntitlements: ["pro", "ads"])
        let tx = AppActorPurchaseInfo(store: .appStore, productId: "store_sku", transactionId: "tx-1")
        func map(_ result: AppActorPurchaseResult) -> ScreenPurchaseOutcome {
            ScreenCheckoutClient.mapPurchaseResult(result, packageKey: "annual", productId: "fallback")
        }

        let success = map(.success(customerInfo: info, purchaseInfo: tx))
        let queued = map(.queued(customerInfo: info, purchaseInfo: tx))
        XCTAssertEqual(success.status, .success)
        XCTAssertEqual(queued.status, .queued)
        for outcome in [success, queued] {
            XCTAssertEqual(outcome.packageKey, "annual")
            XCTAssertEqual(outcome.productId, "store_sku")
            XCTAssertEqual(outcome.transactionId, "tx-1")
            XCTAssertEqual(outcome.activeEntitlementKeys, ["ads", "pro"])
        }
        let empty = Self.emptyCustomerInfo()
        XCTAssertEqual(map(.success(customerInfo: empty, purchaseInfo: nil)).activeEntitlementKeys, [])
        XCTAssertEqual(map(.queued(customerInfo: empty, purchaseInfo: nil)).activeEntitlementKeys, [])
        let unverified = map(.queued(customerInfo: nil, purchaseInfo: tx))
        XCTAssertNil(unverified.activeEntitlementKeys)
        XCTAssertEqual(unverified.transactionId, "tx-1")
        XCTAssertEqual(map(.queued(customerInfo: nil, purchaseInfo: nil)).productId, "fallback")

        let failed = ScreenCheckoutClient.mapPurchaseError(
            AppActorError.validationError("declined"), packageKey: "annual", productId: "fallback"
        )
        XCTAssertEqual(failed.code, "VALIDATION_ERROR")
        XCTAssertEqual(failed.message, "declined")
        let incomplete = [map(.pending), map(.cancelled), failed]
        XCTAssertEqual(incomplete.map(\.status), [.pending, .cancelled, .failed])
        for outcome in incomplete {
            XCTAssertEqual(outcome.packageKey, "annual")
            XCTAssertEqual(outcome.productId, "fallback")
            XCTAssertNil(outcome.transactionId)
            XCTAssertNil(outcome.activeEntitlementKeys)
        }
    }

    func testNetworkErrorUsesBridgeCodeForPurchaseAndRestore() {
        let error = AppActorError.networkError(URLError(.notConnectedToInternet))
        let purchase = ScreenCheckoutClient.mapPurchaseError(error, packageKey: "annual", productId: "store_sku")
        XCTAssertEqual(purchase.code, AppActorBridgeError.CODE_NETWORK)
        XCTAssertEqual(ScreenCheckoutClient.mapRestoreError(error).code, AppActorBridgeError.CODE_NETWORK)
    }

    func testRestoreErrorsDistinguishCancellationsFromFailures() {
        for error in [CancellationError(), StoreKitError.userCancelled] as [Error] {
            XCTAssertEqual(ScreenCheckoutClient.mapRestoreError(error), .init(status: .cancelled))
        }
        let failed = ScreenCheckoutClient.mapRestoreError(AppActorError.validationError("invalid"))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.code, "VALIDATION_ERROR")
        XCTAssertEqual(failed.message, "invalid")
        XCTAssertNil(failed.activeEntitlementKeys)
        XCTAssertNil(failed.activeEntitlementCount)
    }

    @MainActor
    func testPurchaseFailurePreservesProductBeforeAndAfterRevalidation() async throws {
        let pkg = Self.makePackage(
            id: "pkg", lookupKey: "annual", price: 10, displayPrice: "$10", currencyCode: "USD"
        )
        let terms = AppActorScreenPackageTerms(
            storeProductId: "live_sku", price: 10, displayPrice: "$10", currencyCode: "USD"
        )
        var failFetch = true
        let client = ScreenCheckoutClient(
            resolvePackage: { _, _ in pkg },
            fetchFreshTerms: { package in
                if failFetch { throw AppActorError.validationError("fetch") }
                return ScreenFreshCheckoutPayload(package: package, terms: terms)
            },
            executePurchase: { _, _ in throw AppActorError.receiptPostFailed("receipt") },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        let session = try ScreenPresentationSession(flow: Self.makeFlow(), checkoutClient: client)
        session.recordDisplayedPackageTerms(packageKey: "annual", terms: terms)
        await session.performPurchase(actionDict: ["package": .string("annual")])
        XCTAssertEqual(session.lastPurchaseOutcome, .init(
            status: .failed, packageKey: "annual", productId: "prod_annual",
            code: "VALIDATION_ERROR", message: "fetch"
        ))
        failFetch = false
        await session.performPurchase(actionDict: ["package": .string("annual")])
        XCTAssertEqual(session.lastPurchaseOutcome, .init(
            status: .failed, packageKey: "annual", productId: "live_sku",
            code: "RECEIPT_POST_FAILED", message: "receipt"
        ))
    }

    // MARK: - Production funnel

    private func makeOfflineQueue() -> ScreenTelemetryQueue {
        ScreenTelemetryQueue(
            baseURL: URL(string: "https://api.appactor.test")!, apiKey: "pk_b5_test",
            environment: .production, storageBaseDirectory: tempDir,
            transport: { _ in throw URLError(.notConnectedToInternet) },
            autoFlushEnabled: false
        )
    }

    @MainActor
    private func makeFunnelSession(
        queue: ScreenTelemetryQueue, clock: (@Sendable () -> TimeInterval)? = nil
    ) async throws -> ScreenPresentationSession {
        let env = try makePreparedHarness(environment: .production, telemetryQueue: queue, clock: clock)
        let prepared = try await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"]).get()
        return try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [
                ResolvedScreen(id: "A"), ResolvedScreen(id: "B"), ResolvedScreen(id: "C"),
                ResolvedScreen(id: "sheet", presentation: .bottomSheet)
            ]),
            preparedPresentation: prepared,
            dismissOnPurchase: false
        )
    }

    @MainActor
    func testFunnelBackRevisitsAndCloseAcrossUTCMidnight() async throws {
        let queue = makeOfflineQueue()
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 1_760_000_000)
        let session = try await makeFunnelSession(queue: queue, clock: { clock.withLock { $0 } })
        session.setVisible(true)
        _ = await session.commitFirstVisibleFrame()
        _ = await session.commitFirstVisibleFrame()
        clock.withLock { $0 += 86_400 }
        await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("B")])
        await session.handleNavigationAction(["type": .string("back")])
        await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("C")])
        await session.handleNavigationAction(["type": .string("close")])
        await session.dismiss()

        let events = await queue.queuedEvents()
        XCTAssertEqual(events.map(\.eventType), [
            "screen_shown", "step_viewed", "step_completed", "step_viewed",
            "step_viewed", "step_completed", "step_viewed", "flow_dismissed"
        ])
        XCTAssertEqual(events.map(\.stepId), [nil, "A", "A", "B", "A", "A", "C", "C"])
        guard events.count == 8 else { return }
        XCTAssertEqual(events[1].visitId, events[2].visitId)
        XCTAssertEqual(events[4].visitId, events[5].visitId)
        XCTAssertEqual(Set(events.compactMap(\.visitId)).count, 4)
        XCTAssertEqual(Set(events.map(\.eventId)).count, events.count)
        XCTAssertEqual(events.last?.dismissReason, "user_dismissed")
        XCTAssertNotEqual(events.first?.occurredAt.prefix(10), events.last?.occurredAt.prefix(10))
        for event in events {
            XCTAssertEqual(event.presentationId, session.id)
            XCTAssertEqual(event.screenId, "paywall")
            XCTAssertEqual(event.presentationDay, String(events[0].occurredAt.prefix(10)))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
            var keys: Set<String> = [
                "eventId", "eventType", "environment", "occurredAt", "presentationId", "presentationDay",
                "screenId", "revisionId", "buildId", "placementId", "campaignId", "variantId", "splitVersion", "appUserId"
            ]
            if event.eventType.hasPrefix("step_") {
                keys.formUnion(["stepId", "visitId"])
                XCTAssertNotNil(event.visitId.flatMap(UUID.init(uuidString:)))
            } else if event.eventType == "flow_dismissed" {
                keys.formUnion(["stepId", "dismissReason"])
            }
            XCTAssertEqual(Set(json.keys), keys)
        }
        let reloaded = await makeOfflineQueue().queuedEvents()
        XCTAssertEqual(reloaded, events)
    }

    @MainActor
    func testSheetDismissResumesUnderlyingVisitAndHostDismisses() async throws {
        let queue = makeOfflineQueue()
        let session = try await makeFunnelSession(queue: queue)
        session.setVisible(true)
        _ = await session.commitFirstVisibleFrame()
        await session.handleNavigationAction(["type": .string("openSheet"), "screen": .string("sheet")])
        await session.handleInteractiveSheetDismiss()
        await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("C")])
        await session.dismiss()
        let events = await queue.queuedEvents()
        XCTAssertEqual(events.filter { $0.eventType == "step_viewed" }.compactMap(\.stepId), ["A", "sheet", "C"])
        let completions = events.filter { $0.eventType == "step_completed" }
        XCTAssertEqual(completions.compactMap(\.stepId), ["A", "A"])
        XCTAssertEqual(Set(completions.compactMap(\.visitId)).count, 1)
        XCTAssertEqual(events.last?.dismissReason, "host_dismissed")
    }

    @MainActor
    func testSheetBackResumesOriginalVisitWithoutAnotherView() async throws {
        let queue = makeOfflineQueue()
        let session = try await makeFunnelSession(queue: queue)
        session.setVisible(true)
        _ = await session.commitFirstVisibleFrame()
        await session.handleNavigationAction(["type": .string("openSheet"), "screen": .string("sheet")])
        await session.handleNavigationAction(["type": .string("back")])
        XCTAssertEqual(session.activeScreen?.id, "A")

        // Leaving A again exposes the resumed visit ID in step_completed.
        await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("C")])
        let events = await queue.queuedEvents()
        let views = events.filter { $0.eventType == "step_viewed" }
        XCTAssertEqual(views.compactMap(\.stepId), ["A", "sheet", "C"])
        let originalVisitId = try XCTUnwrap(views.first?.visitId)
        let completions = events.filter { $0.eventType == "step_completed" }
        XCTAssertEqual(completions.compactMap(\.stepId), ["A", "A"])
        XCTAssertEqual(completions.last?.visitId, originalVisitId)
    }

    @MainActor
    func testUnexposedCancellationAndPreviewProduceNoFunnelEvents() async throws {
        let queue = makeOfflineQueue()
        let session = try await makeFunnelSession(queue: queue)
        await session.cancelIfUnexposed()
        let preview = try ScreenPresentationSession(flow: session.flow, preparedPresentation: nil)
        preview.setVisible(true)
        _ = await preview.commitFirstVisibleFrame()
        await preview.handleNavigationAction(["type": .string("navigate"), "screen": .string("B")])
        await preview.dismiss()
        let count = await queue.queuedEventCount()
        XCTAssertEqual(count, 0)
    }

    @MainActor
    func testWrapperDismissAfterEntitledRestore() async throws {
        let queue = makeOfflineQueue()
        let session = try await makeFunnelSession(queue: queue)
        session.checkoutClient = ScreenCheckoutClient(
            resolvePackage: { _, _ in nil },
            fetchFreshTerms: { _ in throw CancellationError() },
            executePurchase: { _, _ in throw CancellationError() },
            restorePurchases: { Self.emptyCustomerInfo(activeEntitlements: ["pro"]) }
        )
        session.setVisible(true)
        _ = await session.commitFirstVisibleFrame()
        await session.performRestore()
        XCTAssertFalse(session.isDismissed)
        await ScreenPluginPresentationHandle(session: session).dismiss()
        let events = await queue.queuedEvents()
        XCTAssertEqual(events.last?.dismissReason, "restored")
    }

    // MARK: - 5. Immutable ScreenContext, Preview Stripping & Restore

    @MainActor
    func testScreenContextPreservedPreviewStrippedAndRestoreCallsSPI() async throws {
        let pkg = Self.makePackage(
            id: "pkg-1",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )

        let queue = makeOfflineQueue()
        let prodEnv = try makePreparedHarness(environment: .production, telemetryQueue: queue)
        guard case .success(let prodPrepared) = await prodEnv.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"]) else {
            return XCTFail("Expected production prepared presentation")
        }
        var capturedProdContext: AppActorScreenContext?
        var restoreCalls = 0
        let prodClient = ScreenCheckoutClient(
            resolvePackage: { _, _ in pkg },
            fetchFreshTerms: { ScreenFreshCheckoutPayload(package: $0, terms: AppActorScreenPackageTerms.from(package: $0)!) },
            executePurchase: { _, ctx in
                capturedProdContext = ctx
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: {
                restoreCalls += 1
                return Self.emptyCustomerInfo(activeEntitlements: ["pro", "ads"])
            }
        )
        let prodSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [ResolvedScreen(id: "home"), ResolvedScreen(id: "checkout")]),
            preparedPresentation: prodPrepared,
            checkoutClient: prodClient,
            dismissOnPurchase: false
        )
        prodSession.setVisible(true)
        _ = await prodSession.commitFirstVisibleFrame()
        await prodSession.handleNavigationAction(["type": .string("navigate"), "screen": .string("checkout")])
        await prodSession.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertEqual(prodSession.pendingConfirmedCheckout?.screenContext?.stepId, "checkout")
        await prodSession.confirmPendingPriceChange()
        XCTAssertFalse(prodSession.isDismissed)
        await prodSession.handleNavigationAction(["type": .string("back")])
        XCTAssertEqual(capturedProdContext?.stepId, "checkout")

        XCTAssertEqual(capturedProdContext?.placementId, "paywall")
        XCTAssertEqual(capturedProdContext?.campaignId, "cmp-1")
        XCTAssertEqual(capturedProdContext?.variantId, "var-1")
        XCTAssertEqual(capturedProdContext?.splitVersion, 3)
        XCTAssertEqual(capturedProdContext?.presentationId, prodPrepared.presentationId)
        XCTAssertEqual(capturedProdContext?.screenId, "paywall")
        XCTAssertEqual(capturedProdContext?.revisionId, "00000000-0000-7000-8000-000000000030")
        XCTAssertEqual(capturedProdContext?.buildId, "00000000-0000-7000-8000-000000000020")
        XCTAssertEqual(capturedProdContext?.environment, "production")
        XCTAssertEqual(capturedProdContext?.packageKey, "annual")

        // Preview strips context completely via AppActor.resolveScreenContextForPurchase.
        let previewContext = prodPrepared.screenContext(packageKey: "annual").map {
            AppActorScreenContext(
                placementId: $0.placementId,
                campaignId: $0.campaignId,
                variantId: $0.variantId,
                splitVersion: $0.splitVersion,
                presentationId: $0.presentationId,
                screenId: $0.screenId,
                revisionId: $0.revisionId,
                buildId: $0.buildId,
                environment: "preview",
                packageKey: $0.packageKey
            )
        }
        XCTAssertNil(AppActor.resolveScreenContextForPurchase(previewContext, packageLookupKey: "annual"))

        // Restore calls restorePurchases() cleanly.
        await prodSession.dispatchAction(.object(["type": .string("restore")]), sourceNodeId: "btn-restore")
        XCTAssertEqual(restoreCalls, 1)
        XCTAssertEqual(prodSession.lastRestoreOutcome?.status, .success)
        XCTAssertEqual(prodSession.lastRestoreOutcome?.activeEntitlementKeys, ["ads", "pro"])
        XCTAssertEqual(prodSession.lastRestoreOutcome?.activeEntitlementCount, 2)
        await ScreenPluginPresentationHandle(session: prodSession).dismiss()
        let events = await queue.queuedEvents()
        XCTAssertEqual(events.last?.dismissReason, "purchased")
        XCTAssertEqual(events.last?.stepId, "home")
    }

    // MARK: - 6. Checkout & Displayed Terms Regression Tests

    @MainActor
    func testDisplayedTermsSnapshotIgnoresMutableCacheAndRequiresConfirmationWhenMissing() async throws {
        let initialAnnual = Self.makePackage(
            id: "pkg-1",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let mutatedAnnual = Self.makePackage(
            id: "pkg-1",
            lookupKey: "annual",
            price: Decimal(string: "59.99")!,
            displayPrice: "$59.99",
            currencyCode: "USD"
        )
        var cachedPackage = initialAnnual
        var purchaseCalls = 0
        let client = ScreenCheckoutClient(
            resolvePackage: { _, key in key == "annual" ? cachedPackage : nil },
            fetchFreshTerms: { pkg in
                ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: mutatedAnnual)!)
            },
            executePurchase: { _, _ in
                purchaseCalls += 1
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )

        // 1) Rendered snapshot stays immutable even after mutable cache updates to match live price.
        let session = try ScreenPresentationSession(flow: Self.makeFlow(), checkoutClient: client, dismissOnPurchase: false)
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "annual",
            terms: AppActorScreenPackageTerms.from(package: initialAnnual)
        )
        // Background cache revalidation replaces cached package before user taps Purchase.
        cachedPackage = mutatedAnnual
        // Subsequent re-render attempt must not overwrite the original rendered baseline.
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "annual",
            terms: AppActorScreenPackageTerms.from(package: mutatedAnnual)
        )

        await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.previousTerms?.displayPrice, "$49.99")
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.liveTerms.displayPrice, "$59.99")

        // 2) Missing displayed snapshot requires confirmation before checkout proceeds.
        let unrenderedSession = try ScreenPresentationSession(flow: Self.makeFlow(), checkoutClient: client)
        await unrenderedSession.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertNotNil(unrenderedSession.pendingPriceChangeConfirmation)
        XCTAssertNil(unrenderedSession.pendingPriceChangeConfirmation?.previousTerms)
        XCTAssertEqual(unrenderedSession.pendingPriceChangeConfirmation?.liveTerms.displayPrice, "$59.99")
    }

    @MainActor
    func testSelectedPackagePreservesOfferingAndPackageIdentityThroughRouterAndCheckout() async throws {
        let mainAnnual = Self.makePackage(
            id: "pkg-main",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let promoAnnual = Self.makePackage(
            id: "pkg-promo",
            lookupKey: "annual",
            price: Decimal(string: "29.99")!,
            displayPrice: "$29.99",
            currencyCode: "USD"
        )
        let offerings = AppActorOfferings(
            current: AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainAnnual]),
            all: [
                "main": AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainAnnual]),
                "promo": AppActorOffering(id: "off-promo", displayName: "Promo", isCurrent: false, lookupKey: "promo", metadata: nil, packages: [promoAnnual])
            ]
        )

        var purchasedProductIds: [String] = []
        let client = ScreenCheckoutClient(
            resolvePackage: { offering, key in
                ScreenCheckoutClient.lookupPackage(in: offerings, offeringKey: offering, packageKey: key)
            },
            fetchFreshTerms: { pkg in
                ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: pkg)!)
            },
            executePurchase: { payload, _ in
                purchasedProductIds.append(payload.package.id)
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )

        let body = ScreenNode(
            type: "Column",
            children: [
                ScreenNode(type: "Package", properties: ["offering": .string("main"), "key": .string("annual")]),
                ScreenNode(type: "Package", properties: ["offering": .string("promo"), "key": .string("annual")])
            ]
        )
        let screen = ResolvedScreen(id: "home", presentation: .fullscreen, body: ScreenBodySection(child: body))
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [screen]),
            checkoutClient: client,
            offeringsProvider: { offerings }
        )
        session.recordDisplayedPackageTerms(
            offeringKey: "promo",
            packageKey: "annual",
            terms: AppActorScreenPackageTerms.from(package: promoAnnual)
        )

        await session.dispatchAction(.object([
            "type": .string("selectPackage"),
            "offering": .string("promo"),
            "package": .string("annual")
        ]))
        XCTAssertEqual(session.selectedPackage, ScreenPackageScope(offeringKey: "promo", packageKey: "annual"))
        XCTAssertTrue(session.isPackageSelected(offeringKey: "promo", packageKey: "annual"))
        XCTAssertFalse(session.isPackageSelected(offeringKey: "main", packageKey: "annual"))

        // Bare purchase must resolve and buy the promo offering's package, not main/current.
        await session.dispatchAction(.object(["type": .string("purchase")]))
        XCTAssertEqual(purchasedProductIds, ["pkg-promo"])
    }

    @MainActor
    func testHiddenDefaultPackageExcludedByDrawnForReconcilesOrBlocksBarePurchase() async throws {
        let trialOnly = Self.makePackage(
            id: "pkg-trial",
            lookupKey: "trial_only",
            price: Decimal(string: "39.99")!,
            displayPrice: "$39.99",
            currencyCode: "USD",
            introOffer: nil,
            isEligibleForIntroOffer: false
        )
        let standard = Self.makePackage(
            id: "pkg-std",
            lookupKey: "standard",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let lifetime = Self.makePackage(
            id: "pkg-life",
            lookupKey: "lifetime",
            price: Decimal(string: "99.99")!,
            displayPrice: "$99.99",
            currencyCode: "USD"
        )
        let byKey = ["trial_only": trialOnly, "standard": standard, "lifetime": lifetime]
        var purchasedKeys: [String] = []
        let client = ScreenCheckoutClient(
            resolvePackage: { _, key in byKey[key] },
            fetchFreshTerms: { pkg in ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: pkg)!) },
            executePurchase: { payload, _ in
                purchasedKeys.append(payload.package.lookupKey ?? "")
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        let provider: @MainActor () -> [ScreenPackageSummary] = {
            [
                ScreenPackageSummary(id: "trial_only", name: "Trial", priceString: "$39.99", isTrial: false),
                ScreenPackageSummary(id: "standard", name: "Standard", priceString: "$49.99"),
                ScreenPackageSummary(id: "lifetime", name: "Lifetime", priceString: "$99.99")
            ]
        }

        // Case A: Hidden default falls back to first visible eligible card.
        let fallbackScreen = ResolvedScreen(
            id: "fallback",
            presentation: .fullscreen,
            defaultPackage: "trial_only",
            body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                ScreenNode(type: "Package", properties: ["key": .string("trial_only"), "drawnFor": .string("offer")]),
                ScreenNode(type: "Package", properties: ["key": .string("standard")])
            ]))
        )
        let fallbackSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [fallbackScreen]),
            checkoutClient: client,
            packageProvider: provider
        )
        fallbackSession.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "standard",
            terms: AppActorScreenPackageTerms.from(package: standard)
        )
        XCTAssertEqual(fallbackSession.selectedPackageKey, "standard")
        await fallbackSession.dispatchAction(.object(["type": .string("purchase")]))
        XCTAssertEqual(purchasedKeys, ["standard"])

        // Case B: All packages hidden by drawnFor -> selectedPackage is nil, bare purchase executes zero StoreKit calls.
        let allHiddenScreen = ResolvedScreen(
            id: "all-hidden",
            presentation: .fullscreen,
            defaultPackage: "trial_only",
            body: ScreenBodySection(child: ScreenNode(type: "Package", properties: ["key": .string("trial_only"), "drawnFor": .string("offer")]))
        )
        let hiddenSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [allHiddenScreen]),
            checkoutClient: client,
            packageProvider: provider
        )
        XCTAssertNil(hiddenSession.selectedPackage)
        await hiddenSession.dispatchAction(.object(["type": .string("purchase")]))
        XCTAssertEqual(purchasedKeys, ["standard"])
        XCTAssertEqual(hiddenSession.lastPurchaseOutcome?.status, .failed)

        // Case C: Active tab has only hidden package; inactive tab holds visible package -> nil until tab switch.
        let tabsNode = ScreenNode(type: "Tabs", id: "plans", children: [
            ScreenNode(type: "Tab", id: "sub", child: ScreenNode(type: "Package", properties: ["key": .string("trial_only"), "drawnFor": .string("offer")])),
            ScreenNode(type: "Tab", id: "life", child: ScreenNode(type: "Package", properties: ["key": .string("lifetime")]))
        ])
        let tabsScreen = ResolvedScreen(
            id: "tabbed",
            presentation: .fullscreen,
            defaultPackage: "trial_only",
            body: ScreenBodySection(child: tabsNode)
        )
        let tabbedSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [tabsScreen]),
            checkoutClient: client,
            packageProvider: provider
        )
        XCTAssertNil(tabbedSession.selectedPackage)
        await tabbedSession.dispatchAction(.object(["type": .string("purchase")]))
        XCTAssertEqual(purchasedKeys, ["standard"])

        tabbedSession.selectTab(key: "tabbed:plans", tabId: "life")
        XCTAssertEqual(tabbedSession.selectedPackageKey, "lifetime")
    }

    @MainActor
    func testContainerDrawnForRespectsEnclosingPackageContext() throws {
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            packageProvider: {
                [
                    ScreenPackageSummary(
                        id: "eligible",
                        offeringKey: "main",
                        name: "Eligible",
                        priceString: "$49.99",
                        periodUnit: .year,
                        periodCount: 1,
                        introOfferUnit: .day,
                        introOfferCount: 7,
                        introOfferPriceString: "$0.00",
                        isTrial: true
                    ),
                    ScreenPackageSummary(
                        id: "ineligible",
                        offeringKey: "main",
                        name: "Ineligible",
                        priceString: "$49.99",
                        periodUnit: .year,
                        periodCount: 1
                    )
                ]
            }
        )
        let offerContainer = ScreenNode(type: "Container", properties: ["drawnFor": .string("offer")])
        let noOfferContainer = ScreenNode(type: "Container", properties: ["drawnFor": .string("noOffer")])

        XCTAssertTrue(ScreenContainerView.shouldRender(node: offerContainer, session: session, packageContext: ScreenPackageScope(offeringKey: "main", packageKey: "eligible")))
        XCTAssertFalse(ScreenContainerView.shouldRender(node: offerContainer, session: session, packageContext: ScreenPackageScope(offeringKey: "main", packageKey: "ineligible")))
        XCTAssertTrue(ScreenContainerView.shouldRender(node: noOfferContainer, session: session, packageContext: ScreenPackageScope(offeringKey: "main", packageKey: "ineligible")))
        XCTAssertFalse(ScreenContainerView.shouldRender(node: offerContainer, session: session, packageContext: ScreenPackageScope(offeringKey: "main", packageKey: "missing")))
        XCTAssertTrue(ScreenContainerView.shouldRender(node: offerContainer, session: session, packageContext: nil))
    }

    @MainActor
    func testPriceChangeAlertTargetFollowsNestedSheetPresentation() async throws {
        let flow = Self.makeFlow(screens: [
            ResolvedScreen(id: "root", presentation: .fullscreen),
            ResolvedScreen(id: "sheet", presentation: .bottomSheet)
        ])
        let session = try ScreenPresentationSession(flow: flow)
        XCTAssertFalse(session.hasNestedSheet)

        _ = await session.handleNavigationAction(["type": .string("openSheet"), "screen": .string("sheet")])
        XCTAssertTrue(session.hasNestedSheet)

        _ = await session.handleNavigationAction(["type": .string("dismissSheet")])
        XCTAssertFalse(session.hasNestedSheet)

        // Entry-level bottomSheet has no underlying screen, so root alert modifier remains active.
        let entrySheetFlow = Self.makeFlow(screens: [ResolvedScreen(id: "entrySheet", presentation: .bottomSheet)])
        let entrySheetSession = try ScreenPresentationSession(flow: entrySheetFlow)
        XCTAssertFalse(entrySheetSession.hasNestedSheet)
    }

    @MainActor
    func testMatchBranchSwitchReconcilesSelectedPackageAndPreventsSilentDifferentPlanPurchase() async throws {
        let monthly = Self.makePackage(
            id: "pkg-monthly",
            lookupKey: "monthly",
            price: Decimal(string: "9.99")!,
            displayPrice: "$9.99",
            currencyCode: "USD"
        )
        let annual = Self.makePackage(
            id: "pkg-annual",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let byKey = ["monthly": monthly, "annual": annual]
        var purchaseCalls = 0
        let client = ScreenCheckoutClient(
            resolvePackage: { _, key in byKey[key] },
            fetchFreshTerms: { pkg in ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: pkg)!) },
            executePurchase: { _, _ in
                purchaseCalls += 1
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        let provider: @MainActor () -> [ScreenPackageSummary] = {
            [
                ScreenPackageSummary(id: "monthly", name: "Monthly", priceString: "$9.99", periodUnit: .month, periodCount: 1),
                ScreenPackageSummary(id: "annual", name: "Annual", priceString: "$49.99", periodUnit: .year, periodCount: 1)
            ]
        }

        let screen = ResolvedScreen(
            id: "match-billing",
            presentation: .fullscreen,
            defaultPackage: "monthly",
            body: ScreenBodySection(child: ScreenNode(
                type: "Column",
                children: [
                    ScreenNode(type: "Switch", properties: ["name": .string("billing"), "stateVar": .string("annualBilling")]),
                    ScreenNode(
                        type: "Match",
                        properties: [
                            "cases": .array([
                                .object([
                                    "when": .string("state.annualBilling == true"),
                                    "child": .object(["type": .string("Package"), "key": .string("annual")])
                                ])
                            ]),
                            "default": .object(["type": .string("Package"), "key": .string("monthly")])
                        ]
                    )
                ]
            ))
        )
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "match-billing-flow",
            language: "en",
            direction: .ltr,
            entry: "match-billing",
            state: [StateVarDeclaration(name: "annualBilling", type: .boolean, defaultValue: .bool(false))],
            screens: [screen]
        )

        let session = try ScreenPresentationSession(
            flow: flow,
            checkoutClient: client,
            packageProvider: provider
        )
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "monthly",
            terms: AppActorScreenPackageTerms.from(package: monthly)
        )
        XCTAssertEqual(session.selectedPackageKey, "monthly")
        XCTAssertEqual(session.packageVariableValue("price", packageKey: nil), "$9.99")

        // 1) Toggling Switch immediately reconciles selectedPackage and dependent price before redraw.
        XCTAssertTrue(session.setSwitchValue(name: "billing", stateVar: "annualBilling", value: true))
        XCTAssertEqual(session.selectedPackageKey, "annual")
        XCTAssertEqual(session.packageVariableValue("price", packageKey: nil), "$49.99")

        // 2) Bare purchase before annual terms snapshot is recorded must require confirmation.
        await session.dispatchAction(.object(["type": .string("purchase")]))
        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.packageKey, "annual")
        XCTAssertNil(session.pendingPriceChangeConfirmation?.previousTerms)
        session.cancelPendingPriceChange()
        XCTAssertEqual(purchaseCalls, 0)

        // 3) Even when annual terms were previously recorded, if state drifts before checkout so
        //    pre-purchase reconcile changes monthly -> annual, bare purchase must not buy silently.
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "annual",
            terms: AppActorScreenPackageTerms.from(package: annual)
        )
        XCTAssertTrue(session.setSwitchValue(name: "billing", stateVar: "annualBilling", value: false))
        XCTAssertEqual(session.selectedPackageKey, "monthly")

        try session.stateStore.set("annualBilling", value: .bool(true))
        await session.dispatchAction(.object(["type": .string("purchase")]))
        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.packageKey, "annual")
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.previousTerms?.displayPrice, "$9.99")
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.liveTerms.displayPrice, "$49.99")
    }

    @MainActor
    func testColdStartOfferingsLoadPopulatesCardsReconcilesSelectionAndBumpsRevision() async throws {
        let annual = Self.makePackage(
            id: "pkg-annual",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let offerings = AppActorOfferings(
            current: AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [annual]),
            all: [
                "main": AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [annual])
            ]
        )

        var loaderCalls = 0
        var continuation: CheckedContinuation<AppActorOfferings, Error>?
        var resolvedOfferings: AppActorOfferings?
        var purchasedIds: [String] = []
        let client = ScreenCheckoutClient(
            resolvePackage: { offering, key in
                guard let resolvedOfferings else { return nil }
                return ScreenCheckoutClient.lookupPackage(in: resolvedOfferings, offeringKey: offering, packageKey: key)
            },
            fetchFreshTerms: { pkg in
                ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: pkg)!)
            },
            executePurchase: { payload, _ in
                purchasedIds.append(payload.package.id)
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )

        let screen = ResolvedScreen(
            id: "cold-paywall",
            presentation: .fullscreen,
            defaultPackage: "missing_default",
            body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                ScreenNode(type: "Package", properties: ["key": .string("annual")]),
                ScreenNode(type: "Button", properties: ["onTap": .object(["type": .string("purchase")])])
            ]))
        )
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [screen]),
            checkoutClient: client,
            offeringsProvider: { resolvedOfferings },
            offeringsLoader: {
                loaderCalls += 1
                let loaded = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AppActorOfferings, Error>) in
                    continuation = cont
                }
                resolvedOfferings = loaded
                return loaded
            }
        )

        // While cold-start load is pending: selection is preserved (not wiped), cards unavailable, revision 0.
        XCTAssertTrue(session.isOfferingsLoading)
        XCTAssertEqual(session.selectedPackageKey, "missing_default")
        XCTAssertEqual(session.stateRevision, 0)
        XCTAssertNil(session.resolvePackageSummary(offering: nil, key: "annual"))

        // Concurrent purchase + explicit load coalesce onto the single in-flight offerings load.
        let earlyPurchase = Task { @MainActor in
            await session.dispatchAction(.object(["type": .string("purchase")]))
        }
        let coalescedLoad = Task { @MainActor in
            await session.loadOfferingsIfNeeded()
        }
        for _ in 0..<20 where continuation == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(loaderCalls, 1)
        continuation?.resume(returning: offerings)
        _ = await coalescedLoad.value
        await earlyPurchase.value

        // Loaded offerings populate cards, reconcile fallback selection, bump stateRevision, and keep unrendered terms gated.
        XCTAssertFalse(session.isOfferingsLoading)
        XCTAssertEqual(session.stateRevision, 1)
        XCTAssertNotNil(session.resolvePackageSummary(offering: nil, key: "annual"))
        XCTAssertEqual(session.selectedPackageKey, "annual")
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.packageKey, "annual")
        XCTAssertEqual(purchasedIds, [])
        session.cancelPendingPriceChange()

        // Preview/catalog mock providers never invoke live offeringsLoader.
        var previewLoaderCalls = 0
        let previewSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [screen]),
            offeringsLoader: {
                previewLoaderCalls += 1
                return offerings
            },
            packageProvider: { [] }
        )
        _ = await previewSession.loadOfferingsIfNeeded()
        XCTAssertEqual(previewLoaderCalls, 0)
        XCTAssertFalse(previewSession.isOfferingsLoading)
    }

    @MainActor
    func testExternalURLIgnoresStaleResultsAfterNavigationOrDismissal() async throws {
        let registry = ScreenActionRegistry(actionTimeout: .milliseconds(40))
        registry.registerExternalURLHandler { _, _ in
            try? await Task.sleep(for: .milliseconds(100))
            return true
        }
        let flow = Self.makeFlow(screens: [
            ResolvedScreen(id: "s1", presentation: .fullscreen),
            ResolvedScreen(id: "s2", presentation: .fullscreen)
        ])
        let session = try ScreenPresentationSession(flow: flow, actionRegistry: registry)
        XCTAssertEqual(session.screenGeneration, 0)

        // Navigate s1 -> s2 -> s1 while external URL / OAuth handler is in flight; stale result must be suppressed.
        async let navUrlResult = session.performExternalURL(urlString: "https://example.com/oauth", isDeepLink: false, sourceNodeId: "btn-url-nav")
        try await Task.sleep(for: .milliseconds(25))
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("s2")])
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("s1")])
        let settledNavURL = await navUrlResult
        XCTAssertEqual(session.screenGeneration, 2)
        XCTAssertFalse(settledNavURL)
        XCTAssertEqual(session.suppressedStaleActionCount, 1)

        // Dismiss while external URL / OAuth handler is in flight; stale result must be suppressed.
        async let urlResult = session.performExternalURL(urlString: "https://example.com/oauth", isDeepLink: false, sourceNodeId: "btn-url")
        try await Task.sleep(for: .milliseconds(25))
        await session.dismiss()
        let settledURL = await urlResult
        XCTAssertFalse(settledURL)
        XCTAssertEqual(session.suppressedStaleActionCount, 2)
    }

    @MainActor
    func testTabAndPackageSelectionIgnoredWhilePurchaseIsInFlight() async throws {
        let annual = Self.makePackage(
            id: "pkg-annual",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let lifetime = Self.makePackage(
            id: "pkg-lifetime",
            lookupKey: "lifetime",
            price: Decimal(string: "99.99")!,
            displayPrice: "$99.99",
            currencyCode: "USD"
        )
        let byKey = ["annual": annual, "lifetime": lifetime]
        var continuation: CheckedContinuation<ScreenFreshCheckoutPayload, Error>?
        var purchasedKeys: [String] = []

        let client = ScreenCheckoutClient(
            resolvePackage: { _, key in byKey[key] },
            fetchFreshTerms: { pkg in
                try await withCheckedThrowingContinuation { cont in
                    continuation = cont
                }
            },
            executePurchase: { payload, _ in
                if let key = payload.package.lookupKey {
                    purchasedKeys.append(key)
                }
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        let provider: @MainActor () -> [ScreenPackageSummary] = {
            [
                ScreenPackageSummary(id: "annual", name: "Annual", priceString: "$49.99", periodUnit: .year, periodCount: 1),
                ScreenPackageSummary(id: "lifetime", name: "Lifetime", priceString: "$99.99", periodUnit: .month, periodCount: 1)
            ]
        }

        let pkgTabs = [
            ScreenNode(type: "Tab", id: "sub", child: ScreenNode(type: "Package", properties: ["key": .string("annual")]), properties: ["packages": .array([.string("annual")])]),
            ScreenNode(type: "Tab", id: "life", child: ScreenNode(type: "Package", properties: ["key": .string("lifetime")]), properties: ["packages": .array([.string("lifetime")])])
        ]
        let infoTabs = [
            ScreenNode(type: "Tab", id: "features"),
            ScreenNode(type: "Tab", id: "faq")
        ]
        let screen = ResolvedScreen(
            id: "tabbed",
            presentation: .fullscreen,
            defaultPackage: "annual",
            body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                ScreenNode(type: "Tabs", id: "plans", children: pkgTabs),
                ScreenNode(type: "Tabs", id: "info", children: infoTabs)
            ]))
        )
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [screen]),
            checkoutClient: client,
            packageProvider: provider,
            dismissOnPurchase: false
        )
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "annual",
            terms: AppActorScreenPackageTerms.from(package: annual)
        )
        XCTAssertEqual(session.selectedPackageKey, "annual")
        XCTAssertEqual(session.activeTabId(key: "tabbed:plans", tabs: pkgTabs, defaultIndex: 0, holdsPackages: true), "sub")
        XCTAssertEqual(session.activeTabId(key: "tabbed:info", tabs: infoTabs, defaultIndex: 0, holdsPackages: false), "features")

        let purchaseTask = Task { @MainActor in
            await session.dispatchAction(.object(["type": .string("purchase")]))
        }
        for _ in 0..<20 where continuation == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(continuation)
        XCTAssertTrue(session.isStoreActionInFlight)

        session.selectTab(key: "tabbed:plans", tabId: "life", defaultPackage: "lifetime")
        session.selectTab(key: "tabbed:info", tabId: "faq")
        session.selectPackage(offeringKey: nil, packageKey: "lifetime")
        XCTAssertEqual(session.selectedPackageKey, "annual")
        XCTAssertEqual(session.activeTabId(key: "tabbed:plans", tabs: pkgTabs, defaultIndex: 0, holdsPackages: true), "sub")
        XCTAssertEqual(session.activeTabId(key: "tabbed:info", tabs: infoTabs, defaultIndex: 0, holdsPackages: false), "features")

        continuation?.resume(returning: ScreenFreshCheckoutPayload(
            package: annual,
            terms: AppActorScreenPackageTerms.from(package: annual)!
        ))
        await purchaseTask.value

        XCTAssertFalse(session.isStoreActionInFlight)
        XCTAssertEqual(purchasedKeys, ["annual"])

        session.selectTab(key: "tabbed:info", tabId: "faq")
        session.selectTab(key: "tabbed:plans", tabId: "life", defaultPackage: "lifetime")
        XCTAssertEqual(session.activeTabId(key: "tabbed:info", tabs: infoTabs, defaultIndex: 0, holdsPackages: false), "faq")
        XCTAssertEqual(session.activeTabId(key: "tabbed:plans", tabs: pkgTabs, defaultIndex: 0, holdsPackages: true), "life")
        XCTAssertEqual(session.selectedPackageKey, "lifetime")
        session.selectPackage(offeringKey: nil, packageKey: "annual")
        XCTAssertEqual(session.selectedPackageKey, "annual")
    }

    // MARK: - Intro Eligibility Live Refresh

    @MainActor
    func testPendingIntroEligibilityRefreshesSessionAndClearsStaleTermsWithoutBlocking() async throws {
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let ready = expectation(description: "intro check started")
        let introCheck = AppActorIntroOfferCheck(priority: .utility) {
            await withCheckedContinuation { cont in
                gate.withLock { $0 = cont }
                ready.fulfill()
            }
        }
        let offer = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        var package = Self.makePackage(
            id: "pkg-1",
            lookupKey: "annual",
            price: 49.99,
            displayPrice: "$49.99",
            currencyCode: "USD",
            introOffer: offer,
            isEligibleForIntroOffer: false
        )
        package.introOfferCheck = introCheck
        let offering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [package]
        )
        let offerings = AppActorOfferings(current: offering, all: ["default": offering])
        let flow = Self.makeFlow(screens: [
            ResolvedScreen(id: "paywall", presentation: .fullscreen, defaultPackage: "annual")
        ])

        let session = try ScreenPresentationSession(
            flow: flow,
            offeringsProvider: { offerings }
        )

        // Opens immediately without waiting for eligibility; initial render sees no intro offer.
        let initialSummary = try XCTUnwrap(session.resolvePackageSummary(offering: nil, key: "annual"))
        XCTAssertFalse(initialSummary.hasIntroOffer)
        session.recordDisplayedPackageTerms(offeringKey: nil, packageKey: "annual", terms: initialSummary.terms)
        XCTAssertEqual(session.displayedPackageTermsSnapshot(offeringKey: nil, packageKey: "annual")?.isEligibleForIntroOffer, false)
        let revisionBefore = session.stateRevision

        await fulfillment(of: [ready], timeout: 2.0)
        gate.withLock { cont in
            cont?.resume(returning: true)
            cont = nil
        }
        await session.introEligibilityRefreshTask?.value

        XCTAssertGreaterThan(session.stateRevision, revisionBefore)
        XCTAssertNil(session.displayedPackageTermsSnapshot(offeringKey: nil, packageKey: "annual"))
        let refreshedSummary = try XCTUnwrap(session.resolvePackageSummary(offering: nil, key: "annual"))
        XCTAssertTrue(refreshedSummary.hasIntroOffer)
        XCTAssertEqual(refreshedSummary.terms?.isEligibleForIntroOffer, true)
    }

    @MainActor
    func testPendingIntroEligibilityPreservesDisplayedTermsWhileCheckoutInFlight() async throws {
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let ready = expectation(description: "intro check started")
        let introCheck = AppActorIntroOfferCheck(priority: .utility) {
            await withCheckedContinuation { cont in
                gate.withLock { $0 = cont }
                ready.fulfill()
            }
        }
        let offer = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        var package = Self.makePackage(
            id: "pkg-2",
            lookupKey: "annual",
            price: 49.99,
            displayPrice: "$49.99",
            currencyCode: "USD",
            introOffer: offer,
            isEligibleForIntroOffer: false
        )
        package.introOfferCheck = introCheck
        let offering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [package]
        )
        let offerings = AppActorOfferings(current: offering, all: ["default": offering])
        let flow = Self.makeFlow(screens: [
            ResolvedScreen(id: "paywall", presentation: .fullscreen, defaultPackage: "annual")
        ])

        let session = try ScreenPresentationSession(
            flow: flow,
            offeringsProvider: { offerings }
        )
        let initialSummary = try XCTUnwrap(session.resolvePackageSummary(offering: nil, key: "annual"))
        session.recordDisplayedPackageTerms(offeringKey: nil, packageKey: "annual", terms: initialSummary.terms)
        session.isStoreActionInFlight = true

        await fulfillment(of: [ready], timeout: 2.0)
        gate.withLock { cont in
            cont?.resume(returning: true)
            cont = nil
        }
        await session.introEligibilityRefreshTask?.value

        XCTAssertEqual(
            session.displayedPackageTermsSnapshot(offeringKey: nil, packageKey: "annual")?.isEligibleForIntroOffer,
            false
        )
    }

    // MARK: - Helpers

    private static func makeFlow(screens: [ResolvedScreen]? = nil) -> ResolvedFlow {
        ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "b5-flow",
            language: "en",
            direction: .ltr,
            entry: screens?.first?.id ?? "home",
            screens: screens ?? [ResolvedScreen(id: "home", presentation: .fullscreen)]
        )
    }

    private static func makePackage(
        id: String,
        lookupKey: String?,
        price: Decimal,
        displayPrice: String,
        currencyCode: String,
        introOffer: AppActorSubscriptionOffer? = nil,
        isEligibleForIntroOffer: Bool = false
    ) -> AppActorPackage {
        AppActorPackage(
            id: id,
            lookupKey: lookupKey,
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "prod_\(lookupKey ?? id)",
            storeProductId: "prod_\(lookupKey ?? id)",
            localizedPriceString: displayPrice,
            offeringId: "off-1",
            displayName: "Annual Pro",
            metadata: nil,
            position: 0,
            price: price,
            currencyCode: currencyCode,
            productType: "subscription",
            productName: "Annual Pro",
            productDescription: nil,
            subscriptionPeriod: AppActorSubscriptionPeriod(value: 1, unit: .year),
            introductoryOffer: introOffer,
            isEligibleForIntroOffer: isEligibleForIntroOffer
        )
    }

    private static func emptyCustomerInfo(activeEntitlements: [String] = []) -> AppActorCustomerInfo {
        let entitlements = Dictionary(uniqueKeysWithValues: activeEntitlements.map { key in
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
            entitlements: entitlements,
            snapshotDate: Date(timeIntervalSince1970: 1_700_000_000),
            appUserId: "user-1",
            requestDate: Date(timeIntervalSince1970: 1_700_000_000),
            verification: .notRequested
        )
    }

    private actor ExposureCounter {
        private var events: [ScreenShownExposure] = []
        func record(_ event: ScreenShownExposure) { events.append(event) }
        func count() -> Int { events.count }
    }

    private struct Harness {
        let coordinator: PresentationCoordinator
        let exposureCounter: ExposureCounter
    }

    private func makePreparedHarness(
        environment: AppActorScreens.ScreenEnvironment,
        telemetryQueue: ScreenTelemetryQueue? = nil,
        clock: (@Sendable () -> TimeInterval)? = nil
    ) throws -> Harness {
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let keyring: [String: Curve25519.Signing.PublicKey] = [keyId: privateKey.publicKey]
        let baseURL = URL(string: "https://api.appactor.test")!
        let apiKey = "pk_b5_test"
        let now: TimeInterval = 1_760_000_000
        let cdnNamespace = String(repeating: "a", count: 32)
        let packBaseUrl = "https://cdn.appactor.test"

        let flow = Self.makeFlow(screens: [ResolvedScreen(id: "paywall", presentation: .fullscreen)])
        let flowJSON = try JSONEncoder().encode(flow)
        let gz = Self.gzip(flowJSON)
        let gzSha = ScreenHex.sha256Hex(gz)
        let jsonSha = ScreenHex.sha256Hex(flowJSON)
        let r2Key = "packs/v1/\(cdnNamespace)/\(gzSha).json.gz"
        let artifact = ScreenBuildArtifact(
            language: "en-US",
            r2Key: r2Key,
            jsonSha256: jsonSha,
            gzipSha256: gzSha,
            jsonBytes: flowJSON.count,
            gzipBytes: gz.count,
            verifiedAt: "2026-12-27T12:00:00.000Z"
        )
        let screenRowId = "00000000-0000-7000-8000-000000000010"
        let buildId = "00000000-0000-7000-8000-000000000020"
        let revisionId = "00000000-0000-7000-8000-000000000030"
        let entry = ScreenCatalogEntry(
            screenRowId: screenRowId,
            buildId: buildId,
            revisionId: revisionId,
            revisionNumber: 1,
            schemaVersion: "1",
            compilerVersion: "1.3.1",
            compilerDigest: String(repeating: "c", count: 64),
            minSdkVersion: "0.0.1",
            capabilities: [],
            sourceLanguage: "en-US",
            languages: ["en-US"],
            cdnNamespace: cdnNamespace,
            artifacts: ["en-US": artifact],
            assetIds: [],
            screenRefs: [],
            publishContentHash: String(repeating: "d", count: 64)
        )
        let variant = PublicScreenManifestVariant(
            id: "var-1",
            name: "A",
            screenId: "paywall",
            screenRowId: screenRowId,
            revisionId: revisionId,
            buildId: buildId,
            weightBp: 10_000,
            position: 0
        )
        let campaign = PublicScreenManifestCampaign(
            id: "cmp-1",
            name: "Main",
            priority: 100,
            targetScreenId: screenRowId,
            targetExperimentId: nil,
            salt: "salt-1",
            splitVersion: 3,
            variants: [variant],
            startsAt: nil,
            endsAt: nil,
            targetingRules: ScreenTargetingRules(),
            frequencyCap: nil
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: environment,
            generation: 1,
            packBaseUrl: packBaseUrl,
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "plc-1", key: "paywall", campaigns: [campaign])]
        )
        let manifestInner = try JSONEncoder().encode(manifest)
        let manifestBody = Data("{\"data\":\(String(data: manifestInner, encoding: .utf8)!),\"requestId\":\"req-b5\"}".utf8)
        let manifestPath = "/v1/public/catalog/\(ScreenHex.sha256Hex(Data(apiKey.utf8)))/screens/\(environment.rawValue)/manifest"
        let packURL = "\(packBaseUrl)/\(r2Key)"

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [B5MockURLProtocol.self]
        let urlSession = URLSession(configuration: config)

        B5MockURLProtocol.handler = { request in
            if request.url?.path == manifestPath {
                let bodySha = ScreenHex.sha256Hex(manifestBody)
                let etag = "W/\"\(bodySha)\""
                let signedAt = Int64(now)
                let expiresAt = signedAt + 3600
                let payload = [
                    "catalog-v1",
                    ScreenHex.sha256Hex(Data(apiKey.utf8)),
                    manifestPath,
                    etag,
                    String(signedAt),
                    String(expiresAt),
                    bodySha
                ].joined(separator: "\n")
                let sig = try privateKey.signature(for: Data(payload.utf8)).base64EncodedString()
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "ETag": etag,
                        "X-AppActor-Body-SHA256": bodySha,
                        "X-AppActor-Signature-Mode": "catalog-v1",
                        "X-AppActor-Key-Id": keyId,
                        "X-AppActor-Signature-Timestamp": String(signedAt),
                        "X-AppActor-Signature-Expires": String(expiresAt),
                        "X-AppActor-Signature": sig
                    ]
                )!
                return (resp, manifestBody)
            }
            if request.url?.absoluteString == packURL {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, gz)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let snapshot = AppActorScreensConfigurationSnapshot(
            baseURL: baseURL,
            apiKey: apiKey,
            headerMode: .bearer,
            appUserId: "user-1",
            installId: "install-1",
            sessionGeneration: 1,
            identityGeneration: 1,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [:]
        )
        let repo = ScreenRepository(
            configurationProvider: { snapshot },
            session: urlSession,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: keyring,
            nowProvider: { now }
        )
        let counter = ExposureCounter()
        let coordinator = PresentationCoordinator(
            repository: repo,
            configurationProvider: { snapshot },
            storageBaseDirectory: tempDir,
            environment: environment,
            nowProvider: clock ?? { now },
            monotonicNowProvider: { 100 },
            telemetryQueue: telemetryQueue,
            onScreenShown: { exposure in
                Task { await counter.record(exposure) }
            }
        )
        return Harness(coordinator: coordinator, exposureCounter: counter)
    }

    private static func gzip(_ input: Data) -> Data {
        var stream = z_stream()
        let status = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        precondition(status == Z_OK)
        defer { deflateEnd(&stream) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        input.withUnsafeBytes { rawIn in
            if let base = rawIn.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
                stream.avail_in = uInt(rawIn.count)
            }
            var ret: Int32 = Z_OK
            repeat {
                ret = buffer.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = buffer.count - Int(stream.avail_out)
                if produced > 0 { output.append(contentsOf: buffer.prefix(produced)) }
            } while ret == Z_OK
            precondition(ret == Z_STREAM_END)
        }
        return output
    }

    // MARK: - Checkout & Eligibility Hardening Tests

    @MainActor
    func testClearedIntroEligibilityReloadsAndTransientLoadFailureRetries() async throws {
        let trial = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        let eligibleAnnual = Self.makePackage(
            id: "pkg_a",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD",
            introOffer: trial,
            isEligibleForIntroOffer: true
        )
        let clearedOffering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [eligibleAnnual.clearingIntroOfferEligibility()]
        )
        let clearedOfferings = AppActorOfferings(current: clearedOffering, all: ["default": clearedOffering])
        let freshOffering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [eligibleAnnual]
        )
        let freshOfferings = AppActorOfferings(current: freshOffering, all: ["default": freshOffering])
        XCTAssertTrue(clearedOfferings.needsIntroOfferEligibilityRefresh)
        XCTAssertFalse(freshOfferings.needsIntroOfferEligibilityRefresh)

        let flow = Self.makeFlow(screens: [ResolvedScreen(id: "home", presentation: .fullscreen, defaultPackage: "annual")])
        var loadAttempts = 0
        let session = try ScreenPresentationSession(
            flow: flow,
            offeringsProvider: { clearedOfferings },
            offeringsLoader: {
                loadAttempts += 1
                if loadAttempts == 1 {
                    throw URLError(.timedOut)
                }
                return freshOfferings
            }
        )
        XCTAssertFalse(session.isOfferingsLoading, "Cached prices stay visible while refreshing cleared eligibility")

        // Wait for initial auto-load (fails transiently) and verify retry succeeds.
        for _ in 0..<40 where loadAttempts == 0 || session.offeringsLoadTask != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThanOrEqual(loadAttempts, 1)
        let retried = await session.loadOfferingsIfNeeded()
        XCTAssertNotNil(retried)
        XCTAssertEqual(session.resolvePackageSummary(offering: nil, key: "annual")?.hasIntroOffer, true)
    }

    @MainActor
    func testPurchaseGuardsDriftAndSkuMismatchAndSinglePlanTerms() async throws {
        let annual = Self.makePackage(
            id: "pkg_a",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        let baseTerms = try XCTUnwrap(AppActorScreenPackageTerms.from(package: annual))
        let differentSkuTerms = AppActorScreenPackageTerms(
            storeProductId: "prod_annual_other_sku",
            price: baseTerms.price,
            displayPrice: baseTerms.displayPrice,
            currencyCode: baseTerms.currencyCode,
            subscriptionPeriod: baseTerms.subscriptionPeriod
        )
        XCTAssertFalse(ScreenCheckoutClient.termsMatch(displayed: baseTerms, live: differentSkuTerms))

        let offering = AppActorOffering(id: "off-1", displayName: "Default", isCurrent: true, lookupKey: "default", metadata: nil, packages: [annual])
        let offerings = AppActorOfferings(current: offering, all: ["default": offering])

        var purchaseCalls = 0
        var fetchContinuation: CheckedContinuation<ScreenFreshCheckoutPayload, Error>?
        let client = ScreenCheckoutClient(
            resolvePackage: { _, key in key == "annual" ? annual : nil },
            fetchFreshTerms: { _ in
                try await withCheckedThrowingContinuation { cont in
                    fetchContinuation = cont
                }
            },
            executePurchase: { _, _ in
                purchaseCalls += 1
                return .cancelled
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )

        let screen = ResolvedScreen(id: "home", presentation: .fullscreen, defaultPackage: "annual")
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [screen, ResolvedScreen(id: "next", presentation: .fullscreen)]),
            checkoutClient: client,
            offeringsProvider: { offerings },
            dismissOnPurchase: false
        )

        // Single-plan terms recording triggers on price vars, not name.
        XCTAssertNotNil(session.packageVariableValue("name", packageKey: "annual"))
        XCTAssertNil(session.displayedPackageTermsSnapshot(offeringKey: nil, packageKey: "annual"))
        XCTAssertNotNil(session.packageVariableValue("price", packageKey: "annual"))
        XCTAssertEqual(session.displayedPackageTermsSnapshot(offeringKey: nil, packageKey: "annual"), baseTerms)

        // Drift after fetchFreshTerms aborts cleanly and releases lock.
        let purchaseTask = Task { @MainActor in
            await session.performPurchase(actionDict: ["type": JSONValue.string("purchase")])
        }
        for _ in 0..<40 where fetchContinuation == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        session.advanceScreenGeneration()
        fetchContinuation?.resume(returning: ScreenFreshCheckoutPayload(package: annual, terms: baseTerms))
        _ = await purchaseTask.value
        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertFalse(session.isStoreActionInFlight)
        XCTAssertGreaterThanOrEqual(session.suppressedStaleActionCount, 1)

        // Drift before confirmPendingPriceChange() aborts cleanly and releases lock.
        let driftClient = ScreenCheckoutClient(
            resolvePackage: { _, key in key == "annual" ? annual : nil },
            fetchFreshTerms: { pkg in ScreenFreshCheckoutPayload(package: pkg, terms: differentSkuTerms) },
            executePurchase: { _, _ in
                purchaseCalls += 1
                return .cancelled
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        session.checkoutClient = driftClient
        await session.performPurchase(actionDict: ["type": JSONValue.string("purchase")])
        XCTAssertNotNil(session.pendingPriceChangeConfirmation)
        session.advanceScreenGeneration()
        await session.confirmPendingPriceChange()
        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertFalse(session.isStoreActionInFlight)
    }

    @MainActor
    func testRemoteConfigContextMultiCyclePayAsYouGoAndLiveTabs() throws {
        // 1) remoteConfig wired into ConditionContext
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            remoteConfigProvider: { ["show_trial_badge": .bool(true)] }
        )
        XCTAssertEqual(session.conditionContext().remoteConfig?["show_trial_badge"], .bool(true))

        // 2) Multi-cycle .payAsYouGo vs free trial and .payUpFront
        let payAsYouGo = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .payAsYouGo,
            price: Decimal(string: "1.99")!,
            localizedPriceString: "$1.99",
            period: AppActorSubscriptionPeriod(value: 1, unit: .month),
            periodCount: 3
        )
        let paygPkg = Self.makePackage(id: "p1", lookupKey: "monthly", price: 9.99, displayPrice: "$9.99", currencyCode: "USD", introOffer: payAsYouGo, isEligibleForIntroOffer: true)
        let paygSummary = try XCTUnwrap(ScreenPackageSummary.from(package: paygPkg))
        let paygVars = paygSummary.resolvedVariables(storeWords: nil, language: "en")
        XCTAssertEqual(paygVars["offerPrice"], "$1.99 / month")
        XCTAssertEqual(paygVars["offerPeriod"], "3 months")

        let turkishWords = StoreWords(
            free: "ücretsiz",
            pricePerPeriod: "{price} / {period}",
            day: StoreWordUnit(forms: ["bare": "gün", "one": "{count} gün", "other": "{count} gün"]),
            week: StoreWordUnit(forms: ["bare": "hafta", "one": "{count} hafta", "other": "{count} hafta"]),
            month: StoreWordUnit(forms: ["bare": "ay", "one": "{count} ay", "other": "{count} ay"]),
            year: StoreWordUnit(forms: ["bare": "yıl", "one": "{count} yıl", "other": "{count} yıl"])
        )
        let trVars = paygSummary.resolvedVariables(storeWords: turkishWords, language: "tr")
        XCTAssertEqual(trVars["offerPrice"], "$1.99 / ay")
        XCTAssertEqual(trVars["offerPeriod"], "3 ay")

        let upFront = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .payUpFront,
            price: Decimal(string: "5.99")!,
            localizedPriceString: "$5.99",
            period: AppActorSubscriptionPeriod(value: 3, unit: .month),
            periodCount: 1
        )
        let upFrontVars = try XCTUnwrap(ScreenPackageSummary.from(package: Self.makePackage(id: "p2", lookupKey: "q", price: 9.99, displayPrice: "$9.99", currencyCode: "USD", introOffer: upFront, isEligibleForIntroOffer: true)))
            .resolvedVariables(storeWords: nil, language: "en")
        XCTAssertEqual(upFrontVars["offerPrice"], "$5.99")

        let summaryText = ScreenLocalizedStrings.formatIntroSummary(
            paymentMode: "payAsYouGo",
            localizedPrice: "$1.99",
            periodCount: 3,
            periodValue: 1,
            periodUnit: "month",
            language: "en"
        )
        XCTAssertTrue(summaryText.contains("$1.99 / 1 month"))
        XCTAssertTrue(summaryText.contains("3× 1 month"))

        // 3) Live Tabs availability uses offeringsProvider via hasAvailablePackageData
        let availableOffer = AppActorOffering(id: "off-1", displayName: "Default", isCurrent: true, lookupKey: "default", metadata: nil, packages: [paygPkg])
        let tabSession = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            offeringsProvider: { AppActorOfferings(current: availableOffer, all: ["default": availableOffer]) }
        )
        let tabMissing = ScreenNode(type: "Tab", id: "missing", properties: ["packages": .array([.string("unavailable_pkg")])])
        let tabAvailable = ScreenNode(type: "Tab", id: "avail", properties: ["packages": .array([.string("monthly")])])
        XCTAssertEqual(
            tabSession.activeTabId(key: "tabs", tabs: [tabMissing, tabAvailable], defaultIndex: 0, holdsPackages: true),
            "avail"
        )
        XCTAssertEqual(
            tabSession.preferredPackageKey(defaultPackage: "missing", tabPackages: ["missing", "monthly"]),
            "monthly"
        )
    }

    @MainActor
    func testPurchaseDetectsSelectionDriftAcrossOfferingsRefresh() async throws {
        let trial = AppActorSubscriptionOffer(
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        let pkgA = Self.makePackage(
            id: "pkg_a",
            lookupKey: "pkg_a",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD",
            introOffer: trial,
            isEligibleForIntroOffer: true
        )
        let pkgB = Self.makePackage(
            id: "pkg_b",
            lookupKey: "pkg_b",
            price: Decimal(string: "99.99")!,
            displayPrice: "$99.99",
            currencyCode: "USD"
        )
        let clearedOffering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [pkgA.clearingIntroOfferEligibility(), pkgB]
        )
        let clearedOfferings = AppActorOfferings(current: clearedOffering, all: ["default": clearedOffering])
        let refreshedOffering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [pkgB]
        )
        let refreshedOfferings = AppActorOfferings(current: refreshedOffering, all: ["default": refreshedOffering])

        let screen = ResolvedScreen(
            id: "home",
            presentation: .fullscreen,
            defaultPackage: "pkg_a",
            body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                ScreenNode(type: "Package", properties: ["key": .string("pkg_a")]),
                ScreenNode(type: "Package", properties: ["key": .string("pkg_b")])
            ]))
        )
        var loadAttempts = 0
        var purchaseCalls = 0
        var liveOfferings = clearedOfferings
        let client = ScreenCheckoutClient(
            resolvePackage: { offering, key in
                ScreenCheckoutClient.lookupPackage(in: liveOfferings, offeringKey: offering, packageKey: key)
            },
            fetchFreshTerms: { pkg in
                ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: pkg)!)
            },
            executePurchase: { _, _ in
                purchaseCalls += 1
                return .success(customerInfo: Self.emptyCustomerInfo(), purchaseInfo: nil)
            },
            restorePurchases: { Self.emptyCustomerInfo() }
        )
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: [screen]),
            checkoutClient: client,
            offeringsProvider: { liveOfferings },
            offeringsLoader: {
                loadAttempts += 1
                if loadAttempts == 1 {
                    throw URLError(.timedOut)
                }
                liveOfferings = refreshedOfferings
                return refreshedOfferings
            },
            dismissOnPurchase: false
        )
        for _ in 0..<40 where loadAttempts == 0 || session.offeringsLoadTask != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "pkg_a",
            terms: AppActorScreenPackageTerms.from(package: pkgA)
        )
        session.recordDisplayedPackageTerms(
            offeringKey: nil,
            packageKey: "pkg_b",
            terms: AppActorScreenPackageTerms.from(package: pkgB)
        )
        XCTAssertEqual(session.selectedPackageKey, "pkg_a")

        await session.performPurchase(actionDict: ["type": .string("purchase")])

        XCTAssertEqual(purchaseCalls, 0)
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.packageKey, "pkg_b")
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.previousTerms?.displayPrice, "$49.99")
        XCTAssertEqual(session.pendingPriceChangeConfirmation?.liveTerms.displayPrice, "$99.99")
    }

    @MainActor
    func testExplicitOfferingTabAvailabilityAndPreferredScope() throws {
        let mainMonthly = Self.makePackage(
            id: "pkg-main-monthly",
            lookupKey: "monthly",
            price: Decimal(string: "9.99")!,
            displayPrice: "$9.99",
            currencyCode: "USD"
        )
        let promoAnnual = Self.makePackage(
            id: "pkg-promo-annual",
            lookupKey: "annual",
            price: Decimal(string: "29.99")!,
            displayPrice: "$29.99",
            currencyCode: "USD"
        )
        let mainAnnual = Self.makePackage(
            id: "pkg-main-annual",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )

        let promoOnlyOfferings = AppActorOfferings(
            current: AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainMonthly]),
            all: [
                "main": AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainMonthly]),
                "promo": AppActorOffering(id: "off-promo", displayName: "Promo", isCurrent: false, lookupKey: "promo", metadata: nil, packages: [promoAnnual])
            ]
        )
        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            offeringsProvider: { promoOnlyOfferings }
        )
        let promoTab = ScreenNode(
            type: "Tab",
            id: "promo",
            child: ScreenNode(type: "Package", properties: ["offering": .string("promo"), "key": .string("annual")]),
            properties: ["packages": .array([.string("annual")]), "defaultPackage": .string("annual")]
        )
        let unavailablePromoTab = ScreenNode(
            type: "Tab",
            id: "missing_promo",
            child: ScreenNode(type: "Package", properties: ["offering": .string("missing"), "key": .string("monthly")]),
            properties: ["packages": .array([.string("monthly")]), "defaultPackage": .string("monthly")]
        )

        XCTAssertEqual(
            ScreenTabsHelpers.packageScopes(in: promoTab),
            [ScreenPackageScope(offeringKey: "promo", packageKey: "annual")]
        )
        // Explicit `missing` offering must not fall back to current offering's `monthly`; `promo` offering's `annual` must be available.
        XCTAssertEqual(
            session.activeTabId(key: "tabs", tabs: [unavailablePromoTab, promoTab], defaultIndex: 0, holdsPackages: true),
            "promo"
        )
        XCTAssertNil(
            session.preferredPackageScope(
                defaultPackage: "monthly",
                tabPackages: ScreenTabsHelpers.packageScopes(in: unavailablePromoTab)
            )
        )

        // When both `main` and `promo` offer `annual`, selecting a promo tab resolves the `promo` scope, not `main`.
        let bothOfferings = AppActorOfferings(
            current: AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainAnnual]),
            all: [
                "main": AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainAnnual]),
                "promo": AppActorOffering(id: "off-promo", displayName: "Promo", isCurrent: false, lookupKey: "promo", metadata: nil, packages: [promoAnnual])
            ]
        )
        let bothSession = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            offeringsProvider: { bothOfferings }
        )
        XCTAssertEqual(
            bothSession.preferredPackageScope(
                defaultPackage: "annual",
                tabPackages: ScreenTabsHelpers.packageScopes(in: promoTab)
            ),
            ScreenPackageScope(offeringKey: "promo", packageKey: "annual")
        )
        bothSession.selectPackage(offeringKey: "promo", packageKey: "annual")
        let mainTab = ScreenNode(
            type: "Tab",
            id: "main",
            child: ScreenNode(type: "Package", properties: ["offering": .string("main"), "key": .string("annual")]),
            properties: ["packages": .array([.string("annual")])]
        )
        XCTAssertEqual(
            bothSession.activeTabId(key: "tabs", tabs: [mainTab, promoTab], defaultIndex: 0, holdsPackages: true),
            "promo"
        )
    }

    @MainActor
    func testUserContextScopeEvaluatesAttributesCountryPlatformAndVersion() throws {
        let snapshot = AppActorScreensConfigurationSnapshot(
            baseURL: URL(string: "https://api.appactor.test")!,
            apiKey: "pk_test_user_ctx",
            headerMode: .bearer,
            appUserId: "u_1",
            installId: "inst_1",
            sessionGeneration: 1,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [
                "$email": .string("secret@example.com"),
                "$storefrontCountry": .string("de"),
                "$appVersion": .string("2.1.0"),
                "tier": .string("silver"),
                "score": .number(42)
            ]
        )
        let built = ScreenPresentationSession.buildUserContext(
            snapshot: snapshot,
            placementAttributes: ["tier": .string("gold"), "country": .string("TR")],
            country: "us",
            appVersion: nil,
            platform: "ios"
        )
        XCTAssertNil(built?["$email"])
        XCTAssertEqual(built?["country"], .string("TR"))
        XCTAssertEqual(built?["platform"], .string("ios"))
        XCTAssertEqual(built?["appVersion"], .string("2.1.0"))
        XCTAssertEqual(built?["tier"], .string("gold"))
        XCTAssertEqual(built?["score"], .double(42))

        let fallbackCountry = ScreenPresentationSession.buildUserContext(
            snapshot: snapshot,
            placementAttributes: [:],
            country: nil,
            appVersion: nil,
            platform: "ios"
        )
        XCTAssertEqual(fallbackCountry?["country"], .string("DE"))

        let session = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            userContextProvider: { built }
        )
        let context = session.conditionContext()
        XCTAssertTrue(ConditionEvaluator.evaluate("user.country == 'TR' && user.tier == 'gold' && user.appVersion == '2.1.0' && user.platform == 'ios'", context: context).matched)
    }

    @MainActor
    func testMixedAndSharedKeyTabsStayOnSelectedTab() throws {
        let mainLifetime = Self.makePackage(id: "pkg_main_life", lookupKey: "lifetime", price: Decimal(string: "99.99")!, displayPrice: "$99.99", currencyCode: "USD")
        let promoLifetime = Self.makePackage(id: "pkg_promo_life", lookupKey: "lifetime", price: Decimal(string: "49.99")!, displayPrice: "$49.99", currencyCode: "USD")
        let offerings = AppActorOfferings(
            current: AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainLifetime]),
            all: [
                "main": AppActorOffering(id: "off-main", displayName: "Main", isCurrent: true, lookupKey: "main", metadata: nil, packages: [mainLifetime]),
                "promo": AppActorOffering(id: "off-promo", displayName: "Promo", isCurrent: false, lookupKey: "promo", metadata: nil, packages: [promoLifetime])
            ]
        )
        let mixedPromoTab = ScreenNode(
            type: "Tab",
            id: "promo_tab",
            child: ScreenNode(type: "Package", properties: ["offering": .string("promo"), "key": .string("lifetime")]),
            properties: ["defaultPackage": .string("lifetime")]
        )
        let mixedDefaultTab = ScreenNode(
            type: "Tab",
            id: "default_tab",
            child: ScreenNode(type: "Package", properties: ["key": .string("lifetime")]),
            properties: ["defaultPackage": .string("lifetime")]
        )
        let mixedSession = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            offeringsProvider: { offerings }
        )

        // Exact offeringKey == nil match selects Tab 1 even before selectedTabIds is populated.
        mixedSession.selectPackage(offeringKey: nil, packageKey: "lifetime")
        XCTAssertEqual(
            mixedSession.activeTabId(key: "mixed", tabs: [mixedPromoTab, mixedDefaultTab], defaultIndex: 0, holdsPackages: true),
            "default_tab"
        )
        mixedSession.selectTab(key: "mixed", tabId: "default_tab", defaultPackage: "lifetime", defaultPackageOffering: nil)
        XCTAssertEqual(
            mixedSession.activeTabId(key: "mixed", tabs: [mixedPromoTab, mixedDefaultTab], defaultIndex: 0, holdsPackages: true),
            "default_tab"
        )

        // Shared default offering keys across two tabs keep the user's selected Tab 1.
        let sharedTab0 = ScreenNode(
            type: "Tab",
            id: "tab_0",
            child: ScreenNode(type: "Package", properties: ["key": .string("lifetime")]),
            properties: ["defaultPackage": .string("lifetime")]
        )
        let sharedTab1 = ScreenNode(
            type: "Tab",
            id: "tab_1",
            child: ScreenNode(type: "Package", properties: ["key": .string("lifetime")]),
            properties: ["defaultPackage": .string("lifetime")]
        )
        let sharedSession = try ScreenPresentationSession(
            flow: Self.makeFlow(),
            offeringsProvider: { offerings }
        )
        sharedSession.selectTab(key: "shared", tabId: "tab_1", defaultPackage: "lifetime", defaultPackageOffering: nil)
        XCTAssertEqual(
            sharedSession.activeTabId(key: "shared", tabs: [sharedTab0, sharedTab1], defaultIndex: 0, holdsPackages: true),
            "tab_1"
        )
    }

    @MainActor
    func testEmptyRestoreRefreshesInvalidatedOfferings() async throws {
        let trial = AppActorSubscriptionOffer(
            id: "intro-trial",
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "Free",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        let eligibleAnnual = Self.makePackage(
            id: "pkg_annual",
            lookupKey: "annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD",
            introOffer: trial,
            isEligibleForIntroOffer: true
        )
        let freshOffering = AppActorOffering(id: "off-1", displayName: "Default", isCurrent: true, lookupKey: "default", metadata: nil, packages: [eligibleAnnual])
        let freshOfferings = AppActorOfferings(current: freshOffering, all: ["default": freshOffering])
        let clearedOffering = AppActorOffering(id: "off-1", displayName: "Default", isCurrent: true, lookupKey: "default", metadata: nil, packages: [eligibleAnnual.clearingIntroOfferEligibility()])
        let clearedOfferings = AppActorOfferings(current: clearedOffering, all: ["default": clearedOffering])

        var currentOfferings = freshOfferings
        var refreshCalls = 0
        let flow = Self.makeFlow(screens: [ResolvedScreen(id: "home", presentation: .fullscreen, defaultPackage: "annual")])
        let session = try ScreenPresentationSession(
            flow: flow,
            checkoutClient: ScreenCheckoutClient(
                resolvePackage: { _, _ in eligibleAnnual },
                fetchFreshTerms: { pkg in ScreenFreshCheckoutPayload(package: pkg, terms: AppActorScreenPackageTerms.from(package: pkg)!) },
                executePurchase: { _, _ in .cancelled },
                restorePurchases: {
                    currentOfferings = clearedOfferings
                    return AppActorCustomerInfo(appUserId: "u_empty")
                }
            ),
            offeringsProvider: { currentOfferings },
            offeringsLoader: {
                refreshCalls += 1
                currentOfferings = freshOfferings
                return freshOfferings
            }
        )

        await session.performRestore()

        XCTAssertEqual(session.lastRestoreOutcome?.status, .success)
        XCTAssertEqual(session.lastRestoreOutcome?.activeEntitlementKeys, [])
        XCTAssertEqual(session.lastRestoreOutcome?.activeEntitlementCount, 0)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(session.resolvePackageSummary(offering: nil, key: "annual")?.hasIntroOffer, true)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class B5MockURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
