import XCTest
import CoreText
import CryptoKit
import SwiftUI
@testable import AppActorScreens
@testable import AppActorUI

private actor FontRequestCounter {
    var count = 0
    func increment() { count += 1 }
}

final class ScreenFontAndXMLTests: XCTestCase {
    private let source = "https://storage.appactor.com/fonts/orgs/11111111-1111-1111-1111-111111111111/projects/22222222-2222-2222-2222-222222222222/" + String(repeating: "a", count: 48)

    private func sample() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "DM", withExtension: "ttf", subdirectory: "FontFixtures"))
        return try Data(contentsOf: url)
    }

    private func entry(_ data: Data, _ changes: [String: JSONValue] = [:]) -> JSONValue {
        let fields: [String: JSONValue] = [
            "family": .string("DM"), "weight": .int(400), "italic": .bool(false),
            "minWeight": .int(100), "maxWeight": .int(1000),
            "url": .string(source), "format": .string("ttf"), "bytes": .int(Int64(data.count)),
            "sha256": .string(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        ]
        return .object(fields.merging(changes) { _, updated in updated })
    }

    private func flow(_ entries: [JSONValue], _ node: ScreenNode) -> ResolvedFlow {
        ResolvedFlow(schemaVersion: "1.0", compilerDigest: "local", minSdkVersion: "0.0.1",
                     capabilities: [], id: "test", language: "en", direction: .ltr, entry: "one",
                     screens: [ResolvedScreen(id: "one", presentation: .fullscreen, body: ScreenBodySection(child: node))],
                     additionalFields: ["fonts": .array(entries)])
    }

    func testOnlyUsedFacesFromOneScopedStoragePathSurviveFlowDecoding() throws {
        let bytes = Data(repeating: 1, count: 24)
        let raw = entry(bytes)
        let node = ScreenNode(type: "Column", children: [
            ScreenNode(type: "Text", properties: ["fontFamily": .string("DM")])
        ])
        let original = flow([raw, raw, entry(bytes, ["family": .string("Unused")])], node)
        let decoded = try JSONDecoder().decode(ResolvedFlow.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(ScreenFontAsset.used(in: decoded).count, 1)
        let otherProject = source.replacingOccurrences(of: "22222222-", with: "33333333-")
        XCTAssertTrue(ScreenFontAsset.used(in: flow([raw, entry(bytes, ["url": .string(otherProject)])], node)).isEmpty)
        XCTAssertTrue(ScreenFontAsset.used(in: flow(Array(repeating: raw, count: 17), node)).isEmpty)
        let large = entry(bytes, ["bytes": .int(5 * 1024 * 1024)])
        XCTAssertTrue(ScreenFontAsset.used(in: flow(Array(repeating: large, count: 5), node)).isEmpty)
        for invalid in [
            source + "?x", source + "#", source + "/../x", source + "%2F", source + "\n",
            source.replacingOccurrences(of: "https:", with: "http:"),
            source.replacingOccurrences(of: ".com/", with: ".com.attacker.example/"),
            source.replacingOccurrences(of: ".com/", with: ".com:443/"),
            source.replacingOccurrences(of: "https://", with: "https://user@")
        ] {
            XCTAssertNil(ScreenFontAsset(entry(bytes, ["url": .string(invalid)])))
        }
        XCTAssertNil(ScreenFontAsset(entry(bytes, ["bytes": .int(5 * 1024 * 1024 + 1)])))
        XCTAssertNil(ScreenFontAsset(entry(bytes, ["sha256": .string("../invalid")])))
    }

    func testVariableFaceUsesExactWeightAndScopedFamily() throws {
        let data = try sample()
        let asset = try XCTUnwrap(ScreenFontAsset(entry(data)))
        let face = try XCTUnwrap(ScreenFontFace(asset, data: data))
        let fonts = ScreenFontSet(assets: [asset], faces: [face])
        XCTAssertNil(fonts.match("dm", weight: 550, italic: false))
        for value in [550, 650, 820, 930] {
            let font = face.font(size: 27, weight: value)
            let axes = CTFontCopyVariation(font) as? [NSNumber: NSNumber]
            XCTAssertEqual(axes?[NSNumber(value: 0x77676874)]?.intValue, value)
            XCTAssertEqual(CTFontGetSize(font), 27)
            XCTAssertTrue((CTFontCopyFamilyName(font) as String).contains("DM Sans"))
            XCTAssertGreaterThan(ScreenTypography.nativeWeight(value), ScreenTypography.nativeWeight(value - 1))
        }
        XCTAssertGreaterThan(ScreenTypography.naturalLineHeight(scaledFontSize: 27, weight: 650,
                                                               family: "DM", fonts: fonts), 20)
    }

    func testStaticFaceChoiceMatchesDashboardWeightOrder() throws {
        let data = try sample()
        func single(_ weight: Int64, italic: Bool = false) throws -> ScreenFontFace {
            let raw = entry(data, ["weight": .int(weight), "minWeight": .int(weight),
                                   "maxWeight": .int(weight), "italic": .bool(italic)])
            return try XCTUnwrap(ScreenFontFace(try XCTUnwrap(ScreenFontAsset(raw)), data: data))
        }
        let faces = try [single(400), single(700), single(500, italic: true)]
        let fonts = ScreenFontSet(assets: faces.map(\.asset), faces: faces)
        XCTAssertEqual(fonts.match("DM", weight: 550, italic: false)?.asset.weight, 700)
        XCTAssertEqual(fonts.match("DM", weight: 500, italic: false)?.asset.weight, 400)
        XCTAssertEqual(fonts.match("DM", weight: 650, italic: true)?.asset.weight, 500)
    }

    func testLoadsCoalesceAndDiskCacheIsVerifiedBeforeReuse() async throws {
        let data = try sample()
        let asset = try XCTUnwrap(ScreenFontAsset(entry(data)))
        let disk = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: disk) }
        let requests = FontRequestCounter()
        let loader = ScreenFontLoader(directory: disk) { _ in
            await requests.increment()
            return data
        }
        async let first = loader.load([asset])
        async let second = loader.load([asset])
        let results = await [first, second]
        XCTAssertEqual(results.map { $0.faces.count }, [1, 1])
        let count = await requests.count
        XCTAssertEqual(count, 1)
        let offline = ScreenFontLoader(directory: disk) { _ in throw URLError(.notConnectedToInternet) }
        let hit = await offline.load([asset])
        XCTAssertEqual(hit.faces.count, 1)
        var tampered = data
        tampered[10] ^= 1
        let path = disk.appendingPathComponent(asset.sha256)
        try tampered.write(to: path)
        let invalid = tampered
        let cold = ScreenFontLoader(directory: disk) { _ in invalid }
        let miss = await cold.load([asset])
        XCTAssertTrue(miss.faces.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertEqual(ScreenTypography.resolvedFont(size: 17, weight: 400, family: "DM", design: .default,
                                                      textStyle: .body, scaledSize: 17, fonts: miss),
                       Font.system(size: 17, weight: .regular, design: .default))
    }

    @MainActor
    func testPreloadWaitsForRequiredFacesAndFirstPaintUsesCache() async throws {
        let data = try sample()
        let document = flow([entry(data)], ScreenNode(type: "Text", properties: ["fontFamily": .string("DM")]))
        let requests = FontRequestCounter()
        let loader = ScreenFontLoader(directory: nil) { _ in
            await requests.increment()
            try await Task.sleep(for: .milliseconds(50))
            return data
        }
        let imageLoader = ScreenImageLoader()
        let videos = ScreenVideoCache()
        let pack = try JSONEncoder().encode(document)
        let preload = await ScreenMediaPreloader.warmPriorityFlow(
            from: pack, imageLoader: imageLoader, videoCache: videos, reduceMotion: true,
            allowInsecureLocalhost: false, deadline: 3, fontLoader: loader
        )
        XCTAssertNotNil(preload)
        let cached = await loader.cachedFaces(ScreenFontAsset.used(in: document))
        XCTAssertEqual(cached.count, 1)
        let session = try ScreenPresentationSession(flow: document)
        _ = await ScreenMediaPreloader.warmPriorityFlow(
            flow: document, imageLoader: imageLoader, videoCache: videos, reduceMotion: true,
            allowInsecureLocalhost: false, deadline: 0, fontLoader: loader,
            onFont: { face in session.installFont(face) }
        )
        XCTAssertEqual(session.fonts.faces.count, 1)
        let count = await requests.count
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testPreloadTimeoutUsesFallbackThenUpdatesWithoutWaitingForLaterCarouselPages() async throws {
        let data = try sample()
        let pages = ["First", "Second", "Third"].map { name in
            ScreenNode(type: "Text", properties: ["fontFamily": .string(name)])
        }
        let manifest = ["Unused", "Third", "First", "Second"].map { entry(data, ["family": .string($0)]) }
        let document = flow(manifest, ScreenNode(type: "Carousel", children: pages))
        let plan = ScreenMediaPreloader.extractFlowMedia(from: document)
        XCTAssertEqual(plan.fonts.map(\.family), ["First", "Second", "Third"])
        XCTAssertEqual(plan.priorityFontCount, 2)
        let session = try ScreenPresentationSession(flow: document)
        let loader = ScreenFontLoader(directory: nil) { asset in
            try await Task.sleep(for: .milliseconds(80))
            if asset.family == "Second" { throw URLError(.timedOut) }
            return data
        }
        let preload = await ScreenMediaPreloader.warmPriorityFlow(
            flow: document, imageLoader: ScreenImageLoader(), videoCache: ScreenVideoCache(), reduceMotion: false,
            allowInsecureLocalhost: false, deadline: 0, fontLoader: loader,
            onFont: { face in session.installFont(face) }
        )
        XCTAssertTrue(session.fonts.faces.isEmpty)
        await preload?.value
        XCTAssertEqual(session.fonts.faces.map(\.asset.family), ["First", "Third"])
        XCTAssertNil(session.fonts.match("Second", weight: 400, italic: false))
    }

    func testCancellingLastFontWaiterStopsDownload() async throws {
        let asset = try XCTUnwrap(ScreenFontAsset(entry(try sample())))
        let started = expectation(description: "font request started")
        let cancelled = expectation(description: "last waiter cancels transfer")
        let loader = ScreenFontLoader(directory: nil) { _ in
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                cancelled.fulfill()
                throw error
            }
            return Data()
        }
        let preload = Task { await loader.load([asset]) }
        await fulfillment(of: [started], timeout: 2)
        preload.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        let result = await preload.value
        XCTAssertTrue(result.faces.isEmpty)
    }

    func testBothSkewsUseTheSamePhysicalOrigin() {
        let size = CGSize(width: 100, height: 40)
        for (index, name) in ["topLeft", "top", "topRight", "left", "center", "right",
                              "bottomLeft", "bottom", "bottomRight"].enumerated() {
            let style = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Text", properties: [
                "skewX": .int(45), "skewY": .int(-45), "transformOrigin": .string(name)
            ]))
            let pivot = CGPoint(x: (index % 3) * 50, y: (index / 3) * 20)
            let matrix = style.plane.shear(in: size)
            let point = CGPoint(x: pivot.x + 2, y: pivot.y + 5).applying(matrix)
            XCTAssertEqual(point.x, pivot.x + 5, accuracy: 0.001)
            XCTAssertEqual(point.y, pivot.y + 3, accuracy: 0.001)
            XCTAssertEqual(style.overriding(padding: .zero).plane, style.plane)
        }
        XCTAssertEqual(ScreenPlaneTransform().shear(in: size), .identity)
    }

    func testBorderAndDividerPatternsIncludingLegacyStateReset() {
        let style = ScreenBorderStyle.parse(from: ["border": .object(["style": .string("dotted"), "width": .int(2)])])
        XCTAssertEqual(style?.pattern.stroke(width: 2).lineCap, .round)
        XCTAssertEqual(ScreenStrokePattern.divider(ScreenNode(type: "Divider", properties: ["dashed": .bool(true)])), .dashed)
        let solid = ScreenNode(type: "Divider", properties: ["dashed": .bool(true), "borderStyle": .string("solid")])
        XCTAssertEqual(ScreenStrokePattern.divider(solid), .solid)
        XCTAssertEqual(ScreenStrokePattern.solid.stroke(width: 1).dash, [])
    }

    @MainActor
    func testChoiceGroupWrapUsesIntrinsicCardSizesAndSpacing() throws {
        let options = [60, 50, 70].enumerated().map { index, width in
            ScreenNode(type: "Choice", child: ScreenNode(type: "Container", properties: [
                "width": .int(Int64(width)), "height": .int(30)
            ]), properties: ["value": .string("item-\(index)")])
        }
        let group = ScreenNode(type: "ChoiceGroup", children: options, properties: [
            "name": .string("test"), "wrap": .bool(true), "spacing": .int(8), "wrapAlignment": .string("center")
        ])
        let session = try ScreenPresentationSession(flow: flow([], group))
        func height(at width: CGFloat) throws -> Int {
            let groupView = ScreenChoiceGroupView(node: group, session: session, screenId: "one", path: "body")
            let rendering = ImageRenderer(content: groupView)
            rendering.proposedSize = ProposedViewSize(width: width, height: nil)
            let image = try XCTUnwrap(rendering.cgImage)
            XCTAssertEqual(image.width, Int(width))
            return image.height
        }
        XCTAssertEqual(try height(at: 130), 68)
        XCTAssertEqual(try height(at: 210), 30)
    }
}
