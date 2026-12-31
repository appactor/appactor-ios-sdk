import CryptoKit
import Foundation
import XCTest
@testable import AppActorScreens

final class RuntimeParityTests: XCTestCase {
    private static let expectedFixtureSHA256 = "2f8889654b2545620fa9901c3274c0495911dce16a96841a2a0be964e531eb33"

    private static let allComponentTags: Set<String> = [
        "Screen", "ScreenHeader", "ScreenBody", "ScreenFooter",
        "Column", "Row", "Stack", "HScroll", "Grid", "Wrap", "Container", "Spacer", "Divider",
        "Text", "RichText", "Icon", "Image", "Video", "Background", "ProgressBar", "Countdown",
        "Button", "Package", "SelectionIndicator", "ChoiceGroup", "Choice", "TextField",
        "Tabs", "Tab", "Carousel", "Page", "Timeline", "TimelineItem",
        "Switch", "Slider", "Picker", "Accordion", "Match", "Marquee", "Sequence"
    ]

    private func loadFixtureData() throws -> Data {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent("runtime-parity-v1.json")
        let data = try Data(contentsOf: fixtureURL)
        let digest = Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, Self.expectedFixtureSHA256, "runtime-parity-v1.json SHA-256 mismatch")
        return data
    }

    private func loadFixture() throws -> ParityFixture {
        let data = try loadFixtureData()
        return try JSONDecoder().decode(ParityFixture.self, from: data)
    }

    func testEmbeddedNodeKeepsTypedFieldsAndOriginalJSONValues() throws {
        let value = JSONValue.object([
            "type": .string("Sequence"), "id": .string("stage"), "loop": .bool(true),
            "children": .array([.object([
                "type": .string("Container"), "part": .string("hero"), "shimmer": .bool(true),
                "motion": .object(["ambient": .object(["preset": .string("pulse"), "periodMs": .int(900)])]),
                "child": .object(["type": .string("Text"), "future": .double(2.0)])
            ])])
        ])
        let node = try XCTUnwrap(value.decodeScreenNode())
        XCTAssertEqual(node.id, "stage")
        XCTAssertTrue(node.sequence?.loop == true)
        XCTAssertEqual(node.sequence?.children, node.children)
        let hero = try XCTUnwrap(node.children?.first)
        XCTAssertEqual(hero.part, "hero")
        XCTAssertEqual(hero.motion?.ambient, ResolvedAmbientMotion(preset: .pulse, periodMs: 900))
        XCTAssertTrue(hero.shimmer?.enabled == true)
        XCTAssertEqual(hero.childNode?.properties, ["future": .double(2.0)])
        XCTAssertNil(JSONValue.object(["type": .string("Page"), "child": .object([:])]).decodeScreenNode())
        XCTAssertNil(JSONValue.object(["type": .string(""), "id": .int(1)]).decodeScreenNode())
    }

    // MARK: - Parity: All 43 Flows

    func testAll43FlowsDecodeAndRoundTrip() throws {
        let fixture = try loadFixture()
        XCTAssertEqual(fixture.flows.count, 43)
        XCTAssertEqual(fixture.minSdkVersion, "0.0.1")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var discoveredTags: Set<String> = []
        var discoveredNames: Set<String> = []
        var rtlCount = 0

        for entry in fixture.flows {
            discoveredNames.insert(entry.name)
            let flowData = try encoder.encode(entry.flow)
            let decoded = try decoder.decode(ResolvedFlow.self, from: flowData)
            XCTAssertEqual(decoded.direction.rawValue, entry.direction, "direction mismatch in \(entry.name)")
            XCTAssertEqual(decoded.language, entry.language, "language mismatch in \(entry.name)")
            XCTAssertEqual(decoded.minSdkVersion, "0.0.1", "minSdkVersion mismatch in \(entry.name)")
            XCTAssertEqual(decoded.compilerDigest, fixture.compilerDigest, "compilerDigest mismatch in \(entry.name)")
            XCTAssertNotNil(decoded.screen(withId: decoded.entry), "entry screen missing in \(entry.name)")

            if decoded.direction == .rtl {
                XCTAssertEqual(decoded.language, "ar", "unexpected RTL language in \(entry.name)")
                rtlCount += 1
            }

            // Round-trip encode -> decode preserves structural equality and metadata.
            let reencoded = try encoder.encode(decoded)
            let roundTripped = try decoder.decode(ResolvedFlow.self, from: reencoded)
            XCTAssertEqual(roundTripped, decoded, "round-trip mismatch in \(entry.name)")

            discoveredTags.formUnion(decoded.allNodeTypes())
        }

        XCTAssertTrue(discoveredNames.contains("synthetic/paywall-match-reminder"))
        XCTAssertTrue(discoveredNames.contains("synthetic/onboarding-bind"))
        XCTAssertTrue(discoveredNames.contains("synthetic/components-parity"))
        XCTAssertGreaterThanOrEqual(rtlCount, 2)
        let missingTags = Self.allComponentTags.subtracting(discoveredTags)
        XCTAssertTrue(missingTags.isEmpty, "Missing component tags across 43 flows: \(missingTags.sorted())")
    }

    // MARK: - Parity: Motion / Shimmer / Marquee / Carousel Typed Fields

    func testTypedMotionMarqueeCarouselShimmerDecoding() throws {
        let fixture = try loadFixture()
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        var foundEnterMotion = false
        var foundShimmer = false
        var foundMarquee = false
        var foundCarousel = false
        var foundSequence = false

        func walk(_ node: ScreenNode) {
            if let motion = node.motion, motion.enter != nil { foundEnterMotion = true }
            if let shimmer = node.shimmer, shimmer.enabled, shimmer.shimmerMs == 2000 { foundShimmer = true }
            if let marquee = node.marquee {
                foundMarquee = true
                XCTAssertGreaterThan(marquee.speed, 0)
            }
            if let carousel = node.carousel {
                foundCarousel = true
                XCTAssertNotNil(carousel.accessibilityLabel)
            }
            if let seq = node.sequence {
                foundSequence = true
                XCTAssertGreaterThan(seq.totalDurationMs, 0)
            }
            if let child = node.childNode { walk(child) }
            if let children = node.children { children.forEach(walk) }
        }

        for entry in fixture.flows {
            let flow = try decoder.decode(ResolvedFlow.self, from: encoder.encode(entry.flow))
            for screen in flow.screens {
                if let leading = screen.header?.leading { walk(leading) }
                if let trailing = screen.header?.trailing { walk(trailing) }
                if let body = screen.body?.child { walk(body) }
                if let footer = screen.footer?.child { walk(footer) }
            }
        }

        XCTAssertTrue(foundEnterMotion)
        XCTAssertTrue(foundShimmer)
        XCTAssertTrue(foundMarquee)
        XCTAssertTrue(foundCarousel)
        XCTAssertTrue(foundSequence)

        // Unknown future optional fields are tolerated without failing decode.
        let futureFlowJSON = """
        {
          "type": "Flow",
          "schemaVersion": "1.0",
          "compilerDigest": "\(fixture.compilerDigest)",
          "minSdkVersion": "0.0.1",
          "capabilities": ["motion@1"],
          "id": "future_flow",
          "language": "en-US",
          "direction": "ltr",
          "entry": "home",
          "futureFlowField": {"nested": true},
          "state": [],
          "decorations": [],
          "screens": [
            {
              "type": "Screen",
              "id": "home",
              "futureScreenField": 42,
              "gates": [],
              "body": {
                "type": "ScreenBody",
                "child": {
                  "type": "Text",
                  "futureNodeField": "ok",
                  "motion": {
                    "enter": {"preset": "futurePreset", "durationMs": 200, "delayMs": 0, "curve": "easeOut", "extra": 1},
                    "ambient": {"preset": "futureAmbient", "periodMs": 1000, "extra": 2}
                  }
                }
              }
            }
          ]
        }
        """
        let futureFlow = try decoder.decode(ResolvedFlow.self, from: Data(futureFlowJSON.utf8))
        XCTAssertEqual(futureFlow.additionalFields["futureFlowField"], .object(["nested": .bool(true)]))
        XCTAssertEqual(futureFlow.screens.first?.additionalFields["futureScreenField"], .int(42))
        let textNode = futureFlow.screens.first?.body?.child
        XCTAssertEqual(textNode?.properties["futureNodeField"], .string("ok"))
        XCTAssertEqual(textNode?.motion?.enter?.preset, .other("futurePreset"))
        XCTAssertEqual(textNode?.motion?.ambient?.preset, .other("futureAmbient"))
    }

    // MARK: - Parity: All 77 Condition Vectors

    func testAll77ConditionVectors() throws {
        let fixture = try loadFixture()
        XCTAssertEqual(fixture.conditions.count, 77)
        XCTAssertEqual(fixture.unknownSentinel, "__UNKNOWN__")

        var sawRemovedExperimentScope = false

        for vector in fixture.conditions {
            let context = vector.context.map {
                ConditionContext(
                    remoteConfig: $0["remoteConfig"]?.objectValue,
                    entitlement: $0["entitlement"]?.objectValue,
                    state: $0["state"]?.objectValue,
                    user: $0["user"]?.objectValue,
                    package: $0["package"]?.objectValue,
                    answer: $0["answer"]?.objectValue
                )
            }

            let result = ConditionEvaluator.evaluate(vector.expr, context: context)
            XCTAssertEqual(result.matched, vector.expected.matched, "matched mismatch for \(vector.id)")
            XCTAssertEqual(result.error, vector.expected.error, "error mismatch for \(vector.id)")

            switch vector.expected.value {
            case .bool(let expectedBool):
                XCTAssertEqual(result.value, .bool(expectedBool), "value mismatch for \(vector.id)")
            case .string(let sentinel) where sentinel == fixture.unknownSentinel:
                XCTAssertEqual(result.value, .unknown, "expected unknown sentinel for \(vector.id)")
            default:
                XCTFail("Unexpected expected value in \(vector.id): \(vector.expected.value)")
            }

            if vector.id == "invalid-removed-experiment-scope" {
                sawRemovedExperimentScope = true
                XCTAssertNotNil(result.error)
                XCTAssertTrue(result.error?.contains("experiment") == true)
            }
        }

        XCTAssertTrue(sawRemovedExperimentScope)
    }

    // MARK: - Parity: Navigation (4 Initial States + 32 Steps)

    func testAllNavigationParityVectors() throws {
        let fixture = try loadFixture()
        XCTAssertEqual(fixture.navigation.initialStates.count, 4)
        XCTAssertEqual(fixture.navigation.steps.count, 32)

        for initCase in fixture.navigation.initialStates {
            let actual = try NavigationStateMachine.createNavigationState(
                initCase.entryScreenId,
                presentation: initCase.options?.presentation,
                underlyingScreenId: initCase.options?.underlyingScreenId
            )
            XCTAssertEqual(actual, initCase.expected, "initialState mismatch for \(initCase.id)")
            XCTAssertEqual(NavigationStateMachine.activeScreenOf(actual), actual.sheet ?? actual.stack.last)
        }

        var observedErrors: Set<NavigationErrorReason> = []
        for step in fixture.navigation.steps {
            let result = NavigationStateMachine.stepNavigation(
                step.initial,
                action: step.action,
                screens: step.options?.screens
            )
            XCTAssertEqual(result.ok, step.expected.ok, "ok mismatch for \(step.id)")
            XCTAssertEqual(result.state, step.expected.state, "state mismatch for \(step.id)")
            XCTAssertEqual(result.dismissedFlow, step.expected.dismissedFlow ?? false, "dismissedFlow mismatch for \(step.id)")
            XCTAssertEqual(result.reason?.rawValue, step.expected.reason, "reason mismatch for \(step.id)")
            if let reason = result.reason {
                observedErrors.insert(reason)
            }
        }

        XCTAssertEqual(observedErrors, Set(NavigationErrorReason.allCases))
    }

    // MARK: - Parity: Curves (45), sampleProgress (12), interpolateHexColor (9)

    func testMotionCurvesProgressAndHexColors() throws {
        let fixture = try loadFixture()
        XCTAssertEqual(fixture.motionCurves.curves.count, 45)
        XCTAssertEqual(fixture.motionCurves.sampleProgress.count, 12)
        XCTAssertEqual(fixture.motionCurves.interpolateHexColor.count, 9)

        for sample in fixture.motionCurves.curves {
            let curve = try XCTUnwrap(MotionCurveName(rawValue: sample.curve))
            let actual = try MotionCurves.evaluateCurve(curve, t: sample.t)
            XCTAssertEqual(actual, sample.expected, accuracy: 1e-6, "curve \(sample.curve) at t=\(sample.t)")
        }

        for sample in fixture.motionCurves.sampleProgress {
            let curve = sample.params.curve.flatMap(MotionCurveName.init(rawValue:)) ?? .easeOut
            let actual = try MotionCurves.sampleProgress(
                elapsedMs: sample.params.elapsedMs,
                delayMs: sample.params.delayMs ?? 0,
                durationMs: sample.params.durationMs,
                curve: curve,
                loop: sample.params.loop ?? false
            )
            XCTAssertEqual(actual, sample.expected, accuracy: 1e-6, "sampleProgress \(sample.id)")
        }

        for sample in fixture.motionCurves.interpolateHexColor {
            let actual = try HexColorMath.interpolateHexColor(
                from: sample.from,
                to: sample.to,
                progress: sample.progress
            )
            XCTAssertEqual(actual, sample.expected, "interpolateHexColor \(sample.id)")
        }
    }

    // MARK: - Parity: 10 Sequences (80 Samples + 20 Still Samples)

    func testAllSequenceSamplesAndStillFrames() throws {
        let fixture = try loadFixture()
        XCTAssertEqual(fixture.sequences.count, 10)

        var totalSamples = 0
        var totalStillSamples = 0

        for entry in fixture.sequences {
            XCTAssertEqual(entry.samples.count, 8, "expected 4 timestamps x 2 schemes for \(entry.name)")
            XCTAssertEqual(entry.still.count, 2, "expected 2 schemes for still frame in \(entry.name)")

            for sampleCase in entry.samples {
                totalSamples += 1
                let actual = try MotionSampler.sampleSequence(
                    entry.sequence,
                    elapsedMs: sampleCase.elapsedMs,
                    scheme: sampleCase.scheme
                )
                assertSequenceSample(actual, matches: sampleCase.expected, label: "\(entry.name) t=\(sampleCase.elapsedMs) \(sampleCase.scheme.rawValue)")
            }

            for stillCase in entry.still {
                totalStillSamples += 1
                let actual = try MotionSampler.sampleStillSequence(
                    entry.sequence,
                    scheme: stillCase.scheme
                )
                assertSequenceSample(actual, matches: stillCase.expected, label: "\(entry.name) still \(stillCase.scheme.rawValue)")
            }
        }

        XCTAssertEqual(totalSamples, 80)
        XCTAssertEqual(totalStillSamples, 20)
    }

    private func assertSequenceSample(
        _ actual: SequenceSample,
        matches expected: ExpectedSequenceSample,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.elapsedMs, expected.elapsedMs, accuracy: 1e-6, "\(label) elapsedMs", file: file, line: line)
        XCTAssertEqual(actual.sampleMs, expected.sampleMs, accuracy: 1e-6, "\(label) sampleMs", file: file, line: line)
        XCTAssertEqual(actual.phaseIndex, expected.phaseIndex, "\(label) phaseIndex", file: file, line: line)
        XCTAssertEqual(actual.phaseName, expected.phaseName, "\(label) phaseName", file: file, line: line)
        XCTAssertEqual(actual.parts.count, expected.parts.count, "\(label) parts count", file: file, line: line)

        for (index, expectedPart) in expected.parts.enumerated() {
            let actualPart = actual.parts[index]
            XCTAssertEqual(Set(actualPart.keys), Set(expectedPart.keys), "\(label) part[\(index)] keys", file: file, line: line)
            for (prop, expectedVal) in expectedPart {
                assertSampleValue(actualPart[prop], matches: expectedVal, label: "\(label) part[\(index)].\(prop)", file: file, line: line)
            }
        }

        XCTAssertEqual(Set(actual.byName.keys), Set(expected.byName.keys), "\(label) byName keys", file: file, line: line)
        for (name, expectedPart) in expected.byName {
            let actualPart = actual.byName[name] ?? [:]
            for (prop, expectedVal) in expectedPart {
                assertSampleValue(actualPart[prop], matches: expectedVal, label: "\(label) byName.\(name).\(prop)", file: file, line: line)
            }
        }
    }

    private func assertSampleValue(
        _ actual: SequenceSampleValue?,
        matches expected: JSONValue,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch expected {
        case .int(let intVal):
            XCTAssertEqual(actual?.numberValue ?? .nan, Double(intVal), accuracy: 1e-6, label, file: file, line: line)
        case .double(let doubleVal):
            XCTAssertEqual(actual?.numberValue ?? .nan, doubleVal, accuracy: 1e-4, label, file: file, line: line)
        case .string(let strVal):
            XCTAssertEqual(actual?.stringValue, strVal, label, file: file, line: line)
        case .null:
            XCTAssertEqual(actual, .null, label, file: file, line: line)
        default:
            XCTFail("Unexpected sample value in \(label): \(expected)", file: file, line: line)
        }
    }

    // MARK: - Runtime Edge-Case Unit Tests

    func testSequenceNegativeElapsedNonLoopingClampAndStillPhaseNull() throws {
        let basePart = CompiledSequencePart(
            index: 0,
            name: "badge",
            tag: "Container",
            initial: ["opacity": .number(0)]
        )
        let phase1 = CompiledSequencePhase(
            index: 0,
            name: "fade_in",
            startMs: 0,
            moveEndMs: 500,
            endMs: 500,
            durationMs: 500,
            holdMs: 0,
            curve: .linear,
            tracks: [
                CompiledSequenceTrack(
                    partIndex: 0,
                    property: "opacity",
                    from: .number(0),
                    to: .number(1),
                    startMs: 0,
                    endMs: 500,
                    curve: .linear
                )
            ]
        )

        let nonLooping = CompiledSequence(
            viewWidth: 100,
            viewHeight: 100,
            loop: false,
            stillPhase: "fade_in",
            stillSampleMs: 500,
            totalDurationMs: 500,
            parts: [basePart],
            phases: [phase1]
        )

        // Negative elapsedMs clamps to 0.
        let negSample = try MotionSampler.sampleSequence(nonLooping, elapsedMs: -100, scheme: .light)
        XCTAssertEqual(negSample.elapsedMs, 0)
        XCTAssertEqual(negSample.sampleMs, 0)
        XCTAssertEqual(negSample.byName["badge"]?["opacity"]?.numberValue ?? -1, 0, accuracy: 1e-6)

        // loop: false clamps to totalDurationMs.
        let overSample = try MotionSampler.sampleSequence(nonLooping, elapsedMs: 1000, scheme: .light)
        XCTAssertEqual(overSample.elapsedMs, 1000)
        XCTAssertEqual(overSample.sampleMs, 500)
        XCTAssertEqual(overSample.byName["badge"]?["opacity"]?.numberValue ?? -1, 1, accuracy: 1e-6)

        // sampleStillSequence with stillPhase == nil on a looping sequence does NOT modulo-wrap to 0.
        let loopingNoStill = CompiledSequence(
            viewWidth: 100,
            viewHeight: 100,
            loop: true,
            stillPhase: nil,
            stillSampleMs: nil,
            totalDurationMs: 500,
            parts: [basePart],
            phases: [phase1]
        )
        let stillSample = try MotionSampler.sampleStillSequence(loopingNoStill, scheme: .light)
        XCTAssertEqual(stillSample.sampleMs, 500)
        XCTAssertEqual(stillSample.elapsedMs, 500)
        XCTAssertEqual(stillSample.phaseName, "fade_in")
        XCTAssertEqual(stillSample.byName["badge"]?["opacity"]?.numberValue ?? -1, 1, accuracy: 1e-6)
    }

    func testMultiSelectRouteIncludesAndUnansweredRules() throws {
        let store = try FlowStateStore()
        store.setChoice("goals", values: ["sleep", "focus"])
        store.setTextField("bio", value: "   \u{00A0}\t  ")

        let includesSleep = RouteCondition.question(
            RouteQuestionCondition(question: "goals", kind: .choice, test: .includes, value: "sleep")
        )
        let includesFitness = RouteCondition.question(
            RouteQuestionCondition(question: "goals", kind: .choice, test: .includes, value: "fitness")
        )
        let skippedNotEq = RouteCondition.question(
            RouteQuestionCondition(question: "skipped_q", kind: .choice, test: .notEquals, value: "a")
        )
        let bioAnswered = RouteCondition.question(
            RouteQuestionCondition(question: "bio", kind: .field, test: .answered)
        )
        let bioUnanswered = RouteCondition.question(
            RouteQuestionCondition(question: "bio", kind: .field, test: .unanswered)
        )

        XCTAssertTrue(RouteEvaluator.conditionHolds(includesSleep, answer: store.routeAnswer(for: .init(question: "goals", kind: .choice, test: .includes, value: "sleep"))))
        XCTAssertFalse(RouteEvaluator.conditionHolds(includesFitness, answer: store.routeAnswer(for: .init(question: "goals", kind: .choice, test: .includes, value: "fitness"))))
        XCTAssertFalse(RouteEvaluator.conditionHolds(skippedNotEq, answer: nil))
        XCTAssertFalse(RouteEvaluator.conditionHolds(bioAnswered, answer: store.routeAnswer(for: .init(question: "bio", kind: .field, test: .answered))))
        XCTAssertTrue(RouteEvaluator.conditionHolds(bioUnanswered, answer: store.routeAnswer(for: .init(question: "bio", kind: .field, test: .unanswered))))

        let routes = [
            ResolvedRoute(when: [includesFitness], screen: "fitness_plan"),
            ResolvedRoute(when: [includesSleep, bioUnanswered], screen: "sleep_quick_plan")
        ]
        let target = RouteEvaluator.routeTarget(
            routes: routes,
            fallbackScreen: "default_plan",
            answerOf: store.routeAnswer(for:)
        )
        XCTAssertEqual(target, .screen("sleep_quick_plan"))
    }

    func testActionResultNormalizerURLValidation() {
        XCTAssertTrue(ActionURLValidator.isHttpsUrl("https://appactor.io/terms"))
        XCTAssertFalse(ActionURLValidator.isHttpsUrl("http://appactor.io/terms"))
        XCTAssertFalse(ActionURLValidator.isHttpsUrl("javascript:alert(1)"))
        XCTAssertFalse(ActionURLValidator.isHttpsUrl("https://appactor.io/terms "))
        XCTAssertFalse(ActionURLValidator.isHttpsUrl("https://evil.com\\@good.com"))
        XCTAssertFalse(ActionURLValidator.isHttpsUrl("https://example.com/a\u{FEFF}b"))
        XCTAssertFalse(ActionURLValidator.isHttpsUrl("data:text/html,<h1>x</h1>"))

        XCTAssertTrue(ActionURLValidator.isDeepLinkUrl("https://appactor.io/open"))
        XCTAssertTrue(ActionURLValidator.isDeepLinkUrl("myapp://paywall/annual?src=home"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("http://appactor.io/open"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("javascript:alert(1)"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("file:///etc/passwd"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("data:text/plain,hi"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("myapp://"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("myapp://\u{FEFF}"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("myapp://evil\\path"))
        XCTAssertFalse(ActionURLValidator.isDeepLinkUrl("mailto:user@example.com"))

        let blockedOpen = ActionResultNormalizer.dispatchAction(
            ["type": .string("openUrl"), "url": .string("http://insecure.example")],
            handlers: ["onOpenUrl": { _ in .status("completed") }]
        )
        XCTAssertFalse(blockedOpen.handled)
        XCTAssertEqual(blockedOpen.status, .failed)

        let missingPrefixedOpen = ActionResultNormalizer.dispatchAction(
            ["type": .string("openUrl"), "url": .string("https://appactor.io/terms")],
            handlers: ["openUrl": { _ in .status("completed") }]
        )
        XCTAssertFalse(missingPrefixedOpen.handled)
        XCTAssertEqual(missingPrefixedOpen.status, .unavailable)

        let allowedOpen = ActionResultNormalizer.dispatchAction(
            ["type": .string("openUrl"), "url": .string("https://appactor.io/terms")],
            handlers: ["onOpenUrl": { _ in .status("completed") }]
        )
        XCTAssertTrue(allowedOpen.handled)
        XCTAssertEqual(allowedOpen.status, .completed)

        let blockedDeepLink = ActionResultNormalizer.dispatchAction(
            ["type": .string("deepLink"), "url": .string("javascript:alert(1)")],
            handlers: ["onDeepLink": { _ in .status("completed") }]
        )
        XCTAssertFalse(blockedDeepLink.handled)
        XCTAssertEqual(blockedDeepLink.status, .failed)

        let bareKeyDeepLink = ActionResultNormalizer.dispatchAction(
            ["type": .string("deepLink"), "url": .string("myapp://path")],
            handlers: ["deepLink": { _ in .status("completed") }]
        )
        XCTAssertFalse(bareKeyDeepLink.handled)
        XCTAssertEqual(bareKeyDeepLink.status, .unavailable)

        let allowedDeepLink = ActionResultNormalizer.dispatchAction(
            ["type": .string("deepLink"), "url": .string("myapp://path")],
            handlers: ["onDeepLink": { _ in .status("completed") }]
        )
        XCTAssertTrue(allowedDeepLink.handled)
        XCTAssertEqual(allowedDeepLink.status, .completed)
    }

    func testCustomActionKeepsDeniedAndCancelledDistinct() {
        for status in [ActionResultStatus.denied, .cancelled] {
            let result = ActionResultNormalizer.dispatchAction(
                ["type": .string("customAction"), "name": .string("sync")],
                handlers: ["onCustomAction": { _ in .status(status.rawValue) }]
            )
            XCTAssertTrue(result.handled)
            XCTAssertEqual(result.status, status)
        }
    }

    func testFlowStateStoreInMemoryRedactionAndTemplates() throws {
        let secretEmail = "private.user@example.com"
        let store = try FlowStateStore(declarations: [
            StateVarDeclaration(name: "tier", type: .string, defaultValue: .string("free")),
            StateVarDeclaration(name: "quota", type: .number, defaultValue: .number(3))
        ])
        store.setTextField("email", value: secretEmail)
        try store.set("tier", value: .string("pro"))

        // Redacted string descriptions prevent accidental log leakage.
        XCTAssertFalse(String(describing: store).contains(secretEmail))
        XCTAssertFalse(String(reflecting: store).contains(secretEmail))
        XCTAssertEqual(store.textFieldValue(for: "email"), secretEmail)
        XCTAssertEqual(store.get("tier"), .string("pro"))

        store.reset()
        XCTAssertNil(store.textFieldValue(for: "email"))
        XCTAssertEqual(store.get("tier"), .string("free"))

        let arabicWords = StoreWords(
            percent: "{value}%",
            plural: "arabic",
            pricePerPeriod: "{price} / {period}",
            day: StoreWordUnit(forms: ["one": "يوم", "two": "يومان", "few": "{count} أيام", "other": "{count} يوم"])
        )
        XCTAssertEqual(
            TemplateResolver.formatUnit(count: 3, unit: arabicWords.day, fallbackSingular: "day", fallbackPlural: "days", pluralRule: arabicWords.plural),
            "3 أيام"
        )
        XCTAssertEqual(TemplateResolver.formatPricePerPeriod(price: "$9.99", period: "month", storeWords: arabicWords), "$9.99 / month")

        // Verify MatchBranchSelector falls through unknown -> default.
        let matchJSON = """
        {
          "type": "Match",
          "cases": [
            {"when": "state.missing == true", "child": {"type": "Text", "text": [{"type": "literal", "value": "A"}]}},
            {"when": "state.tier == 'pro'", "child": {"type": "Text", "text": [{"type": "literal", "value": "B"}]}}
          ],
          "default": {"type": "Text", "text": [{"type": "literal", "value": "Default"}]}
        }
        """
        let matchNode = try JSONDecoder().decode(ScreenNode.self, from: Data(matchJSON.utf8))
        let picked = MatchBranchSelector.select(matchNode: matchNode, context: store.conditionContext())
        guard case .default = picked else {
            return XCTFail("Expected default branch, got \(String(describing: picked))")
        }
    }

    func testControlStateRoutingAndIsolation() throws {
        // 1. Named Picker selection routes cleanly as .choice.
        let store = try FlowStateStore()
        store.setPicker("tier", value: "b")
        let eqB = RouteCondition.question(RouteQuestionCondition(question: "tier", kind: .choice, test: .equals, value: "b"))
        let incB = RouteCondition.question(RouteQuestionCondition(question: "tier", kind: .choice, test: .includes, value: "b"))
        XCTAssertEqual(store.pickerValue(for: "tier"), "b")
        XCTAssertEqual(store.routeAnswer(for: RouteQuestionCondition(question: "tier", kind: .choice, test: .equals, value: "b")), .choice(["b"]))
        XCTAssertTrue(RouteEvaluator.conditionHolds(eqB, answer: store.routeAnswer(for: .init(question: "tier", kind: .choice, test: .equals, value: "b"))))
        XCTAssertTrue(RouteEvaluator.conditionHolds(incB, answer: store.routeAnswer(for: .init(question: "tier", kind: .choice, test: .includes, value: "b"))))
        let route = RouteEvaluator.routeTarget(routes: [ResolvedRoute(when: [eqB], screen: "beta")], fallbackScreen: "fallback", answerOf: store.routeAnswer(for:))
        XCTAssertEqual(route, .screen("beta"))

        // 2. Switch and Accordion with the same identifier do not collide.
        store.setSwitch("faq", value: false)
        store.setAccordionExpanded("faq", expanded: true)
        XCTAssertEqual(store.switchValue(for: "faq"), false)
        XCTAssertEqual(store.isAccordionExpanded("faq"), true)
        store.reset()
        XCTAssertNil(store.switchValue(for: "faq"))
        XCTAssertNil(store.isAccordionExpanded("faq"))

        // 3. Full 13 CLDR plural rules + digits mapping (Russian, Polish, Arabic, plus rule checks).
        let russian = StoreWordUnit(forms: ["one": "{count} день", "few": "{count} дня", "many": "{count} дней", "other": "{count} дня"])
        XCTAssertEqual(TemplateResolver.formatUnit(count: 1, unit: russian, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "eastSlavic"), "1 день")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 2, unit: russian, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "eastSlavic"), "2 дня")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 5, unit: russian, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "eastSlavic"), "5 дней")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 21, unit: russian, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "eastSlavic"), "21 день")

        let polish = StoreWordUnit(forms: ["one": "{count} dzień", "few": "{count} dni", "many": "{count} dni", "other": "{count} dnia"])
        XCTAssertEqual(TemplateResolver.formatUnit(count: 1, unit: polish, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "polish"), "1 dzień")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 2, unit: polish, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "polish"), "2 dni")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 5, unit: polish, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "polish"), "5 dni")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 21, unit: polish, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "polish"), "21 dni")

        let arabic = StoreWordUnit(forms: ["zero": "0 يوم", "one": "يوم", "two": "يومان", "few": "{count} أيام", "many": "{count} يومًا", "other": "{count} يوم"])
        XCTAssertEqual(TemplateResolver.formatUnit(count: 0, unit: arabic, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "arabic"), "0 يوم")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 1, unit: arabic, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "arabic"), "يوم")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 2, unit: arabic, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "arabic"), "يومان")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 3, unit: arabic, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "arabic"), "3 أيام")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 11, unit: arabic, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "arabic"), "11 يومًا")
        XCTAssertEqual(TemplateResolver.formatUnit(count: 11, unit: arabic, fallbackSingular: "day", fallbackPlural: "days", pluralRule: "arabic", digits: "٠١٢٣٤٥٦٧٨٩"), "١١ يومًا")

        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "zeroOne", count: 0), "one")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "oneMany", count: 1_000_000), "many")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "zeroOneMany", count: 0), "one")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "zeroOneMany", count: 2_000_000), "many")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "czech", count: 3), "few")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "croatian", count: 21), "one")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "slovenian", count: 102), "two")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "romanian", count: 15), "few")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "hebrew", count: 2), "two")
        XCTAssertEqual(TemplateResolver.pluralCategory(rule: "other", count: 1), "other")

        // 4. Structural array/object equality in ConditionEvaluator.
        let ctx = ConditionContext(remoteConfig: [
            "flags": .array([.string("a"), .string("b")]),
            "left": .array([.string("a")]),
            "right": .array([.string("b")]),
            "objA": .object(["x": .int(1), "y": .array([.bool(true)])]),
            "objB": .object(["x": .double(1.0), "y": .array([.bool(true)])])
        ])
        XCTAssertEqual(ConditionEvaluator.evaluate("remoteConfig.flags == remoteConfig.flags", context: ctx).value, .bool(true))
        XCTAssertEqual(ConditionEvaluator.evaluate("remoteConfig.flags != remoteConfig.flags", context: ctx).value, .bool(false))
        XCTAssertEqual(ConditionEvaluator.evaluate("remoteConfig.left == remoteConfig.right", context: ctx).value, .bool(false))
        XCTAssertEqual(ConditionEvaluator.evaluate("remoteConfig.left != remoteConfig.right", context: ctx).value, .bool(true))
        XCTAssertEqual(ConditionEvaluator.evaluate("remoteConfig.objA == remoteConfig.objB", context: ctx).value, .bool(true))

        // 5. Non-finite / overflow safety in MotionCurves.lerp and HexColorMath.clampChannel.
        XCTAssertEqual(MotionCurves.lerp(from: 10, to: 20, progress: .nan), 10)
        XCTAssertEqual(MotionCurves.lerp(from: .infinity, to: 20, progress: 0.5), 0)
        XCTAssertEqual(try HexColorMath.interpolateHexColor(from: "#000000", to: "#FFFFFF", progress: 1e30), "#FFFFFFFF")
        XCTAssertEqual(try HexColorMath.interpolateHexColor(from: "#000000", to: "#FFFFFF", progress: -1e30), "#000000FF")

        // 6. Localized percent digits match JS & Android (e.g. Bengali 20% -> ২০%).
        let bengaliWords = StoreWords(digits: "০১২৩৪৫৬৭৮৯", percent: "{value}%")
        XCTAssertEqual(TemplateResolver.formatPercent("20", storeWords: bengaliWords), "২০%")
    }
}

// MARK: - Fixture DTOs

private struct ParityFixture: Decodable {
    let compilerDigest: String
    let minSdkVersion: String
    let unknownSentinel: String
    let flows: [FlowVector]
    let conditions: [ConditionVector]
    let navigation: NavigationFixture
    let motionCurves: MotionCurvesFixture
    let sequences: [SequenceFixture]
}

private struct FlowVector: Decodable {
    let name: String
    let language: String
    let direction: String
    let flow: JSONValue
}

private struct ConditionVector: Decodable {
    let id: String
    let expr: String
    let context: [String: JSONValue]?
    let expected: ExpectedCondition
}

private struct ExpectedCondition: Decodable {
    let value: JSONValue
    let matched: Bool
    let error: String?
}

private struct NavigationFixture: Decodable {
    let initialStates: [NavigationInitialVector]
    let steps: [NavigationStepVector]
}

private struct NavigationInitialOptions: Decodable {
    let presentation: String?
    let underlyingScreenId: String?
}

private struct NavigationInitialVector: Decodable {
    let id: String
    let entryScreenId: String
    let options: NavigationInitialOptions?
    let expected: NavigationState
}

private struct NavigationStepOptions: Decodable {
    let screens: [String: String]?
}

private struct NavigationStepExpected: Decodable {
    let ok: Bool
    let state: NavigationState
    let dismissedFlow: Bool?
    let reason: String?
}

private struct NavigationStepVector: Decodable {
    let id: String
    let initial: NavigationState
    let action: NavigationAction?
    let options: NavigationStepOptions?
    let expected: NavigationStepExpected
}

private struct MotionCurvesFixture: Decodable {
    let curves: [CurveVector]
    let sampleProgress: [SampleProgressVector]
    let interpolateHexColor: [InterpolateColorVector]
}

private struct CurveVector: Decodable {
    let curve: String
    let t: Double
    let expected: Double
}

private struct SampleProgressParams: Decodable {
    let elapsedMs: Double
    let delayMs: Double?
    let durationMs: Double
    let curve: String?
    let loop: Bool?
}

private struct SampleProgressVector: Decodable {
    let id: String
    let params: SampleProgressParams
    let expected: Double
}

private struct InterpolateColorVector: Decodable {
    let id: String
    let from: String
    let to: String
    let progress: Double
    let expected: String
}

private struct SequenceFixture: Decodable {
    let name: String
    let sequence: CompiledSequence
    let samples: [SequenceSampleVector]
    let still: [SequenceStillVector]
}

private struct SequenceSampleVector: Decodable {
    let elapsedMs: Double
    let scheme: ColorSchemeMode
    let expected: ExpectedSequenceSample
}

private struct SequenceStillVector: Decodable {
    let scheme: ColorSchemeMode
    let expected: ExpectedSequenceSample
}

private struct ExpectedSequenceSample: Decodable {
    let elapsedMs: Double
    let sampleMs: Double
    let phaseIndex: Int
    let phaseName: String?
    let parts: [[String: JSONValue]]
    let byName: [String: [String: JSONValue]]
}
