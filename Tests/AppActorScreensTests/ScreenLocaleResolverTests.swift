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

    func testRegionalFallbackPrecedesNextPreferredLocale() {
        let cases = [
            "es_MX": ["es-MX", "es-ES"],
            "es-419": ["es-419", "es-MX", "es-ES"],
            "fr-CA": ["fr-CA", "fr-FR"],
            "pt-PT": ["pt-PT", "pt-BR"],
            "en-GB": ["en-GB", "en-US"],
            "en-AU": ["en-AU", "en-US"],
            "en-CA": ["en-CA", "en-US"]
        ]
        for (locale, expected) in cases {
            XCTAssertEqual(ScreenLocaleResolver.canonicalCandidates(for: locale), expected)
            let resolved = ScreenLocaleResolver.resolve(
                preferredLocales: [locale, "tr-TR"], availableLanguages: [expected[1], "tr"]
            )
            XCTAssertEqual(resolved.language, expected[1])
        }
    }

    func testChineseScriptTakesPrecedenceOverRegion() {
        XCTAssertEqual(ScreenLocaleResolver.resolve("zh-Hans-TW").language, "zh-Hans")
        XCTAssertEqual(ScreenLocaleResolver.resolve("zh-Hant-CN").language, "zh-Hant")
    }

    func testFallbackForUnknownLanguage() {
        // Unknown locale with non-en-US sourceLanguage still strictly falls back to "en-US".
        XCTAssertEqual(
            ScreenLocaleResolver.resolve(preferredLocales: ["zz-ZZ"], availableLanguages: ["tr"]),
            ResolvedLocale(language: "en-US", direction: .ltr)
        )
    }
}
