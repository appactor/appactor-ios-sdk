#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable @_spi(AppActorScreens) import AppActorScreens
@testable import AppActorUI

final class ScreenNavigationHostTests: XCTestCase {
    @MainActor
    private func makeSession() throws -> ScreenPresentationSession {
        try ScreenPresentationSession(flow: ResolvedFlow(
            schemaVersion: "1.0", compilerDigest: "test", minSdkVersion: "0.0.1", capabilities: [],
            id: "navigation", language: "en", direction: .ltr, entry: "intro",
            screens: ["intro", "detail", "paywall"].map { ResolvedScreen(id: $0, presentation: .fullscreen) }
                + [ResolvedScreen(id: "info", presentation: .bottomSheet)]
        ))
    }

    @MainActor
    func testNativePushBackAndReplacementDuringTransition() async throws {
        let session = try makeSession()
        let host = UIHostingController(rootView: ScreenFlowView(session: session)
            .environment(\.screenReduceMotionOverride, false))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        let nav = try XCTUnwrap(host.children.compactMap { $0 as? UINavigationController }.first)
        let root = try XCTUnwrap(nav.topViewController)
        XCTAssertEqual(nav.viewControllers.count, 1)
        XCTAssertFalse(nav.view.bounds.isEmpty)
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("detail")])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(nav.viewControllers.count, 2)
        XCTAssertFalse(nav.topViewController === root)
        _ = await session.handleNavigationAction(["type": .string("back")])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(nav.topViewController === root)
        _ = await session.handleNavigationAction(["type": .string("navigate"), "stack": .string("replace"), "screen": .string("paywall")])
        try await Task.sleep(nanoseconds: 100_000_000)
        let paywall = try XCTUnwrap(nav.topViewController)
        XCTAssertFalse(paywall === root)
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("detail")])
        // A push received mid-dissolve waits for the replacement to finish.
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(nav.topViewController === paywall)
        try await Task.sleep(nanoseconds: 1_080_000_000)
        XCTAssertEqual(nav.viewControllers.count, 2)
        XCTAssertTrue(nav.viewControllers.first === paywall)
        _ = await session.handleNavigationAction(["type": .string("navigate"), "stack": .string("reset"), "screen": .string("paywall")])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(nav.viewControllers.count, 1)
        XCTAssertEqual(session.stackReplacementRevision, 2)
        XCTAssertFalse(session.isDismissed)
    }

    @MainActor
    func testReducedMotionAndSheetKeepUnderlyingStack() async throws {
        let session = try makeSession()
        let nav = UINavigationController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = nav
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let coordinator = ScreenNavigationHost.Coordinator()
        func render() { coordinator.render(session, in: nav, reduceMotion: true) }
        render()
        let root = try XCTUnwrap(nav.topViewController)
        _ = await session.handleNavigationAction(["type": .string("openSheet"), "screen": .string("info")])
        render()
        XCTAssertTrue(nav.topViewController === root)
        _ = await session.handleNavigationAction(["type": .string("dismissSheet")])
        render()
        XCTAssertTrue(nav.topViewController === root)
        _ = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("detail")])
        render()
        XCTAssertEqual(nav.viewControllers.count, 2)
        XCTAssertNil(nav.transitionCoordinator)
    }
}
#endif
