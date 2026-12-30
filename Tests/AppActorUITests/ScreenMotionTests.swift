import XCTest
import SwiftUI
@testable import AppActorUI
@testable import AppActorScreens
import AppActor

final class ScreenMotionTests: XCTestCase {
    private struct GoldenMotionFixture: Decodable {
        let schemaVersion: String
        let compilerDigest: String
        let minSdkVersion: String
        let scenes: [GoldenMotionScene]
    }

    private struct GoldenMotionScene: Decodable {
        let slug: String
        let file: String
        let flow: ResolvedFlow
    }

    private func loadGoldenMotionScenes() throws -> [GoldenMotionScene] {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/motion-scenes-v1.json")
        let data = try Data(contentsOf: fixtureURL)
        let fixture = try JSONDecoder().decode(GoldenMotionFixture.self, from: data)
        return fixture.scenes
    }

    private func collectNodes(ofType type: String, in root: ScreenNode?) -> [ScreenNode] {
        guard let root else { return [] }
        var result: [ScreenNode] = []
        if root.type == type {
            result.append(root)
        }
        if let child = root.childNode {
            result.append(contentsOf: collectNodes(ofType: type, in: child))
        }
        if let children = root.children {
            for entry in children {
                result.append(contentsOf: collectNodes(ofType: type, in: entry))
            }
        }
        if let sequence = root.sequence {
            for entry in sequence.children {
                result.append(contentsOf: collectNodes(ofType: type, in: entry))
            }
        }
        return result
    }

    private func collectSequenceParts(in nodes: [ScreenNode]) -> [ScreenNode] {
        var result: [ScreenNode] = []
        for node in nodes {
            if node.partIndex != nil {
                result.append(node)
            }
            if let child = node.childNode {
                result.append(contentsOf: collectSequenceParts(in: [child]))
            }
            if let children = node.children {
                result.append(contentsOf: collectSequenceParts(in: children))
            }
        }
        return result
    }

    // MARK: - 1. All 14 Golden Motion Scenes Decode & Sample Matching MotionSampler

    func testAll14GoldenMotionScenesDecodeAndSampleAcrossPhases() throws {
        let scenes = try loadGoldenMotionScenes()
        XCTAssertEqual(scenes.count, 14)

        var sequenceSceneCount = 0
        for scene in scenes {
            XCTAssertTrue(scene.flow.capabilities.contains("motion@1"), "\(scene.slug) missing motion@1 capability")
            guard let body = scene.flow.screens.first?.body?.child else {
                XCTFail("\(scene.slug) missing body child")
                continue
            }

            let sequences = collectNodes(ofType: "Sequence", in: body)
            if !sequences.isEmpty {
                sequenceSceneCount += 1
                for seqNode in sequences {
                    let seq = try XCTUnwrap(seqNode.sequence, "\(scene.slug) Sequence failed to decode")
                    XCTAssertGreaterThan(seq.viewWidth, 0, "\(scene.slug) viewWidth")
                    XCTAssertGreaterThan(seq.viewHeight, 0, "\(scene.slug) viewHeight")
                    XCTAssertGreaterThan(seq.phases.count, 0, "\(scene.slug) phases")
                    XCTAssertGreaterThan(seq.parts.count, 0, "\(scene.slug) parts")

                    let partNodes = collectSequenceParts(in: seq.children)
                    let partIndices = Set(partNodes.compactMap(\.partIndex))
                    for part in seq.parts {
                        XCTAssertTrue(partIndices.contains(part.index), "\(scene.slug) missing node for partIndex \(part.index) (\(part.name))")
                    }

                    for scheme in [ColorSchemeMode.light, ColorSchemeMode.dark] {
                        for phase in seq.phases {
                            let timestamps = [phase.startMs, (phase.startMs + phase.moveEndMs) / 2.0, phase.moveEndMs]
                            for ms in timestamps {
                                let expected = try MotionSampler.sampleSequence(seq, elapsedMs: ms, scheme: scheme)
                                let actual = ScreenSequenceMath.sample(
                                    sequence: seq,
                                    elapsedMs: ms,
                                    reduceMotion: false,
                                    scheme: scheme
                                )
                                XCTAssertEqual(actual, expected, "\(scene.slug) mismatch at \(ms)ms (\(scheme.rawValue))")
                            }
                        }

                        let expectedStill = try MotionSampler.sampleStillSequence(seq, scheme: scheme)
                        let actualStill = ScreenSequenceMath.sample(
                            sequence: seq,
                            elapsedMs: 1234,
                            reduceMotion: true,
                            scheme: scheme
                        )
                        XCTAssertEqual(actualStill, expectedStill, "\(scene.slug) stillPhase mismatch (\(scheme.rawValue))")
                        if let stillPhase = seq.stillPhase {
                            XCTAssertEqual(actualStill?.phaseName, stillPhase, "\(scene.slug) stillPhase name")
                        }
                    }
                }
            }
        }

        XCTAssertEqual(sequenceSceneCount, 10)

        // Verify micro-motion golden scenes 01–04 decoded with expected typed fields.
        let bySlug = Dictionary(uniqueKeysWithValues: scenes.map { ($0.slug, $0.flow.screens[0].body?.child) })
        let ctaButtons = collectNodes(ofType: "Button", in: bySlug["01-cta-shimmer-busy"] ?? nil)
        XCTAssertTrue(ctaButtons.contains { $0.shimmer?.enabled == true && $0.shimmer?.shimmerMs == 2000 && $0.double("pressScale") == 0.96 })

        let staggerCols = collectNodes(ofType: "Column", in: bySlug["02-feature-stagger"] ?? nil)
        XCTAssertTrue(staggerCols.contains { $0.int("staggerMs") == 80 })
        let enterContainers = collectNodes(ofType: "Container", in: bySlug["02-feature-stagger"] ?? nil)
        XCTAssertEqual(enterContainers.filter { $0.motion?.enter?.preset == .rise }.count, 4)

        let carousels = collectNodes(ofType: "Carousel", in: bySlug["03-watch-slideshow-fade"] ?? nil)
        let carouselConfig = try XCTUnwrap(carousels.first?.carousel)
        XCTAssertEqual(carouselConfig.autoPlayIntervalMs, 2500)
        XCTAssertTrue(carouselConfig.loop)
        XCTAssertEqual(carouselConfig.transition, .fade)

        let marquees = collectNodes(ofType: "Marquee", in: bySlug["04-marquee-strip"] ?? nil)
        let marqueeConfig = try XCTUnwrap(marquees.first?.marquee)
        XCTAssertEqual(marqueeConfig.speed, 42)
        XCTAssertEqual(marqueeConfig.direction, .leading)
        XCTAssertEqual(marqueeConfig.spacing, 12)
        XCTAssertTrue(marqueeConfig.pauseOnTouch)
    }

    // MARK: - 2. Sequence partIndex Targeting, Aspect-Fit Scaling & Decorative ProgressBar

    @MainActor
    func testSequencePartIndexPatchingScaleMathAndDecorativeProgressBar() throws {
        // Aspect-fit scaling preserves proportions inside landscape, portrait, and narrow boxes.
        XCTAssertEqual(ScreenSequenceMath.stageScale(viewWidth: 300, viewHeight: 120, containerSize: CGSize(width: 600, height: 400)), 2.0, accuracy: 0.0001)
        XCTAssertEqual(ScreenSequenceMath.stageScale(viewWidth: 300, viewHeight: 120, containerSize: CGSize(width: 150, height: 300)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ScreenSequenceMath.stageScale(viewWidth: 300, viewHeight: 120, containerSize: CGSize(width: 300, height: 60)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ScreenSequenceMath.stageScale(viewWidth: 0, viewHeight: 120, containerSize: CGSize(width: 300, height: 120)), 1.0, accuracy: 0.0001)

        // Effective scale combines independent scale * scaleX / scale * scaleY.
        let partState = ScreenSequencePartState(values: [
            "scale": .number(1.2),
            "scaleX": .number(0.5),
            "scaleY": .number(1.5),
            "width": .number(248),
            "height": .number(72),
            "cornerRadius": .number(32),
            "background": .string("#5856D6FF"),
            "borderColor": .string("#FF9500FF"),
            "color": .string("#FFFFFFFF"),
            "progress": .number(0.72),
            "reveal": .number(0.6),
            "offsetX": .number(14),
            "offsetY": .number(-8),
            "opacity": .number(0.8)
        ])
        XCTAssertEqual(partState.effectiveScaleX, 0.6, accuracy: 0.0001)
        XCTAssertEqual(partState.effectiveScaleY, 1.8, accuracy: 0.0001)

        let rawNode = ScreenNode(
            type: "Container",
            properties: [
                "partIndex": .int(2),
                "width": .double(124),
                "height": .double(36),
                "border": .object(["width": .double(2), "color": .string("#000000FF")]),
                "background": .object(["type": .string("Background"), "color": .string("#111111FF")]),
                "offset": .object(["x": .double(5), "y": .double(5)]),
                "opacity": .double(0.3)
            ]
        )
        let patched = ScreenSequenceMath.applyPartState(to: rawNode, state: partState)
        XCTAssertEqual(patched.double("width"), 248)
        XCTAssertEqual(patched.double("height"), 72)
        XCTAssertEqual(patched.object("cornerRadius")?["topLeading"]?.doubleValue, 32)
        XCTAssertEqual(patched.object("background")?["color"]?.stringValue, "#5856D6FF")
        XCTAssertEqual(patched.object("border")?["color"]?.stringValue, "#FF9500FF")
        XCTAssertEqual(patched.string("color"), "#FFFFFFFF")
        XCTAssertEqual(patched.double("value"), 0.72)
        XCTAssertEqual(patched.double("reveal"), 0.6)
        // Spatial props cleared on surface patch so transform modifier applies them once outside scale.
        XCTAssertEqual(patched.double("opacity"), 1.0)
        XCTAssertEqual(patched.object("offset")?["x"]?.doubleValue, 0)
        XCTAssertEqual(patched.object("offset")?["y"]?.doubleValue, 0)

        let transform = ScreenSequenceMath.partTransform(node: rawNode, state: partState)
        XCTAssertEqual(transform.offsetX, 14)
        XCTAssertEqual(transform.offsetY, -8)
        XCTAssertEqual(transform.scaleX, 0.6, accuracy: 0.0001)
        XCTAssertEqual(transform.scaleY, 1.8, accuracy: 0.0001)
        XCTAssertEqual(transform.opacity, 0.8, accuracy: 0.0001)

        // All 3 golden sequences containing ProgressBar keep progress partIndex intact and render decorative inside Sequence.
        let scenes = try loadGoldenMotionScenes()
        let progressSlugs = ["06-watch-companion-download", "11-trial-unlock-sequence", "14-watch-countdown-ring"]
        for slug in progressSlugs {
            let scene = try XCTUnwrap(scenes.first { $0.slug == slug })
            let seq = try XCTUnwrap(collectNodes(ofType: "Sequence", in: scene.flow.screens[0].body?.child).first?.sequence)
            let progressNodes = collectNodes(ofType: "ProgressBar", in: seq.children[0])
            XCTAssertFalse(progressNodes.isEmpty, "\(slug) expected ProgressBar inside Sequence")
            XCTAssertNotNil(progressNodes.first?.partIndex, "\(slug) ProgressBar should carry numeric partIndex")
            let barView = ScreenProgressBarView(
                node: progressNodes[0],
                session: try ScreenPresentationSession(flow: scene.flow),
                decorative: true
            )
            XCTAssertTrue(barView.decorative)
        }
    }

    // MARK: - 3. Reduce Motion (`stillPhase`) -> Zero Active Ticks

    func testReduceMotionStillPhaseStopsAllTicksAndZeroesDelays() throws {
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: true,
                isActiveScreen: true,
                isBackgrounded: false,
                isCovered: false,
                isContentActive: true,
                isInViewport: true,
                reduceMotion: true
            )
        )
        XCTAssertEqual(ScreenMotionPolicy.enterDelayMs(baseDelayMs: 120, staggerDelayMs: 160, reduceMotion: true), 0)
        XCTAssertFalse(
            ScreenMotionPolicy.shouldShowShimmer(
                config: ResolvedShimmerConfig(enabled: true, shimmerMs: 1800),
                isSuppressed: false,
                reduceMotion: true,
                isTicking: true
            )
        )

        let scenes = try loadGoldenMotionScenes()
        let island = try XCTUnwrap(scenes.first { $0.slug == "08-dynamic-island-morph" })
        let seq = try XCTUnwrap(collectNodes(ofType: "Sequence", in: island.flow.screens[0].body?.child).first?.sequence)
        let still = try XCTUnwrap(
            ScreenSequenceMath.sample(sequence: seq, elapsedMs: 9999, reduceMotion: true, scheme: .light)
        )
        XCTAssertEqual(still.phaseName, "expanded")
        XCTAssertEqual(still.byName["island"]?["width"]?.numberValue, 248)
        XCTAssertEqual(still.byName["island"]?["height"]?.numberValue, 72)

        // When stillPhase is nil on a looping sequence, Reduce Motion settles to final frame instead of wrapping to 0.
        let noStillSeq = CompiledSequence(
            viewWidth: 100,
            viewHeight: 100,
            loop: true,
            playWhenVisible: true,
            stillPhase: nil,
            stillSampleMs: nil,
            totalDurationMs: 1000,
            children: [],
            parts: [CompiledSequencePart(index: 0, name: "box", tag: "Container", initial: ["opacity": .number(0)])],
            phases: [
                CompiledSequencePhase(
                    index: 0,
                    name: "fade_in",
                    startMs: 0,
                    moveEndMs: 1000,
                    endMs: 1000,
                    durationMs: 1000,
                    holdMs: 0,
                    curve: .linear,
                    tracks: [
                        CompiledSequenceTrack(partIndex: 0, property: "opacity", from: .number(0), to: .number(1), startMs: 0, endMs: 1000, curve: .linear)
                    ]
                )
            ]
        )
        let settled = try XCTUnwrap(
            ScreenSequenceMath.sample(sequence: noStillSeq, elapsedMs: 1000, reduceMotion: true, scheme: .light)
        )
        XCTAssertEqual(settled.sampleMs, 1000)
        XCTAssertEqual(settled.parts[0]["opacity"]?.numberValue, 1.0)
    }

    // MARK: - 4. Viewport / Background / Cover Visibility Pause & Off-Viewport Reset

    func testVisibilityLifecyclePausesTicksAndResetsOffViewportSequence() {
        XCTAssertTrue(
            ScreenMotionPolicy.shouldTick(
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: false, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: true, isActiveScreen: false, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: true, isActiveScreen: true, isBackgrounded: true,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: true, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: false, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldTick(
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: false, reduceMotion: false
            )
        )

        let nonLoopSeq = CompiledSequence(viewWidth: 100, viewHeight: 100, loop: false, playWhenVisible: true, totalDurationMs: 1000)
        var clock = ScreenSequenceClockState()
        clock.advance(byDeltaMs: 650, sequence: nonLoopSeq)
        XCTAssertEqual(clock.elapsedMs, 650)
        XCTAssertFalse(clock.isCompleted(for: nonLoopSeq))

        // Leaving viewport when playWhenVisible is true resets elapsed time to 0.
        clock.updateViewport(isInViewport: false, playWhenVisible: true)
        XCTAssertEqual(clock.elapsedMs, 0)

        // Re-entering starts cleanly from 0 and clamps at totalDurationMs when non-looping.
        clock.updateViewport(isInViewport: true, playWhenVisible: true)
        clock.advance(byDeltaMs: 2500, sequence: nonLoopSeq)
        XCTAssertEqual(clock.elapsedMs, 1000)
        XCTAssertTrue(clock.isCompleted(for: nonLoopSeq))
    }

    // MARK: - 5. Marquee Seamless Wrap Math & Carousel Autoplay Pause Rules

    func testMarqueeSeamlessWrapAndCarouselAutoplayRules() {
        // LTR leading moves left (-1); RTL leading mirrors right (+1).
        XCTAssertEqual(ScreenMarqueeMath.scrollSign(direction: .leading, isRTL: false), -1)
        XCTAssertEqual(ScreenMarqueeMath.scrollSign(direction: .trailing, isRTL: false), 1)
        XCTAssertEqual(ScreenMarqueeMath.scrollSign(direction: .leading, isRTL: true), 1)
        XCTAssertEqual(ScreenMarqueeMath.scrollSign(direction: .trailing, isRTL: true), -1)

        let span = ScreenMarqueeMath.spanWidth(contentWidth: 200, spacing: 12)
        XCTAssertEqual(span, 212)
        XCTAssertEqual(ScreenMarqueeMath.spanWidth(contentWidth: 0, spacing: 12), 0)

        // Seamless wrap across full span under LTR leading.
        let step1 = ScreenMarqueeMath.advance(offsetPx: 0, dtSeconds: 1.0, speed: 50, scrollSign: -1, span: 100)
        XCTAssertEqual(step1, 50, accuracy: 0.0001)
        XCTAssertEqual(ScreenMarqueeMath.renderOffset(offsetPx: 0, span: 100, scrollSign: -1, isRTL: false), 0, accuracy: 0.0001)
        XCTAssertEqual(ScreenMarqueeMath.renderOffset(offsetPx: 90, span: 100, scrollSign: -1, isRTL: false), -10, accuracy: 0.0001)
        XCTAssertEqual(ScreenMarqueeMath.renderOffset(offsetPx: 10, span: 100, scrollSign: 1, isRTL: true), 10, accuracy: 0.0001)
        XCTAssertEqual(ScreenMarqueeMath.repeatCount(containerWidth: 390, span: 150), 4)

        // Carousel autoplay obeys every pause condition and non-loop end-of-deck stop.
        XCTAssertTrue(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: false, activeIndex: 0, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: false, activeIndex: 2, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertTrue(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 2, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        // Pause on manual drag, background, cover, inactive tab/page, off-viewport, and Reduce Motion.
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 0, isDragging: true,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 0, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: true,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 0, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: true, isContentActive: true, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 0, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: false, isInViewport: true, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 0, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: false, reduceMotion: false
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: 2500, pageCount: 3, loop: true, activeIndex: 0, isDragging: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: true, reduceMotion: true
            )
        )
    }

    // MARK: - 6. Viewport & Static Transform Regression Guards

    func testViewportEmptyFramePlayWhenVisibleAndStaticTransformParity() {
        let viewport = CGRect(x: 0, y: 0, width: 390, height: 700)
        // Empty / zero-sized / non-finite frames always report false.
        XCTAssertFalse(ScreenMotionPolicy.isFrameVisible(.zero, in: viewport))
        XCTAssertFalse(ScreenMotionPolicy.isFrameVisible(CGRect(x: 20, y: 20, width: 0, height: 40), in: viewport))
        XCTAssertFalse(ScreenMotionPolicy.isFrameVisible(CGRect(x: 20, y: 20, width: 40, height: 0), in: viewport))
        XCTAssertFalse(ScreenMotionPolicy.isFrameVisible(CGRect(x: 0, y: -100, width: 100, height: 80), in: viewport))
        XCTAssertTrue(ScreenMotionPolicy.isFrameVisible(CGRect(x: 0, y: 690, width: 100, height: 80), in: viewport))

        // playWhenVisible = false still suspends ticks off-screen while preserving elapsedMs.
        let seq = CompiledSequence(viewWidth: 100, viewHeight: 100, loop: true, playWhenVisible: false, totalDurationMs: 1000)
        XCTAssertFalse(
            ScreenMotionPolicy.shouldPlaySequence(
                sequence: seq, hasCompleted: false,
                isVisible: true, isActiveScreen: true, isBackgrounded: false,
                isCovered: false, isContentActive: true, isInViewport: false, reduceMotion: false
            )
        )
        var clock = ScreenSequenceClockState()
        clock.advance(byDeltaMs: 420, sequence: seq)
        clock.updateViewport(isInViewport: false, playWhenVisible: false)
        XCTAssertEqual(clock.elapsedMs, 420)

        // Scale-only part clears unanimated static opacity/offset/rotation so they apply strictly once.
        let staticNode = ScreenNode(
            type: "Container",
            properties: [
                "partIndex": .int(0),
                "opacity": .double(0.5),
                "offset": .object(["x": .double(10), "y": .double(-6)]),
                "rotation": .double(15),
                "rotateX": .double(12),
                "rotateY": .double(24)
            ]
        )
        let scaleOnlyState = ScreenSequencePartState(values: ["scale": .number(1.25)])
        let patched = ScreenSequenceMath.applyPartState(to: staticNode, state: scaleOnlyState)
        XCTAssertEqual(patched.double("opacity"), 1.0)
        XCTAssertEqual(patched.object("offset")?["x"]?.doubleValue, 0)
        XCTAssertEqual(patched.object("offset")?["y"]?.doubleValue, 0)
        XCTAssertEqual(patched.double("rotation"), 0)
        XCTAssertEqual(patched.double("rotateX"), 0)
        XCTAssertEqual(patched.double("rotateY"), 0)

        let transform = ScreenSequenceMath.partTransform(node: staticNode, state: scaleOnlyState)
        XCTAssertEqual(transform.opacity, 0.5, accuracy: 0.0001)
        XCTAssertEqual(transform.offsetX, 10)
        XCTAssertEqual(transform.offsetY, -6)
        XCTAssertEqual(transform.rotation, 15)
        XCTAssertEqual(transform.rotateX, 12)
        XCTAssertEqual(transform.rotateY, 24)
        XCTAssertEqual(transform.scaleX, 1.25, accuracy: 0.0001)

        // Normalized sequence progress clears min/max/total so ProgressBar evaluates 0.5 instead of 0.5/100.
        let boundedBar = ScreenNode(
            type: "ProgressBar",
            properties: ["value": .double(50), "min": .double(0), "total": .double(100), "max": .double(100)]
        )
        let patchedBar = ScreenSequenceMath.applyPartState(
            to: boundedBar,
            state: ScreenSequencePartState(values: ["progress": .number(0.5)])
        )
        XCTAssertEqual(ScreenProgressBarMath.evaluate(node: patchedBar), 0.5, accuracy: 0.0001)

        // 3D rotation chains both rotateX and rotateY sequentially using normalized perspective.
        let rotations = ScreenTransformModifier.resolved3DRotations(rotateX: 20, rotateY: 45)
        XCTAssertEqual(rotations.count, 2)
        XCTAssertEqual(rotations[0].degrees, 20)
        XCTAssertEqual(rotations[0].axis.x, 1)
        XCTAssertEqual(rotations[0].perspective, 0.5, accuracy: 0.0001)
        XCTAssertEqual(rotations[1].degrees, 45)
        XCTAssertEqual(rotations[1].axis.y, 1)
        XCTAssertEqual(rotations[1].perspective, 0.5, accuracy: 0.0001)

        // Marquee drag axis lock ignores gestures under slop and locks vertical vs horizontal cleanly.
        XCTAssertEqual(ScreenMarqueeMath.resolveDragAxis(dx: 4, dy: 2), .undecided)
        XCTAssertEqual(ScreenMarqueeMath.resolveDragAxis(dx: 3, dy: 12), .vertical)
        XCTAssertEqual(ScreenMarqueeMath.resolveDragAxis(dx: 12, dy: 3), .horizontal)
        XCTAssertEqual(ScreenMarqueeMath.resolveDragAxis(dx: 40, dy: 2, current: .vertical), .vertical)

        // Stagger delay helper skips hidden children.
        let staggerNodes = [
            ScreenNode(type: "Container"),
            ScreenNode(type: "Match"),
            ScreenNode(type: "Container")
        ]
        let delays = ScreenStaggerHelper.delaysMs(for: staggerNodes, staggerMs: 80) { node in
            node.type != "Match"
        }
        XCTAssertEqual(delays, [0, 0, 80])
    }

    func testDelayedEntranceInteractivityGating() {
        let delayedEnter = ResolvedEnterMotion(preset: .rise, durationMs: 300, delayMs: 200, curve: .easeOut)

        // Invisible during delay window (including stagger delay) -> non-interactive & hidden from VoiceOver.
        XCTAssertFalse(
            ScreenMotionPolicy.isEnterInteractive(
                enter: delayedEnter,
                elapsedMs: 199,
                staggerDelayMs: 0,
                reduceMotion: false,
                enterOpacity: 0.0
            )
        )
        XCTAssertFalse(
            ScreenMotionPolicy.isEnterInteractive(
                enter: delayedEnter,
                elapsedMs: 250,
                staggerDelayMs: 80,
                reduceMotion: false,
                enterOpacity: 1.0
            )
        )
        // Right at delay end with opacity <= 0.05 -> still non-interactive.
        XCTAssertFalse(
            ScreenMotionPolicy.isEnterInteractive(
                enter: delayedEnter,
                elapsedMs: 200,
                staggerDelayMs: 0,
                reduceMotion: false,
                enterOpacity: 0.05
            )
        )
        // Past delay with visible opacity -> interactive.
        XCTAssertTrue(
            ScreenMotionPolicy.isEnterInteractive(
                enter: delayedEnter,
                elapsedMs: 280,
                staggerDelayMs: 80,
                reduceMotion: false,
                enterOpacity: 0.06
            )
        )
        // Completed enter animation, Reduce Motion, nil enter, and .none preset -> always interactive.
        XCTAssertTrue(
            ScreenMotionPolicy.isEnterInteractive(
                enter: delayedEnter,
                hasActiveEnter: false,
                elapsedMs: 0,
                staggerDelayMs: 0,
                reduceMotion: false,
                enterOpacity: 0.0
            )
        )
        XCTAssertTrue(
            ScreenMotionPolicy.isEnterInteractive(
                enter: delayedEnter,
                elapsedMs: 0,
                staggerDelayMs: 80,
                reduceMotion: true,
                enterOpacity: 0.0
            )
        )
        XCTAssertTrue(
            ScreenMotionPolicy.isEnterInteractive(
                enter: nil,
                elapsedMs: 0,
                staggerDelayMs: 0,
                reduceMotion: false,
                enterOpacity: 0.0
            )
        )
        XCTAssertTrue(
            ScreenMotionPolicy.isEnterInteractive(
                enter: ResolvedEnterMotion(preset: .none, durationMs: 300, delayMs: 200),
                elapsedMs: 0,
                staggerDelayMs: 0,
                reduceMotion: false,
                enterOpacity: 0.0
            )
        )
    }

    func testCarouselSwipeGateMarqueeCloneIdsShimmerOpacityAndTimelineMotion() {
        // Carousel drag gesture attaches only when swipeEnabled && pageCount > 1.
        XCTAssertFalse(ScreenCarouselMath.shouldAttachDragGesture(swipeEnabled: false, pageCount: 3))
        XCTAssertFalse(ScreenCarouselMath.shouldAttachDragGesture(swipeEnabled: true, pageCount: 1))
        XCTAssertTrue(ScreenCarouselMath.shouldAttachDragGesture(swipeEnabled: true, pageCount: 2))
        XCTAssertFalse(ScreenCarouselMath.shouldCommitHorizontalDrag(translation: CGSize(width: 4, height: 1)))
        XCTAssertFalse(ScreenCarouselMath.shouldCommitHorizontalDrag(translation: CGSize(width: 10, height: 30)))
        XCTAssertTrue(ScreenCarouselMath.shouldCommitHorizontalDrag(translation: CGSize(width: 30, height: 10)))
        XCTAssertEqual(
            ScreenCarouselMath.clampedDragOffset(translation: 40, activeIndex: 0, pageCount: 3, loop: false, isRTL: false),
            10,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScreenCarouselMath.clampedDragOffset(translation: 40, activeIndex: 0, pageCount: 3, loop: true, isRTL: false),
            40,
            accuracy: 0.001
        )

        // Marquee clones receive distinct group IDs, item paths, and item IDs.
        XCTAssertNotEqual(
            ScreenMarqueeMath.groupId(basePath: "body.m", copyIndex: 0),
            ScreenMarqueeMath.groupId(basePath: "body.m", copyIndex: 1)
        )
        XCTAssertNotEqual(
            ScreenMarqueeMath.itemPath(basePath: "body.m", index: 0, copyIndex: 0),
            ScreenMarqueeMath.itemPath(basePath: "body.m", index: 0, copyIndex: 1)
        )
        XCTAssertNotEqual(
            ScreenMarqueeMath.itemId(basePath: "body.m", index: 0, copyIndex: 1),
            ScreenMarqueeMath.itemId(basePath: "body.m", index: 0, copyIndex: 2)
        )

        // Shimmer suppresses while entrance opacity is invisible (<= 0.05).
        let shimmer = ResolvedShimmerConfig(enabled: true, shimmerMs: 1800)
        XCTAssertFalse(ScreenMotionPolicy.shouldShowShimmer(config: shimmer, isSuppressed: false, reduceMotion: false, isTicking: true, opacity: 0.0))
        XCTAssertFalse(ScreenMotionPolicy.shouldShowShimmer(config: shimmer, isSuppressed: false, reduceMotion: false, isTicking: true, opacity: 0.05))
        XCTAssertTrue(ScreenMotionPolicy.shouldShowShimmer(config: shimmer, isSuppressed: false, reduceMotion: false, isTicking: true, opacity: 0.06))

        // TimelineItem detects authored motion/shimmer so ScreenTimelineView wraps it in ScreenMotionModifier.
        let plainItem = ScreenNode(type: "TimelineItem")
        let animatedItem = ScreenNode(
            type: "TimelineItem",
            motion: ResolvedMotionConfig(enter: ResolvedEnterMotion(preset: .rise, durationMs: 250))
        )
        let shimmerItem = ScreenNode(
            type: "TimelineItem",
            shimmer: ResolvedShimmerConfig(enabled: true, shimmerMs: 1800)
        )
        XCTAssertFalse(TimelineVisibility.needsMotionWrapper(for: plainItem))
        XCTAssertTrue(TimelineVisibility.needsMotionWrapper(for: animatedItem))
        XCTAssertTrue(TimelineVisibility.needsMotionWrapper(for: shimmerItem))
    }
}
