import XCTest
import SwiftUI
@testable import AppActorScreens
@testable import AppActorUI

final class ScreenLayoutAndStyleTests: XCTestCase {
    func testScreenNodeAccessorsAndStableIdentity() {
        let node = ScreenNode(
            type: "Container",
            id: "legacy-id",
            properties: [
                "nodeId": .string("nd_42"),
                "partIndex": .int(3),
                "fillsWidth": .bool(true),
                "spacing": .double(12.5),
                "color": .object(["light": .string("#007AFFFF"), "dark": .string("#0A84FFFF")])
            ]
        )

        XCTAssertEqual(node.nodeId, "nd_42")
        XCTAssertEqual(node.partIndex, 3)
        XCTAssertEqual(node.stableIdentity(screenId: "home", path: "body[0]"), "nd_42")
        XCTAssertTrue(node.fillsWidth)
        XCTAssertFalse(node.fillsHeight)
        XCTAssertEqual(node.double("spacing"), 12.5)
        XCTAssertEqual(node.adaptiveColor("color"), AdaptiveHexPair(light: "#007AFFFF", dark: "#0A84FFFF"))

        let fallbackNode = ScreenNode(type: "Row")
        XCTAssertEqual(fallbackNode.stableIdentity(screenId: "home", path: "body[1]"), "home:body[1]")
    }

    func testHexColorAdaptiveResolutionAndBlurMapping() {
        let rgba = ScreenStyleParser.parseHexRGBA("#007AFF80")
        XCTAssertNotNil(rgba)
        XCTAssertEqual(rgba?.r ?? 0, 0.0, accuracy: 0.01)
        XCTAssertEqual(rgba?.g ?? 0, 122.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(rgba?.b ?? 0, 1.0, accuracy: 0.01)
        XCTAssertEqual(rgba?.a ?? 0, 128.0 / 255.0, accuracy: 0.01)

        let adaptive: JSONValue = .object([
            "light": .string("#112233FF"),
            "dark": .string("#DDEEFFCC")
        ])
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: adaptive, colorScheme: .light), "#112233FF")
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: adaptive, colorScheme: .dark), "#DDEEFFCC")

        // Compiled screen colors already bake `opacity` into `#RRGGBBAA` alpha; resolveRGBA must not double-multiply.
        let translucent: JSONValue = .object([
            "light": .string("#11223380"),
            "dark": .string("#DDEEFF80"),
            "opacity": .double(0.5)
        ])
        let resolvedTranslucent = ScreenStyleParser.resolveRGBA(translucent, colorScheme: .light)
        XCTAssertEqual(resolvedTranslucent?.a ?? 0, 128.0 / 255.0, accuracy: 0.001)

        XCTAssertNil(ScreenStyleParser.blurMaterial(for: .none))
        XCTAssertNotNil(ScreenStyleParser.blurMaterial(for: .ultraThin))
        XCTAssertNotNil(ScreenStyleParser.blurMaterial(for: .regular))
        XCTAssertNotNil(ScreenStyleParser.blurMaterial(for: .ultraThick))
    }

    func testGradientParsingLinearRadialConic() {
        let colors: JSONValue = .array([.string("#FFFFFFFF"), .string("#000000FF")])
        let linear = ScreenGradientSpec.parse(from: .object([
            "type": .string("LinearGradient"),
            "direction": .string("diagonal"),
            "colors": colors
        ]))
        XCTAssertEqual(linear?.kind, .linear)
        XCTAssertEqual(linear?.start, CGPoint(x: 0, y: 0))
        XCTAssertEqual(linear?.end, CGPoint(x: 1, y: 1))

        let radial = ScreenGradientSpec.parse(from: .object([
            "type": .string("RadialGradient"),
            "center": .object(["x": .double(0.25), "y": .double(0.75)]),
            "colors": colors
        ]))
        XCTAssertEqual(radial?.kind, .radial)
        XCTAssertEqual(radial?.center, CGPoint(x: 0.25, y: 0.75))
        // CSS radial-gradient farthest-corner from (50, 300) in 200x400 -> hypot(150, 300).
        XCTAssertEqual(radial?.radialEndRadius(in: CGSize(width: 200, height: 400)) ?? 0, hypot(150, 300), accuracy: 0.001)

        let conic = ScreenGradientSpec.parse(from: .object([
            "type": .string("ConicGradient"),
            "angle": .double(90),
            "colors": colors
        ]))
        XCTAssertEqual(conic?.kind, .conic)
        XCTAssertEqual(conic?.angleDegrees, 90)
        // CSS 0° is 12 o'clock; SwiftUI AngularGradient 0° is 3 o'clock (-90° shift).
        XCTAssertEqual(conic?.conicStartAngleDegrees ?? -999, 0, accuracy: 0.001)
    }

    func testGridTrackLayoutLeavesTrailingTracksEmpty() {
        let layout = GridTrackLayoutEngine.compute(
            availableWidth: 320,
            columns: 3,
            columnSpacing: 10,
            itemCount: 5
        )
        XCTAssertEqual(layout.columnWidth, 100, accuracy: 0.001)
        XCTAssertEqual(layout.rows, 2)
        XCTAssertEqual(layout.lastRowCount, 2)
        XCTAssertEqual(layout.trailingEmptyTracks, 1)
    }

    func testWrapLayoutWrappingAndLogicalOrdering() {
        let sizes = [
            CGSize(width: 80, height: 30),
            CGSize(width: 90, height: 40),
            CGSize(width: 60, height: 30)
        ]
        let layout = WrapLayoutEngine.compute(
            sizes: sizes,
            maxWidth: 180,
            spacing: 8,
            runSpacing: 12,
            alignment: "start",
            crossAxisAlignment: "center"
        )
        XCTAssertEqual(layout.items.count, 3)
        XCTAssertEqual(layout.items[0].x, 0, accuracy: 0.001)
        XCTAssertEqual(layout.items[1].x, 88, accuracy: 0.001)
        XCTAssertEqual(layout.items[2].x, 0, accuracy: 0.001) // wrapped to run 2, logical leading edge
        XCTAssertEqual(layout.items[2].y, 52, accuracy: 0.001)
    }

    func testMatchBranchSelectionWithFlowStateStore() throws {
        let store = try FlowStateStore(declarations: [
            StateVarDeclaration(name: "isPro", type: .boolean, defaultValue: .bool(false))
        ])
        let matchNode = ScreenNode(
            type: "Match",
            properties: [
                "cases": .array([
                    .object([
                        "when": .string("state.isPro == true"),
                        "child": .object(["type": .string("Text"), "text": .string("PRO")])
                    ])
                ]),
                "default": .object(["type": .string("Text"), "text": .string("FREE")])
            ]
        )

        let freeSel = MatchBranchSelector.select(matchNode: matchNode, context: store.conditionContext())
        guard case .default = freeSel else {
            return XCTFail("Expected default branch, got \(String(describing: freeSel))")
        }

        try store.set("isPro", value: .bool(true))
        let proSel = MatchBranchSelector.select(matchNode: matchNode, context: store.conditionContext())
        guard case .case(let index, _, _) = proSel else {
            return XCTFail("Expected case branch, got \(String(describing: proSel))")
        }
        XCTAssertEqual(index, 0)
    }

    @MainActor
    func testFlexStackLayoutFillsCrossAxisWhenProposedBounded() {
        let box = FrameBox()
        let root = FlexStackLayout(
            axis: .vertical,
            spacing: 0,
            mainAxisAlignment: "start",
            crossAxisAlignment: "center",
            layoutDirection: .leftToRight,
            fillsCrossAxis: true
        ) {
            Color.clear
                .frame(width: 40, height: 20)
                .background(captureFrame(box, key: "child"))
        }
        .background(captureFrame(box, key: "stack"))
        .frame(width: 300, height: 100, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root)

        let stackFrame = box.frames["stack"]
        let childFrame = box.frames["child"]
        XCTAssertNotNil(stackFrame)
        XCTAssertNotNil(childFrame)
        XCTAssertEqual(stackFrame?.width ?? 0, 300, accuracy: 0.5)
        XCTAssertEqual(stackFrame?.height ?? 0, 20, accuracy: 0.5)
        XCTAssertEqual(childFrame?.midX ?? 0, 150, accuracy: 0.5)
    }

    @MainActor
    func testFlexStackLayoutFillsMainAxisWhenProposedBounded() {
        let box = FrameBox()
        let root = FlexStackLayout(
            axis: .horizontal,
            spacing: 0,
            mainAxisAlignment: "start",
            crossAxisAlignment: "start",
            layoutDirection: .leftToRight,
            fillsMainAxis: true
        ) {
            Color.clear
                .frame(width: 40, height: 20)
        }
        .background(captureFrame(box, key: "row"))
        .frame(width: 280, height: 80, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root)

        let rowFrame = box.frames["row"]
        XCTAssertNotNil(rowFrame)
        XCTAssertEqual(rowFrame?.width ?? 0, 280, accuracy: 0.5)
        XCTAssertEqual(rowFrame?.height ?? 0, 20, accuracy: 0.5)
    }

    @MainActor
    func testSurfaceModifierAlignmentStretchResetAndTextFrameAlignment() {
        XCTAssertEqual(ScreenTypography.frameAlignment(for: .center), .top)
        XCTAssertEqual(ScreenTypography.frameAlignment(for: .trailing), .topTrailing)
        XCTAssertEqual(ScreenTypography.frameAlignment(for: .leading), .topLeading)

        let box = FrameBox()
        let buttonStyle = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Button", properties: ["height": .double(60)]))
        let emptyContainerStyle = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Container", properties: ["height": .double(72)]))
        let grandchildStyle = ScreenSurfaceStyle.parse(from: ScreenNode(type: "Container"))

        let root = VStack(spacing: 0) {
            Color.clear
                .frame(width: 40, height: 20)
                .background(captureFrame(box, key: "buttonLabel"))
                .background(
                    StretchProbe { h, v in
                        box.childStretch = (h, v)
                    }
                )
                .screenSurface(buttonStyle, contentAlignment: .center)
                .background(captureFrame(box, key: "button"))

            Color.clear
                .frame(width: 0, height: 0)
                .screenSurface(emptyContainerStyle)
                .background(captureFrame(box, key: "emptyContainer"))

            Color.clear
                .frame(width: 10, height: 10)
                .screenSurface(grandchildStyle)
                .background(captureFrame(box, key: "unmodified"))
        }
        .environment(\.screenStretchedHorizontally, true)
        .environment(\.screenStretchedVertically, true)
        .frame(width: 300, height: 200, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root)

        XCTAssertEqual(box.frames["button"]?.width ?? 0, 300, accuracy: 0.5)
        XCTAssertEqual(box.frames["button"]?.height ?? 0, 60, accuracy: 0.5)
        XCTAssertEqual(box.frames["buttonLabel"]?.midX ?? 0, 150, accuracy: 0.5)
        XCTAssertEqual(box.frames["buttonLabel"]?.midY ?? 0, 30, accuracy: 0.5)
        XCTAssertEqual(box.childStretch?.0, false)
        XCTAssertEqual(box.childStretch?.1, false)
        XCTAssertEqual(box.frames["emptyContainer"]?.width ?? 0, 300, accuracy: 0.5)
        XCTAssertEqual(box.frames["emptyContainer"]?.height ?? 0, 72, accuracy: 0.5)
        XCTAssertEqual(box.frames["unmodified"]?.width ?? 0, 300, accuracy: 0.5)
    }

    func testAsymmetricCornerRadiiPreserveFullBadgeCurvesMatchingWebAndCompose() {
        // 78×22 POPULAR badge with topTrailing=16, bottomLeading=18 (opposite corners 0).
        let badgeRect = CGRect(x: 0, y: 0, width: 78, height: 22)
        let badge = ScreenRoundedCornersShape.resolvedCornerRadii(tl: 0, tr: 16, bl: 18, br: 0, in: badgeRect)
        XCTAssertEqual(badge.tl, 0, accuracy: 0.01)
        XCTAssertEqual(badge.tr, 16, accuracy: 0.01)
        XCTAssertEqual(badge.bl, 18, accuracy: 0.01)
        XCTAssertEqual(badge.br, 0, accuracy: 0.01)

        // Uniform huge radii still scale proportionally down to height / 2 (capsule).
        let pillRect = CGRect(x: 0, y: 0, width: 120, height: 44)
        let pill = ScreenRoundedCornersShape.resolvedCornerRadii(tl: 999, tr: 999, bl: 999, br: 999, in: pillRect)
        XCTAssertEqual(pill.tl, 22, accuracy: 0.01)
        XCTAssertEqual(pill.tr, 22, accuracy: 0.01)
        XCTAssertEqual(pill.bl, 22, accuracy: 0.01)
        XCTAssertEqual(pill.br, 22, accuracy: 0.01)
    }

    func testElementSafeAreaFlagsParseAndApplyOnSurfaceStyle() throws {
        let json = """
        {
          "type": "Container",
          "padding": { "top": 8, "leading": 0, "trailing": 16, "bottom": 12 },
          "safeArea": { "top": true, "bottom": false }
        }
        """
        let node = try JSONDecoder().decode(ScreenNode.self, from: Data(json.utf8))
        let style = ScreenSurfaceStyle.parse(from: node)
        XCTAssertTrue(style.safeTop)
        XCTAssertFalse(style.safeBottom)
        XCTAssertEqual(style.padding.top, 8)
        XCTAssertEqual(style.padding.bottom, 12)
    }

    @MainActor
    func testStackOverlayLayoutFillsBoundsAndCentersIconInsideCloseButtonAndStretchedColumn() {
        let box = FrameBox()
        let closeCircle = StackOverlayLayout(
            defaultAlignment: .center,
            layoutDirection: .leftToRight,
            fillsWidth: true,
            fillsHeight: true
        ) {
            Color.clear
                .frame(width: 14, height: 14)
                .background(captureFrame(box, key: "closeIcon"))
        }
        .background(captureFrame(box, key: "closeStack"))
        .frame(width: 36, height: 36, alignment: .topLeading)

        let cardIconRow = StackOverlayLayout(
            defaultAlignment: .center,
            layoutDirection: .leftToRight,
            fillsWidth: true,
            fillsHeight: false
        ) {
            Color.clear
                .frame(width: 24, height: 24)
                .background(captureFrame(box, key: "cardIcon"))
        }
        .background(captureFrame(box, key: "cardStack"))
        .frame(width: 100, alignment: .topLeading)

        let root = VStack(alignment: .leading, spacing: 10) {
            closeCircle
            cardIconRow
        }
        .frame(width: 200, height: 120, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root)

        XCTAssertEqual(box.frames["closeStack"]?.width ?? 0, 36, accuracy: 0.5)
        XCTAssertEqual(box.frames["closeStack"]?.height ?? 0, 36, accuracy: 0.5)
        XCTAssertEqual(box.frames["closeIcon"]?.midX ?? 0, box.frames["closeStack"]?.midX ?? -1, accuracy: 0.5)
        XCTAssertEqual(box.frames["closeIcon"]?.midY ?? 0, box.frames["closeStack"]?.midY ?? -1, accuracy: 0.5)

        XCTAssertEqual(box.frames["cardStack"]?.width ?? 0, 100, accuracy: 0.5)
        XCTAssertEqual(box.frames["cardStack"]?.height ?? 0, 24, accuracy: 0.5)
        XCTAssertEqual(box.frames["cardIcon"]?.midX ?? 0, box.frames["cardStack"]?.midX ?? -1, accuracy: 0.5)
    }

    @MainActor
    func testMultilineTextInsideFlexStackKeepsFullTwoLineHeightWithoutSquashing() {
        let box = FrameBox()
        let title = Text("Your Watch Doesn't Have To Look Boring")
            .font(.system(size: 30, weight: .bold))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .background(captureFrame(box, key: "title"))

        let root = FlexStackLayout(
            axis: .vertical,
            spacing: 12,
            mainAxisAlignment: "start",
            crossAxisAlignment: "center",
            layoutDirection: .leftToRight,
            fillsMainAxis: true,
            fillsCrossAxis: true
        ) {
            title
            Color.clear
                .layoutValue(key: FlexChildLayoutValueKey.self, value: 1)
        }
        .frame(width: 345, height: 220, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root)

        let titleHeight = box.frames["title"]?.height ?? 0
        XCTAssertGreaterThan(titleHeight, 60, "Expected full 2-line height, got \(titleHeight)")
        XCTAssertLessThan(titleHeight, 95, "Expected lineLimit(2) cap, got \(titleHeight)")
    }

    @MainActor
    func testSpacerExpandsOnlyAlongParentFlexAxis() {
        let box = FrameBox()
        let closeRow = FlexStackLayout(
            axis: .horizontal,
            spacing: 0,
            mainAxisAlignment: "start",
            crossAxisAlignment: "center",
            layoutDirection: .leftToRight
        ) {
            ScreenSpacerView(node: ScreenNode(type: "Spacer"))
                .environment(\.screenFlexAxis, .horizontal)
                .layoutValue(key: FlexChildLayoutValueKey.self, value: 1)
            Color.clear
                .frame(width: 36, height: 36)
                .background(captureFrame(box, key: "closeButton"))
        }
        .background(captureFrame(box, key: "closeRow"))

        let stackRoot = StackOverlayLayout(
            defaultAlignment: .topLeading,
            layoutDirection: .leftToRight,
            fillsWidth: true,
            fillsHeight: true
        ) {
            closeRow
        }
        .frame(width: 390, height: 600, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(stackRoot, size: CGSize(width: 390, height: 600))

        XCTAssertEqual(box.frames["closeRow"]?.width ?? 0, 390, accuracy: 0.5)
        XCTAssertEqual(box.frames["closeRow"]?.height ?? 0, 36, accuracy: 0.5)
        XCTAssertEqual(box.frames["closeButton"]?.minY ?? -1, 0, accuracy: 0.5)
        XCTAssertEqual(box.frames["closeButton"]?.maxX ?? 0, 390, accuracy: 0.5)

        let colRoot = FlexStackLayout(
            axis: .vertical,
            spacing: 0,
            mainAxisAlignment: "start",
            crossAxisAlignment: "start",
            layoutDirection: .leftToRight
        ) {
            ScreenSpacerView(node: ScreenNode(type: "Spacer"))
                .environment(\.screenFlexAxis, .vertical)
                .layoutValue(key: FlexChildLayoutValueKey.self, value: 1)
            Color.clear
                .frame(width: 80, height: 24)
        }
        .background(captureFrame(box, key: "column"))
        .frame(width: 300, height: 200, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(colRoot, size: CGSize(width: 300, height: 200))

        XCTAssertEqual(box.frames["column"]?.width ?? 0, 80, accuracy: 0.5)
        XCTAssertEqual(box.frames["column"]?.height ?? 0, 200, accuracy: 0.5)
    }

    @MainActor
    func testHeaderRowLayoutSymmetryPreventsTitleCollisionAndSafeAreaClampsKeyboardLeak() {
        let box = FrameBox()
        let header = ScreenHeaderRowLayout(minHeight: 52, alignLeading: false) {
            Color.clear
                .frame(width: 0, height: 0)
                .layoutValue(key: ScreenHeaderSlotKey.self, value: .leading)
            Text("A Very Long Centered Paywall Header Title")
                .font(.headline)
                .lineLimit(1)
                .background(captureFrame(box, key: "title"))
                .layoutValue(key: ScreenHeaderSlotKey.self, value: .title)
            Color.clear
                .frame(width: 100, height: 40)
                .background(captureFrame(box, key: "trailing"))
                .layoutValue(key: ScreenHeaderSlotKey.self, value: .trailing)
        }
        .frame(width: 304, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(header, size: CGSize(width: 304, height: 60))

        let titleFrame = box.frames["title"] ?? .zero
        let trailingFrame = box.frames["trailing"] ?? .zero
        XCTAssertEqual(titleFrame.midX, 152, accuracy: 1.0)
        XCTAssertLessThanOrEqual(titleFrame.maxX, trailingFrame.minX - 7.5)

        let leaked = ScreenSafeAreaInsetHelper.resolvedAvailableSafeInsets(
            proxyInsets: EdgeInsets(top: 59, leading: 0, bottom: 336, trailing: 0),
            windowBottomInset: 34,
            hasVisibleHeader: false,
            bodySafeTop: false,
            hasFooter: false,
            bodySafeBottom: false
        )
        XCTAssertEqual(leaked.top, 59, accuracy: 0.01)
        XCTAssertEqual(leaked.bottom, 34, accuracy: 0.01)

        let pushedUp = ScreenSafeAreaInsetHelper.resolvedAvailableSafeInsets(
            proxyInsets: EdgeInsets(top: 59, leading: 0, bottom: 0, trailing: 0),
            windowBottomInset: 34,
            hasVisibleHeader: false,
            bodySafeTop: false,
            hasFooter: false,
            bodySafeBottom: false
        )
        XCTAssertEqual(pushedUp.bottom, 0, accuracy: 0.01)
    }

    @MainActor
    func testMaxSizeCapDoesNotExpandAndAspectRatioFixedAxisAndEmptyContainerWork() {
        let box = FrameBox()
        let fixedWidthRatio = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["width": .double(200), "aspectRatio": .double(2.0)]
        ))
        let fixedHeightRatio = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["height": .double(80), "aspectRatio": .double(2.0)]
        ))
        let emptyHeroRatio = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["fillsWidth": .bool(true), "aspectRatio": .double(16.0 / 9.0)]
        ))

        let root = VStack(alignment: .leading, spacing: 8) {
            ScreenMaxSizeCapLayout(maxWidth: 200) {
                Color.clear.frame(width: 40, height: 20)
            }
            .background(captureFrame(box, key: "huggingCap"))

            ScreenMaxSizeCapLayout(maxWidth: 200) {
                Color.clear.frame(width: 280, height: 20)
            }
            .background(captureFrame(box, key: "clampedCap"))

            Color.clear
                .screenSurface(fixedWidthRatio)
                .background(captureFrame(box, key: "fixedW"))

            Color.clear
                .screenSurface(fixedHeightRatio)
                .background(captureFrame(box, key: "fixedH"))

            Color.clear
                .screenSurface(emptyHeroRatio)
                .background(captureFrame(box, key: "emptyHero"))
        }
        .frame(width: 320, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root, size: CGSize(width: 320, height: 600))

        XCTAssertEqual(box.frames["huggingCap"]?.width ?? 0, 40, accuracy: 0.5)
        XCTAssertEqual(box.frames["clampedCap"]?.width ?? 0, 200, accuracy: 0.5)
        XCTAssertEqual(box.frames["fixedW"]?.width ?? 0, 200, accuracy: 0.5)
        XCTAssertEqual(box.frames["fixedW"]?.height ?? 0, 100, accuracy: 0.5)
        XCTAssertEqual(box.frames["fixedH"]?.width ?? 0, 160, accuracy: 0.5)
        XCTAssertEqual(box.frames["fixedH"]?.height ?? 0, 80, accuracy: 0.5)
        XCTAssertEqual(box.frames["emptyHero"]?.width ?? 0, 320, accuracy: 0.5)
        XCTAssertEqual(box.frames["emptyHero"]?.height ?? 0, 180, accuracy: 0.5)

        let circleBounds = ScreenAnyShape(.circle, cornerRadius: .zero, layoutDirection: .leftToRight)
            .path(in: CGRect(x: 0, y: 0, width: 120, height: 60))
            .boundingRect
        XCTAssertEqual(circleBounds.width, 60, accuracy: 0.01)
        XCTAssertEqual(circleBounds.height, 60, accuracy: 0.01)
        XCTAssertEqual(circleBounds.midX, 60, accuracy: 0.01)
    }

    @MainActor
    func testFlexRowShrinkPassWrapsLongTextWithoutOverflow() {
        let targets = FlexRowShrinkEngine.computeTargetWidths(
            naturalWidths: [24, 300, 40],
            minWidths: [24, 40, 40],
            availableWidth: 200
        )
        XCTAssertNotNil(targets)
        XCTAssertEqual(targets?[0] ?? 0, 24, accuracy: 0.5)
        XCTAssertEqual(targets?[1] ?? 0, 136, accuracy: 0.5)
        XCTAssertEqual(targets?[2] ?? 0, 40, accuracy: 0.5)

        let box = FrameBox()
        let row = FlexStackLayout(
            axis: .horizontal,
            spacing: 8,
            mainAxisAlignment: "start",
            crossAxisAlignment: "center",
            layoutDirection: .leftToRight
        ) {
            Color.clear
                .frame(width: 24, height: 24)
                .background(captureFrame(box, key: "icon"))
            Text("This long feature line should wrap onto multiple lines inside a narrow row")
                .font(.system(size: 15))
                .fixedSize(horizontal: false, vertical: true)
                .background(captureFrame(box, key: "text"))
        }
        .background(captureFrame(box, key: "row"))
        .frame(width: 200, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(row, size: CGSize(width: 200, height: 240))

        XCTAssertLessThanOrEqual(box.frames["row"]?.width ?? 999, 200.5)
        XCTAssertEqual(box.frames["icon"]?.width ?? 0, 24, accuracy: 0.5)
        XCTAssertLessThanOrEqual(box.frames["text"]?.maxX ?? 999, 200.5)
        XCTAssertGreaterThan(box.frames["text"]?.height ?? 0, 35)
    }

    @MainActor
    func testStackMatchUnwrapsActiveChildAlignSelfAndOuterShadowExcludesInterior() throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "stack-match-test",
            language: "en",
            direction: .ltr,
            entry: "home",
            state: [StateVarDeclaration(name: "pinnedEnd", type: .boolean, defaultValue: .bool(false))],
            screens: [ResolvedScreen(id: "home", presentation: .fullscreen)]
        )
        let session = try ScreenPresentationSession(flow: flow)
        let matchNode = ScreenNode(
            type: "Match",
            properties: [
                "cases": .array([
                    .object([
                        "when": .string("state.pinnedEnd == true"),
                        "child": .object([
                            "type": .string("Container"),
                            "alignSelf": .string("bottomTrailing")
                        ])
                    ])
                ]),
                "default": .object([
                    "type": .string("Container"),
                    "alignSelf": .string("topLeading")
                ])
            ]
        )

        XCTAssertEqual(ScreenStaggerHelper.resolveActiveChild(matchNode, session: session)?.string("alignSelf"), "topLeading")
        try session.setStateVar("pinnedEnd", value: .bool(true))
        XCTAssertEqual(ScreenStaggerHelper.resolveActiveChild(matchNode, session: session)?.string("alignSelf"), "bottomTrailing")

        // Render a translucent white card with a heavy black shadow over pure white;
        // interior pixel must remain pure white (no shadow bleed), exterior pixel must darken.
        let cardStyle = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: [
                "width": .double(80),
                "height": .double(60),
                "background": .object(["color": .string("#FFFFFF80")]),
                "shadow": .object([
                    "color": .string("#000000FF"),
                    "radius": .double(10),
                    "offset": .object(["x": .double(0), "y": .double(6)])
                ])
            ]
        ))
        let canvas = ZStack {
            Color.white
            Color.clear.screenSurface(cardStyle)
        }
        .frame(width: 160, height: 140)

        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 1.0
        renderer.proposedSize = ProposedViewSize(width: 160, height: 140)
        let cgImage = try XCTUnwrap(renderer.cgImage)
        let interior = sampleRGB(in: cgImage, x: 80, y: 70)
        let belowCard = sampleRGB(in: cgImage, x: 80, y: 104)
        XCTAssertEqual(interior.r, 255)
        XCTAssertEqual(interior.g, 255)
        XCTAssertEqual(interior.b, 255)
        XCTAssertLessThan(belowCard.r, 220)
    }

    @MainActor
    func testOpacityZeroButtonIsCompletelyInert() throws {
        let shimmer = ResolvedShimmerConfig(enabled: true, shimmerMs: 1200)
        let hiddenNode = ScreenNode(
            type: "Button",
            shimmer: shimmer,
            properties: [
                "opacity": .double(0),
                "width": .double(80),
                "height": .double(40),
                "background": .object(["color": .string("#FF0000FF")]),
                "onTap": .object(["type": .string("close")])
            ]
        )
        let hiddenStyle = ScreenSurfaceStyle.parse(from: hiddenNode)
        let hiddenState = ScreenButtonView.resolveInteractionState(
            style: hiddenStyle,
            enabled: true,
            busy: false,
            nodeBusy: false,
            visuallyDisabled: false,
            isStoreActionInFlight: false,
            isClose: true,
            shimmer: hiddenNode.shimmer,
            reduceMotion: false,
            isTicking: true
        )
        XCTAssertFalse(hiddenState.isVisuallyOpaque)
        XCTAssertFalse(hiddenState.isInteractive)
        XCTAssertFalse(hiddenState.canShimmer)

        let visibleStyle = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Button",
            properties: ["opacity": .double(0.5)]
        ))
        let visibleState = ScreenButtonView.resolveInteractionState(
            style: visibleStyle,
            enabled: true,
            busy: false,
            nodeBusy: false,
            visuallyDisabled: false,
            isStoreActionInFlight: false,
            isClose: true,
            shimmer: shimmer,
            reduceMotion: false,
            isTicking: true
        )
        XCTAssertTrue(visibleState.isVisuallyOpaque)
        XCTAssertTrue(visibleState.isInteractive)
        XCTAssertTrue(visibleState.canShimmer)
    }

    @MainActor
    func testCircularCardOuterShadowDoesNotCompositeBlackAntiAliasedRim() throws {
        // With options: .shadowOnly, a translucent white outer shadow over pure white leaves every
        // pixel pure white (without .shadowOnly, the black source fill creates a dark curved rim).
        let circleStyle = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: [
                "width": .double(80),
                "height": .double(80),
                "clipShape": .string("circle"),
                "background": .object(["color": .string("#FFFFFFFF")]),
                "shadow": .object([
                    "color": .string("#FFFFFF80"),
                    "radius": .double(10),
                    "offset": .object(["x": .double(0), "y": .double(4)])
                ])
            ]
        ))
        let canvas = ZStack {
            Color.white
            Color.clear.screenSurface(circleStyle)
        }
        .frame(width: 140, height: 140)

        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 1.0
        renderer.proposedSize = ProposedViewSize(width: 140, height: 140)
        let cgImage = try XCTUnwrap(renderer.cgImage)

        var minChannel: UInt8 = 255
        for y in 20..<120 {
            for x in 20..<120 {
                let px = sampleRGB(in: cgImage, x: x, y: y)
                minChannel = min(minChannel, px.r, px.g, px.b)
            }
        }
        XCTAssertEqual(minChannel, 255)
    }

    @MainActor
    func testAspectRatioDerivedDimensionsClampToMinMaxBounds() {
        let box = FrameBox()
        let clampedMaxW = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["height": .double(240), "aspectRatio": .double(2.0), "maxWidth": .double(340)]
        ))
        let clampedMinW = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["height": .double(80), "aspectRatio": .double(1.0), "minWidth": .double(120)]
        ))
        let clampedMaxH = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["width": .double(400), "aspectRatio": .double(1.0), "maxHeight": .double(250)]
        ))
        let clampedMinH = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "Container",
            properties: ["width": .double(100), "aspectRatio": .double(2.0), "minHeight": .double(80)]
        ))

        let root = VStack(alignment: .leading, spacing: 8) {
            Color.clear.screenSurface(clampedMaxW).background(captureFrame(box, key: "maxW"))
            Color.clear.screenSurface(clampedMinW).background(captureFrame(box, key: "minW"))
            Color.clear.screenSurface(clampedMaxH).background(captureFrame(box, key: "maxH"))
            Color.clear.screenSurface(clampedMinH).background(captureFrame(box, key: "minH"))
        }
        .frame(width: 500, height: 800, alignment: .topLeading)
        .coordinateSpace(name: "layout-test")

        renderLayout(root, size: CGSize(width: 500, height: 800))

        XCTAssertEqual(box.frames["maxW"]?.width ?? 0, 340, accuracy: 0.5)
        XCTAssertEqual(box.frames["maxW"]?.height ?? 0, 240, accuracy: 0.5)
        XCTAssertEqual(box.frames["minW"]?.width ?? 0, 120, accuracy: 0.5)
        XCTAssertEqual(box.frames["minW"]?.height ?? 0, 80, accuracy: 0.5)
        XCTAssertEqual(box.frames["maxH"]?.width ?? 0, 400, accuracy: 0.5)
        XCTAssertEqual(box.frames["maxH"]?.height ?? 0, 250, accuracy: 0.5)
        XCTAssertEqual(box.frames["minH"]?.width ?? 0, 100, accuracy: 0.5)
        XCTAssertEqual(box.frames["minH"]?.height ?? 0, 80, accuracy: 0.5)
    }

    private func sampleRGB(in image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    private final class FrameBox {
        var frames: [String: CGRect] = [:]
        var childStretch: (Bool, Bool)?
    }

    private struct StretchProbe: View {
        @Environment(\.screenStretchedHorizontally) private var stretchedH
        @Environment(\.screenStretchedVertically) private var stretchedV
        let onRead: (Bool, Bool) -> Void

        var body: some View {
            onRead(stretchedH, stretchedV)
            return Color.clear
        }
    }

    private func captureFrame(_ box: FrameBox, key: String) -> some View {
        GeometryReader { proxy -> Color in
            box.frames[key] = proxy.frame(in: .named("layout-test"))
            return Color.clear
        }
    }

    @MainActor
    private func renderLayout<V: View>(_ view: V, size: CGSize = CGSize(width: 320, height: 240)) {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: size.width, height: size.height)
        _ = renderer.cgImage
    }
}
