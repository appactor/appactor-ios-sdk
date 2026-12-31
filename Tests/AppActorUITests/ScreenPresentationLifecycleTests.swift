import XCTest
import Combine
import CryptoKit
import zlib
@testable @_spi(AppActorScreens) import AppActor
@testable @_spi(AppActorScreens) import AppActorScreens
@testable import AppActorUI

final class ScreenPresentationLifecycleTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorUITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - Duplicate Rejection, Exposure Strictly Once & Cancel Before Exposure

    func testDuplicateRejectionAndStrictlyOnceExposure() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let firstResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let first) = firstResult else {
            return XCTFail("Expected first presentation to succeed, got \(firstResult)")
        }

        let secondResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        XCTAssertEqual(secondResult.errorOrNil, .alreadyPresented)

        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: first.pack.jsonData)
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: first)
        }

        // Hidden / backgrounded / covered must block exposure commit.
        let beforeVisible = await session.commitFirstVisibleFrame()
        XCTAssertFalse(beforeVisible)

        await MainActor.run {
            session.setBackgrounded(true)
            session.setVisible(true)
        }
        let whileBackgrounded = await session.commitFirstVisibleFrame()
        XCTAssertFalse(whileBackgrounded)

        await MainActor.run {
            session.setBackgrounded(false)
            session.setCovered(true)
        }
        let whileCovered = await session.commitFirstVisibleFrame()
        XCTAssertFalse(whileCovered)

        // Becoming visible and unobscured commits strictly once.
        await MainActor.run { session.setCovered(false) }
        try await Task.sleep(nanoseconds: 50_000_000)

        let secondCommit = await session.commitFirstVisibleFrame()
        XCTAssertFalse(secondCommit)

        let exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 1)

        // Duplicate dismiss calls are safe and release the lock.
        await session.dismiss()
        await session.dismiss()
        let active = await env.coordinator.hasActivePresentation
        XCTAssertFalse(active)
    }

    func testCancelBeforeExposureEmitsZeroImpressionsAndReleasesLock() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let result = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let prepared) = result else {
            return XCTFail("Expected presentation to succeed, got \(result)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: prepared.pack.jsonData)
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: prepared)
        }

        await session.cancelIfUnexposed()
        await session.cancelIfUnexposed()

        let exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 0)
        let active = await env.coordinator.hasActivePresentation
        XCTAssertFalse(active)
    }

    func testScreenPlacementLoaderReloadGuardAndDisappearCleanup() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)

        // Live session with matching key must not reload on TabView/NavigationStack return.
        let firstResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let first) = firstResult else {
            return XCTFail("Expected presentation to succeed, got \(firstResult)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: first.pack.jsonData)
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: first)
        }

        await MainActor.run {
            XCTAssertFalse(
                ScreenPlacementLoaderView.shouldReloadPlacement(
                    loadedPlacementKey: "paywall",
                    requestedPlacementKey: "paywall",
                    session: session
                )
            )
            XCTAssertTrue(
                ScreenPlacementLoaderView.shouldReloadPlacement(
                    loadedPlacementKey: "paywall",
                    requestedPlacementKey: "onboarding",
                    session: session
                )
            )
            XCTAssertTrue(
                ScreenPlacementLoaderView.shouldReloadPlacement(
                    loadedPlacementKey: "paywall",
                    requestedPlacementKey: "paywall",
                    session: nil
                )
            )
        }

        // Commit impression and verify disappear cleanup on macOS dismisses & releases the lock.
        await MainActor.run {
            session.markContentVisiblyPresented(isInWindow: true, isBackgrounded: false)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let didCommit = await MainActor.run { session.hasCommittedImpression }
        XCTAssertTrue(didCommit)

        await ScreenPlacementLoaderView.performDisappearCleanup(for: session)
        #if os(iOS) && canImport(UIKit)
        let stillLive = await MainActor.run { !session.isDismissed }
        XCTAssertTrue(stillLive)
        await session.dismiss()
        #else
        let dismissed = await MainActor.run { session.isDismissed }
        XCTAssertTrue(dismissed)
        let activeAfterDismiss = await env.coordinator.hasActivePresentation
        XCTAssertFalse(activeAfterDismiss)
        #endif

        // Unexposed session is cancelled on disappear without committing an impression.
        let secondResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let second) = secondResult else {
            return XCTFail("Expected second presentation to succeed, got \(secondResult)")
        }
        let secondSession = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: second)
        }
        await ScreenPlacementLoaderView.performDisappearCleanup(for: secondSession)
        let secondDismissed = await MainActor.run { secondSession.isDismissed }
        XCTAssertTrue(secondDismissed)
        await MainActor.run {
            XCTAssertTrue(
                ScreenPlacementLoaderView.shouldReloadPlacement(
                    loadedPlacementKey: "paywall",
                    requestedPlacementKey: "paywall",
                    session: secondSession
                )
            )
        }
        let activeAfterCancel = await env.coordinator.hasActivePresentation
        XCTAssertFalse(activeAfterCancel)
        let exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 1)
    }

    // MARK: - BottomSheet Max Depth = 1 & Interactive Dismiss

    @MainActor
    func testBottomSheetMaxDepthAndInteractiveDismiss() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "sheet-test",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [
                ResolvedScreen(id: "root", presentation: .fullscreen),
                ResolvedScreen(id: "sheet1", presentation: .bottomSheet),
                ResolvedScreen(id: "sheet2", presentation: .bottomSheet)
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)
        XCTAssertTrue(session.canPresentSheet)

        let openFirst = await session.handleNavigationAction([
            "type": .string("openSheet"),
            "screen": .string("sheet1")
        ])
        XCTAssertTrue(openFirst.ok)
        XCTAssertEqual(session.activeSheetScreen?.id, "sheet1")
        XCTAssertFalse(session.canPresentSheet)

        // Nested sheet must be rejected.
        let openNested = await session.handleNavigationAction([
            "type": .string("openSheet"),
            "screen": .string("sheet2")
        ])
        XCTAssertFalse(openNested.ok)
        XCTAssertEqual(openNested.reason, .sheetAlreadyOpen)
        XCTAssertEqual(session.activeSheetScreen?.id, "sheet1")

        // Pull-down is blocked only while a store action is active.
        #if os(iOS)
        let controller = ScreenHostingController(session: session, onDismissComplete: {})
        #endif
        session.isStoreActionInFlight = true
        #if os(iOS)
        XCTAssertTrue(controller.isModalInPresentation)
        #endif
        await session.handleInteractiveSheetDismiss()
        XCTAssertEqual(session.activeSheetScreen?.id, "sheet1")
        session.isStoreActionInFlight = false
        #if os(iOS)
        XCTAssertFalse(controller.isModalInPresentation)
        #endif
        await session.handleInteractiveSheetDismiss()
        XCTAssertNil(session.activeSheetScreen)
        XCTAssertEqual(session.activeScreen?.id, "root")
        XCTAssertTrue(session.canPresentSheet)
    }

    // MARK: - AutoNavigate Pause / Resume / Cancel

    @MainActor
    func testAutoNavigatePauseResumeAndCancel() async throws {
        let clock = FakeMonotonicClock()
        let controller = AutoNavigateController(
            clockMs: { clock.nowMs },
            sleepMs: { _ in
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        )
        let screen = ResolvedScreen(
            id: "loader",
            autoNavigate: ResolvedAutoNavigate(
                after: 5,
                action: ["type": .string("navigate"), "screen": .string("next")],
                raw: ["afterMs": .int(2000)]
            )
        )

        var fireCount = 0
        controller.start(for: screen) { _ in fireCount += 1 }
        XCTAssertEqual(controller.remainingMs, 2000)

        // Advance 700ms then pause -> 1300ms remaining.
        clock.nowMs = 700
        controller.pause()
        XCTAssertTrue(controller.isPaused)
        XCTAssertEqual(controller.remainingMs, 1300, accuracy: 0.1)

        // Resume starts from remaining time (never fires twice).
        controller.resume()
        XCTAssertFalse(controller.isPaused)
        controller.cancel()
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(fireCount, 0)

        // Verify zero-delay fires exactly once.
        let instantController = AutoNavigateController(
            clockMs: { 0 },
            sleepMs: { _ in }
        )
        let instantScreen = ResolvedScreen(
            id: "instant",
            autoNavigate: ResolvedAutoNavigate(
                after: 0,
                action: ["type": .string("navigate"), "screen": .string("next")],
                raw: ["afterMs": .int(0)]
            )
        )
        let fired = expectation(description: "AutoNavigate fired once")
        instantController.start(for: instantScreen) { _ in
            fireCount += 1
            fired.fulfill()
        }
        await fulfillment(of: [fired], timeout: 1.0)
        XCTAssertEqual(fireCount, 1)
        XCTAssertTrue(instantController.hasFired)
    }

    // MARK: - Programmatic Dismiss, Failed Commit, AutoNavigate Deferred Start, Non-Blocking Telemetry & Reset Wiring

    @MainActor
    func testProgrammaticDismissPublishesIsDismissedAndNotifiesOnce() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "dismiss-test",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )
        let session = try ScreenPresentationSession(flow: flow)
        var emittedValues: [Bool] = []
        let cancellable = session.$isDismissed.sink { emittedValues.append($0) }
        defer { cancellable.cancel() }

        var dismissCallbacks = 0
        session.onDismissed = { dismissCallbacks += 1 }

        await session.dismiss()
        await session.dismiss()
        await session.cancelIfUnexposed()

        XCTAssertTrue(session.isDismissed)
        XCTAssertEqual(emittedValues.last, true)
        XCTAssertEqual(dismissCallbacks, 1)
    }

    func testFailedCommitFirstVisibleFrameDismissesSessionImmediately() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let result = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let prepared) = result else {
            return XCTFail("Expected presentation to succeed, got \(result)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: prepared.pack.jsonData)
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: prepared)
        }
        let dismissedCount = CounterBox()
        // Simulate identity change before the first visible frame commits.
        env.snapshotBox.mutate { current in
            AppActorScreensConfigurationSnapshot(
                baseURL: current.baseURL,
                apiKey: current.apiKey,
                headerMode: current.headerMode,
                appUserId: "user-switched",
                installId: current.installId,
                sessionGeneration: current.sessionGeneration,
                identityGeneration: current.identityGeneration + 1,
                activeEntitlementKeys: [],
                entitlements: [:],
                pendingCustomerAttributes: [:]
            )
        }
        await MainActor.run {
            session.onDismissed = { dismissedCount.increment() }
            session.setVisible(true)
        }

        let committed = await session.commitFirstVisibleFrame()
        XCTAssertFalse(committed)
        for _ in 0..<20 {
            if await MainActor.run(body: { session.isDismissed }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let isDismissed = await MainActor.run { session.isDismissed }
        let hasImpression = await MainActor.run { session.hasCommittedImpression }
        XCTAssertTrue(isDismissed)
        XCTAssertFalse(hasImpression)
        XCTAssertEqual(dismissedCount.value, 1)
        let active = await env.coordinator.hasActivePresentation
        XCTAssertFalse(active)
    }

    func testDismissDoesNotWaitForSlowTelemetryFlush() async throws {
        let telemetryQueue = ScreenTelemetryQueue(
            baseURL: URL(string: "https://api.appactor.test")!,
            apiKey: "pk_test_ui_lifecycle",
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { _ in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw URLError(.timedOut)
            },
            autoFlushEnabled: false
        )
        let env = try makePreparedCoordinator(tempDir: tempDir, telemetryQueue: telemetryQueue)
        let result = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let prepared) = result else {
            return XCTFail("Expected presentation to succeed, got \(result)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: prepared.pack.jsonData)
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: flow, preparedPresentation: prepared)
        }
        await MainActor.run { session.setVisible(true) }
        for _ in 0..<20 {
            if await MainActor.run(body: { session.hasCommittedImpression }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let hasImpression = await MainActor.run { session.hasCommittedImpression }
        XCTAssertTrue(hasImpression)

        let start = ContinuousClock.now
        await session.dismiss()
        let elapsed = start.duration(to: ContinuousClock.now)
        XCTAssertLessThan(elapsed, .seconds(1))

        let active = await env.coordinator.hasActivePresentation
        XCTAssertFalse(active)
    }

    @MainActor
    func testAutoNavigateStartsOnFirstEligibleTransitionAndDoesNotRestartAfterFiring() async throws {
        let controller = AutoNavigateController(
            clockMs: { 0 },
            sleepMs: { _ in }
        )
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "autonav-deferred",
            language: "en",
            direction: .ltr,
            entry: "splash",
            screens: [
                ResolvedScreen(
                    id: "splash",
                    autoNavigate: ResolvedAutoNavigate(
                        after: 0,
                        action: ["type": .string("dismiss")],
                        raw: ["afterMs": .int(0)]
                    )
                )
            ]
        )
        let session = try ScreenPresentationSession(flow: flow, autoNavigateController: controller)
        var actionCount = 0
        session.actionRouter = InlineActionRouter { _, _ in
            actionCount += 1
        }

        // Start covered (mirrors ScreenHostingController.init); timer must not start yet.
        session.setCovered(true)
        session.setVisible(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(actionCount, 0)
        XCTAssertFalse(controller.isActive)

        // Uncovering triggers the first eligible transition and fires AutoNavigate once.
        session.setCovered(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(actionCount, 1)
        XCTAssertTrue(controller.hasFired)

        // Backgrounding and returning to foreground on the same screen visit must not restart AutoNavigate.
        session.setBackgrounded(true)
        session.setBackgrounded(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(actionCount, 1)
    }

    @MainActor
    func testAutoNavigateDefersDuringRestoreAndCancelsOnAutoDismiss() async throws {
        func makeAutoNavFlow() -> ResolvedFlow {
            ResolvedFlow(
                schemaVersion: "1.0",
                compilerDigest: "test",
                minSdkVersion: "0.0.1",
                capabilities: [],
                id: "autonav-restore",
                language: "en",
                direction: .ltr,
                entry: "paywall",
                screens: [
                    ResolvedScreen(
                        id: "paywall",
                        autoNavigate: ResolvedAutoNavigate(
                            after: 0,
                            action: ["type": .string("dismiss")],
                            raw: ["afterMs": .int(0)]
                        )
                    )
                ]
            )
        }

        // Case 1: empty restore settles without dismissing -> deferred AutoNavigate fires once.
        var restoreContinuation: CheckedContinuation<AppActorCustomerInfo, Error>?
        let controller1 = AutoNavigateController(clockMs: { 0 }, sleepMs: { _ in })
        let session1 = try ScreenPresentationSession(
            flow: makeAutoNavFlow(),
            checkoutClient: ScreenCheckoutClient(
                resolvePackage: { _, _ in nil },
                fetchFreshTerms: { _ in throw CancellationError() },
                executePurchase: { _, _ in .cancelled },
                restorePurchases: {
                    try await withCheckedThrowingContinuation { restoreContinuation = $0 }
                }
            ),
            autoNavigateController: controller1
        )
        var actionCount1 = 0
        session1.actionRouter = InlineActionRouter { _, _ in actionCount1 += 1 }
        let restoreTask1 = Task { @MainActor in await session1.performRestore() }
        for _ in 0..<20 where restoreContinuation == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        session1.setVisible(true)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(actionCount1, 0)
        XCTAssertFalse(controller1.hasFired)
        XCTAssertTrue(controller1.isActive)

        restoreContinuation?.resume(returning: AppActorCustomerInfo(appUserId: "u_empty"))
        await restoreTask1.value
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(actionCount1, 1)
        XCTAssertTrue(controller1.hasFired)

        // Case 2: restore gains entitlement and auto-dismisses -> deferred AutoNavigate never fires.
        var restoreContinuation2: CheckedContinuation<AppActorCustomerInfo, Error>?
        let controller2 = AutoNavigateController(clockMs: { 0 }, sleepMs: { _ in })
        let session2 = try ScreenPresentationSession(
            flow: makeAutoNavFlow(),
            checkoutClient: ScreenCheckoutClient(
                resolvePackage: { _, _ in nil },
                fetchFreshTerms: { _ in throw CancellationError() },
                executePurchase: { _, _ in .cancelled },
                restorePurchases: {
                    try await withCheckedThrowingContinuation { restoreContinuation2 = $0 }
                }
            ),
            autoNavigateController: controller2,
            dismissOnPurchase: true
        )
        var actionCount2 = 0
        session2.actionRouter = InlineActionRouter { _, _ in actionCount2 += 1 }
        let restoreTask2 = Task { @MainActor in await session2.performRestore() }
        for _ in 0..<20 where restoreContinuation2 == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        session2.setVisible(true)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(actionCount2, 0)
        XCTAssertFalse(controller2.hasFired)
        XCTAssertTrue(controller2.isActive)

        restoreContinuation2?.resume(returning: AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
            appUserId: "u_pro"
        ))
        await restoreTask2.value
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(session2.isDismissed)
        XCTAssertEqual(actionCount2, 0)
        XCTAssertFalse(controller2.hasFired)
    }

    @MainActor
    func testConfigureSchedulesCancellableWarmupOnlyForConfiguredCatalog() throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let ui = AppActorUI(configurationProvider: { env.snapshotBox.get() })
        ui.configure(ScreenRuntimeConfiguration(storageBaseDirectory: tempDir))
        let task = try XCTUnwrap(ui.startupWarmupTask)
        ui.configure(ScreenRuntimeConfiguration(environment: .preview, storageBaseDirectory: tempDir))
        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(ui.startupWarmupTask)
        ui.configure(ScreenRuntimeConfiguration(storageBaseDirectory: tempDir))
        let rebuilt = try XCTUnwrap(ui.startupWarmupTask)
        ui.reset()
        XCTAssertTrue(rebuilt.isCancelled)
        let unconfigured = AppActorUI(configurationProvider: { nil })
        unconfigured.configure()
        XCTAssertNil(unconfigured.startupWarmupTask)
    }

    func testStartupWarmupCachesFirstPlacementWithoutExposure() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        await env.coordinator.preloadFirstPlacement(preferredLocales: ["en-US"])
        let pack = try await env.coordinator.preloadPlacement(placementKey: "paywall", preferredLocales: ["en-US"]).get()
        let exposures = await env.exposureCounter.count()
        XCTAssertEqual(pack.source, .cache)
        XCTAssertEqual(exposures, 0)
    }

    @MainActor
    func testAppActorUIPreviewReusesCoordinatorAndResetsOnAppActorReset() async throws {
        let apiKey = "pk_test_ui_preview_reset"
        let storage = PreviewInMemoryStorage()
        let config = AppActorPaymentConfiguration(
            apiKey: apiKey,
            baseURL: URL(string: "https://api.appactor.test")!,
            headerMode: .bearer,
            appUserId: "user-preview"
        )
        _ = try AppActor.shared.configureInternal(config, baseStorage: storage)
        defer { AppActor.clearCachedScreensConfigurationSnapshot() }

        let ui = AppActorUI()
        ui.configure(ScreenRuntimeConfiguration(environment: .preview, storageBaseDirectory: tempDir))
        _ = await ui.preloadPlacement("paywall")
        let firstCoordinator = ui.coordinator
        XCTAssertNotNil(firstCoordinator)

        _ = await ui.preloadPlacement("paywall")
        XCTAssertTrue(ui.coordinator === firstCoordinator)

        await AppActor.shared.reset()
        XCTAssertNil(ui.coordinator)
        XCTAssertNil(ui.repository)
    }

    @MainActor
    func testFallbackScreensReappliedAcrossRuntimeRebuild() async throws {
        let storage = PreviewInMemoryStorage()
        let firstConfig = AppActorPaymentConfiguration(
            apiKey: "pk_test_fallback_1",
            baseURL: URL(string: "https://api.appactor.test")!,
            headerMode: .bearer,
            appUserId: "user-fb-1"
        )
        _ = try AppActor.shared.configureInternal(firstConfig, baseStorage: storage)
        defer { AppActor.clearCachedScreensConfigurationSnapshot() }

        let ui = AppActorUI()
        ui.configure(ScreenRuntimeConfiguration(
            environment: .production,
            appId: "app_test",
            fallbackScreens: ["paywall": Data("not-a-valid-envelope".utf8)],
            storageBaseDirectory: tempDir
        ))
        _ = await ui.preloadPlacement("paywall")
        let firstRepo = try XCTUnwrap(ui.repository)
        let firstFallback = await firstRepo.loadOfflineFallback(
            placementKey: "paywall",
            appId: "app_test",
            environment: .production,
            preferredLocales: ["en"]
        )
        if case .skipped(reason: "no_fallback_registered") = firstFallback.errorOrNil {
            return XCTFail("Expected fallback envelope to be registered on initial runtime")
        }

        // Trigger a reset + runtime rebuild with a new API key and confirm fallbackScreens are re-applied.
        await AppActor.shared.reset()
        XCTAssertNil(ui.repository)
        let secondConfig = AppActorPaymentConfiguration(
            apiKey: "pk_test_fallback_2",
            baseURL: URL(string: "https://api.appactor.test")!,
            headerMode: .bearer,
            appUserId: "user-fb-2"
        )
        let reconfigured = try AppActor.shared.configureInternal(secondConfig, baseStorage: storage)
        XCTAssertTrue(reconfigured)
        _ = await ui.preloadPlacement("paywall")
        let rebuiltRepo = try XCTUnwrap(ui.repository)
        XCTAssertFalse(rebuiltRepo === firstRepo)
        let rebuiltFallback = await rebuiltRepo.loadOfflineFallback(
            placementKey: "paywall",
            appId: "app_test",
            environment: .production,
            preferredLocales: ["en"]
        )
        if case .skipped(reason: "no_fallback_registered") = rebuiltFallback.errorOrNil {
            return XCTFail("Expected fallback envelope to survive runtime rebuild")
        }
        await AppActor.shared.reset()
    }

    @MainActor
    func testScreenEventsEmitPresentedAndDismissedOncePlusFlowPurchaseAndCustomAction() async throws {
        var events: [ScreenEvent] = []
        let registry = ScreenActionRegistry()
        registry.registerScreenAction(name: "ping") { context in
            .completed(value: "ok:\(context.name)")
        }
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "events-flow",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )
        let session = try ScreenPresentationSession(
            flow: flow,
            preparedPresentation: nil,
            actionRegistry: registry,
            onEvent: { events.append($0) }
        )

        session.setVisible(true)
        let firstCommit = await session.commitFirstVisibleFrame()
        let secondCommit = await session.commitFirstVisibleFrame()
        XCTAssertTrue(firstCommit)
        XCTAssertFalse(secondCommit)

        await session.dispatchAction(.object(["type": .string("customAction"), "name": .string("ping")]))
        await session.dispatchAction(.object(["type": .string("navigate"), "flow": .string("upsell_flow")]))
        await session.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("missing_pkg")])

        await session.dismiss()
        await session.dismiss()

        XCTAssertEqual(events.filter { $0 == .presented }.count, 1)
        XCTAssertEqual(events.filter { $0 == .dismissed }.count, 1)
        XCTAssertTrue(events.contains(.customActionCompleted(name: "ping", value: "ok:ping")))
        XCTAssertTrue(events.contains(.flowRequested(flowId: "upsell_flow")))
        XCTAssertTrue(events.contains {
            guard case .purchase(let outcome) = $0 else { return false }
            return outcome.status == .failed && outcome.packageKey == "missing_pkg"
        })
    }

    @MainActor
    func testDismissAwaitsDismissPresenterBeforeEmittingDismissedAndReturning() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "dismiss-presenter-order",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )
        var trace: [String] = []
        var dismissedEventCount = 0
        var isPresenterLocked = true
        var presenterContinuation: CheckedContinuation<Void, Never>?
        let presenterStarted = expectation(description: "dismissPresenter started")

        let session = try ScreenPresentationSession(
            flow: flow,
            onEvent: { event in
                if case .dismissed = event {
                    dismissedEventCount += 1
                    XCTAssertFalse(isPresenterLocked)
                    trace.append("event.dismissed")
                }
            }
        )
        session.dismissPresenter = {
            trace.append("presenter.start")
            presenterStarted.fulfill()
            await withCheckedContinuation { continuation in
                presenterContinuation = continuation
            }
            isPresenterLocked = false
            trace.append("presenter.end")
        }

        let firstDismiss = Task { @MainActor in
            await session.dismissOrCancel()
            trace.append("handle.returned")
        }
        await fulfillment(of: [presenterStarted], timeout: 1.0)

        let secondDismiss = Task { @MainActor in
            await session.dismissOrCancel()
            trace.append("handle2.returned")
        }
        await Task.yield()

        XCTAssertTrue(session.isDismissed)
        XCTAssertTrue(isPresenterLocked)
        XCTAssertEqual(dismissedEventCount, 0)
        XCTAssertEqual(trace, ["presenter.start"])

        presenterContinuation?.resume()
        await firstDismiss.value
        await secondDismiss.value

        XCTAssertFalse(isPresenterLocked)
        XCTAssertNil(session.dismissPresenter)
        XCTAssertEqual(dismissedEventCount, 1)
        XCTAssertEqual(Array(trace.prefix(3)), ["presenter.start", "presenter.end", "event.dismissed"])
        XCTAssertEqual(Set(trace.suffix(2)), ["handle.returned", "handle2.returned"])
    }

    @MainActor
    func testLateOfferCodeAndManageSubscriptionsSuppressedAfterDismissal() async throws {
        var events: [ScreenEvent] = []
        var fallbackCount = 0
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "late-store-events",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )
        let session = try ScreenPresentationSession(
            flow: flow,
            fallbackActionHandler: { _ in fallbackCount += 1 },
            onEvent: { events.append($0) }
        )

        await session.dismiss()
        await session.dispatchAction(.object(["type": .string("redeemOfferCode")]))
        await session.dispatchAction(.object(["type": .string("manageSubscriptions")]))

        XCTAssertFalse(events.contains(.offerCodeRedemptionRequested))
        XCTAssertFalse(events.contains(.manageSubscriptionsRequested))
        XCTAssertEqual(fallbackCount, 0)
    }

    func testAbandonedPreparedHandleReleasesCoordinatorLockOnDeinit() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let firstResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let first) = firstResult else {
            return XCTFail("Expected first presentation to succeed, got \(firstResult)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: first.pack.jsonData)

        // Create and immediately abandon the session without mounting or dismissing.
        await MainActor.run {
            let session = try? ScreenPresentationSession(flow: flow, preparedPresentation: first)
            _ = session
        }

        // Wait for the Task spawned in ScreenPresentationSession.deinit to release the lock.
        var isActive = true
        for _ in 0..<50 {
            isActive = await env.coordinator.hasActivePresentation
            if !isActive { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(isActive)
        let exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 0)

        let secondResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let second) = secondResult else {
            return XCTFail("Expected second presentation to succeed after abandonment, got \(secondResult)")
        }
        await second.cancel()
    }

    @MainActor
    func testPurchaseAndRestoreDeliverOutcomesAfterCloseThenReleaseCallbacks() async throws {
        let package = AppActorPackage(
            id: "pkg-late-1",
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
        let terms = try XCTUnwrap(AppActorScreenPackageTerms.from(package: package))
        let customerInfo = AppActorCustomerInfo(
            entitlements: [:],
            snapshotDate: Date(timeIntervalSince1970: 1_700_000_000),
            appUserId: "user-1",
            requestDate: Date(timeIntervalSince1970: 1_700_000_000),
            verification: .notRequested
        )
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "late-commerce-events",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )

        var purchaseEvents: [ScreenEvent] = []
        var globalEvents: [ScreenEvent] = []
        var purchases: [ScreenPurchaseOutcome] = []
        var purchaseContinuation: CheckedContinuation<AppActorPurchaseResult, Never>?
        let purchaseStarted = expectation(description: "executePurchase started")
        let purchaseClient = ScreenCheckoutClient(
            resolvePackage: { _, key in key == "annual" ? package : nil },
            fetchFreshTerms: { pkg in ScreenFreshCheckoutPayload(package: pkg, terms: terms) },
            executePurchase: { _, _ in
                purchaseStarted.fulfill()
                return await withCheckedContinuation { continuation in
                    purchaseContinuation = continuation
                }
            },
            restorePurchases: { customerInfo }
        )
        let purchaseSession = try ScreenPresentationSession(
            flow: flow,
            checkoutClient: purchaseClient,
            onEvent: { purchaseEvents.append($0) },
            globalEventHandler: { _, event in globalEvents.append(event) }
        )
        purchaseSession.onPurchaseOutcome = { purchases.append($0) }
        purchaseSession.recordDisplayedPackageTerms(offeringKey: nil, packageKey: "annual", terms: terms)
        let purchaseTask = Task { @MainActor in
            await purchaseSession.performPurchase(actionDict: ["type": .string("purchase"), "package": .string("annual")])
        }
        await fulfillment(of: [purchaseStarted], timeout: 1.0)
        await purchaseSession.dispatchAction(.object(["type": .string("close")]))
        XCTAssertEqual(purchaseEvents, [.dismissed])
        purchaseContinuation?.resume(returning: .success(customerInfo: customerInfo, purchaseInfo: nil))
        await purchaseTask.value

        let purchase = ScreenPurchaseOutcome(status: .success, packageKey: "annual", productId: "prod_annual")
        XCTAssertEqual(purchaseEvents, [.dismissed, .purchase(purchase)])
        XCTAssertEqual(globalEvents, purchaseEvents)
        XCTAssertEqual(purchases, [purchase])
        XCTAssertNil(purchaseSession.onEvent)
        XCTAssertNil(purchaseSession.globalEventHandler)
        XCTAssertNil(purchaseSession.onPurchaseOutcome)

        globalEvents.removeAll()
        var restores: [ScreenRestoreOutcome] = []
        var restoreEvents: [ScreenEvent] = []
        var restoreContinuation: CheckedContinuation<AppActorCustomerInfo, Never>?
        let restoreStarted = expectation(description: "restorePurchases started")
        let restoreClient = ScreenCheckoutClient(
            resolvePackage: { _, _ in nil },
            fetchFreshTerms: { pkg in ScreenFreshCheckoutPayload(package: pkg, terms: terms) },
            executePurchase: { _, _ in .success(customerInfo: customerInfo, purchaseInfo: nil) },
            restorePurchases: {
                restoreStarted.fulfill()
                return await withCheckedContinuation { continuation in
                    restoreContinuation = continuation
                }
            }
        )
        let restoreSession = try ScreenPresentationSession(
            flow: flow,
            checkoutClient: restoreClient,
            onEvent: { restoreEvents.append($0) },
            globalEventHandler: { _, event in globalEvents.append(event) }
        )
        restoreSession.onRestoreOutcome = { restores.append($0) }
        let restoreTask = Task { @MainActor in
            await restoreSession.performRestore()
        }
        await fulfillment(of: [restoreStarted], timeout: 1.0)
        await restoreSession.dispatchAction(.object(["type": .string("close")]))
        XCTAssertEqual(restoreEvents, [.dismissed])
        restoreContinuation?.resume(returning: customerInfo)
        await restoreTask.value

        let restore = ScreenRestoreOutcome(status: .success, activeEntitlementKeys: [])
        XCTAssertEqual(restoreEvents, [.dismissed, .restore(restore)])
        XCTAssertEqual(globalEvents, restoreEvents)
        XCTAssertEqual(restores, [restore])
        XCTAssertNil(restoreSession.onEvent)
        XCTAssertNil(restoreSession.globalEventHandler)
        XCTAssertNil(restoreSession.onRestoreOutcome)
    }

    func testSheetOnlyEntryAndCoveredToUncoveredImpressionTiming() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let result = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let prepared) = result else {
            return XCTFail("Expected presentation to succeed, got \(result)")
        }
        let sheetFlow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "sheet-only-impression",
            language: "en",
            direction: .ltr,
            entry: "entry_sheet",
            screens: [
                ResolvedScreen(id: "entry_sheet", presentation: .bottomSheet)
            ]
        )
        let session = try await MainActor.run {
            try ScreenPresentationSession(flow: sheetFlow, preparedPresentation: prepared)
        }
        let isSheetOnly = await MainActor.run {
            session.underlyingScreen == nil && session.activeSheetScreen?.id == "entry_sheet"
        }
        XCTAssertTrue(isSheetOnly)

        // Premature SwiftUI / hidden transition states must emit zero impressions.
        await MainActor.run {
            session.markContentVisiblyPresented(isInWindow: false, isBackgrounded: false)
            session.markContentVisiblyPresented(isInWindow: true, isTransitioning: true, isBackgrounded: false)
            session.markContentVisiblyPresented(isInWindow: true, isBeingDismissed: true, isBackgrounded: false)
            session.markContentVisiblyPresented(isInWindow: true, hasPresentedModal: true, isBackgrounded: false)
            session.markContentVisiblyPresented(isInWindow: true, isBackgrounded: true)
            session.setCovered(true)
            session.setVisible(true)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        var exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 0)

        // Foreground + covered=false still commits strictly once.
        await MainActor.run {
            session.markContentVisiblyPresented(isInWindow: true, isBackgrounded: false)
        }
        for _ in 0..<20 {
            if await MainActor.run(body: { session.hasCommittedImpression }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 1)

        // Subsequent cover/uncover cycle never emits a duplicate impression.
        await MainActor.run {
            session.setCovered(true)
            session.setCovered(false)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        exposureCount = await env.exposureCounter.count()
        XCTAssertEqual(exposureCount, 1)
        await session.dismiss()
    }

    // MARK: - Helpers

    private actor ExposureCounter {
        var values: [ScreenShownExposure] = []
        func record(_ exposure: ScreenShownExposure) { values.append(exposure) }
        func count() -> Int { values.count }
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    private final class FakeMonotonicClock: @unchecked Sendable {
        var nowMs: Double = 0
    }

    private final class SnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshot: AppActorScreensConfigurationSnapshot

        init(_ snapshot: AppActorScreensConfigurationSnapshot) {
            self.snapshot = snapshot
        }

        func get() -> AppActorScreensConfigurationSnapshot {
            lock.withLock { snapshot }
        }

        func mutate(_ transform: (AppActorScreensConfigurationSnapshot) -> AppActorScreensConfigurationSnapshot) {
            lock.withLock { snapshot = transform(snapshot) }
        }
    }

    private final class InlineActionRouter: ScreenActionRouting {
        let handler: @MainActor (JSONValue, String?) async -> Void
        init(handler: @escaping @MainActor (JSONValue, String?) async -> Void) {
            self.handler = handler
        }
        func dispatch(_ action: JSONValue, sourceNodeId: String?) async {
            await handler(action, sourceNodeId)
        }
    }

    private final class PreviewInMemoryStorage: AppActorPaymentStorage, @unchecked Sendable {
        private var values: [String: String] = [:]
        private let lock = NSLock()
        func string(forKey key: String) -> String? { lock.withLock { values[key] } }
        func set(_ value: String?, forKey key: String) {
            lock.withLock {
                if let value { values[key] = value } else { values.removeValue(forKey: key) }
            }
        }
        func remove(forKey key: String) { _ = lock.withLock { values.removeValue(forKey: key) } }
        func allKeys() -> [String] { lock.withLock { Array(values.keys) } }
    }

    private struct Harness {
        let coordinator: PresentationCoordinator
        let exposureCounter: ExposureCounter
        let snapshotBox: SnapshotBox
    }

    private func makePreparedCoordinator(
        tempDir: URL,
        telemetryQueue: ScreenTelemetryQueue? = nil
    ) throws -> Harness {
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyId = ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let keyring: [String: Curve25519.Signing.PublicKey] = [keyId: privateKey.publicKey]
        let baseURL = URL(string: "https://api.appactor.test")!
        let apiKey = "pk_test_ui_lifecycle"
        let now: TimeInterval = 1_760_000_000
        let cdnNamespace = String(repeating: "a", count: 32)
        let packBaseUrl = "https://cdn.appactor.test"

        let flowJSON = """
        {
          "type": "Flow",
          "schemaVersion": "1.0",
          "compilerDigest": "sha256:test",
          "minSdkVersion": "0.0.1",
          "capabilities": [],
          "id": "paywall_flow",
          "language": "en",
          "direction": "ltr",
          "entry": "paywall",
          "screens": [
            {
              "type": "Screen",
              "id": "paywall",
              "body": { "type": "ScreenBody", "scrollable": true, "child": { "type": "Column", "children": [] } }
            }
          ]
        }
        """.data(using: .utf8)!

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
            splitVersion: 1,
            variants: [variant],
            startsAt: nil,
            endsAt: nil,
            targetingRules: ScreenTargetingRules(),
            frequencyCap: nil
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: packBaseUrl,
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "plc-1", key: "paywall", campaigns: [campaign])]
        )
        let manifestInner = try JSONEncoder().encode(manifest)
        let manifestBody = Data("{\"data\":\(String(data: manifestInner, encoding: .utf8)!),\"requestId\":\"req-ui\"}".utf8)
        let manifestPath = "/v1/public/catalog/\(ScreenHex.sha256Hex(Data(apiKey.utf8)))/screens/production/manifest"
        let packURL = "\(packBaseUrl)/\(r2Key)"

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)

        MockURLProtocol.handler = { request in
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
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, gz)
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let snapshotBox = SnapshotBox(AppActorScreensConfigurationSnapshot(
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
        ))
        let repo = ScreenRepository(
            configurationProvider: { snapshotBox.get() },
            session: urlSession,
            storageBaseDirectory: tempDir,
            v1PublicKey: privateKey.publicKey,
            keyring: keyring,
            nowProvider: { now }
        )
        let counter = ExposureCounter()
        let coordinator = PresentationCoordinator(
            repository: repo,
            configurationProvider: { snapshotBox.get() },
            storageBaseDirectory: tempDir,
            environment: .production,
            nowProvider: { now },
            monotonicNowProvider: { 100 },
            telemetryQueue: telemetryQueue,
            onScreenShown: { exposure in
                Task { await counter.record(exposure) }
            }
        )
        return Harness(coordinator: coordinator, exposureCounter: counter, snapshotBox: snapshotBox)
    }

    private static func gzip(_ input: Data) -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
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
                if produced > 0 {
                    output.append(contentsOf: buffer.prefix(produced))
                }
            } while ret == Z_OK
            precondition(ret == Z_STREAM_END)
        }
        return output
    }

    func testCommittedSessionDeinitReleasesCoordinatorLock() async throws {
        let env = try makePreparedCoordinator(tempDir: tempDir)
        let firstResult = await env.coordinator.presentPlacement(placementKey: "paywall", preferredLocales: ["en"])
        guard case .success(let prepared) = firstResult else {
            return XCTFail("Expected first presentation to succeed, got \(firstResult)")
        }
        let flow = try JSONDecoder().decode(ResolvedFlow.self, from: prepared.pack.jsonData)

        do {
            let session = try await MainActor.run {
                try ScreenPresentationSession(flow: flow, preparedPresentation: prepared)
            }
            await MainActor.run {
                session.markContentVisiblyPresented(isInWindow: true, isBackgrounded: false)
            }
            var committed = false
            for _ in 0..<40 {
                if await MainActor.run(body: { session.hasCommittedImpression }) {
                    committed = true
                    break
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(committed, "Session must commit its first visible frame before testing deinit lock release")
            let exposureCount = await env.exposureCounter.count()
            XCTAssertEqual(exposureCount, 1)
            // Intentionally drop session without calling dismiss().
        }

        // Wait briefly for deinit's async release task.
        var released = false
        for _ in 0..<40 {
            if !(await env.coordinator.hasActivePresentation) {
                released = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(released, "Deallocating a committed session must release PresentationCoordinator lock")
    }

    @MainActor
    func testSheetOpenAndDismissPreservesRootPackageSelectionAndDisplayedTerms() async throws {
        let rootScreen = ResolvedScreen(
            id: "paywall",
            presentation: .fullscreen,
            defaultPackage: "monthly"
        )
        let faqSheet = ResolvedScreen(
            id: "faq",
            presentation: .bottomSheet
        )
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "sheet-flow",
            language: "en",
            direction: .ltr,
            entry: "paywall",
            screens: [rootScreen, faqSheet]
        )
        let session = try ScreenPresentationSession(flow: flow)
        let terms = AppActorScreenPackageTerms(
            storeProductId: "com.app.annual",
            price: Decimal(string: "49.99")!,
            displayPrice: "$49.99",
            currencyCode: "USD"
        )
        session.selectPackage(offeringKey: "promo", packageKey: "annual")
        session.recordDisplayedPackageTerms(offeringKey: "promo", packageKey: "annual", terms: terms)

        let genBefore = session.screenGeneration
        let openResult = await session.handleNavigationAction(["type": .string("openSheet"), "screen": .string("faq")])
        XCTAssertTrue(openResult.ok)
        XCTAssertGreaterThan(session.screenGeneration, genBefore)

        let genDuringSheet = session.screenGeneration
        let dismissResult = await session.handleNavigationAction(["type": .string("dismissSheet")])
        XCTAssertTrue(dismissResult.ok)
        XCTAssertGreaterThan(session.screenGeneration, genDuringSheet)
        XCTAssertEqual(session.selectedPackage, ScreenPackageScope(offeringKey: "promo", packageKey: "annual"))
        XCTAssertEqual(session.displayedPackageTermsSnapshot(offeringKey: "promo", packageKey: "annual"), terms)
    }

    @MainActor
    func testDoubleTapNavigationBackAndChoiceSuppressedByScreenGeneration() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "double-tap-guard",
            language: "en",
            direction: .ltr,
            entry: "s1",
            screens: [
                ResolvedScreen(id: "s1", presentation: .fullscreen),
                ResolvedScreen(id: "s2", presentation: .fullscreen),
                ResolvedScreen(id: "s3", presentation: .fullscreen)
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)
        let gen1 = session.screenGeneration

        // Double-tap navigate from s1 -> s2 must not navigate again with stale generation.
        await session.dispatchAction(.object(["type": .string("navigate"), "screen": .string("s2")]), expectedGeneration: gen1)
        XCTAssertEqual(session.activeScreen?.id, "s2")
        let gen2 = session.screenGeneration
        XCTAssertGreaterThan(gen2, gen1)

        await session.dispatchAction(.object(["type": .string("navigate"), "screen": .string("s3")]), expectedGeneration: gen1)
        XCTAssertEqual(session.activeScreen?.id, "s2")
        XCTAssertEqual(session.suppressedStaleActionCount, 1)

        // Move to s3 and double-tap back: second back with stale gen3 must not pop s2.
        await session.dispatchAction(.object(["type": .string("navigate"), "screen": .string("s3")]), expectedGeneration: gen2)
        XCTAssertEqual(session.activeScreen?.id, "s3")
        let gen3 = session.screenGeneration
        await session.dispatchAction(.object(["type": .string("back")]), expectedGeneration: gen3)
        XCTAssertEqual(session.activeScreen?.id, "s2")
        await session.dispatchAction(.object(["type": .string("back")]), expectedGeneration: gen3)
        XCTAssertEqual(session.activeScreen?.id, "s2")
        XCTAssertEqual(session.suppressedStaleActionCount, 2)

        // Stale choice tap must be rejected before mutating state or advancing.
        let acceptedStale = await session.tapChoice(
            groupName: "goal",
            value: "fit",
            selectMode: "one",
            options: ["fit"],
            advance: .object(["type": .string("navigate"), "screen": .string("s3")]),
            expectedGeneration: gen3
        )
        XCTAssertFalse(acceptedStale)
        XCTAssertEqual(session.activeScreen?.id, "s2")
        XCTAssertEqual(session.suppressedStaleActionCount, 3)
        XCTAssertNil(session.stateStore.choiceAnswer(for: "goal"))
    }

    @MainActor
    func testRedeemOfferCodeAndManageSubscriptionsSingleFlightLock() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "store-sheet-single-flight",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )
        var events: [ScreenEvent] = []
        var redeemCalls = 0
        var manageCalls = 0
        var redeemContinuation: CheckedContinuation<Bool, Never>?
        let redeemStarted = expectation(description: "redeem started")
        var manageContinuation: CheckedContinuation<Bool, Never>?
        let manageStarted = expectation(description: "manage started")

        let session = try ScreenPresentationSession(flow: flow, onEvent: { events.append($0) })
        let router = DefaultScreenActionRouter(
            session: session,
            offerCodePresenter: {
                redeemCalls += 1
                redeemStarted.fulfill()
                return await withCheckedContinuation { redeemContinuation = $0 }
            },
            manageSubscriptionsPresenter: {
                manageCalls += 1
                manageStarted.fulfill()
                return await withCheckedContinuation { manageContinuation = $0 }
            }
        )
        session.actionRouter = router

        let firstRedeem = Task { @MainActor in
            await session.dispatchAction(.object(["type": .string("redeemOfferCode")]), sourceNodeId: "btn-redeem")
        }
        await fulfillment(of: [redeemStarted], timeout: 1.0)
        XCTAssertTrue(session.inFlightNodeIds.contains("btn-redeem"))

        // Concurrent duplicate redeem and cross-sheet manage taps must be ignored while in flight.
        await session.dispatchAction(.object(["type": .string("redeemOfferCode")]), sourceNodeId: "btn-redeem")
        await session.dispatchAction(.object(["type": .string("manageSubscriptions")]), sourceNodeId: "btn-manage")
        XCTAssertEqual(redeemCalls, 1)
        XCTAssertEqual(manageCalls, 0)

        redeemContinuation?.resume(returning: false)
        await firstRedeem.value
        XCTAssertFalse(session.inFlightNodeIds.contains("btn-redeem"))
        XCTAssertEqual(events, [.offerCodeRedemptionRequested])

        // Once released, manageSubscriptions runs cleanly under the same single-flight lock.
        let firstManage = Task { @MainActor in
            await session.dispatchAction(.object(["type": .string("manageSubscriptions")]), sourceNodeId: "btn-manage")
        }
        await fulfillment(of: [manageStarted], timeout: 1.0)
        await session.dispatchAction(.object(["type": .string("manageSubscriptions")]), sourceNodeId: "btn-manage")
        XCTAssertEqual(manageCalls, 1)

        manageContinuation?.resume(returning: false)
        await firstManage.value
        XCTAssertFalse(session.inFlightNodeIds.contains("btn-manage"))
        XCTAssertEqual(events, [.offerCodeRedemptionRequested, .manageSubscriptionsRequested])
    }
}

private extension Result {
    var errorOrNil: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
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
