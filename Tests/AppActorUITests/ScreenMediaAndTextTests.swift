import XCTest
import SwiftUI
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import AppActorScreens
@testable import AppActorUI

final class ScreenMediaAndTextTests: XCTestCase {
    // MARK: - 1. All 210 Tabler Icons Parse to Valid Non-Empty CGPaths

    func testAll210TablerIconsParseToValidNonEmptyCGPaths() throws {
        let iconsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/icons.xml")
        let data = try Data(contentsOf: iconsURL)

        let collector = IconGlyphXMLCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        XCTAssertTrue(parser.parse(), "Failed to parse icons.xml: \(parser.parserError?.localizedDescription ?? "unknown")")
        XCTAssertEqual(collector.glyphs.count, 210, "Expected all 210 Tabler glyphs in icons.xml")

        var arcGlyphCount = 0
        var dotGlyphCount = 0
        let cache = SVGPathCache()

        for glyph in collector.glyphs {
            if glyph.path.contains("a") || glyph.path.contains("A") { arcGlyphCount += 1 }
            if glyph.path.contains(".01") { dotGlyphCount += 1 }

            let cgPath = cache.path(for: glyph.path)
            XCTAssertFalse(cgPath.isEmpty, "Glyph '\(glyph.name)' produced empty CGPath")
            let bounds = cgPath.boundingBoxOfPath
            XCTAssertFalse(bounds.isNull, "Glyph '\(glyph.name)' produced null bounding box")
            XCTAssertTrue(
                bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite,
                "Glyph '\(glyph.name)' produced non-finite bounds: \(bounds)"
            )
            XCTAssertTrue(bounds.width > 0 || bounds.height > 0, "Glyph '\(glyph.name)' collapsed to zero size")
            // Confirm cache returns identical object on second fetch.
            XCTAssertTrue(cache.path(for: glyph.path) === cgPath)
        }

        XCTAssertGreaterThan(arcGlyphCount, 0)
        XCTAssertGreaterThan(dotGlyphCount, 0)

        // Tight-packed arc flags + scientific notation smoke check.
        let compactArc = SVGPathParser.parse("M10 10a1e0 1 0 102 0")
        XCTAssertFalse(compactArc.isEmpty)
        XCTAssertFalse(compactArc.boundingBoxOfPath.isNull)
    }

    // MARK: - 2. Text Segments, StoreWords, Fallback, RichText Spans & TimelineItem.drawnFor

    func testMonthlySavingsCompareOnlyMatchingCurrencies() {
        func package(_ code: String, _ price: Double) -> ScreenPackageSummary {
            ScreenPackageSummary(id: code, name: code, priceString: "10", priceAmount: price,
                                 currencyCode: code, periodUnit: .month, periodCount: 1)
        }
        let target = package("usd", 10)
        let rates = ScreenPackageSummary.dearestPerMonth(in: [
            target, package("USD", 20), package("JPY", 3000), package(" ", 50),
            package("USD", .infinity), package("EUR", -1)
        ])
        XCTAssertEqual(rates, ["USD": 20, "JPY": 3000])
        let vars = target.resolvedVariables(storeWords: nil, language: "en-US", dearestPerMonth: rates[target.currencyCode])
        XCTAssertEqual(vars["discount"], "50%")
        XCTAssertEqual(vars["comparePrice"], "$20.00")
    }

    func testPriceUsesStorefrontSymbolThenScreenLocaleAndNeverInventsMissingCurrency() {
        func variables(_ code: String, _ price: String, _ language: String) -> [String: String] {
            ScreenPackageSummary(id: "m", name: "Month", priceString: price, priceAmount: 10,
                                 currencyCode: code, periodUnit: .month, periodCount: 1)
                .resolvedVariables(storeWords: nil, language: language)
        }
        let unknown = variables("", "10", "en-US")
        XCTAssertNil(unknown["currencySymbol"])
        XCTAssertNil(unknown["pricePerMonth"])
        let storefront = variables("USD", "10,00 US$", "en-US")
        XCTAssertEqual(storefront["currencySymbol"], "US$")
        XCTAssertEqual(storefront["pricePerMonth"], "US$10.00")
        XCTAssertEqual(variables("CAD", "10", "en-CA")["currencySymbol"], "$")
        XCTAssertEqual(variables("CAD", "10", "en-US")["currencySymbol"], "CA$")
    }

    func testTextSegmentsStoreWordsFallbackAndTurkishCase() {
        let turkishWords = StoreWords(
            date: ["{day} Ocak", "{day} Şubat", "{day} Mart", "{day} Nisan", "{day} Mayıs", "{day} Haziran",
                   "{day} Temmuz", "{day} Ağustos", "{day} Eylül", "{day} Ekim", "{day} Kasım", "{day} Aralık"],
            digits: "0123456789",
            free: "ücretsiz",
            percent: "%{value}",
            plural: "one",
            pricePerPeriod: "{price} / {period}",
            day: StoreWordUnit(forms: ["bare": "gün", "one": "{count} gün", "other": "{count} gün"]),
            week: StoreWordUnit(forms: ["bare": "hafta", "one": "{count} hafta", "other": "{count} hafta"]),
            month: StoreWordUnit(forms: ["bare": "ay", "one": "{count} ay", "other": "{count} ay"]),
            year: StoreWordUnit(forms: ["bare": "yıl", "one": "{count} yıl", "other": "{count} yıl"])
        )

        let packages = [
            ScreenPackageSummary(
                id: "annual",
                name: "Yıllık",
                priceString: "₺499",
                priceAmount: 499,
                currencyCode: "TRY",
                currencySymbol: "₺",
                periodUnit: .year,
                periodCount: 1,
                introOfferUnit: .day,
                introOfferCount: 7,
                isTrial: true
            ),
            ScreenPackageSummary(
                id: "monthly",
                name: "Aylık",
                priceString: "₺59",
                priceAmount: 59,
                currencyCode: "TRY",
                currencySymbol: "₺",
                periodUnit: .month,
                periodCount: 1
            )
        ]

        let dearest = ScreenPackageSummary.dearestPerMonth(in: packages)["TRY"]
        let today = DateComponents(year: 2026, month: 1, day: 31)
        let vars = packages[0].resolvedVariables(
            storeWords: turkishWords,
            language: "tr",
            dearestPerMonth: dearest,
            today: today
        )
        XCTAssertEqual(vars["period"], "yıl")
        XCTAssertEqual(vars["offerPeriod"], "7 gün")
        XCTAssertEqual(vars["offerDays"], "7")
        XCTAssertEqual(vars["offerPrice"], "ücretsiz")
        XCTAssertEqual(vars["offerEndDate"], "7 Şubat")
        XCTAssertEqual(vars["pricePerPeriod"], "₺499 / yıl")
        XCTAssertEqual(vars["discount"], "%29") // floor(100 * (1 - (499/12)/59)) = 29

        // Month-end clamping: 1 month from Jan 31 lands on Feb 28 (non-leap year 2026).
        XCTAssertEqual(
            ScreenPackageSummary.formatOfferEndDate(start: today, unit: .month, count: 1, storeWords: turkishWords),
            "28 Şubat"
        )

        // Primary text resolves when variable present; falls back when partial variable missing.
        let textNode = ScreenNode(
            type: "Text",
            properties: [
                "text": .array([
                    .object(["type": .string("variable"), "name": .string("offerPeriod"), "package": .null]),
                    .object(["type": .string("literal"), "value": .string(" ücretsiz")])
                ]),
                "fallbackText": .array([
                    .object(["type": .string("literal"), "value": .string("Satın al · ")]),
                    .object(["type": .string("variable"), "name": .string("price"), "package": .null])
                ]),
                "textCase": .string("uppercase")
            ]
        )
        let withOffer = ScreenTextValueResolver.resolveText(
            node: textNode,
            language: "tr",
            variableLookup: { _, name in vars[name] },
            fieldLookup: { _ in nil },
            stateLookup: { _ in nil }
        )
        XCTAssertEqual(withOffer, "7 GÜN ÜCRETSİZ")

        let noOffer = ScreenTextValueResolver.resolveText(
            node: textNode,
            language: "tr",
            variableLookup: { _, name in name == "price" ? "₺499" : nil },
            fieldLookup: { _ in nil },
            stateLookup: { _ in nil }
        )
        XCTAssertEqual(noOffer, "SATIN AL · ₺499")

        // Turkish dotted/dotless casing obeys model language.
        XCTAssertEqual(ScreenTextValueResolver.applyTextCase("iI", textCase: "uppercase", language: "tr"), "İI")
        XCTAssertEqual(ScreenTextValueResolver.applyTextCase("iI", textCase: "lowercase", language: "tr"), "iı")
    }

    func testRichTextSpansAndTimelineItemDrawnForVisibility() {
        let richNode = ScreenNode(
            type: "RichText",
            properties: [
                "decoration": .string("underline"),
                "spans": .array([
                    .object(["text": .string("Hello "), "decoration": .string("none")]),
                    .object([
                        "text": .array([
                            .object(["type": .string("field"), "name": .string("name")]),
                            .object(["type": .string("literal"), "value": .string("Terms")])
                        ]),
                        "link": .string("https://example.com/terms")
                    ]),
                    .object([
                        "text": .array([.object(["type": .string("variable"), "name": .string("offerPrice")])])
                    ]),
                    .object([
                        "text": .string("bad-link"),
                        "link": .string("javascript:alert(1)")
                    ])
                ])
            ]
        )
        let spans = ScreenTextValueResolver.resolveRichTextSpans(
            node: richNode,
            language: "en",
            variableLookup: { _, _ in nil }, // drops offerPrice span only
            fieldLookup: { _ in "  " }, // skipped inside span without dropping "Terms"
            stateLookup: { _ in nil }
        )
        XCTAssertEqual(spans.count, 3)
        XCTAssertEqual(spans[0].decoration, "none")
        XCTAssertEqual(spans[1].text, "Terms")
        XCTAssertEqual(spans[1].linkURL?.absoluteString, "https://example.com/terms")
        XCTAssertNil(spans[2].linkURL) // non-HTTPS rejected

        let offerPkg = ScreenPackageSummary(
            id: "annual",
            name: "Annual",
            priceString: "$49",
            periodUnit: .year,
            periodCount: 1,
            introOfferUnit: .day,
            introOfferCount: 7,
            isTrial: true
        )
        let plainPkg = ScreenPackageSummary(
            id: "monthly",
            name: "Monthly",
            priceString: "$9",
            periodUnit: .month,
            periodCount: 1
        )

        // Nil package hides BOTH `offer` and `noOffer`.
        XCTAssertTrue(TimelineVisibility.isItemVisible(drawnFor: nil, selectedPackage: nil))
        XCTAssertFalse(TimelineVisibility.isItemVisible(drawnFor: "offer", selectedPackage: nil))
        XCTAssertFalse(TimelineVisibility.isItemVisible(drawnFor: "noOffer", selectedPackage: nil))

        XCTAssertTrue(TimelineVisibility.isItemVisible(drawnFor: "offer", selectedPackage: offerPkg))
        XCTAssertFalse(TimelineVisibility.isItemVisible(drawnFor: "noOffer", selectedPackage: offerPkg))
        XCTAssertFalse(TimelineVisibility.isItemVisible(drawnFor: "offer", selectedPackage: plainPkg))
        XCTAssertTrue(TimelineVisibility.isItemVisible(drawnFor: "noOffer", selectedPackage: plainPkg))
    }

    // MARK: - 3. Image Loader GIF Rejection, Downsampling Math & Cache/Deduplication

    func testImageLoaderRejectsGIFDownsamplesAndDeduplicates() async throws {
        // GIF rejection: extension, MIME (with charset), magic bytes, data URI.
        XCTAssertTrue(ScreenImageValidation.isRejectedGIF(url: URL(string: "https://cdn.example.com/anim.GIF?v=2")))
        XCTAssertTrue(ScreenImageValidation.isRejectedGIF(url: URL(string: "data:image/gif;base64,R0lGODlh")))
        XCTAssertTrue(ScreenImageValidation.isRejectedGIF(mimeType: "image/gif; charset=binary"))
        XCTAssertTrue(ScreenImageValidation.isRejectedGIF(data: Data("GIF89a\u{01}\u{00}".utf8)))
        XCTAssertTrue(ScreenImageValidation.isRejectedGIF(data: Data("GIF87a\u{01}\u{00}".utf8)))
        XCTAssertFalse(ScreenImageValidation.isSupportedStaticFormat(data: Data("GIF89a\u{01}\u{00}\u{01}\u{00}".utf8)))

        // Downsampling math.
        XCTAssertEqual(ScreenImageValidation.targetMaxPixelSize(pointSize: CGSize(width: 120, height: 80), scale: 3), 360)
        XCTAssertEqual(ScreenImageValidation.targetMaxPixelSize(pointSize: .zero, scale: 2), 1024)
        XCTAssertEqual(ScreenImageValidation.targetMaxPixelSize(pointSize: CGSize(width: 5000, height: 100), scale: 2), 4096)

        // Generate real 300x200 PNG bytes & confirm ImageIO thumbnail downsampling.
        let largePNG = try XCTUnwrap(makeTestPNGData(width: 300, height: 200))
        XCTAssertTrue(ScreenImageValidation.isSupportedStaticFormat(data: largePNG))
        let thumb = try XCTUnwrap(ScreenImageValidation.downsampleImage(data: largePNG, maxPixelSize: 128))
        XCTAssertLessThanOrEqual(max(thumb.width, thumb.height), 128)

        // Configure URLProtocol mock session to verify MIME/magic rejection + dedup + cache hit.
        StubImageURLProtocol.reset()
        StubImageURLProtocol.register(
            url: URL(string: "https://mock.appactor.test/hero.png")!,
            mimeType: "image/png",
            data: largePNG,
            delay: 0.05
        )
        StubImageURLProtocol.register(
            url: URL(string: "https://mock.appactor.test/disguised.png")!,
            mimeType: "image/gif",
            data: largePNG
        )
        StubImageURLProtocol.register(
            url: URL(string: "https://mock.appactor.test/magic-gif.png")!,
            mimeType: "image/png",
            data: Data("GIF89a\u{01}\u{00}\u{01}\u{00}\u{00}\u{00}\u{00};".utf8)
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubImageURLProtocol.self]
        let loader = ScreenImageLoader(urlSession: URLSession(configuration: config))

        // Rejected GIF responses return nil cleanly.
        let mimeRejected = await loader.loadImage(from: URL(string: "https://mock.appactor.test/disguised.png")!, maxPixelSize: 128)
        let magicRejected = await loader.loadImage(from: URL(string: "https://mock.appactor.test/magic-gif.png")!, maxPixelSize: 128)
        XCTAssertNil(mimeRejected)
        XCTAssertNil(magicRejected)

        // Concurrent identical requests deduplicate to exactly 1 network call; subsequent read hits memory cache.
        let heroURL = URL(string: "https://mock.appactor.test/hero.png")!
        async let imgA = loader.loadImage(from: heroURL, maxPixelSize: 128)
        async let imgB = loader.loadImage(from: heroURL, maxPixelSize: 128)
        let (resA, resB) = await (imgA, imgB)
        XCTAssertNotNil(resA)
        XCTAssertNotNil(resB)
        XCTAssertEqual(StubImageURLProtocol.requestCount(for: heroURL), 1)

        let cached = await loader.loadImage(from: heroURL, maxPixelSize: 128)
        XCTAssertNotNil(cached)
        XCTAssertEqual(StubImageURLProtocol.requestCount(for: heroURL), 1)

        // Preloading at 2048px makes a 300x200 image hit synchronously for any larger measured bucket (0 extra requests).
        let preloadURL = URL(string: "https://mock.appactor.test/preloaded-hero.png")!
        StubImageURLProtocol.register(url: preloadURL, mimeType: "image/png", data: largePNG)
        await loader.prefetch(urls: [preloadURL], maxConcurrency: 2, maxPixelSize: 2048)
        XCTAssertEqual(StubImageURLProtocol.requestCount(for: preloadURL), 1)

        let syncHit = loader.cachedImageSync(for: preloadURL, maxPixelSize: 2560)
        XCTAssertNotNil(syncHit, "Preloaded image must be synchronously available on Frame 0")
        XCTAssertEqual(syncHit?.exactOrLarger, true, "Image smaller than preload cap should reuse without re-fetch")
        let upgraded = await loader.loadImage(from: preloadURL, maxPixelSize: 2560)
        XCTAssertNotNil(upgraded)
        XCTAssertEqual(StubImageURLProtocol.requestCount(for: preloadURL), 1)
    }

    func testImageLoaderWaiterCancellationSafetyAndHardCaps() async throws {
        let png = try XCTUnwrap(makeTestPNGData(width: 64, height: 64))
        StubImageURLProtocol.reset()

        // 1. Oversized data: URI rejected before base64 decoding.
        let oversizedPayload = String(repeating: "A", count: ScreenImageValidation.maxDataURIBase64Length + 4)
        let oversizedURI = try XCTUnwrap(URL(string: "data:image/png;base64,\(oversizedPayload)"))
        XCTAssertNil(ScreenImageValidation.decodeStaticDataURI(oversizedURI))

        // 2. HTTP scheme policy: HTTPS allowed, plain HTTP rejected unless allowInsecureLocalhost + loopback.
        XCTAssertTrue(ScreenImageValidation.isAllowedImageURL(URL(string: "https://cdn.example.com/a.png")!))
        XCTAssertFalse(ScreenImageValidation.isAllowedImageURL(URL(string: "http://cdn.example.com/a.png")!))
        XCTAssertFalse(ScreenImageValidation.isAllowedImageURL(URL(string: "http://127.0.0.1:8080/a.png")!, allowInsecureLocalhost: false))
        XCTAssertTrue(ScreenImageValidation.isAllowedImageURL(URL(string: "http://127.0.0.1:8080/a.png")!, allowInsecureLocalhost: true))
        XCTAssertTrue(ScreenImageValidation.isAllowedImageURL(URL(string: "http://localhost:8080/a.png")!, allowInsecureLocalhost: true))
        XCTAssertFalse(ScreenImageValidation.isAllowedImageURL(URL(string: "http://cdn.example.com/a.png")!, allowInsecureLocalhost: true))

        // 3. Hard 12 MB HTTP cap (streaming chunks without Content-Length).
        let hugeURL = URL(string: "https://mock.appactor.test/too-big.png")!
        let redirectGIFURL = URL(string: "https://mock.appactor.test/redir-start.png")!
        let gifTargetURL = URL(string: "https://mock.appactor.test/redir-final.gif")!
        StubImageURLProtocol.register(
            url: hugeURL,
            mimeType: "image/png",
            data: png,
            chunkCount: 13,
            chunkSize: 1024 * 1024,
            omitContentLength: true
        )
        StubImageURLProtocol.register(
            url: redirectGIFURL,
            mimeType: "image/png",
            data: png,
            redirectTo: gifTargetURL
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubImageURLProtocol.self]
        let loader = ScreenImageLoader(urlSession: URLSession(configuration: config))

        let hugeResult = await loader.loadImage(from: hugeURL, maxPixelSize: 128)
        XCTAssertNil(hugeResult)

        let redirectResult = await loader.loadImage(from: redirectGIFURL, maxPixelSize: 128)
        XCTAssertNil(redirectResult)
        XCTAssertEqual(StubImageURLProtocol.requestCount(for: gifTargetURL), 0)

        // 4. Cancelling one waiter keeps sibling alive; cancelling sole waiter never cancels a replacement entry.
        let sharedURL = URL(string: "https://mock.appactor.test/shared.png")!
        StubImageURLProtocol.register(url: sharedURL, mimeType: "image/png", data: png, delay: 0.12)
        let waiterA = Task { await loader.loadImage(from: sharedURL, maxPixelSize: 128) }
        let waiterB = Task { await loader.loadImage(from: sharedURL, maxPixelSize: 128) }
        try await Task.sleep(nanoseconds: 20_000_000)
        waiterA.cancel()
        let resultB = await waiterB.value
        _ = await waiterA.value
        XCTAssertNotNil(resultB)
        XCTAssertEqual(StubImageURLProtocol.requestCount(for: sharedURL), 1)

        let replaceURL = URL(string: "https://mock.appactor.test/replace.png")!
        StubImageURLProtocol.register(url: replaceURL, mimeType: "image/png", data: png, delay: 0.08)
        let firstTask = Task { await loader.loadImage(from: replaceURL, maxPixelSize: 128) }
        try await Task.sleep(nanoseconds: 15_000_000)
        firstTask.cancel()
        let replacementTask = Task { await loader.loadImage(from: replaceURL, maxPixelSize: 128) }
        _ = await firstTask.value
        let replacementImage = await replacementTask.value
        XCTAssertNotNil(replacementImage)
    }

    // MARK: - 4. Video Reduce Motion, Playback Pause & Non-Looping Completion Policy

    func testOnlyEligibleVideoContentCanCreatePlayers() {
        func creates(active: Bool, screen: Bool) -> Bool {
            ScreenVideoPolicy.shouldCreatePlayer(
                source: "https://example.org/video.mp4", reduceMotion: false, isMounted: true,
                isContentActive: active, isActiveScreen: screen, hasFailed: false
            )
        }
        XCTAssertFalse(creates(active: false, screen: true))
        XCTAssertFalse(creates(active: true, screen: false))
        XCTAssertTrue(creates(active: true, screen: true))
        XCTAssertEqual((0..<6).filter { ScreenCarouselMath.isNeighbor($0, of: 2, count: 6, loop: false) }, [1, 3])
        XCTAssertEqual((0..<6).filter { ScreenCarouselMath.isNeighbor($0, of: 0, count: 6, loop: true) }, [1, 5])
    }

    func testVideoAudioSessionRestoresOnlyItsOwnChangeAfterLastPlayer() {
        let solo = ScreenVideoPolicy.soloAmbientCategoryRawValue
        let ambient = ScreenVideoPolicy.ambientCategoryRawValue
        var category = solo
        var writes: [String] = []
        let session = ScreenVideoAudioSession(category: { category }, setCategory: {
            category = $0
            writes.append($0)
        })
        session.acquire()
        session.acquire()
        session.release()
        XCTAssertEqual(writes, [ambient])
        session.release()
        XCTAssertEqual(writes, [ambient, solo])

        session.acquire()
        category = "hostPlayback"
        session.release()
        XCTAssertEqual(category, "hostPlayback")
        category = ambient
        session.acquire()
        session.release()
        XCTAssertEqual(writes, [ambient, solo, ambient])
    }

    func testVideoPolicySuppressesPlaybackUnderReduceMotion() {
        let validURL = "https://cdn.example.com/hero.mp4"
        // Creation stays enabled when mounted with a valid URL even if transiently backgrounded/covered/off-viewport.
        XCTAssertTrue(ScreenVideoPolicy.shouldCreatePlayer(source: validURL, reduceMotion: false, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: validURL, reduceMotion: true, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: validURL, reduceMotion: false, isMounted: false, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: validURL, reduceMotion: false, isMounted: true, hasFailed: true))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: "file:///tmp/bad.mp4", reduceMotion: false, isMounted: true, hasFailed: false))

        XCTAssertTrue(
            ScreenVideoPolicy.shouldPlay(
                source: validURL,
                reduceMotion: false,
                isVisible: true,
                isActiveScreen: true,
                isBackgrounded: false,
                isCovered: false,
                isInViewport: true,
                hasFailed: false
            )
        )
        // Backgrounded, covered, off-viewport, non-top screen (e.g. behind bottomSheet), Reduce Motion, or failed pause playback.
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: validURL, reduceMotion: true, isVisible: true, isActiveScreen: true, isBackgrounded: false, isCovered: false, isInViewport: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: validURL, reduceMotion: false, isVisible: true, isActiveScreen: false, isBackgrounded: false, isCovered: false, isInViewport: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: validURL, reduceMotion: false, isVisible: true, isActiveScreen: true, isBackgrounded: true, isCovered: false, isInViewport: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: validURL, reduceMotion: false, isVisible: true, isActiveScreen: true, isBackgrounded: false, isCovered: true, isInViewport: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: validURL, reduceMotion: false, isVisible: true, isActiveScreen: true, isBackgrounded: false, isCovered: false, isInViewport: false, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: validURL, reduceMotion: false, isVisible: true, isActiveScreen: true, isBackgrounded: false, isCovered: false, isInViewport: true, hasFailed: true))

        // Non-looping completed clips preserve final frame instead of restarting.
        XCTAssertFalse(ScreenVideoPolicy.shouldResumePlayback(loop: false, didComplete: true))
        XCTAssertTrue(ScreenVideoPolicy.shouldResumePlayback(loop: false, didComplete: false))
        XCTAssertTrue(ScreenVideoPolicy.shouldResumePlayback(loop: true, didComplete: true))

        XCTAssertEqual(ScreenVideoPolicy.videoGravityName(for: "cover"), "resizeAspectFill")
        XCTAssertEqual(ScreenVideoPolicy.videoGravityName(for: "contain"), "resizeAspect")
        XCTAssertEqual(ScreenVideoPolicy.videoGravityName(for: "stretch"), "resize")
    }

    func testVideoPolicyReduceMotionOverrideAndHTTPSParity() {
        let httpsURL = "https://cdn.example.com/hero.mp4"
        let publicHTTPURL = "http://cdn.example.com/hero.mp4"
        let loopbackIP = "http://127.0.0.1:8080/hero.mp4"
        let loopbackHost = "http://localhost:8080/hero.mp4"

        // Override takes precedence over system Reduce Motion.
        let forcedOn = ScreenVideoPolicy.effectiveReduceMotion(override: true, system: false)
        let forcedOff = ScreenVideoPolicy.effectiveReduceMotion(override: false, system: true)
        let fallbackSystem = ScreenVideoPolicy.effectiveReduceMotion(override: nil, system: true)
        XCTAssertTrue(forcedOn)
        XCTAssertFalse(forcedOff)
        XCTAssertTrue(fallbackSystem)
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: httpsURL, reduceMotion: forcedOn, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: httpsURL, reduceMotion: forcedOn, isVisible: true, isBackgrounded: false, isCovered: false, isInViewport: true, hasFailed: false))
        XCTAssertTrue(ScreenVideoPolicy.shouldCreatePlayer(source: httpsURL, reduceMotion: forcedOff, isMounted: true, hasFailed: false))

        // HTTPS parity matches ScreenImageValidation.isAllowedImageURL.
        XCTAssertTrue(ScreenVideoPolicy.shouldCreatePlayer(source: httpsURL, reduceMotion: false, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: "https:///no-host.mp4", reduceMotion: false, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: publicHTTPURL, reduceMotion: false, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: publicHTTPURL, reduceMotion: false, isMounted: true, hasFailed: false, allowInsecureLocalhost: true))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: loopbackIP, reduceMotion: false, isMounted: true, hasFailed: false))
        XCTAssertFalse(ScreenVideoPolicy.shouldCreatePlayer(source: loopbackHost, reduceMotion: false, isMounted: true, hasFailed: false))
        XCTAssertTrue(ScreenVideoPolicy.shouldCreatePlayer(source: loopbackIP, reduceMotion: false, isMounted: true, hasFailed: false, allowInsecureLocalhost: true))
        XCTAssertTrue(ScreenVideoPolicy.shouldCreatePlayer(source: loopbackHost, reduceMotion: false, isMounted: true, hasFailed: false, allowInsecureLocalhost: true))
        XCTAssertTrue(ScreenVideoPolicy.shouldPlay(source: loopbackIP, reduceMotion: false, isVisible: true, isBackgrounded: false, isCovered: false, isInViewport: true, hasFailed: false, allowInsecureLocalhost: true))
        XCTAssertFalse(ScreenVideoPolicy.shouldPlay(source: loopbackIP, reduceMotion: false, isVisible: true, isBackgrounded: false, isCovered: false, isInViewport: true, hasFailed: false, allowInsecureLocalhost: false))
    }

    // MARK: - 5. Custom Font Avoids Double Dynamic Type Scaling

    func testCustomFontDoesNotDoubleScaleDynamicType() {
        let alreadyScaled = ScreenTypography.makeFont(
            size: 16,
            weight: .regular,
            family: "Helvetica",
            design: .default,
            textStyle: .body,
            scaledSize: 24
        )
        XCTAssertEqual(alreadyScaled, Font.custom("Helvetica", fixedSize: 24).weight(.regular))
        XCTAssertNotEqual(alreadyScaled, Font.custom("Helvetica", size: 24, relativeTo: .body).weight(.regular))

        let unscaled = ScreenTypography.makeFont(
            size: 16,
            weight: .regular,
            family: "Helvetica",
            design: .default,
            textStyle: .body,
            scaledSize: nil
        )
        XCTAssertEqual(unscaled, Font.custom("Helvetica", size: 16, relativeTo: .body).weight(.regular))
    }

    // MARK: - 6. Media, Single-Axis Image, RichText Link/Tabular & Real Line Height

    func testMutedVideoAudioSessionAndSingleAxisImageIntrinsicSizing() {
        let soloUpgrade = ScreenVideoPolicy.mutedVideoAudioSessionConfiguration(
            currentCategoryRawValue: ScreenVideoPolicy.soloAmbientCategoryRawValue
        )
        XCTAssertEqual(soloUpgrade?.categoryRawValue, ScreenVideoPolicy.ambientCategoryRawValue)
        XCTAssertEqual(soloUpgrade?.optionsRawValue, 0)
        XCTAssertNil(ScreenVideoPolicy.mutedVideoAudioSessionConfiguration(currentCategoryRawValue: "AVAudioSessionCategoryPlayback"))
        XCTAssertNil(ScreenVideoPolicy.mutedVideoAudioSessionConfiguration(currentCategoryRawValue: "AVAudioSessionCategoryPlayAndRecord"))
        XCTAssertNil(ScreenVideoPolicy.mutedVideoAudioSessionConfiguration(currentCategoryRawValue: ScreenVideoPolicy.ambientCategoryRawValue))

        let bare = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image"))
        let widthOnly = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image", properties: ["width": .double(120)]))
        let heightOnly = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image", properties: ["height": .double(48)]))
        let bothAxes = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image", properties: ["width": .double(120), "height": .double(48)]))
        let fillsWidthOnly = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image", properties: ["fillsWidth": .bool(true)]))
        let fillsHeightOnly = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image", properties: ["fillsHeight": .bool(true)]))
        let flexOnly = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Image", properties: ["flex": .int(1)]))

        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: bare, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: bare, stretchedVertically: true))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: widthOnly, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: heightOnly, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: fillsWidthOnly, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: fillsHeightOnly, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: flexOnly, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: flexOnly, stretchedVertically: true))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: flexOnly, stretchedVertically: false, stretchedHorizontally: true))
        XCTAssertFalse(ScreenImageView.shouldPreserveIntrinsicSize(style: flexOnly, stretchedVertically: true, stretchedHorizontally: true))
        XCTAssertFalse(ScreenImageView.shouldPreserveIntrinsicSize(style: bothAxes, stretchedVertically: false))
        XCTAssertFalse(ScreenImageView.shouldPreserveIntrinsicSize(style: heightOnly, stretchedVertically: false, stretchedHorizontally: true))
        XCTAssertFalse(ScreenImageView.shouldPreserveIntrinsicSize(style: widthOnly, stretchedVertically: true))
    }

    func testRichTextLinkTintColorTabularDigitsAndRealFontMetrics() throws {
        let authoredLink = ResolvedRichTextSpan(
            text: "Terms",
            color: .string("#FFFFFF"),
            fontWeight: 600,
            fontSize: nil,
            italic: false,
            decoration: "underline",
            linkURL: URL(string: "https://example.com/terms")
        )
        let plainLink = ResolvedRichTextSpan(
            text: "Privacy",
            color: nil,
            fontWeight: nil,
            fontSize: nil,
            italic: false,
            decoration: "underline",
            linkURL: URL(string: "https://example.com/privacy")
        )
        let plainText = ResolvedRichTextSpan(
            text: "Agree to ",
            color: nil,
            fontWeight: nil,
            fontSize: nil,
            italic: false,
            decoration: "none",
            linkURL: nil
        )

        XCTAssertNil(ScreenRichTextView.resolvedLinkTintColor(spans: [plainText], baseColor: .gray, colorScheme: .light))
        XCTAssertEqual(
            ScreenRichTextView.resolvedLinkTintColor(spans: [plainText, plainLink], baseColor: .gray, colorScheme: .light),
            .gray
        )
        XCTAssertEqual(
            ScreenRichTextView.resolvedLinkTintColor(spans: [plainText, authoredLink], baseColor: .gray, colorScheme: .light),
            ScreenStyleParser.resolveColor(.string("#FFFFFF"), colorScheme: .light)
        )

        let regularAttr = ScreenRichTextView.buildAttributedString(
            spans: [plainText],
            baseSize: 16,
            scaledBaseSize: 16,
            scaleFactor: 1,
            baseWeight: 400,
            family: nil,
            design: .default,
            textStyle: .body,
            baseItalic: false,
            baseColor: .primary,
            colorScheme: .light,
            tabular: false
        )
        let tabularAttr = ScreenRichTextView.buildAttributedString(
            spans: [plainText],
            baseSize: 16,
            scaledBaseSize: 16,
            scaleFactor: 1,
            baseWeight: 400,
            family: nil,
            design: .default,
            textStyle: .body,
            baseItalic: false,
            baseColor: .primary,
            colorScheme: .light,
            tabular: true
        )
        let regularFont = try XCTUnwrap(regularAttr.runs.first?.font)
        let tabularFont = try XCTUnwrap(tabularAttr.runs.first?.font)
        XCTAssertNotEqual(regularFont, tabularFont)

        let natural = ScreenTypography.naturalLineHeight(scaledFontSize: 17, weight: 400, family: nil, design: .default)
        XCTAssertGreaterThan(natural, 17)
        XCTAssertEqual(
            ScreenTypography.effectiveLineHeight(scaledFontSize: 17, lineHeight: nil, lineHeightMultiplier: nil, weight: 400, design: .default),
            natural,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScreenTypography.effectiveLineHeight(scaledFontSize: 17, lineHeight: 10, lineHeightMultiplier: nil, baseFontSize: 17, weight: 400, design: .default),
            natural,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScreenTypography.effectiveLineHeight(scaledFontSize: 17, lineHeight: 30, lineHeightMultiplier: nil, baseFontSize: 17, weight: 400, design: .default),
            30,
            accuracy: 0.001
        )

        let tallPriceSpan = ResolvedRichTextSpan(
            text: "$99",
            color: nil,
            fontWeight: 700,
            fontSize: 32,
            italic: false,
            decoration: "none",
            linkURL: nil
        )
        let base14Natural = ScreenTypography.naturalLineHeight(scaledFontSize: 14, weight: 400, family: nil, design: .default)
        let span32Natural = ScreenTypography.naturalLineHeight(scaledFontSize: 32, weight: 700, family: nil, design: .default)
        let resolvedBox = ScreenRichTextView.resolvedBoxLineHeight(
            spans: [plainText, tallPriceSpan],
            baseSize: 14,
            scaledBaseSize: 14,
            scaleFactor: 1,
            baseWeight: 400,
            family: nil,
            design: .default,
            lineHeight: nil,
            lineHeightMultiplier: nil
        )
        XCTAssertGreaterThan(resolvedBox, base14Natural)
        XCTAssertEqual(resolvedBox, span32Natural, accuracy: 0.001)
    }

    func testDefaultSemanticStylePointSizesAndLargeTitleClipHeight() {
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .largeTitle), 34)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .title), 28)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .title2), 22)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .title3), 20)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .headline), 17)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .body), 17)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .callout), 16)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .subheadline), 15)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .footnote), 13)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .caption), 12)
        XCTAssertEqual(ScreenTypography.defaultBasePointSize(for: .caption2), 11)

        let largeTitleBase = ScreenTypography.defaultBasePointSize(for: .largeTitle)
        let largeTitleLineHeight = ScreenTypography.effectiveLineHeight(
            scaledFontSize: largeTitleBase,
            lineHeight: nil,
            lineHeightMultiplier: nil,
            baseFontSize: largeTitleBase,
            design: .default
        )
        let bodyLineHeight = ScreenTypography.effectiveLineHeight(
            scaledFontSize: 17,
            lineHeight: nil,
            lineHeightMultiplier: nil,
            baseFontSize: 17,
            design: .default
        )
        XCTAssertGreaterThan(largeTitleLineHeight, largeTitleBase)
        XCTAssertGreaterThan(largeTitleLineHeight, bodyLineHeight * 1.5)

        let plainSpan = ResolvedRichTextSpan(
            text: "Title",
            color: nil,
            fontWeight: nil,
            fontSize: nil,
            italic: false,
            decoration: "none",
            linkURL: nil
        )
        let richBox = ScreenRichTextView.resolvedBoxLineHeight(
            spans: [plainSpan],
            baseSize: nil,
            scaledBaseSize: largeTitleBase,
            scaleFactor: 1,
            baseWeight: 400,
            family: nil,
            design: .default,
            textStyle: .largeTitle,
            lineHeight: 44,
            lineHeightMultiplier: nil
        )
        XCTAssertEqual(richBox, 44, accuracy: 0.001)
    }

    // MARK: - Helpers

    private func makeTestPNGData(width: Int, height: Int) -> Data? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 0.06, green: 0.46, blue: 0.43, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else { return nil }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }
}

private final class IconGlyphXMLCollector: NSObject, XMLParserDelegate {
    struct Entry {
        let name: String
        let path: String
    }

    var glyphs: [Entry] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        guard elementName == "Glyph",
              let name = attributeDict["name"],
              let path = attributeDict["path"] else {
            return
        }
        glyphs.append(Entry(name: name, path: path))
    }
}

private final class StubImageURLProtocol: URLProtocol {
    struct ResponseStub {
        let mimeType: String
        let data: Data
        let delay: TimeInterval
        let chunkCount: Int
        let chunkSize: Int
        let omitContentLength: Bool
        let redirectTo: URL?
    }

    private static let lock = NSLock()
    private static var stubs: [URL: ResponseStub] = [:]
    private static var counts: [URL: Int] = [:]
    private var cancelled = false

    static func reset() {
        lock.lock()
        stubs.removeAll()
        counts.removeAll()
        lock.unlock()
    }

    static func register(
        url: URL,
        mimeType: String,
        data: Data,
        delay: TimeInterval = 0,
        chunkCount: Int = 0,
        chunkSize: Int = 0,
        omitContentLength: Bool = false,
        redirectTo: URL? = nil
    ) {
        lock.lock()
        stubs[url] = ResponseStub(
            mimeType: mimeType,
            data: data,
            delay: delay,
            chunkCount: chunkCount,
            chunkSize: chunkSize,
            omitContentLength: omitContentLength,
            redirectTo: redirectTo
        )
        lock.unlock()
    }

    static func requestCount(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[url] ?? 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        Self.counts[url, default: 0] += 1
        let stub = Self.stubs[url]
        Self.lock.unlock()

        guard let stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        let deliver = { [weak self] in
            guard let self, !self.cancelled else { return }
            if let redirectTo = stub.redirectTo {
                let redirectResponse = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": redirectTo.absoluteString]
                )!
                self.client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectTo), redirectResponse: redirectResponse)
                return
            }
            var headers = ["Content-Type": stub.mimeType]
            if !stub.omitContentLength {
                headers["Content-Length"] = String(stub.data.count)
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if stub.chunkCount > 0 && stub.chunkSize > 0 {
                let chunk = Data(repeating: 0x41, count: stub.chunkSize)
                for _ in 0..<stub.chunkCount {
                    if self.cancelled { return }
                    self.client?.urlProtocol(self, didLoad: chunk)
                }
            } else {
                self.client?.urlProtocol(self, didLoad: stub.data)
            }
            if !self.cancelled {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}
