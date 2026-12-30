import XCTest
@testable import AppActorScreens

final class ScreenLocaleResolverTests: XCTestCase {
    func testClosedTableMatchesExactFiftyLanguagesAndThreeRTL() {
        XCTAssertEqual(ScreenLocaleResolver.supportedLanguages.count, 50)
        let rtl = ScreenLocaleResolver.directionsByLanguage.filter { $0.value == .rtl }.map(\.key).sorted()
        XCTAssertEqual(rtl, ["ar", "he", "ur"])
        XCTAssertEqual(ScreenLocaleResolver.defaultLanguage, "en-US")
    }

    func testCanonicalResolutionRules() {
        let all = ScreenLocaleResolver.supportedLanguages

        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["pt_PT"], availableLanguages: all), ResolvedLocale(language: "pt-PT", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["de-AT"], availableLanguages: all), ResolvedLocale(language: "de", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["nb-NO"], availableLanguages: all), ResolvedLocale(language: "no", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["zh-CN"], availableLanguages: all), ResolvedLocale(language: "zh-Hans", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["zh-SG"], availableLanguages: all), ResolvedLocale(language: "zh-Hans", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["zh-TW"], availableLanguages: all), ResolvedLocale(language: "zh-Hant", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["zh-HK"], availableLanguages: all), ResolvedLocale(language: "zh-Hant", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["en"], availableLanguages: all), ResolvedLocale(language: "en-US", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["es"], availableLanguages: all), ResolvedLocale(language: "es-ES", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["fr"], availableLanguages: all), ResolvedLocale(language: "fr-FR", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["pt"], availableLanguages: all), ResolvedLocale(language: "pt-BR", direction: .ltr))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["ar-SA"], availableLanguages: all), ResolvedLocale(language: "ar", direction: .rtl))
        XCTAssertEqual(ScreenLocaleResolver.resolve(preferredLocales: ["xx-YY"], availableLanguages: ["tr", "en-US"]), ResolvedLocale(language: "en-US", direction: .ltr))
    }

    func testRespectsAvailableLanguagesWithoutCrossRegionSubstitution() {
        // Distinct English store variant unavailable -> falls through to second preferred locale ("tr"), never "en-GB" -> "en-US" ahead of "tr".
        XCTAssertEqual(
            ScreenLocaleResolver.resolve(preferredLocales: ["en-GB", "tr-TR"], availableLanguages: ["en-US", "tr"]),
            ResolvedLocale(language: "tr", direction: .ltr)
        )
        // Unknown locale with non-en-US sourceLanguage still strictly falls back to "en-US".
        XCTAssertEqual(
            ScreenLocaleResolver.resolve(preferredLocales: ["zz-ZZ"], availableLanguages: ["tr"]),
            ResolvedLocale(language: "en-US", direction: .ltr)
        )
    }
}
