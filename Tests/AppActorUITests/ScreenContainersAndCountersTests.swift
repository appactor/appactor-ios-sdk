import XCTest
import AppActorScreens
@testable import AppActorUI

final class ScreenContainersAndCountersTests: XCTestCase {
    // MARK: - 1. Carousel Identity, Boundaries (loop/non-loop), Router & Back-Stack Restoration

    @MainActor
    func testCarouselIdentityBoundariesRouterAndBackStackRestoration() async throws {
        // Non-loop clamps boundaries; loop wraps cleanly both directions.
        XCTAssertEqual(ScreenCarouselMath.steppedPage(from: 0, delta: -1, count: 3, loop: false), 0)
        XCTAssertEqual(ScreenCarouselMath.steppedPage(from: 2, delta: 1, count: 3, loop: false), 2)
        XCTAssertEqual(ScreenCarouselMath.steppedPage(from: 0, delta: -1, count: 3, loop: true), 2)
        XCTAssertEqual(ScreenCarouselMath.steppedPage(from: 2, delta: 1, count: 3, loop: true), 0)

        // RTL page offsets mirror sign without reversing model indices.
        XCTAssertEqual(ScreenCarouselMath.pageOffsetX(index: 1, activeIndex: 0, pageWidth: 300, dragTranslation: 0, isRTL: false), 300)
        XCTAssertEqual(ScreenCarouselMath.pageOffsetX(index: 1, activeIndex: 0, pageWidth: 300, dragTranslation: 0, isRTL: true), -300)
        XCTAssertEqual(ScreenCarouselMath.dragCommitDelta(translation: 100, predictedEndTranslation: 100, pageWidth: 300, isRTL: true), 1)
        XCTAssertEqual(ScreenCarouselMath.dragCommitDelta(translation: -100, predictedEndTranslation: -100, pageWidth: 300, isRTL: false), 1)

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "carousel-flow",
            language: "en",
            direction: .ltr,
            entry: "home",
            state: [StateVarDeclaration(name: "slideIndex", type: .number, defaultValue: .number(0))],
            screens: [
                ResolvedScreen(
                    id: "home",
                    body: ScreenBodySection(
                        child: ScreenNode(
                            type: "Column",
                            children: [
                                ScreenNode(
                                    type: "Carousel",
                                    id: "benefits",
                                    children: [
                                        ScreenNode(type: "Page"),
                                        ScreenNode(type: "Page"),
                                        ScreenNode(type: "Page")
                                    ],
                                    properties: ["loop": .bool(false), "stateVar": .string("slideIndex")]
                                ),
                                ScreenNode(
                                    type: "Carousel",
                                    id: "looping",
                                    children: [
                                        ScreenNode(type: "Page"),
                                        ScreenNode(type: "Page")
                                    ],
                                    properties: ["loop": .bool(true)]
                                )
                            ]
                        )
                    )
                ),
                ResolvedScreen(id: "detail")
            ]
        )

        var fallbackActions: [String] = []
        let session = try ScreenPresentationSession(
            flow: flow,
            fallbackActionHandler: { event in
                if let type = event.type { fallbackActions.append(type) }
            }
        )

        let benefitsNode = flow.screen(withId: "home")!.body!.child!.children![0]
        let benefitsKey = session.containerStateKey(screenId: "home", node: benefitsNode, path: "body.children[0]")

        // Handled by DefaultScreenActionRouter BEFORE fallbackHandler.
        await session.dispatchAction(.object(["type": .string("previousPage"), "carousel": .string("benefits")]))
        XCTAssertEqual(session.activeCarouselPage(key: benefitsKey, pageCount: 3), 0)
        await session.dispatchAction(.object(["type": .string("nextPage"), "carousel": .string("benefits")]))
        await session.dispatchAction(.object(["type": .string("nextPage"), "carousel": .string("benefits")]))
        await session.dispatchAction(.object(["type": .string("nextPage"), "carousel": .string("benefits")]))
        XCTAssertEqual(session.activeCarouselPage(key: benefitsKey, pageCount: 3), 2)
        XCTAssertEqual(session.stateStore.get("slideIndex"), .number(2))
        XCTAssertTrue(fallbackActions.isEmpty)

        // Looping carousel wraps across boundaries cleanly.
        let loopingNode = flow.screen(withId: "home")!.body!.child!.children![1]
        let loopingKey = session.containerStateKey(screenId: "home", node: loopingNode, path: "body.children[1]")
        await session.dispatchAction(.object(["type": .string("previousPage"), "carousel": .string("looping")]))
        XCTAssertEqual(session.activeCarouselPage(key: loopingKey, pageCount: 2, loop: true), 1)
        await session.dispatchAction(.object(["type": .string("nextPage"), "carousel": .string("looping")]))
        XCTAssertEqual(session.activeCarouselPage(key: loopingKey, pageCount: 2, loop: true), 0)

        // Leaving and returning via Back restores the exact active page.
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("detail"), "stack": .string("push")])
        XCTAssertEqual(session.activeScreen?.id, "detail")
        // Cross-screen carousel targets must not resolve while on `detail`.
        XCTAssertFalse(session.navigateCarousel(target: "benefits", delta: -1))
        XCTAssertFalse(session.navigateCarousel(target: benefitsKey, delta: -1))
        XCTAssertFalse(session.navigateCarousel(target: nil, delta: 1))
        _ = await session.handleNavigationAction(["type": .string("back")])
        XCTAssertEqual(session.activeScreen?.id, "home")
        XCTAssertEqual(session.activeCarouselPage(key: benefitsKey, pageCount: 3), 2)
        // Untargeted navigation resolves deterministically to the first carousel in document order (`benefits`).
        XCTAssertTrue(session.navigateCarousel(target: nil, delta: -1))
        XCTAssertEqual(session.activeCarouselPage(key: benefitsKey, pageCount: 3), 1)
    }

    // MARK: - 2. Tabs Stable Identity Selection Across Locale Switches & Package Sync

    @MainActor
    func testTabsStableIdentitySelectionAcrossLocaleAndPackageSwitch() throws {
        let englishTabs = [
            ScreenNode(type: "Tab", id: "overview", properties: ["title": .string("Overview")]),
            ScreenNode(type: "Tab", id: "features", properties: ["title": .string("Features")]),
            ScreenNode(type: "Tab", id: "billing", properties: ["title": .string("Billing")])
        ]
        // Turkish labels reordered; explicit stable ID keeps "features" selected.
        let turkishReorderedTabs = [
            ScreenNode(type: "Tab", id: "billing", properties: ["title": .string("Faturalama")]),
            ScreenNode(type: "Tab", id: "features", properties: ["title": .string("Özellikler")]),
            ScreenNode(type: "Tab", id: "overview", properties: ["title": .string("Genel Bakış")])
        ]

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "tabs-flow",
            language: "en",
            direction: .ltr,
            entry: "plans",
            screens: [ResolvedScreen(id: "plans")]
        )
        let session = try ScreenPresentationSession(flow: flow)
        let tabsKey = "plans:main-tabs"

        session.selectTab(key: tabsKey, tabId: ScreenTabsHelpers.stableTabId(for: englishTabs[1], index: 1))
        XCTAssertEqual(session.activeTabId(key: tabsKey, tabs: turkishReorderedTabs), "features")

        // Fallback ID without explicit id/nodeId/testTag uses index, never title.
        let unnamedEn = ScreenNode(type: "Tab", properties: ["title": .string("Monthly")])
        let unnamedTr = ScreenNode(type: "Tab", properties: ["title": .string("Aylık")])
        XCTAssertEqual(ScreenTabsHelpers.stableTabId(for: unnamedEn, index: 1), ScreenTabsHelpers.stableTabId(for: unnamedTr, index: 1))

        // Card-holding Tabs follow `selectedPackageKey` and update it on switch.
        let packageTabs = [
            ScreenNode(type: "Tab", id: "sub", properties: ["title": .string("Subscription"), "packages": .array([.string("annual")]), "defaultPackage": .string("annual")]),
            ScreenNode(type: "Tab", id: "life", properties: ["title": .string("Lifetime"), "packages": .array([.string("lifetime")]), "defaultPackage": .string("lifetime")])
        ]
        session.selectedPackageKey = "lifetime"
        XCTAssertEqual(session.activeTabId(key: "plans:pkg-tabs", tabs: packageTabs, holdsPackages: true), "life")
        session.selectTab(key: "plans:pkg-tabs", tabId: "sub", defaultPackage: "annual")
        XCTAssertEqual(session.selectedPackageKey, "annual")
        XCTAssertEqual(session.activeTabId(key: "plans:pkg-tabs", tabs: packageTabs, holdsPackages: true), "sub")

        // Unavailable default/opens/persisted tab falls back to first available package & tab.
        let pkgTabsWithFallback = [
            ScreenNode(type: "Tab", id: "empty", properties: ["title": .string("Empty"), "packages": .array([.string("missing_a")]), "defaultPackage": .string("missing_a")]),
            ScreenNode(type: "Tab", id: "mixed", properties: ["title": .string("Mixed"), "packages": .array([.string("missing_b"), .string("live_pkg")]), "defaultPackage": .string("missing_b")])
        ]
        session.packageProvider = {
            [ScreenPackageSummary(id: "live_pkg", name: "Live", priceString: "$9.99")]
        }
        session.selectedPackageKey = "missing_a"
        session.selectTab(key: "plans:fallback-tabs", tabId: "empty")
        XCTAssertEqual(
            session.activeTabId(key: "plans:fallback-tabs", tabs: pkgTabsWithFallback, defaultIndex: 0, holdsPackages: true),
            "mixed"
        )
        XCTAssertEqual(
            session.preferredPackageKey(defaultPackage: "missing_b", tabPackages: ["missing_b", "live_pkg"]),
            "live_pkg"
        )
    }

    // MARK: - 3. Accordion Session-Scoped Expand/Collapse & Stable Key

    @MainActor
    func testAccordionSessionScopedToggleAndDisabledProtection() throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "accordion-flow",
            language: "en",
            direction: .ltr,
            entry: "faq",
            screens: [ResolvedScreen(id: "faq")]
        )
        let session = try ScreenPresentationSession(flow: flow)

        let accordion = ScreenNode(type: "Accordion", properties: ["nodeId": .string("faq-billing"), "defaultExpanded": .bool(false)])
        let keyA = session.containerStateKey(screenId: "faq", node: accordion, path: "body[0]")
        let keyB = session.containerStateKey(screenId: "faq", node: accordion, path: "body[3]")
        XCTAssertEqual(keyA, keyB) // nodeId stays stable even if reordered

        XCTAssertFalse(session.isAccordionExpanded(key: keyA, defaultExpanded: false))
        XCTAssertTrue(session.toggleAccordion(key: keyA, defaultExpanded: false, enabled: true))
        XCTAssertTrue(session.isAccordionExpanded(key: keyA, defaultExpanded: false))

        // Disabled accordion refuses mutation.
        XCTAssertFalse(session.toggleAccordion(key: keyA, defaultExpanded: false, enabled: false))
        XCTAssertTrue(session.isAccordionExpanded(key: keyA, defaultExpanded: false))
    }

    // MARK: - 4. Countdown Monotonic Anchoring & Strictly-Once Completion

    @MainActor
    func testCountdownMonotonicAnchorAndSingleFireCompletion() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "countdown-flow",
            language: "en",
            direction: .ltr,
            entry: "offer",
            screens: [ResolvedScreen(id: "offer"), ResolvedScreen(id: "other")]
        )
        var completionEvents = 0
        let session = try ScreenPresentationSession(
            flow: flow,
            fallbackActionHandler: { event in
                if event.type == "customAction" { completionEvents += 1 }
            }
        )

        // Sleep boundary avoids stalling a full extra second just above integer boundaries.
        XCTAssertEqual(ScreenCountdownFormatter.sleepSecondsToNextTick(remainingSeconds: 5.002), 0.002, accuracy: 0.0001)
        XCTAssertEqual(ScreenCountdownFormatter.sleepSecondsToNextTick(remainingSeconds: 5.0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(ScreenCountdownFormatter.sleepSecondsToNextTick(remainingSeconds: 4.999), 0.999, accuracy: 0.0001)

        let t0 = ContinuousClock.now
        let anchor1 = session.countdownAnchor(key: "offer:timer", durationSeconds: 10, format: "ms", at: t0, nowEpoch: 1_000)
        // Re-requesting after redraw/wall-clock jump MUST keep the original monotonic anchor.
        let t4 = t0.advanced(by: .seconds(4))
        let anchor2 = session.countdownAnchor(key: "offer:timer", durationSeconds: 10, format: "ms", at: t4, nowEpoch: 9_999)
        XCTAssertEqual(anchor1, anchor2)
        XCTAssertEqual(anchor2.remainingSeconds(at: t4), 6.0, accuracy: 0.05)

        // Formatting uses fixed leading width and colon-separated Latin digits.
        let w = ScreenCountdownFormatter.initialFirstFieldWidth(remainingSeconds: 100 * 3600, format: "hms")
        XCTAssertEqual(w, 3)
        XCTAssertEqual(
            ScreenCountdownFormatter.format(remainingSeconds: 99 * 3600 + 59 * 60 + 59, format: "hms", initialFirstFieldWidth: w),
            "099:59:59"
        )
        XCTAssertEqual(
            ScreenCountdownFormatter.format(remainingSeconds: 0, format: "dhms", initialFirstFieldWidth: 2),
            "00:00:00:00"
        )

        let action: JSONValue = .object(["type": .string("customAction"), "name": .string("timer_done")])
        let t10 = t0.advanced(by: .seconds(10))

        // Hidden / backgrounded / covered / inactive-screen / dismissed states never fire completion.
        let blockedHidden = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", screenId: "offer", action: action, at: t10)
        XCTAssertFalse(blockedHidden)
        session.setVisible(true)
        session.setBackgrounded(true)
        let blockedBg = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", screenId: "offer", action: action, at: t10)
        XCTAssertFalse(blockedBg)
        session.setBackgrounded(false)
        session.setCovered(true)
        let blockedCovered = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", screenId: "offer", action: action, at: t10)
        XCTAssertFalse(blockedCovered)
        session.setCovered(false)
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("other"), "stack": .string("push")])
        let blockedInactiveScreen = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", action: action, at: t10)
        XCTAssertFalse(blockedInactiveScreen)
        _ = await session.handleNavigationAction(["type": .string("back")])
        XCTAssertEqual(completionEvents, 0)

        // Before reaching 0 -> must not fire.
        let early = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", screenId: "offer", action: action, at: t4)
        XCTAssertFalse(early)
        XCTAssertEqual(completionEvents, 0)

        // Reaching 0 while active -> fires strictly once even across repeated ticks / re-mounts.
        let firstFire = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", screenId: "offer", action: action, at: t10)
        let secondFire = await session.handleCountdownCompletionIfNeeded(key: "offer:timer", screenId: "offer", action: action, at: t10.advanced(by: .seconds(5)))
        XCTAssertTrue(firstFire)
        XCTAssertFalse(secondFire)
        XCTAssertEqual(completionEvents, 1)

        // Dismissed session blocks completion.
        await session.dismiss()
        let blockedDismissed = await session.handleCountdownCompletionIfNeeded(key: "offer:timer2", screenId: "offer", durationSeconds: 0, action: action, at: t10)
        XCTAssertFalse(blockedDismissed)
        XCTAssertEqual(completionEvents, 1)
    }

    // MARK: - 5. ProgressBar Clamping, Expression Binding & Percentage Semantics

    @MainActor
    func testProgressBarClampingStateBindingAndPercentage() throws {
        let store = try FlowStateStore(declarations: [
            StateVarDeclaration(name: "step", type: .number, defaultValue: .number(3))
        ])

        // Direct clamping and non-finite rejection.
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: ScreenNode(type: "ProgressBar", properties: ["value": .double(-0.5)])), 0)
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: ScreenNode(type: "ProgressBar", properties: ["value": .double(1.8)])), 1)
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: ScreenNode(type: "ProgressBar", properties: ["value": .double(0.65)])), 0.65, accuracy: 0.0001)
        XCTAssertEqual(ScreenProgressBarMath.percentage(for: 0.654), 65)
        XCTAssertEqual(ScreenProgressBarMath.percentage(for: .nan), 0)

        // Invalid range (total <= min) yields 0.
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: ScreenNode(type: "ProgressBar", properties: ["value": .double(5), "min": .double(10), "total": .double(10)])), 0)

        // State expression binding (`state.step` and `{state.step}`) with `total`.
        let boundA = ScreenNode(type: "ProgressBar", properties: ["progress": .string("state.step"), "total": .double(5)])
        let boundB = ScreenNode(type: "ProgressBar", properties: ["value": .string("{state.step}"), "min": .double(1), "total": .double(5)])
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: boundA, stateStore: store), 0.6, accuracy: 0.0001)
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: boundB, stateStore: store), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ScreenProgressBarMath.percentage(for: ScreenProgressBarMath.evaluate(node: boundA, stateStore: store)), 60)

        // Non-finite manual clamp fallback.
        XCTAssertEqual(ScreenProgressBarMath.clamp(.infinity), 0)
        XCTAssertEqual(ScreenProgressBarMath.clamp(.nan), 0)
    }
}
