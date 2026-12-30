import XCTest
import os
@testable @_spi(AppActorScreens) import AppActor
@testable @_spi(AppActorScreens) import AppActorScreens
@testable @_spi(AppActorScreens) import AppActorUI

final class RequestReviewAndOnAppearTests: XCTestCase {
    func testResolvedScreenOnAppearRoundTripAndActionHandlerRegistration() throws {
        XCTAssertEqual(ActionResultNormalizer.actionHandlers["requestReview"], "onRequestReview")
        XCTAssertTrue(ActionResultNormalizer.supportedActionTypes.contains("requestReview"))

        let withOnAppearJSON = Data("""
        {
          "type": "Screen",
          "id": "rate",
          "gates": [],
          "onAppear": {
            "action": { "type": "requestReview" },
            "delayMs": 1200
          }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(ResolvedScreen.self, from: withOnAppearJSON)
        XCTAssertEqual(decoded.onAppear?.action["type"]?.stringValue, "requestReview")
        XCTAssertEqual(decoded.onAppear?.delayMs, 1200)
        XCTAssertNil(decoded.additionalFields["onAppear"])

        let encoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(ResolvedScreen.self, from: encoded)
        XCTAssertEqual(roundTripped, decoded)

        let withoutOnAppearJSON = Data("""
        { "type": "Screen", "id": "plain", "gates": [] }
        """.utf8)
        let plain = try JSONDecoder().decode(ResolvedScreen.self, from: withoutOnAppearJSON)
        XCTAssertNil(plain.onAppear)
        let plainEncoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any]
        XCTAssertNil(plainEncoded?["onAppear"])

        let nullOnAppearJSON = Data("""
        { "type": "Screen", "id": "nullCase", "gates": [], "onAppear": null }
        """.utf8)
        let nullScreen = try JSONDecoder().decode(ResolvedScreen.self, from: nullOnAppearJSON)
        XCTAssertNil(nullScreen.onAppear)

        let clampedJSON = Data("""
        {
          "type": "Screen",
          "id": "clamped",
          "gates": [],
          "onAppear": { "action": { "type": "requestReview" }, "delayMs": -50 }
        }
        """.utf8)
        let clamped = try JSONDecoder().decode(ResolvedScreen.self, from: clampedJSON)
        XCTAssertEqual(clamped.onAppear?.delayMs, 0)
    }

    @MainActor
    func testRequestReviewWithoutScreenStaysAndAllowsRepeatedTaps() async throws {
        let session = try ScreenPresentationSession(flow: Self.makeFlow(screens: [
            ResolvedScreen(id: "home", presentation: .fullscreen)
        ]))
        var reviewCalls = 0
        session.reviewRequester = { reviewCalls += 1 }

        let action: JSONValue = .object(["type": .string("requestReview")])
        await session.dispatchAction(action, sourceNodeId: "rate-btn")
        await session.dispatchAction(action, sourceNodeId: "rate-btn")

        XCTAssertEqual(reviewCalls, 2)
        XCTAssertEqual(session.activeScreen?.id, "home")
        XCTAssertEqual(session.navigationState.stack, ["home"])
        XCTAssertFalse(session.inFlightNodeIds.contains("rate-btn"))
    }

    @MainActor
    func testRequestReviewWithScreenNavigatesUsingStackMode() async throws {
        let screens = [
            ResolvedScreen(id: "a", presentation: .fullscreen),
            ResolvedScreen(id: "b", presentation: .fullscreen),
            ResolvedScreen(id: "c", presentation: .fullscreen)
        ]

        let pushSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        var reviewCalls = 0
        pushSession.reviewRequester = { reviewCalls += 1 }
        await pushSession.dispatchAction(.object([
            "type": .string("requestReview"),
            "screen": .string("b")
        ]), sourceNodeId: "btn")
        XCTAssertEqual(reviewCalls, 1)
        XCTAssertEqual(pushSession.navigationState.stack, ["a", "b"])

        let replaceSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        replaceSession.reviewRequester = { reviewCalls += 1 }
        await replaceSession.dispatchAction(.object([
            "type": .string("requestReview"),
            "screen": .string("b"),
            "stack": .string("replace")
        ]))
        XCTAssertEqual(replaceSession.navigationState.stack, ["b"])

        let resetSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        resetSession.reviewRequester = { reviewCalls += 1 }
        _ = await resetSession.handleNavigationAction(["type": .string("navigate"), "screen": .string("b")])
        await resetSession.dispatchAction(.object([
            "type": .string("requestReview"),
            "screen": .string("c"),
            "stack": .string("reset")
        ]))
        XCTAssertEqual(resetSession.navigationState.stack, ["c"])
        XCTAssertEqual(reviewCalls, 3)

        let flowSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        var requestedFlows: [String] = []
        flowSession.onEvent = { event in
            if case .flowRequested(let flowId) = event {
                requestedFlows.append(flowId)
            }
        }
        await flowSession.dispatchAction(.object([
            "type": .string("requestReview"),
            "flow": .string("upsell")
        ]))
        XCTAssertEqual(requestedFlows, ["upsell"])
    }

    @MainActor
    func testLegacyRequestPermissionIsNoOpAndCustomActionPostActionNavigationGuards() async throws {
        let screens = [
            ResolvedScreen(id: "start", presentation: .fullscreen),
            ResolvedScreen(id: "next", presentation: .fullscreen),
            ResolvedScreen(id: "alt", presentation: .fullscreen)
        ]

        // Legacy requestPermission is a safe no-op that still runs post-action navigation.
        let permSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        await permSession.dispatchAction(.object([
            "type": .string("requestPermission"),
            "permission": .string("notifications"),
            "screen": .string("next"),
            "stack": .string("replace")
        ]), sourceNodeId: "perm-btn")
        XCTAssertEqual(permSession.navigationState.stack, ["next"])

        // customAction alias navigates after handler completes.
        let customRegistry = ScreenActionRegistry()
        customRegistry.registerScreenAction(name: "sync") { _ in .completed(value: "ok") }
        let customSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: screens),
            actionRegistry: customRegistry
        )
        await customSession.dispatchAction(.object([
            "type": .string("onAction"),
            "name": .string("sync"),
            "screen": .string("next")
        ]), sourceNodeId: "custom-btn")
        XCTAssertEqual(customSession.navigationState.stack, ["start", "next"])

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

        // Unhandled customAction waits for fallbackHandler before navigating.
        let fallbackGate = AsyncGate()
        var fallbackFinished = false
        let fallbackSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: screens),
            fallbackActionHandler: { _ in
                await fallbackGate.wait()
                fallbackFinished = true
            }
        )
        let fallbackTask = Task { @MainActor in
            await fallbackSession.dispatchAction(.object([
                "type": .string("action"),
                "name": .string("unregistered"),
                "screen": .string("next")
            ]), sourceNodeId: "fb-btn")
        }
        await Task.yield()
        XCTAssertFalse(fallbackFinished)
        XCTAssertEqual(fallbackSession.activeScreen?.id, "start")
        await fallbackGate.open()
        await fallbackTask.value
        XCTAssertTrue(fallbackFinished)
        XCTAssertEqual(fallbackSession.activeScreen?.id, "next")
    }

    @MainActor
    func testScreenOnAppearFiresOncePerScreenAndCancelsOnExitBeforeDelay() async throws {
        let screens = [
            ResolvedScreen(
                id: "reviewScreen",
                presentation: .fullscreen,
                onAppear: ResolvedScreenOnAppear(
                    action: ["type": .string("requestReview")],
                    delayMs: 500
                )
            ),
            ResolvedScreen(id: "other", presentation: .fullscreen)
        ]

        // 1) Navigating away before delay cancels onAppear.
        let cancelGate = AsyncGate()
        let recordedDelays = OSAllocatedUnfairLock(initialState: [UInt64]())
        let cancelSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        var cancelReviewCalls = 0
        cancelSession.reviewRequester = { cancelReviewCalls += 1 }
        cancelSession.onAppearSleepMs = { ms in
            recordedDelays.withLock { $0.append(ms) }
            await cancelGate.wait()
        }
        cancelSession.setVisible(true)
        await waitUntil { recordedDelays.withLock { !$0.isEmpty } }
        XCTAssertEqual(recordedDelays.withLock { $0 }, [500])

        _ = await cancelSession.handleNavigationAction(["type": .string("navigate"), "screen": .string("other")])
        await cancelGate.open()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(cancelReviewCalls, 0)
        XCTAssertFalse(cancelSession.firedOnAppearScreenIds.contains("reviewScreen"))

        // 2) After firing once, navigating away and back does NOT re-fire.
        let fireGate = AsyncGate()
        let fireSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        var fireReviewCalls = 0
        fireSession.reviewRequester = { fireReviewCalls += 1 }
        let sleepCount = OSAllocatedUnfairLock(initialState: 0)
        fireSession.onAppearSleepMs = { _ in
            sleepCount.withLock { $0 += 1 }
            await fireGate.wait()
        }
        fireSession.setVisible(true)
        await waitUntil { sleepCount.withLock { $0 == 1 } }
        await fireGate.open()
        await waitUntil { fireReviewCalls == 1 }
        XCTAssertTrue(fireSession.firedOnAppearScreenIds.contains("reviewScreen"))

        _ = await fireSession.handleNavigationAction(["type": .string("navigate"), "screen": .string("other")])
        _ = await fireSession.handleNavigationAction(["type": .string("back")])
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(fireReviewCalls, 1)
        XCTAssertEqual(sleepCount.withLock { $0 }, 1)

        // 3) delayMs <= 0 executes promptly without sleeping.
        let immediateSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: [
            ResolvedScreen(
                id: "immediate",
                presentation: .fullscreen,
                onAppear: ResolvedScreenOnAppear(action: ["type": .string("requestReview")], delayMs: 0)
            )
        ]))
        var immediateCalls = 0
        let immediateSleeps = OSAllocatedUnfairLock(initialState: 0)
        immediateSession.reviewRequester = { immediateCalls += 1 }
        immediateSession.onAppearSleepMs = { _ in immediateSleeps.withLock { $0 += 1 } }
        immediateSession.setVisible(true)
        await waitUntil { immediateCalls == 1 }
        XCTAssertEqual(immediateCalls, 1)
        XCTAssertEqual(immediateSleeps.withLock { $0 }, 0)
    }

    @MainActor
    func testPostActionNavigationIgnoresUnsatisfiedScreenGates() async throws {
        let gatedScreen = ResolvedScreen(
            id: "gated",
            presentation: .fullscreen,
            gates: [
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

        // Direct navigate remains blocked by the unsatisfied required gate.
        let directNavSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        await directNavSession.dispatchAction(.object([
            "type": .string("navigate"),
            "screen": .string("next")
        ]))
        XCTAssertEqual(directNavSession.activeScreen?.id, "gated")
        XCTAssertFalse(directNavSession.validationErrors.isEmpty)

        // requestReview, requestPermission, and customAction still navigate after finishing.
        let reviewSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        reviewSession.reviewRequester = {}
        await reviewSession.dispatchAction(.object([
            "type": .string("requestReview"),
            "screen": .string("next")
        ]))
        XCTAssertEqual(reviewSession.activeScreen?.id, "next")
        XCTAssertTrue(reviewSession.validationErrors.isEmpty)

        let permSession = try ScreenPresentationSession(flow: Self.makeFlow(screens: screens))
        await permSession.dispatchAction(.object([
            "type": .string("requestPermission"),
            "permission": .string("notifications"),
            "screen": .string("next")
        ]))
        XCTAssertEqual(permSession.activeScreen?.id, "next")
        XCTAssertTrue(permSession.validationErrors.isEmpty)

        let customRegistry = ScreenActionRegistry()
        customRegistry.registerScreenAction(name: "sync") { _ in .completed() }
        let customSession = try ScreenPresentationSession(
            flow: Self.makeFlow(screens: screens),
            actionRegistry: customRegistry
        )
        await customSession.dispatchAction(.object([
            "type": .string("customAction"),
            "name": .string("sync"),
            "screen": .string("next")
        ]))
        XCTAssertEqual(customSession.activeScreen?.id, "next")
        XCTAssertTrue(customSession.validationErrors.isEmpty)
    }

    // MARK: - Helpers

    private static func makeFlow(screens: [ResolvedScreen]) -> ResolvedFlow {
        ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "review-test",
            language: "en",
            direction: .ltr,
            entry: screens[0].id,
            screens: screens
        )
    }

    @MainActor
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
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
