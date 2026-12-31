import XCTest
import SwiftUI
import AppActorScreens
@testable @_spi(AppActorScreens) import AppActor
@testable import AppActorUI

final class ScreenRuntimeAndLocalizationTests: XCTestCase {
    // MARK: - Telemetry Flush Controller

    func testTelemetryFlushControllerLifecycleTransitions() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var modes: [ScreenTelemetryFlushController.FlushMode] = []
            func append(_ mode: ScreenTelemetryFlushController.FlushMode) {
                lock.withLock { modes.append(mode) }
            }
            func snapshot() -> [ScreenTelemetryFlushController.FlushMode] {
                lock.withLock { modes }
            }
        }

        let recorder = Recorder()
        let controller = ScreenTelemetryFlushController { mode in
            recorder.append(mode)
        }

        controller.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(recorder.snapshot(), [.respectBackoff], "Startup should trigger one backoff-respecting flush")

        // Initial satisfied callback must NOT flush.
        XCTAssertNil(controller.handleNetworkPathSatisfied(true))
        XCTAssertEqual(recorder.snapshot(), [.respectBackoff])

        // Unsatisfied -> satisfied triggers exactly one recovery flush.
        XCTAssertNil(controller.handleNetworkPathSatisfied(false))
        let recoveryTask = controller.handleNetworkPathSatisfied(true)
        XCTAssertNotNil(recoveryTask)
        await recoveryTask?.value
        XCTAssertEqual(recorder.snapshot(), [.respectBackoff, .networkRecovered])

        // Consecutive satisfied callback does NOT flush again.
        XCTAssertNil(controller.handleNetworkPathSatisfied(true))
        XCTAssertEqual(recorder.snapshot(), [.respectBackoff, .networkRecovered])

        // Background transition triggers a forced flush.
        let bgTask = controller.handleDidEnterBackground()
        XCTAssertNotNil(bgTask)
        await bgTask?.value
        XCTAssertEqual(recorder.snapshot(), [.respectBackoff, .networkRecovered, .force])

        // Stopped controller ignores further transitions.
        controller.stop()
        XCTAssertNil(controller.handleDidEnterBackground())
        XCTAssertNil(controller.handleNetworkPathSatisfied(false))
        XCTAssertNil(controller.handleNetworkPathSatisfied(true))
    }

    // MARK: - Dynamic Type Scaling

    func testLineHeightAndRichTextSpanScaleWithDynamicType() {
        // Explicit lineHeight scales proportionally with scaledFontSize / baseFontSize.
        let defaultLineHeight = ScreenTypography.effectiveLineHeight(
            scaledFontSize: 16,
            lineHeight: 24,
            lineHeightMultiplier: nil,
            baseFontSize: 16
        )
        let scaledLineHeight = ScreenTypography.effectiveLineHeight(
            scaledFontSize: 32,
            lineHeight: 24,
            lineHeightMultiplier: nil,
            baseFontSize: 16
        )
        XCTAssertEqual(defaultLineHeight, 24, accuracy: 0.01)
        XCTAssertEqual(scaledLineHeight, 48, accuracy: 0.01)

        let defaultSpacing = ScreenTypography.lineSpacing(
            scaledFontSize: 16,
            lineHeight: 24,
            lineHeightMultiplier: nil,
            baseFontSize: 16
        )
        let scaledSpacing = ScreenTypography.lineSpacing(
            scaledFontSize: 32,
            lineHeight: 24,
            lineHeightMultiplier: nil,
            baseFontSize: 16
        )
        let defaultNatural = ScreenTypography.naturalLineHeight(scaledFontSize: 16)
        let scaledNatural = ScreenTypography.naturalLineHeight(scaledFontSize: 32)
        XCTAssertEqual(defaultSpacing, max(0, 24 - defaultNatural), accuracy: 0.01)
        XCTAssertEqual(scaledSpacing, max(0, 48 - scaledNatural), accuracy: 0.01)
        XCTAssertEqual(scaledSpacing, defaultSpacing * 2, accuracy: 0.01)

        // RichText span with explicit fontSize scales even when parent baseSize is nil.
        let scaledSpan = ScreenRichTextView.resolvedScaledSpanSize(
            rawSpanSize: 22,
            baseSize: nil,
            scaledBaseSize: 34,
            scaleFactor: 2.0
        )
        XCTAssertEqual(scaledSpan ?? -1, 44, accuracy: 0.01)

        // Span without explicit fontSize and nil parent baseSize remains nil (uses native textStyle scaling).
        XCTAssertNil(
            ScreenRichTextView.resolvedScaledSpanSize(
                rawSpanSize: nil,
                baseSize: nil,
                scaledBaseSize: 34,
                scaleFactor: 2.0
            )
        )
    }

    @MainActor
    func testAsyncFlowDecodeFromPresentation() async throws {
        let data = Data("""
        {"schemaVersion":"1","compilerDigest":"test","minSdkVersion":"0.1.0","language":"tr",
         "id":"flow","entry":"first","screens":[{"id":"first","body":{"child":{"type":"Text"}}}]}
        """.utf8)
        let flow = try await AppActorUI.decodeFlow(data)
        XCTAssertEqual(flow.screen(withId: flow.entry)?.body?.child?.type, "Text")
    }

    // MARK: - Localization

    func testVoiceOverUsesScreenLanguageAndLocalizedWordOrder() {
        let labels = ScreenLocalizedStrings.voiceOver(language: "tr-TR")
        XCTAssertEqual(labels.loading, "Yükleniyor")
        XCTAssertEqual(labels.required, "Zorunlu")
        XCTAssertEqual(labels.invalid("E-posta"), "Geçersiz: E-posta")
        XCTAssertEqual(labels.tab(index: 2, count: 4), "4 sekmeden 2. sekme")
        XCTAssertEqual(labels.page(index: 1, count: 3), "3 sayfadan 1. sayfa")
        XCTAssertEqual(labels.expandHint, "Genişletmek için çift dokunun")
        XCTAssertEqual(labels.off, "Kapalı")
        XCTAssertEqual(ScreenLocalizedStrings.voiceOver(language: "zh-Hans-TW").pages, "页面")
        XCTAssertEqual(ScreenLocalizedStrings.voiceOver(language: "zh-Hant-CN").pages, "頁面")
        XCTAssertEqual(ScreenLocalizedStrings.voiceOver(language: "xx").tab(index: 1, count: 2), "Tab 1 of 2")
    }

    func testAdditionalLanguagesCoverValidationCheckoutAndVoiceOver() {
        for code in ["he", "ur", "uk", "id", "vi", "th", "cs", "ro", "el", "da", "fi", "no", "hu", "ms"] {
            XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage(code), code)
            XCTAssertNotEqual(ScreenLocalizedStrings.invalidEmail(language: code), ScreenLocalizedStrings.invalidEmail(language: "en"))
            XCTAssertNotEqual(ScreenLocalizedStrings.confirmPurchase(language: code), "Confirm Purchase")
            XCTAssertNotEqual(ScreenLocalizedStrings.voiceOver(language: code).pages, "Pages")
        }
    }

    func testLocalizedStringsAndValidatorMessages() {
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("tr-TR"), "tr")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("de-DE"), "de")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("ar-SA"), "ar")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("zh-TW"), "zh-Hant")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("zh-HK"), "zh-Hant")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("zh-CN"), "zh-Hans")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("pt-BR"), "pt")
        XCTAssertEqual(ScreenLocalizedStrings.normalizedLanguage("xx"), "en")

        let emailChecks = ScreenTextFieldChecks(inputType: "email", required: true)
        XCTAssertEqual(
            ScreenTextFieldValidator.errorMessage(for: emailChecks, problem: .invalid, label: nil, language: "tr-TR"),
            "Geçerli bir e-posta adresi girin."
        )
        XCTAssertEqual(
            ScreenTextFieldValidator.errorMessage(for: emailChecks, problem: .invalid, label: nil, language: "de-DE"),
            "Gib eine gültige E-Mail-Adresse ein."
        )
        XCTAssertEqual(
            ScreenTextFieldValidator.errorMessage(for: emailChecks, problem: .invalid, label: nil, language: "ar-SA"),
            "أدخل عنوان بريد إلكتروني صالحًا."
        )
        XCTAssertEqual(
            ScreenTextFieldValidator.errorMessage(for: emailChecks, problem: .invalid, label: nil, language: "zh-TW"),
            "請輸入有效的電子郵件地址。"
        )
        XCTAssertEqual(
            ScreenTextFieldValidator.errorMessage(for: emailChecks, problem: .invalid, label: nil, language: "xx"),
            "Enter a valid email address."
        )

        let terms = AppActorScreenPackageTerms(
            price: 9.99,
            displayPrice: "$9.99",
            currencyCode: "USD",
            subscriptionPeriod: AppActorSubscriptionPeriod(value: 1, unit: .month),
            introductoryOffer: AppActorSubscriptionOffer(
                id: nil,
                type: .introductory,
                paymentMode: .freeTrial,
                price: 0,
                localizedPriceString: "$0.00",
                period: AppActorSubscriptionPeriod(value: 1, unit: .week),
                periodCount: 1
            ),
            isEligibleForIntroOffer: true
        )
        let confirmation = ScreenPriceChangeConfirmation(
            packageKey: "pro",
            offeringKey: "default",
            packageName: "Pro",
            previousTerms: nil,
            liveTerms: terms,
            language: "tr-TR"
        )
        XCTAssertEqual(confirmation.title, "Satın Alma Koşullarını Onayla")
        XCTAssertTrue(confirmation.message.contains("1 ay başına"))
        XCTAssertTrue(confirmation.message.contains("ücretsiz deneme"))
        XCTAssertFalse(confirmation.message.contains("per 1 month"))
        XCTAssertFalse(confirmation.message.contains("freeTrial"))
        let fallbackMessage = ScreenPriceChangeConfirmation.describe(terms, language: "xx")
        XCTAssertTrue(fallbackMessage.contains("per 1 month"))
        XCTAssertTrue(fallbackMessage.contains("free trial"))
        XCTAssertEqual(ScreenLocalizedStrings.back(language: "de-DE"), "Zurück")
        XCTAssertEqual(ScreenLocalizedStrings.close(language: "zh-TW"), "關閉")
        XCTAssertEqual(ScreenLocalizedStrings.back(language: "xx"), "Back")

        // Verify cover intrinsic-height flag initializes cleanly without breaking defaults.
        let view = ScreenAsyncStaticImage(
            urlString: nil,
            contentMode: "cover",
            preserveIntrinsicSizeWhenCover: true
        ) {
            EmptyView()
        }
        XCTAssertTrue(view.preserveIntrinsicSizeWhenCover)
    }
}
