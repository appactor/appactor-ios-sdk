@_spi(AppActorScreens) import AppActor
import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import AppActorScreens
@testable import AppActorUI

final class ScreenMediaPreloadAndCacheTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appactor-media-tests-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        StubMediaURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        StubMediaURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - 1. Entry Screen Media Extraction

    func testExtractEntryScreenMediaOnlyWalksEntryAndFiltersInvalidURLs() {
        let headerLeadingURL = "https://cdn.example.com/header-leading.png"
        let headerBgURL = "https://cdn.example.com/header-bg.png"
        let bodyBgURL = "https://cdn.example.com/body-bg.jpg"
        let posterURL = "https://cdn.example.com/hero-poster.png"
        let videoURL = "https://cdn.example.com/hero.mp4"
        let matchImageURL = "https://cdn.example.com/match-branch.png"
        let defaultVideoURL = "https://cdn.example.com/default-branch.mp4"
        let selectedBgURL = "https://cdn.example.com/selected-bg.png"
        let footerImageURL = "https://cdn.example.com/footer.png"
        let secondScreenImageURL = "https://cdn.example.com/second-screen.png"
        let secondScreenVideoURL = "https://cdn.example.com/second-screen.mp4"

        let entryScreen = ResolvedScreen(
            id: "entry",
            header: ScreenHeaderSection(
                leading: ScreenNode(type: "Image", properties: ["source": .string(headerLeadingURL)]),
                properties: ["backgroundImage": .string(headerBgURL)]
            ),
            body: ScreenBodySection(
                child: ScreenNode(
                    type: "Column",
                    children: [
                        ScreenNode(type: "Video", properties: [
                            "source": .string(videoURL),
                            "poster": .string(posterURL)
                        ]),
                        ScreenNode(type: "Image", properties: ["source": .string("https://cdn.example.com/anim.gif")]),
                        ScreenNode(type: "Image", properties: ["source": .string("data:image/png;base64,iVBORw0KGgo=")]),
                        ScreenNode(type: "Image", properties: ["source": .string("http://cdn.example.com/insecure.png")]),
                        ScreenNode(type: "Video", properties: ["source": .string("https://cdn.example.com/bad.gif")]),
                        ScreenNode(type: "Image", properties: ["source": .string(headerLeadingURL)]), // duplicate
                        ScreenNode(
                            type: "Match",
                            properties: [
                                "cases": .array([
                                    .object([
                                        "when": .string("pro"),
                                        "child": .object([
                                            "type": .string("Image"),
                                            "source": .string(matchImageURL)
                                        ])
                                    ])
                                ]),
                                "default": .object([
                                    "type": .string("Video"),
                                    "source": .string(defaultVideoURL)
                                ])
                            ]
                        ),
                        ScreenNode(
                            type: "Container",
                            properties: [
                                "selected": .object(["backgroundImage": .string(selectedBgURL)])
                            ]
                        )
                    ]
                ),
                properties: [
                    "background": .object([
                        "image": .object(["source": .string(bodyBgURL)])
                    ])
                ]
            ),
            footer: ScreenFooterSection(
                child: ScreenNode(type: "Image", properties: ["source": .string(footerImageURL)])
            )
        )

        let secondScreen = ResolvedScreen(
            id: "second",
            body: ScreenBodySection(
                child: ScreenNode(
                    type: "Column",
                    children: [
                        ScreenNode(type: "Image", properties: ["source": .string(secondScreenImageURL)]),
                        ScreenNode(type: "Video", properties: ["source": .string(secondScreenVideoURL)])
                    ]
                )
            )
        )

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "digest",
            minSdkVersion: "1.0.0",
            capabilities: [],
            id: "flow-1",
            language: "en",
            direction: .ltr,
            entry: "entry",
            screens: [secondScreen, entryScreen]
        )

        let extracted = ScreenMediaPreloader.extractEntryScreenMedia(from: flow)
        XCTAssertEqual(
            extracted.imageURLs.map(\.absoluteString),
            [headerBgURL, headerLeadingURL, bodyBgURL, matchImageURL, selectedBgURL, footerImageURL]
        )
        XCTAssertEqual(
            extracted.videoURLs.map(\.absoluteString),
            [videoURL, defaultVideoURL]
        )
    }

    // MARK: - 2. Video Cache Storage, Validation, LRU Pinning & Priority Pool

    func testVideoCacheValidationRejectsBadResponsesAndLeavesNoTempFiles() async throws {
        let validMP4 = makeFakeMP4(totalBytes: 512)
        let session = makeStubSession()
        let cache = ScreenVideoCache(
            directory: tempDir,
            urlSession: session,
            maxCacheBytes: 10 * 1024,
            maxSingleFileBytes: 1024
        )

        let validURL = URL(string: "https://media.appactor.test/valid.mp4")!
        let omittedCTURL = URL(string: "https://media.appactor.test/omitted-ct.mp4")!
        let htmlURL = URL(string: "https://media.appactor.test/error.mp4")!
        let badMagicURL = URL(string: "https://media.appactor.test/not-mp4.mp4")!
        let tooLargeURL = URL(string: "https://media.appactor.test/too-large.mp4")!
        let downgradeURL = URL(string: "https://media.appactor.test/downgrade.mp4")!
        let httpTargetURL = URL(string: "http://127.0.0.1:8080/downgraded.mp4")!
        let notFoundURL = URL(string: "https://media.appactor.test/missing.mp4")!

        StubMediaURLProtocol.register(url: validURL, statusCode: 200, contentType: "video/mp4", data: validMP4)
        StubMediaURLProtocol.register(url: omittedCTURL, statusCode: 200, contentType: nil, data: validMP4)
        StubMediaURLProtocol.register(url: htmlURL, statusCode: 200, contentType: "text/html", data: validMP4)
        StubMediaURLProtocol.register(url: badMagicURL, statusCode: 200, contentType: "video/mp4", data: Data("<html>nope</html>".utf8))
        StubMediaURLProtocol.register(
            url: tooLargeURL,
            statusCode: 200,
            contentType: "video/mp4",
            data: validMP4,
            chunkCount: 4,
            chunkSize: 400,
            omitContentLength: true
        )
        StubMediaURLProtocol.register(url: downgradeURL, statusCode: 302, contentType: "video/mp4", data: Data(), redirectTo: httpTargetURL)
        StubMediaURLProtocol.register(url: notFoundURL, statusCode: 404, contentType: "video/mp4", data: validMP4)

        let cachedValid = await cache.prefetch(url: validURL)
        XCTAssertNotNil(cachedValid)
        let hitURL = await cache.cachedFileURL(for: validURL)
        XCTAssertEqual(hitURL, cachedValid)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: validURL), 1)

        let cachedOmitted = await cache.prefetch(url: omittedCTURL)
        XCTAssertNotNil(cachedOmitted)

        let badHTML = await cache.prefetch(url: htmlURL)
        let badMagic = await cache.prefetch(url: badMagicURL)
        let badSize = await cache.prefetch(url: tooLargeURL)
        let badRedirect = await cache.prefetch(url: downgradeURL)
        let badStatus = await cache.prefetch(url: notFoundURL)
        XCTAssertNil(badHTML)
        XCTAssertNil(badMagic)
        XCTAssertNil(badSize)
        XCTAssertNil(badRedirect)
        XCTAssertNil(badStatus)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: httpTargetURL), 0)

        let leftoverTmpFiles = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "tmp" }
        XCTAssertTrue(leftoverTmpFiles.isEmpty, "Unexpected temp files left behind: \(leftoverTmpFiles)")

        await cache.remove(for: validURL)
        let afterRemove = await cache.cachedFileURL(for: validURL)
        XCTAssertNil(afterRemove)
    }

    func testVideoCacheDefaultLimitAndPriorityQueueOrderingAndUpgrade() async throws {
        XCTAssertEqual(ScreenVideoCache.defaultMaxCacheBytes, 75 * 1024 * 1024)
        XCTAssertEqual(ScreenVideoCache.defaultMaxConcurrentDownloads, 3)

        let payload = makeFakeMP4(totalBytes: 512)
        let session = makeStubSession()
        let cache = ScreenVideoCache(
            directory: tempDir,
            urlSession: session,
            maxCacheBytes: 100 * 1024,
            maxSingleFileBytes: 4096,
            maxConcurrentDownloads: 2
        )

        let slot1URL = URL(string: "https://media.appactor.test/prio-slot1.mp4")!
        let slot2URL = URL(string: "https://media.appactor.test/prio-slot2.mp4")!
        let bgWaiter1 = URL(string: "https://media.appactor.test/prio-bg1.mp4")!
        let bgUpgraded = URL(string: "https://media.appactor.test/prio-bg-upgraded.mp4")!
        let highWaiter = URL(string: "https://media.appactor.test/prio-high.mp4")!

        let slot1Gate = StubGate()
        let slot2Gate = StubGate()
        StubMediaURLProtocol.register(url: slot1URL, statusCode: 200, contentType: "video/mp4", data: payload, gate: slot1Gate)
        StubMediaURLProtocol.register(url: slot2URL, statusCode: 200, contentType: "video/mp4", data: payload, gate: slot2Gate)
        for url in [bgWaiter1, bgUpgraded, highWaiter] {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "video/mp4", data: payload)
        }

        // Fill both download slots with high-priority requests.
        let t1 = Task { await cache.prefetch(url: slot1URL, priority: .high) }
        let t2 = Task { await cache.prefetch(url: slot2URL, priority: .high) }
        try await waitUntil { StubMediaURLProtocol.requestCount(for: slot1URL) == 1 && StubMediaURLProtocol.requestCount(for: slot2URL) == 1 }

        // Queue two background requests, then upgrade the second via high-priority dedup, then queue another high request.
        let tBg1 = Task { await cache.prefetch(url: bgWaiter1, priority: .background) }
        let tBg2 = Task { await cache.prefetch(url: bgUpgraded, priority: .background) }
        // Yield briefly so both background entries register in backgroundWaitQueue in order.
        try await Task.sleep(nanoseconds: 40_000_000)

        let tBg2Upgrade = Task { await cache.prefetch(url: bgUpgraded, priority: .high) }
        try await Task.sleep(nanoseconds: 20_000_000)
        let tHigh = Task { await cache.prefetch(url: highWaiter, priority: .high) }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Release slot 1 and slot 2 -> promoted bgUpgraded and highWaiter must start before bgWaiter1.
        slot1Gate.release()
        slot2Gate.release()

        let results = await (t1.value, t2.value, tBg1.value, tBg2.value, tBg2Upgrade.value, tHigh.value)
        XCTAssertNotNil(results.0)
        XCTAssertNotNil(results.1)
        XCTAssertNotNil(results.2)
        XCTAssertNotNil(results.3)
        XCTAssertEqual(results.3, results.4)
        XCTAssertNotNil(results.5)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: bgUpgraded), 1)

        let startOrder = StubMediaURLProtocol.startedVideoURLs()
        let upgradedIdx = try XCTUnwrap(startOrder.firstIndex(of: bgUpgraded))
        let highIdx = try XCTUnwrap(startOrder.firstIndex(of: highWaiter))
        let bg1Idx = try XCTUnwrap(startOrder.firstIndex(of: bgWaiter1))
        XCTAssertLessThan(upgradedIdx, bg1Idx, "Upgraded request should jump ahead of background waiter. Order: \(startOrder)")
        XCTAssertLessThan(highIdx, bg1Idx, "High-priority request should jump ahead of background waiter. Order: \(startOrder)")
    }

    func testVideoCacheBackgroundHeadroomPreventsEvictionAndSkipsAt75Percent() async throws {
        let session = makeStubSession()
        // maxCacheBytes = 2000 -> background headroom = 1500 (75%).
        let cache = ScreenVideoCache(
            directory: tempDir,
            urlSession: session,
            maxCacheBytes: 2000,
            maxSingleFileBytes: 1500
        )

        let p1URL = URL(string: "https://media.appactor.test/headroom-p1.mp4")!
        let bgTooBigURL = URL(string: "https://media.appactor.test/headroom-bg-oversize.mp4")!
        let p2URL = URL(string: "https://media.appactor.test/headroom-p2.mp4")!
        let bgSkippedURL = URL(string: "https://media.appactor.test/headroom-bg-skipped.mp4")!

        StubMediaURLProtocol.register(url: p1URL, statusCode: 200, contentType: "video/mp4", data: makeFakeMP4(totalBytes: 900))
        StubMediaURLProtocol.register(url: bgTooBigURL, statusCode: 200, contentType: "video/mp4", data: makeFakeMP4(totalBytes: 1200))
        StubMediaURLProtocol.register(url: p2URL, statusCode: 200, contentType: "video/mp4", data: makeFakeMP4(totalBytes: 700))
        StubMediaURLProtocol.register(url: bgSkippedURL, statusCode: 200, contentType: "video/mp4", data: makeFakeMP4(totalBytes: 100))

        // Cache 900 bytes (< 1500 headroom).
        let p1 = await cache.prefetch(url: p1URL, priority: .high)
        XCTAssertNotNil(p1)

        // Background download starts (900 < 1500), but 900 + 1200 = 2100 > 2000 so commit is discarded without evicting p1.
        let bgTooBig = await cache.prefetch(url: bgTooBigURL, priority: .background)
        XCTAssertNil(bgTooBig)
        let p1StillCached = await cache.cachedFileURL(for: p1URL)
        XCTAssertNotNil(p1StillCached)
        let leftoverTmp = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "tmp" }
        XCTAssertTrue(leftoverTmp.isEmpty)

        // Bring cache to 1600 bytes (>= 1500 headroom) -> background request must skip without network I/O.
        let p2 = await cache.prefetch(url: p2URL, priority: .high)
        XCTAssertNotNil(p2)
        let bgSkipped = await cache.prefetch(url: bgSkippedURL, priority: .background)
        XCTAssertNil(bgSkipped)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: bgSkippedURL), 0)
    }

    func testVideoCacheLRUEvictionRespectsPinsAndCapsConcurrencyAt2() async throws {
        let payload = makeFakeMP4(totalBytes: 900)
        let session = makeStubSession()

        // 1. Concurrency = 2 across 3 distinct videos with duplicate deduplicated to 1 request.
        let poolDir = tempDir.appendingPathComponent("pool", isDirectory: true)
        try FileManager.default.createDirectory(at: poolDir, withIntermediateDirectories: true)
        let poolCache = ScreenVideoCache(
            directory: poolDir,
            urlSession: session,
            maxCacheBytes: 10 * 1024,
            maxSingleFileBytes: 4096,
            maxConcurrentDownloads: 2
        )

        let urlA = URL(string: "https://media.appactor.test/a.mp4")!
        let urlB = URL(string: "https://media.appactor.test/b.mp4")!
        let urlC = URL(string: "https://media.appactor.test/c.mp4")!
        let urlD = URL(string: "https://media.appactor.test/d.mp4")!

        for url in [urlA, urlB, urlC] {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "video/mp4", data: payload, delay: 0.08)
        }
        StubMediaURLProtocol.register(url: urlD, statusCode: 200, contentType: "video/mp4", data: payload)

        async let resA1 = poolCache.prefetch(url: urlA)
        async let resA2 = poolCache.prefetch(url: urlA)
        async let resB = poolCache.prefetch(url: urlB)
        async let resC = poolCache.prefetch(url: urlC)
        let (fileA1, fileA2, fileBPool, fileCPool) = await (resA1, resA2, resB, resC)
        XCTAssertNotNil(fileA1)
        XCTAssertEqual(fileA1, fileA2)
        XCTAssertNotNil(fileBPool)
        XCTAssertNotNil(fileCPool)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: urlA), 1)
        XCTAssertEqual(StubMediaURLProtocol.maxConcurrentVideoRequests(), 2)

        // 2. Pin oldest file A, make B newer than A, then store C (total 2700 > 2048) -> B must be evicted, A & C survive.
        let lruCache = ScreenVideoCache(
            directory: tempDir,
            urlSession: session,
            maxCacheBytes: 2048,
            maxSingleFileBytes: 4096
        )
        let rawPathA = await lruCache.prefetch(url: urlA)
        let pathA = try XCTUnwrap(rawPathA)
        let rawPathB = await lruCache.prefetch(url: urlB)
        let pathB = try XCTUnwrap(rawPathB)
        let playbackFile = await lruCache.acquirePlaybackFile(for: urlA)
        XCTAssertNotNil(playbackFile)

        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-100)], ofItemAtPath: pathA.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-50)], ofItemAtPath: pathB.path)

        let rawFileC = await lruCache.prefetch(url: urlC)
        let fileC = try XCTUnwrap(rawFileC)
        let stillA = await lruCache.cachedFileURL(for: urlA)
        let evictedB = await lruCache.cachedFileURL(for: urlB)
        let stillC = await lruCache.cachedFileURL(for: urlC)
        XCTAssertNotNil(stillA)
        XCTAssertNil(evictedB)
        XCTAssertNotNil(stillC)

        // Unpin A, make A older than C, then store D -> A is evicted while C & D survive.
        await lruCache.unpin(urlA)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-200)], ofItemAtPath: pathA.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: fileC.path)
        let rawFileD = await lruCache.prefetch(url: urlD)
        _ = try XCTUnwrap(rawFileD)

        let evictedA = await lruCache.cachedFileURL(for: urlA)
        let keptC = await lruCache.cachedFileURL(for: urlC)
        let keptD = await lruCache.cachedFileURL(for: urlD)
        XCTAssertNil(evictedA)
        XCTAssertNotNil(keptC)
        XCTAssertNotNil(keptD)
    }

    // MARK: - 3. Entry & Priority Flow Warmup (Image Concurrency <= 6, Sliding 3-Video Window)

    func testWarmEntryScreenMediaRespectsReduceMotionCapsConcurrencyAndHandlesErrors() async throws {
        let png = try XCTUnwrap(makeTestPNGData(width: 64, height: 64))
        let mp4 = makeFakeMP4(totalBytes: 512)
        let imageURLs = (0..<8).map { URL(string: "https://img.appactor.test/img-\($0).png")! }
        let failingImageURL = URL(string: "https://img.appactor.test/fail.png")!
        let videoURL = URL(string: "https://vid.appactor.test/hero.mp4")!

        for url in imageURLs {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "image/png", data: png, delay: 0.05)
        }
        StubMediaURLProtocol.register(url: failingImageURL, statusCode: 500, contentType: "text/plain", data: Data("boom".utf8))
        StubMediaURLProtocol.register(url: videoURL, statusCode: 200, contentType: "video/mp4", data: mp4)

        var children: [ScreenNode] = imageURLs.map {
            ScreenNode(type: "Image", properties: ["source": .string($0.absoluteString)])
        }
        children.append(ScreenNode(type: "Image", properties: ["source": .string(failingImageURL.absoluteString)]))
        children.append(ScreenNode(type: "Video", properties: ["source": .string(videoURL.absoluteString)]))

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "digest",
            minSdkVersion: "1.0.0",
            capabilities: [],
            id: "warmup-flow",
            language: "en",
            direction: .ltr,
            entry: "entry",
            screens: [ResolvedScreen(id: "entry", body: ScreenBodySection(child: ScreenNode(type: "Column", children: children)))]
        )
        let packData = try JSONEncoder().encode(flow)

        let session = makeStubSession()
        let imageLoader = ScreenImageLoader(urlSession: session)
        let videoCache = ScreenVideoCache(directory: tempDir, urlSession: session, maxCacheBytes: 10 * 1024, maxSingleFileBytes: 4096)

        // Reduce Motion ON: images warm (max concurrency <= 6), video is skipped, failing image is ignored.
        _ = await ScreenMediaPreloader.warmPriorityFlow(
            from: packData,
            imageLoader: imageLoader,
            videoCache: videoCache,
            reduceMotion: true,
            allowInsecureLocalhost: false,
            deadline: 5.0
        )

        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: videoURL), 0)
        XCTAssertLessThanOrEqual(StubMediaURLProtocol.maxConcurrentImageRequests(), 6)
        for url in imageURLs {
            XCTAssertEqual(StubMediaURLProtocol.requestCount(for: url), 1)
        }

        // Reduce Motion OFF: video is prefetched and cached on disk.
        _ = await ScreenMediaPreloader.warmPriorityFlow(
            from: packData,
            imageLoader: imageLoader,
            videoCache: videoCache,
            reduceMotion: false,
            allowInsecureLocalhost: false,
            deadline: 5.0
        )
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: videoURL), 1)
        let cachedVideo = await videoCache.cachedFileURL(for: videoURL)
        XCTAssertNotNil(cachedVideo)
    }

    @MainActor
    func testPlacementAndConcurrentPresentationShareFifteenSecondLimit() {
        let scheduler = ScreenPreloadScheduler()
        let start = AppActorClock.monotonicSeconds()
        let preload = scheduler.beginHighPriorityOperation()
        let presentation = scheduler.beginHighPriorityOperation()
        XCTAssertEqual(ScreenMediaPreloader.remainingBudget(nil, since: start), 15, accuracy: 0.1)
        XCTAssertEqual(ScreenMediaPreloader.remainingBudget(60, since: start), 15, accuracy: 0.1)
        XCTAssertEqual(ScreenMediaPreloader.remainingBudget(2, since: start), 2, accuracy: 0.1)
        _ = scheduler.mediaStart(for: "pack", token: preload, startedAt: start - 16)
        let shared = scheduler.mediaStart(for: "pack", token: presentation, startedAt: start)
        XCTAssertEqual(ScreenMediaPreloader.remainingBudget(nil, since: start, mediaStart: shared), 0)
        let other = scheduler.beginHighPriorityOperation()
        XCTAssertEqual(scheduler.mediaStart(for: "other", token: other, startedAt: start), start)
        scheduler.cancelHighPriorityOperation(token: preload)
        XCTAssertEqual(scheduler.mediaStart(for: "pack", token: presentation, startedAt: start), start)
        scheduler.cancelAll()
    }

    func testThreeCarouselVideosStartTogetherAndOnlyFirstTwoBlockPresentation() async throws {
        let videos = (1...3).map { URL(string: "https://vid.appactor.test/page-\($0).mp4")! }
        let image = URL(string: "https://img.appactor.test/paywall.png")!
        let gates = videos.map { _ in StubGate() }
        let imageGate = StubGate()
        defer {
            gates.forEach { $0.release() }
            imageGate.release()
        }
        for (url, gate) in zip(videos, gates) {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "video/mp4", data: makeFakeMP4(totalBytes: 512), gate: gate)
        }
        let png = try XCTUnwrap(makeTestPNGData(width: 32, height: 32))
        StubMediaURLProtocol.register(url: image, statusCode: 200, contentType: "image/png", data: png, gate: imageGate)
        let pages = videos.map { url in
            ScreenNode(type: "Page", child: ScreenNode(type: "Video", properties: ["source": .string(url.absoluteString)]))
        }
        let flow = ResolvedFlow(
            schemaVersion: "1.0", compilerDigest: "digest", minSdkVersion: "1.0.0", capabilities: [],
            id: "video-pages", language: "en", direction: .ltr, entry: "onboarding",
            screens: [
                ResolvedScreen(id: "onboarding", body: ScreenBodySection(child: ScreenNode(type: "Carousel", children: pages))),
                ResolvedScreen(id: "paywall", body: ScreenBodySection(child: ScreenNode(type: "Image", properties: ["source": .string(image.absoluteString)])))
            ]
        )
        let session = makeStubSession()
        let loader = ScreenImageLoader(urlSession: session)
        let cache = ScreenVideoCache(directory: tempDir, urlSession: session)
        let finished = LockedFlag()
        let runner = Task {
            let continuation = await ScreenMediaPreloader.warmPriorityFlow(
                flow: flow, imageLoader: loader, videoCache: cache, reduceMotion: false,
                allowInsecureLocalhost: false, deadline: nil
            )
            finished.set(true)
            return continuation
        }
        try await waitUntil { videos.allSatisfy { StubMediaURLProtocol.requestCount(for: $0) == 1 } }
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: image), 0)
        gates[1].release()
        try await waitUntil { StubMediaURLProtocol.requestCount(for: image) == 1 }
        XCTAssertFalse(finished.get())
        gates[0].release()
        try await waitUntil { finished.get() }
        gates[2].release()
        imageGate.release()
        let continuation = await runner.value
        await continuation?.value
        for url in videos {
            let cached = await cache.cachedFileURL(for: url)
            XCTAssertNotNil(cached)
        }
        XCTAssertNotNil(loader.cachedImageSync(for: image, maxPixelSize: 1024))
    }

    func testExtractFlowMediaAndWarmPriorityFlowWaitsForAllAssetsOnFirstTwoScreens() async throws {
        let png = try XCTUnwrap(makeTestPNGData(width: 32, height: 32))
        let mp4 = makeFakeMP4(totalBytes: 512)
        let entryImg = URL(string: "https://img.appactor.test/flow-entry.png")!
        let trailingImg = URL(string: "https://img.appactor.test/flow-trailing.png")!
        let videos = (1...5).map { URL(string: "https://vid.appactor.test/flow-v\($0).mp4")! }

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "digest",
            minSdkVersion: "1.0.0",
            capabilities: [],
            id: "sliding-window-flow",
            language: "en",
            direction: .ltr,
            entry: "s1",
            screens: [
                ResolvedScreen(
                    id: "s2",
                    body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                        ScreenNode(type: "Image", properties: ["source": .string(entryImg.absoluteString)]), // duplicate of entry
                        ScreenNode(type: "Image", properties: ["source": .string(trailingImg.absoluteString)]),
                        ScreenNode(type: "Video", properties: ["source": .string(videos[1].absoluteString)]),
                        ScreenNode(type: "Video", properties: ["source": .string(videos[2].absoluteString)])
                    ]))
                ),
                ResolvedScreen(
                    id: "s1",
                    body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                        ScreenNode(type: "Image", properties: ["source": .string(entryImg.absoluteString)]),
                        ScreenNode(type: "Video", properties: ["source": .string(videos[0].absoluteString)])
                    ]))
                ),
                ResolvedScreen(
                    id: "s3",
                    body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                        ScreenNode(type: "Video", properties: ["source": .string(videos[3].absoluteString)]),
                        ScreenNode(type: "Video", properties: ["source": .string(videos[4].absoluteString)]),
                        ScreenNode(type: "Video", properties: ["source": .string(videos[0].absoluteString)]) // duplicate
                    ]))
                )
            ]
        )

        let plan = ScreenMediaPreloader.extractFlowMedia(from: flow)
        XCTAssertEqual(plan.entryImageURLs, [entryImg])
        XCTAssertEqual(plan.trailingImageURLs, [trailingImg])
        XCTAssertEqual(plan.videoURLs, videos)

        let gates = videos.map { _ in StubGate() }
        let trailingImgGate = StubGate()
        StubMediaURLProtocol.register(url: entryImg, statusCode: 200, contentType: "image/png", data: png)
        StubMediaURLProtocol.register(url: trailingImg, statusCode: 200, contentType: "image/png", data: png, gate: trailingImgGate)
        for (url, gate) in zip(videos, gates) {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "video/mp4", data: mp4, gate: gate)
        }

        let session = makeStubSession()
        let imageLoader = ScreenImageLoader(urlSession: session)
        let videoCache = ScreenVideoCache(directory: tempDir, urlSession: session, maxCacheBytes: 100 * 1024, maxSingleFileBytes: 4096)

        let finishedForeground = LockedFlag()
        let packData = try JSONEncoder().encode(flow)
        let warmupRunner = Task { () -> Task<Void, Never>? in
            let continuation = await ScreenMediaPreloader.warmPriorityFlow(
                from: packData,
                imageLoader: imageLoader,
                videoCache: videoCache,
                reduceMotion: false,
                allowInsecureLocalhost: false,
                deadline: 10.0
            )
            finishedForeground.set(true)
            return continuation
        }

        defer {
            gates.forEach { $0.release() }
            trailingImgGate.release()
        }
        try await waitUntil {
            videos.prefix(3).allSatisfy { StubMediaURLProtocol.requestCount(for: $0) == 1 }
        }
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: videos[3]), 0)
        gates[0].release()
        gates[1].release()
        gates[2].release()
        try await waitUntil {
            videos.suffix(2).allSatisfy { StubMediaURLProtocol.requestCount(for: $0) == 1 }
        }
        XCTAssertFalse(finishedForeground.get(), "The second screen still needs its image")
        trailingImgGate.release()
        try await waitUntil { finishedForeground.get() }
        let rawContinuation = await warmupRunner.value
        let continuation = try XCTUnwrap(rawContinuation)
        gates[3].release()
        gates[4].release()
        await continuation.value

        for url in videos {
            let cached = await videoCache.cachedFileURL(for: url)
            XCTAssertNotNil(cached, "Expected video cached after continuation: \(url)")
        }
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: entryImg), 1)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: trailingImg), 1)
        XCTAssertEqual(StubMediaURLProtocol.maxConcurrentVideoRequests(), 3)
    }

    @MainActor
    func testWarmPriorityFlowCancellationSemanticsAndSchedulerTracking() async throws {
        let mp4 = makeFakeMP4(totalBytes: 512)
        let session = makeStubSession()
        let imageLoader = ScreenImageLoader(urlSession: session)
        let videoCache = ScreenVideoCache(directory: tempDir, urlSession: session, maxCacheBytes: 100 * 1024, maxSingleFileBytes: 4096)

        func makeThreeVideoPack(prefix: String) throws -> (videos: [URL], gates: [StubGate], packData: Data) {
            let videos = (1...3).map { URL(string: "https://vid.appactor.test/\(prefix)-v\($0).mp4")! }
            let gates = videos.map { _ in StubGate() }
            for (url, gate) in zip(videos, gates) {
                StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "video/mp4", data: mp4, gate: gate)
            }
            let flow = ResolvedFlow(
                schemaVersion: "1.0",
                compilerDigest: "digest",
                minSdkVersion: "1.0.0",
                capabilities: [],
                id: "cancel-\(prefix)",
                language: "en",
                direction: .ltr,
                entry: "s1",
                screens: [
                    ResolvedScreen(
                        id: "s1",
                        body: ScreenBodySection(child: ScreenNode(type: "Column", children: videos.map {
                            ScreenNode(type: "Video", properties: ["source": .string($0.absoluteString)])
                        }))
                    )
                ]
            )
            return (videos, gates, try JSONEncoder().encode(flow))
        }

        // 1. Scheduler cancelAll() cancels a continuation registered via onContinuationStarted while V1/V2 are in flight.
        let case1 = try makeThreeVideoPack(prefix: "cancel-all")
        let scheduler = ScreenPreloadScheduler()
        let op = scheduler.beginHighPriorityOperation()
        let capturedCancelAll = LockedTaskBox()
        let runner1 = Task {
            await ScreenMediaPreloader.warmPriorityFlow(
                from: case1.packData,
                imageLoader: imageLoader,
                videoCache: videoCache,
                reduceMotion: false,
                allowInsecureLocalhost: false,
                deadline: 10.0,
                onContinuationStarted: { task in
                    capturedCancelAll.set(task)
                    scheduler.trackHighPriorityTask(token: op, task: task)
                }
            )
        }
        try await waitUntil {
            StubMediaURLProtocol.requestCount(for: case1.videos[0]) == 1 &&
            StubMediaURLProtocol.requestCount(for: case1.videos[1]) == 1 &&
            StubMediaURLProtocol.requestCount(for: case1.videos[2]) == 1 &&
            capturedCancelAll.get() != nil
        }
        let task1 = try XCTUnwrap(capturedCancelAll.get())
        XCTAssertFalse(task1.isCancelled)

        scheduler.cancelAll()
        XCTAssertTrue(task1.isCancelled)
        let returned1 = await runner1.value
        case1.gates.forEach { $0.release() }
        await task1.value
        await returned1?.value
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: case1.videos[2]), 1)

        // 2. Direct outer caller cancellation cancels the continuation while V1/V2 are in flight.
        let case2 = try makeThreeVideoPack(prefix: "caller-cancel")
        let capturedCallerCancel = LockedTaskBox()
        let runner2 = Task {
            await ScreenMediaPreloader.warmPriorityFlow(
                from: case2.packData,
                imageLoader: imageLoader,
                videoCache: videoCache,
                reduceMotion: false,
                allowInsecureLocalhost: false,
                deadline: 10.0,
                onContinuationStarted: { task in
                    capturedCallerCancel.set(task)
                }
            )
        }
        try await waitUntil {
            StubMediaURLProtocol.requestCount(for: case2.videos[0]) == 1 &&
            StubMediaURLProtocol.requestCount(for: case2.videos[1]) == 1 &&
            StubMediaURLProtocol.requestCount(for: case2.videos[2]) == 1 &&
            capturedCallerCancel.get() != nil
        }
        let task2 = try XCTUnwrap(capturedCallerCancel.get())
        runner2.cancel()
        _ = await runner2.value
        XCTAssertTrue(task2.isCancelled)
        case2.gates.forEach { $0.release() }
        await task2.value
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: case2.videos[2]), 1)

        // 3. Internal deadline expiry does NOT cancel the continuation.
        let case3 = try makeThreeVideoPack(prefix: "deadline")
        let rawContinuation3 = await ScreenMediaPreloader.warmPriorityFlow(
            from: case3.packData,
            imageLoader: imageLoader,
            videoCache: videoCache,
            reduceMotion: false,
            allowInsecureLocalhost: false,
            deadline: 0.08
        )
        let continuation3 = try XCTUnwrap(rawContinuation3)
        XCTAssertFalse(continuation3.isCancelled)
        case3.gates.forEach { $0.release() }
        await continuation3.value
        for url in case3.videos {
            let cached = await videoCache.cachedFileURL(for: url)
            XCTAssertNotNil(cached, "Expected video cached after deadline expiry continuation: \(url)")
        }
    }

    // MARK: - 4. Preload Scheduler Preemption, Idle Resume, Deduplication & CancelAll

    @MainActor
    func testPreloadSchedulerPreemptionIdleResumeAndGenerationFencing() async throws {
        let scheduler = ScreenPreloadScheduler()
        let warmedKeys = LockedStringArray()
        let warmPackCalls = LockedStringArray()
        let generationBox = LockedInt(1)
        let startedP4 = AsyncSignal()
        let p4Cancelled = AsyncSignal()
        let allowP4Finish = AsyncSignal()
        let attemptCount = LockedInt(0)
        let blockP4 = LockedFlag(true)

        let makeContext = { () -> ScreenPreloadScheduler.BackgroundWarmupContext in
            ScreenPreloadScheduler.BackgroundWarmupContext(
                loadPlacements: {
                    let gen = generationBox.get()
                    if gen == 1 {
                        return (gen, ["p1", "p2", "p3", "p2"])
                    }
                    return (gen, ["p1", "p4"])
                },
                loadPack: { key in
                    if key == "p4" {
                        let attempt = attemptCount.increment()
                        if attempt == 1 && blockP4.get() {
                            return .pack(.init(deduplicationKey: "pack-p4", jsonData: Data()))
                        }
                        return .pack(.init(deduplicationKey: "pack-p4", jsonData: Data()))
                    }
                    // p2 and p3 share one identical pack key.
                    let dedup = (key == "p2" || key == "p3") ? "shared-pack" : "pack-\(key)"
                    return .pack(.init(deduplicationKey: dedup, jsonData: Data()))
                },
                warmPack: { data in
                    _ = data
                },
                maxConcurrentPlacements: 1
            )
        }

        // First context records warmed placement keys and pack calls.
        let trackingContext = ScreenPreloadScheduler.BackgroundWarmupContext(
            loadPlacements: { (1, ["p1", "p2", "p3", "p2"]) },
            loadPack: { key in
                warmedKeys.append(key)
                let dedup = (key == "p2" || key == "p3") ? "shared-pack" : "pack-\(key)"
                return .pack(.init(deduplicationKey: dedup, jsonData: Data(dedup.utf8)))
            },
            warmPack: { data in
                warmPackCalls.append(String(decoding: data, as: UTF8.self))
            },
            maxConcurrentPlacements: 2
        )

        // 1. Background cannot start while a high-priority operation is active.
        let op1 = scheduler.beginHighPriorityOperation()
        scheduler.scheduleBackgroundWarmup(debounceNanoseconds: 0, context: trackingContext)
        XCTAssertNil(scheduler.backgroundTask)

        // 2. Completing op1 with a continuation task keeps background idle until continuation finishes,
        //    then records p1 as warmed and skips p1 when warming p2 & p3 (deduplicating shared-pack).
        let op1Gate = AsyncSignal()
        let continuation1 = Task<Void, Never> {
            await op1Gate.wait()
        }
        scheduler.finishHighPriorityOperation(
            token: op1,
            continuationTask: continuation1,
            warmedPlacementKey: "p1",
            manifestGeneration: 1,
            scheduleBackgroundWhenIdle: true,
            backgroundContextProvider: { trackingContext }
        )
        XCTAssertNil(scheduler.backgroundTask)

        await op1Gate.fire()
        try await waitUntilMainActor {
            scheduler.warmedPlacementKeys == Set(["p1", "p2", "p3"]) && scheduler.backgroundTask == nil
        }
        XCTAssertFalse(warmedKeys.values().contains("p1"), "Already warmed p1 must be skipped")
        XCTAssertEqual(warmPackCalls.values().filter { $0 == "shared-pack" }.count, 1)

        // 3. Running background warmup is immediately preempted by a new Priority 1 op,
        //    and incomplete placements resume once Priority 1 finishes.
        let p4Context = ScreenPreloadScheduler.BackgroundWarmupContext(
            loadPlacements: { (1, ["p1", "p2", "p3", "p4", "p5"]) },
            loadPack: { key in
                warmedKeys.append("round2:\(key)")
                return .pack(.init(deduplicationKey: "pack-\(key)", jsonData: Data(key.utf8)))
            },
            warmPack: { data in
                let key = String(decoding: data, as: UTF8.self)
                if key == "p4" && blockP4.get() {
                    await startedP4.fire()
                    await withTaskCancellationHandler {
                        await allowP4Finish.wait()
                    } onCancel: {
                        Task { await p4Cancelled.fire() }
                    }
                }
            },
            maxConcurrentPlacements: 1
        )
        scheduler.scheduleBackgroundWarmup(debounceNanoseconds: 0, context: p4Context)
        await startedP4.wait()
        XCTAssertNotNil(scheduler.backgroundTask)

        let op2 = scheduler.beginHighPriorityOperation()
        XCTAssertNil(scheduler.backgroundTask)
        await p4Cancelled.wait()

        // Finish op2 unblocking p4 so p4 & p5 resume and complete (skipping p1, p2, p3).
        blockP4.set(false)
        await allowP4Finish.fire()
        scheduler.finishHighPriorityOperation(
            token: op2,
            continuationTask: nil,
            warmedPlacementKey: nil,
            manifestGeneration: 1,
            scheduleBackgroundWhenIdle: true,
            backgroundContextProvider: { p4Context }
        )
        try await waitUntilMainActor {
            scheduler.warmedPlacementKeys == Set(["p1", "p2", "p3", "p4", "p5"]) && scheduler.backgroundTask == nil
        }
        let round2Loads = warmedKeys.values().filter { $0.hasPrefix("round2:") }
        XCTAssertFalse(round2Loads.contains("round2:p1"))
        XCTAssertFalse(round2Loads.contains("round2:p2"))
        XCTAssertFalse(round2Loads.contains("round2:p3"))
        XCTAssertTrue(round2Loads.contains("round2:p4"))
        XCTAssertTrue(round2Loads.contains("round2:p5"))

        // 4. Bumping manifest generation clears previously warmed keys and warms new generation keys.
        generationBox.set(2)
        let gen2Context = makeContext()
        scheduler.scheduleBackgroundWarmup(debounceNanoseconds: 0, context: gen2Context)
        try await waitUntilMainActor {
            scheduler.warmedManifestGeneration == 2
                && scheduler.warmedPlacementKeys == Set(["p1", "p4"])
                && scheduler.backgroundTask == nil
        }

        // 5. cancelAll resets state, cancels active tasks, and ignores stale op tokens.
        let staleOp = scheduler.beginHighPriorityOperation()
        let bgAfterCancel = makeContext()
        scheduler.cancelAll()
        XCTAssertTrue(scheduler.warmedPlacementKeys.isEmpty)
        XCTAssertNil(scheduler.warmedManifestGeneration)
        scheduler.finishHighPriorityOperation(
            token: staleOp,
            continuationTask: nil,
            warmedPlacementKey: "stale",
            manifestGeneration: 2,
            scheduleBackgroundWhenIdle: true,
            backgroundContextProvider: { bgAfterCancel }
        )
        XCTAssertTrue(scheduler.warmedPlacementKeys.isEmpty)
        XCTAssertNil(scheduler.backgroundTask)
    }

    // MARK: - 5. Shared In-Flight Waiter Cancellation

    func testCancellingOneSharedWaiterReturnsImmediatelyWhileOtherCompletes() async throws {
        let mp4 = makeFakeMP4(totalBytes: 512)
        let png = try XCTUnwrap(makeTestPNGData(width: 32, height: 32))
        let videoURL = URL(string: "https://media.appactor.test/slow-shared.mp4")!
        let imageURL = URL(string: "https://img.appactor.test/slow-shared.png")!

        StubMediaURLProtocol.register(url: videoURL, statusCode: 200, contentType: "video/mp4", data: mp4, delay: 0.6)
        StubMediaURLProtocol.register(url: imageURL, statusCode: 200, contentType: "image/png", data: png, delay: 0.6)

        let session = makeStubSession()
        let videoCache = ScreenVideoCache(directory: tempDir, urlSession: session, maxCacheBytes: 10 * 1024, maxSingleFileBytes: 4096)
        let imageLoader = ScreenImageLoader(urlSession: session)

        // Video: caller B cancels while sharing caller A's slow in-flight prefetch.
        let videoCallerA = Task { await videoCache.prefetch(url: videoURL) }
        for _ in 0..<100 where StubMediaURLProtocol.requestCount(for: videoURL) == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: videoURL), 1)

        let videoCallerB = Task { await videoCache.prefetch(url: videoURL) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let videoCancelStart = Date()
        videoCallerB.cancel()
        let videoResultB = await videoCallerB.value
        let videoElapsedB = Date().timeIntervalSince(videoCancelStart)

        XCTAssertNil(videoResultB)
        XCTAssertLessThan(videoElapsedB, 0.35, "Cancelled video waiter waited \(videoElapsedB)s for slow shared download")

        let videoResultA = await videoCallerA.value
        XCTAssertNotNil(videoResultA)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: videoURL), 1)

        // Image: caller B cancels while sharing caller A's slow in-flight loadImage.
        let imageCallerA = Task { await imageLoader.loadImage(from: imageURL, maxPixelSize: 128) }
        for _ in 0..<100 where StubMediaURLProtocol.requestCount(for: imageURL) == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: imageURL), 1)

        let imageCallerB = Task { await imageLoader.loadImage(from: imageURL, maxPixelSize: 128) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let imageCancelStart = Date()
        imageCallerB.cancel()
        let imageResultB = await imageCallerB.value
        let imageElapsedB = Date().timeIntervalSince(imageCancelStart)

        XCTAssertNil(imageResultB)
        XCTAssertLessThan(imageElapsedB, 0.35, "Cancelled image waiter waited \(imageElapsedB)s for slow shared download")

        let imageResultA = await imageCallerA.value
        XCTAssertNotNil(imageResultA)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: imageURL), 1)
    }

    // MARK: - 6. Carousel preload and URL-level image coalescing

    @MainActor
    func testCarouselInitialStateMatchesPresentationAndPreload() throws {
        let urls = (0..<4).map { URL(string: "https://img.appactor.test/page-\($0).png")! }
        let pages = urls.map {
            ScreenNode(type: "Page", child: ScreenNode(type: "Image", properties: ["source": .string($0.absoluteString)]))
        }
        let cases: [(Double, Bool, [Int])] = [
            (2, false, [2, 3]), (1.9, false, [1, 2]), (-1, true, [3, 0]),
            (1e19, false, [3, 2]), (-1e19, false, [0, 1]), (1e19, true, [0, 1])
        ]
        for (initial, loop, expected) in cases {
            let props: [String: JSONValue] = ["stateVar": .string("slide"), "loop": .bool(loop)]
            let node = ScreenNode(type: "Carousel", children: pages, properties: props)
            let flow = ResolvedFlow(
                schemaVersion: "1.0", compilerDigest: "test", minSdkVersion: "0.0.1",
                capabilities: [], id: "start", language: "en", direction: .ltr, entry: "root",
                state: [.init(name: "slide", type: .number, defaultValue: .number(initial))],
                screens: [ResolvedScreen(id: "root", body: ScreenBodySection(child: node))]
            )
            let session = try ScreenPresentationSession(flow: flow)
            let active = session.activeCarouselPage(key: "pages", pageCount: 4, loop: loop, stateVar: "slide")
            let plan = ScreenMediaPreloader.extractFlowMedia(from: flow)
            XCTAssertEqual(active, expected[0])
            XCTAssertEqual(plan.firstPaintImageURLs, [urls[active]])
            XCTAssertEqual(Array(plan.entryImageURLs.prefix(plan.priorityImageCount)), expected.map { urls[$0] })
            XCTAssertEqual(Set(plan.entryImageURLs), Set(urls))
            XCTAssertEqual(ScreenMediaPreloader.extractEntryScreenMedia(from: flow).imageURLs, plan.entryImageURLs)
        }
        XCTAssertEqual(ScreenCarouselMath.initialPage(.nan, count: 4, loop: true), 0)
        XCTAssertEqual(ScreenCarouselMath.initialPage(-1e19, count: 3, loop: true), 2)
    }

    func testSameURLPromotesLargerCachedBitmapWithoutDowngrading() async throws {
        let url = URL(string: "https://img.appactor.test/resized.png")!
        let png = try XCTUnwrap(makeTestPNGData(width: 480, height: 320))
        StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "image/png", data: png)
        let loader = ScreenImageLoader(urlSession: makeStubSession())
        let thumbnail = await loader.loadImage(from: url, maxPixelSize: 64)
        let small = try XCTUnwrap(thumbnail)
        let preloaded = await loader.loadImage(from: url, maxPixelSize: 512)
        let large = try XCTUnwrap(preloaded)
        XCTAssertGreaterThan(large.width, small.width)
        let hit = try XCTUnwrap(loader.cachedImageSync(for: url, maxPixelSize: 512))
        XCTAssertTrue(hit.preferredImage(over: small) === large)
        let smallHit = try XCTUnwrap(loader.cachedImageSync(for: url, maxPixelSize: 64))
        XCTAssertTrue(smallHit.preferredImage(over: large) === large)
    }

    func testCarouselWarmsFirstTwoImagesAlongsidePaywallVideoWithoutWaitingForVideo() async throws {
        let png = try XCTUnwrap(makeTestPNGData(width: 32, height: 32))
        let mp4 = makeFakeMP4(totalBytes: 512)

        let bg = URL(string: "https://img.appactor.test/onboard_v7.png")!
        let page0 = URL(string: "https://img.appactor.test/mockup1.png")!
        let page1 = URL(string: "https://img.appactor.test/mockups2.png")!
        let page2 = URL(string: "https://img.appactor.test/mockup3.png")!
        let paywallPoster = URL(string: "https://img.appactor.test/watch-poster.jpg")!
        let paywallBg = URL(string: "https://img.appactor.test/paywallBg.png")!
        let paywallVideo = URL(string: "https://vid.appactor.test/watch.mp4")!
        let upsellImg = URL(string: "https://img.appactor.test/upsell.png")!
        let upsellVideo = URL(string: "https://vid.appactor.test/upsell.mp4")!

        func makeCarouselFlow(initialPage: Double = 0) -> ResolvedFlow {
            let carouselProps: [String: JSONValue] = ["stateVar": .string("currentPage")]
            return ResolvedFlow(
                schemaVersion: "1.0",
                compilerDigest: "digest",
                minSdkVersion: "1.0.0",
                capabilities: [],
                id: "onboarding-paywall",
                language: "en",
                direction: .ltr,
                entry: "onboarding",
                state: [StateVarDeclaration(name: "currentPage", type: .number, defaultValue: .number(initialPage))],
                screens: [
                    ResolvedScreen(
                        id: "onboarding",
                        body: ScreenBodySection(
                            child: ScreenNode(
                                type: "Carousel",
                                children: [
                                    ScreenNode(type: "Page", child: ScreenNode(type: "Image", properties: ["source": .string(page0.absoluteString)])),
                                    ScreenNode(type: "Page", child: ScreenNode(type: "Image", properties: ["source": .string(page1.absoluteString)])),
                                    ScreenNode(type: "Page", child: ScreenNode(type: "Column", children: [
                                        ScreenNode(type: "Image", properties: ["source": .string(page2.absoluteString)]),
                                        ScreenNode(type: "Image", properties: ["source": .string(page0.absoluteString)]) // dup of page0
                                    ]))
                                ],
                                properties: carouselProps
                            ),
                            properties: ["backgroundImage": .string(bg.absoluteString)]
                        )
                    ),
                    ResolvedScreen(
                        id: "paywall",
                        body: ScreenBodySection(
                            child: ScreenNode(
                                type: "Video",
                                properties: [
                                    "source": .string(paywallVideo.absoluteString),
                                    "poster": .string(paywallPoster.absoluteString)
                                ]
                            ),
                            properties: ["backgroundImage": .string(paywallBg.absoluteString)]
                        )
                    ),
                    ResolvedScreen(
                        id: "upsell",
                        body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                            ScreenNode(type: "Image", properties: ["source": .string(upsellImg.absoluteString)]),
                            ScreenNode(type: "Video", properties: ["source": .string(upsellVideo.absoluteString)])
                        ]))
                    )
                ]
            )
        }

        // Use the compiled state variable, including out-of-bounds page defaults.
        let flow = makeCarouselFlow()
        let plan = ScreenMediaPreloader.extractFlowMedia(from: flow)
        XCTAssertEqual(plan.firstPaintImageURLs, [bg, page0])
        XCTAssertEqual(plan.entrySecondaryImageURLs, [page1, page2])
        XCTAssertEqual(plan.orderedRemainingImageURLs, [page1, page2, paywallBg, upsellImg])
        XCTAssertEqual(plan.entryImageURLs, [bg, page0, page1, page2])
        XCTAssertEqual(plan.trailingImageURLs, [paywallBg, upsellImg])
        XCTAssertEqual(plan.videoURLs, [paywallVideo, upsellVideo])

        let clampedPlan = ScreenMediaPreloader.extractFlowMedia(from: makeCarouselFlow(initialPage: 99))
        XCTAssertEqual(clampedPlan.firstPaintImageURLs, [bg, page2, page0])
        XCTAssertEqual(clampedPlan.entrySecondaryImageURLs, [page1])

        XCTAssertEqual(plan.priorityImageCount, 3)
        XCTAssertEqual(plan.priorityVideoCount, 0)
        let thirdGate = StubGate()
        let firstPaintGate = StubGate()
        let secondaryGate = StubGate()
        let paywallVideoGate = StubGate()
        for url in [bg, page0] {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "image/png", data: png, gate: firstPaintGate)
        }
        StubMediaURLProtocol.register(url: page1, statusCode: 200, contentType: "image/png", data: png, gate: secondaryGate)
        StubMediaURLProtocol.register(url: page2, statusCode: 200, contentType: "image/png", data: png, gate: thirdGate)
        for url in [paywallBg, upsellImg] {
            StubMediaURLProtocol.register(url: url, statusCode: 200, contentType: "image/png", data: png)
        }
        StubMediaURLProtocol.register(url: paywallVideo, statusCode: 200, contentType: "video/mp4", data: mp4, gate: paywallVideoGate)
        StubMediaURLProtocol.register(url: upsellVideo, statusCode: 200, contentType: "video/mp4", data: mp4)

        let session = makeStubSession()
        let imageLoader = ScreenImageLoader(urlSession: session)
        let videoCache = ScreenVideoCache(directory: tempDir, urlSession: session, maxCacheBytes: 100 * 1024, maxSingleFileBytes: 4096)

        let finished = LockedFlag()
        defer {
            firstPaintGate.release()
            secondaryGate.release()
            thirdGate.release()
            paywallVideoGate.release()
        }
        let runner = Task {
            let task = await ScreenMediaPreloader.warmPriorityFlow(
                flow: flow, imageLoader: imageLoader, videoCache: videoCache,
                reduceMotion: false, allowInsecureLocalhost: false, deadline: 10
            )
            finished.set(true)
            return task
        }
        try await waitUntil {
            [bg, page0, page1, paywallVideo].allSatisfy { StubMediaURLProtocol.requestCount(for: $0) == 1 }
        }
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: page2), 0)
        firstPaintGate.release()
        try await waitUntil { StubMediaURLProtocol.requestCount(for: page2) == 1 }
        XCTAssertFalse(finished.get())
        secondaryGate.release()
        try await waitUntil { finished.get() }
        for url in [bg, page0, page1] {
            XCTAssertTrue(imageLoader.cachedImageSync(for: url, maxPixelSize: 1024)?.exactOrLarger == true)
        }
        thirdGate.release()
        paywallVideoGate.release()
        let continuation = await runner.value
        await continuation?.value
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: paywallBg), 1)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: paywallPoster), 0)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: upsellImg), 1)

        let entryVideoPoster = URL(string: "https://img.appactor.test/entry-vid-poster.png")!
        let entryVideo = URL(string: "https://vid.appactor.test/entry-vid.mp4")!
        let nextImg = URL(string: "https://img.appactor.test/next-screen.png")!
        let nextVid = URL(string: "https://vid.appactor.test/next-screen.mp4")!
        let entryVideoFlow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "digest",
            minSdkVersion: "1.0.0",
            capabilities: [],
            id: "entry-video-paywall",
            language: "en",
            direction: .ltr,
            entry: "hero",
            screens: [
                ResolvedScreen(id: "hero", body: ScreenBodySection(child: ScreenNode(type: "Video", properties: [
                    "source": .string(entryVideo.absoluteString),
                    "poster": .string(entryVideoPoster.absoluteString)
                ]))),
                ResolvedScreen(id: "next", body: ScreenBodySection(child: ScreenNode(type: "Column", children: [
                    ScreenNode(type: "Image", properties: ["source": .string(nextImg.absoluteString)]),
                    ScreenNode(type: "Video", properties: ["source": .string(nextVid.absoluteString)])
                ])))
            ]
        )
        StubMediaURLProtocol.register(url: entryVideo, statusCode: 200, contentType: "video/mp4", data: mp4)
        StubMediaURLProtocol.register(url: nextImg, statusCode: 200, contentType: "image/png", data: png)
        StubMediaURLProtocol.register(url: nextVid, statusCode: 200, contentType: "video/mp4", data: mp4)

        let entryVidRunner = Task {
            await ScreenMediaPreloader.warmFlowAllMedia(
                flow: entryVideoFlow,
                imageLoader: imageLoader,
                videoCache: videoCache,
                reduceMotion: false,
                allowInsecureLocalhost: false,
                priority: .high
            )
        }
        await entryVidRunner.value
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: entryVideoPoster), 0)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: entryVideo), 1)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: nextImg), 1)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: nextVid), 1)
    }

    func testImageLoaderCoalescesSmallerAndResizedRequestsOntoInFlightPreload() async throws {
        let png = try XCTUnwrap(makeTestPNGData(width: 64, height: 64))
        let heroURL = URL(string: "https://img.appactor.test/coalesce-hero.png")!
        let gate = StubGate()
        StubMediaURLProtocol.register(url: heroURL, statusCode: 200, contentType: "image/png", data: png, gate: gate)

        let session = makeStubSession()
        let loader = ScreenImageLoader(urlSession: session)

        // Start preload at 2048px.
        let preloadTask = Task {
            await loader.prefetch(urls: [heroURL], maxConcurrency: 1, maxPixelSize: 2048)
        }
        try await waitUntil { StubMediaURLProtocol.requestCount(for: heroURL) == 1 }

        // View asks for 1024px (initial .zero size), then cancels when GeometryReader measures 1408px.
        let initialViewTask = Task {
            await loader.loadImage(from: heroURL, maxPixelSize: 1024)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        initialViewTask.cancel()
        let cancelledResult = await initialViewTask.value
        XCTAssertNil(cancelledResult)

        let resizedViewTask = Task {
            await loader.loadImage(from: heroURL, maxPixelSize: 1408)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: heroURL), 1)

        gate.release()
        await preloadTask.value
        let resizedImage = await resizedViewTask.value
        XCTAssertNotNil(resizedImage)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: heroURL), 1)

        // A larger waiter upgrades the same transfer.
        let upsizeURL = URL(string: "https://img.appactor.test/coalesce-upsize.png")!
        let upsizeGate = StubGate()
        StubMediaURLProtocol.register(url: upsizeURL, statusCode: 200, contentType: "image/png", data: png, gate: upsizeGate)
        let smallTask = Task { await loader.loadImage(from: upsizeURL, maxPixelSize: 1024) }
        try await waitUntil { StubMediaURLProtocol.requestCount(for: upsizeURL) == 1 }
        let largeTask = Task { await loader.loadImage(from: upsizeURL, maxPixelSize: 2048) }
        try await Task.sleep(nanoseconds: 30_000_000)
        upsizeGate.release()
        let (smallImg, largeImg) = await (smallTask.value, largeTask.value)
        XCTAssertNotNil(smallImg)
        XCTAssertNotNil(largeImg)
        XCTAssertEqual(StubMediaURLProtocol.requestCount(for: upsizeURL), 1)
    }

    // MARK: - Helpers

    private func waitUntil(timeoutSeconds: TimeInterval = 3.0, _ predicate: @escaping @Sendable () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for condition after \(timeoutSeconds)s")
    }

    @MainActor
    private func waitUntilMainActor(timeoutSeconds: TimeInterval = 3.0, _ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for condition after \(timeoutSeconds)s")
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubMediaURLProtocol.self]
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    private func makeFakeMP4(totalBytes: Int) -> Data {
        var bytes: [UInt8] = [0x00, 0x00, 0x00, 0x18] // box size
        bytes.append(contentsOf: "ftypisom".utf8)
        if totalBytes > bytes.count {
            bytes.append(contentsOf: repeatElement(0x00, count: totalBytes - bytes.count))
        }
        return Data(bytes.prefix(totalBytes))
    }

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
        ctx.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.4, alpha: 1))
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

private final class StubGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var callbacks: [() -> Void] = []

    func onRelease(_ callback: @escaping () -> Void) {
        lock.lock()
        if released {
            lock.unlock()
            DispatchQueue.global().async(execute: callback)
            return
        }
        callbacks.append(callback)
        lock.unlock()
    }

    func release() {
        lock.lock()
        guard !released else {
            lock.unlock()
            return
        }
        released = true
        let pending = callbacks
        callbacks.removeAll()
        lock.unlock()
        for callback in pending {
            DispatchQueue.global().async(execute: callback)
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool = false) { self.value = value }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int = 0) { self.value = value }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Int) { lock.lock(); value = newValue; lock.unlock() }
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
}

private final class LockedStringArray: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    func values() -> [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class LockedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func get() -> Task<Void, Never>? { lock.lock(); defer { lock.unlock() }; return task }
    func set(_ newValue: Task<Void, Never>) { lock.lock(); task = newValue; lock.unlock() }
}

private actor AsyncSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        fired = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if fired { return }
        await withCheckedContinuation { continuation in
            if fired {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private final class StubMediaURLProtocol: URLProtocol {
    struct Stub {
        let statusCode: Int
        let contentType: String?
        let data: Data
        let delay: TimeInterval
        let chunkCount: Int
        let chunkSize: Int
        let omitContentLength: Bool
        let redirectTo: URL?
        let gate: StubGate?
    }

    private static let lock = NSLock()
    private static var stubs: [URL: Stub] = [:]
    private static var counts: [URL: Int] = [:]
    private static var startedVideos: [URL] = []
    private static var activeImages = 0
    private static var maxImages = 0
    private static var activeVideos = 0
    private static var maxVideos = 0
    private var cancelled = false

    static func reset() {
        lock.lock()
        stubs.removeAll()
        counts.removeAll()
        startedVideos.removeAll()
        activeImages = 0
        maxImages = 0
        activeVideos = 0
        maxVideos = 0
        lock.unlock()
    }

    static func register(
        url: URL,
        statusCode: Int,
        contentType: String?,
        data: Data,
        delay: TimeInterval = 0,
        chunkCount: Int = 0,
        chunkSize: Int = 0,
        omitContentLength: Bool = false,
        redirectTo: URL? = nil,
        gate: StubGate? = nil
    ) {
        lock.lock()
        stubs[url] = Stub(
            statusCode: statusCode,
            contentType: contentType,
            data: data,
            delay: delay,
            chunkCount: chunkCount,
            chunkSize: chunkSize,
            omitContentLength: omitContentLength,
            redirectTo: redirectTo,
            gate: gate
        )
        lock.unlock()
    }

    static func startedVideoURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return startedVideos
    }

    static func requestCount(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[url] ?? 0
    }

    static func maxConcurrentImageRequests() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return maxImages
    }

    static func maxConcurrentVideoRequests() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return maxVideos
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let isVideo = url.pathExtension.lowercased() == "mp4"
        Self.lock.lock()
        Self.counts[url, default: 0] += 1
        let stub = Self.stubs[url]
        if isVideo {
            Self.startedVideos.append(url)
            Self.activeVideos += 1
            Self.maxVideos = max(Self.maxVideos, Self.activeVideos)
        } else {
            Self.activeImages += 1
            Self.maxImages = max(Self.maxImages, Self.activeImages)
        }
        Self.lock.unlock()

        let finishCounters = {
            Self.lock.lock()
            if isVideo {
                Self.activeVideos = max(0, Self.activeVideos - 1)
            } else {
                Self.activeImages = max(0, Self.activeImages - 1)
            }
            Self.lock.unlock()
        }

        guard let stub else {
            finishCounters()
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        let deliver = { [weak self] in
            defer { finishCounters() }
            guard let self, !self.cancelled else { return }
            if let redirectTo = stub.redirectTo {
                let redirectResponse = HTTPURLResponse(
                    url: url,
                    statusCode: stub.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": redirectTo.absoluteString]
                )!
                self.client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectTo), redirectResponse: redirectResponse)
                return
            }
            var headers: [String: String] = [:]
            if let contentType = stub.contentType {
                headers["Content-Type"] = contentType
            }
            if !stub.omitContentLength {
                let total = stub.chunkCount > 0 ? stub.chunkCount * stub.chunkSize : stub.data.count
                headers["Content-Length"] = String(total)
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if stub.chunkCount > 0 && stub.chunkSize > 0 {
                let chunk = Data(stub.data.prefix(stub.chunkSize))
                for _ in 0..<stub.chunkCount {
                    if self.cancelled { return }
                    self.client?.urlProtocol(self, didLoad: chunk)
                }
            } else if !stub.data.isEmpty {
                self.client?.urlProtocol(self, didLoad: stub.data)
            }
            if !self.cancelled {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        if let gate = stub.gate {
            gate.onRelease(deliver)
        } else if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}
