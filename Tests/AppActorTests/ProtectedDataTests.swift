import XCTest
@testable import AppActor
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

@MainActor
final class ProtectedDataTests: XCTestCase {

    func testWaitReturnsRightAwayWhenAvailable() async {
        let isAvailable = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = isAvailable }
        AppActorProtectedData.isAvailable = { true }

        await AppActorProtectedData.waitUntilAvailable()
    }

    #if canImport(UIKit) && !os(watchOS)
    func testRecordedProbeReadsBackAsAvailable() {
        let probe = AppActorProtectedData.probeURL
        defer { try? FileManager.default.removeItem(at: probe) }
        AppActorProtectedData.recordFirstUnlockProbe()

        XCTAssertTrue(FileManager.default.fileExists(atPath: probe.path))
        XCTAssertTrue(AppActorProtectedData.isAvailable())
    }

    func testResetSupersedesConfigureWaitingForFirstUnlock() async throws {
        let saved = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = saved }
        var available = false
        var waiting = false
        AppActorProtectedData.isAvailable = { waiting = true; return available }
        let configure = Task { @MainActor in try await AppActor.configure(apiKey: "pk_waiting_for_unlock") }
        while !waiting { await Task.yield() }
        await AppActor.shared.reset()
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        try await configure.value
        XCTAssertNil(AppActor.shared.paymentConfig)
        await AppActor.shared.reset()
    }

    func testWaitResumesWhenProtectedDataBecomesAvailable() async {
        let isAvailable = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = isAvailable }
        var available = false
        AppActorProtectedData.isAvailable = { available }

        var finished = false
        let wait = Task { @MainActor in
            await AppActorProtectedData.waitUntilAvailable()
            finished = true
        }
        await Task.yield()
        XCTAssertFalse(finished)

        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await wait.value

        XCTAssertTrue(finished)
    }
    #endif
}
