import XCTest
@testable @_spi(AppActorScreens) import AppActor
@testable @_spi(AppActorScreens) import AppActorScreens
@testable @_spi(AppActorScreens) import AppActorUI

final class PreviewEntryPointTests: XCTestCase {
    func testExtractPreviewToken() {
        XCTAssertEqual(
            AppActorUI.extractPreviewToken(from: "appactor://screen-preview?token=spt1.app.tok&appId=app_1&env=sandbox&lang=en"),
            "spt1.app.tok"
        )
        XCTAssertEqual(
            AppActorUI.extractPreviewToken(from: "appactor://screen-preview?token=%20%20&token=spt1.second"),
            "spt1.second"
        )
        XCTAssertEqual(
            AppActorUI.extractPreviewToken(from: "https://api.appactor.test/v1/screens/preview?token=spt1.https.tok"),
            "spt1.https.tok"
        )
        XCTAssertEqual(
            AppActorUI.extractPreviewToken(from: "https://api.appactor.test/preview#token=spt1.frag.tok&env=sandbox"),
            "spt1.frag.tok"
        )
        XCTAssertEqual(
            AppActorUI.extractPreviewToken(from: "https://api.appactor.test/preview#token=spt1.a%26b&env=sandbox"),
            "spt1.a&b"
        )
        XCTAssertEqual(
            AppActorUI.extractPreviewToken(from: "  spt1.raw.tok \n"),
            "spt1.raw.tok"
        )

        XCTAssertNil(AppActorUI.extractPreviewToken(from: "https://api.appactor.test/v1/screens/preview?foo=bar"))
        XCTAssertNil(AppActorUI.extractPreviewToken(from: "appactor://screen-preview?token=%20%20"))
        XCTAssertNil(AppActorUI.extractPreviewToken(from: "not-a-valid://[broken"))
        XCTAssertNil(AppActorUI.extractPreviewToken(from: ""))
        XCTAssertNil(AppActorUI.extractPreviewToken(from: "   \n\t "))
    }

    @MainActor
    func testResetRejectsLatePreviewWithoutCancellingNextPreview() {
        let ui = AppActorUI(configurationProvider: { nil })
        let scheduler = ui.preloadScheduler
        let previous = scheduler.beginHighPriorityOperation()
        XCTAssertTrue(ui.canContinuePreview(previous))
        ui.reset()
        XCTAssertFalse(ui.canContinuePreview(previous))
        let next = scheduler.beginHighPriorityOperation()
        XCTAssertFalse(ui.canContinuePreview(previous))
        XCTAssertTrue(ui.canContinuePreview(next))
        scheduler.cancelHighPriorityOperation(token: next)
        XCTAssertFalse(ui.canContinuePreview(next))
    }

    @MainActor
    func testPreparePreviewRejectsInvalidURLAndIsolatedSessionEmitsZeroImpression() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorPreviewTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ui = AppActorUI(configurationProvider: { nil })
        ui.configure(ScreenRuntimeConfiguration(environment: .sandbox, storageBaseDirectory: tempDir))

        let missingTokenDeepLink = await ui.preparePreviewSession(tokenOrURL: "appactor://screen-preview?env=sandbox")
        guard case .failure(.failed("Invalid preview token or URL.")) = missingTokenDeepLink else {
            return XCTFail("Expected invalid preview URL error, got \(missingTokenDeepLink)")
        }

        let missingTokenHTTPS = await ui.preparePreviewSession(tokenOrURL: "https://api.appactor.test/v1/screens/preview")
        guard case .failure(.failed("Invalid preview token or URL.")) = missingTokenHTTPS else {
            return XCTFail("Expected invalid preview URL error, got \(missingTokenHTTPS)")
        }

        let brokenURL = await ui.preparePreviewSession(tokenOrURL: "not-a-valid://[broken")
        guard case .failure(.failed("Invalid preview token or URL.")) = brokenURL else {
            return XCTFail("Expected invalid preview URL error, got \(brokenURL)")
        }

        let unconfigured = await ui.preparePreviewSession(tokenOrURL: "spt1.valid.token")
        guard case .failure(.notConfigured) = unconfigured else {
            return XCTFail("Expected notConfigured error, got \(unconfigured)")
        }

        // Confirm isolated preview sessions carry no PreparedPresentation (no telemetry, frequency, split, or screenContext).
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "preview-isolation",
            language: "en",
            direction: .ltr,
            entry: "root",
            screens: [ResolvedScreen(id: "root", presentation: .fullscreen)]
        )
        let session = try ScreenPresentationSession(flow: flow, preparedPresentation: nil)
        XCTAssertNil(session.preparedPresentation)
        XCTAssertNil(ui.telemetryQueue)
        session.setVisible(true)
        let committed = await session.commitFirstVisibleFrame()
        XCTAssertTrue(committed)
        XCTAssertTrue(session.hasCommittedImpression)
        await session.dismiss()
        XCTAssertTrue(session.isDismissed)
    }
}
