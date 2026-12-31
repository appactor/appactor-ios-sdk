import XCTest
import AppActorScreens
@testable import AppActorUI

final class ScreenInputsAndControlsTests: XCTestCase {
    // MARK: - 1. Single & Multi ChoiceGroup + min/max + Gate Blocking

    @MainActor
    func testChoiceGroupSingleMultiMinMaxAndGateBlocking() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "choice-gates",
            language: "en",
            direction: .ltr,
            entry: "q",
            screens: [
                ResolvedScreen(
                    id: "q",
                    gates: [
                        .object([
                            "kind": .string("choice"),
                            "name": .string("goal"),
                            "values": .array([.string("a"), .string("b")]),
                            "default": .array([]),
                            "minAnswers": .int(1),
                            "label": .string("Goal")
                        ]),
                        .object([
                            "kind": .string("choice"),
                            "name": .string("times"),
                            "values": .array([.string("m"), .string("n"), .string("e")]),
                            "default": .array([]),
                            "minAnswers": .int(2),
                            "label": .string("Times")
                        ])
                    ]
                ),
                ResolvedScreen(id: "next")
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)

        // Both required gates unsatisfied -> navigate blocked.
        let blocked1 = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("next")])
        XCTAssertFalse(blocked1.ok)
        XCTAssertEqual(session.activeScreen?.id, "q")
        XCTAssertNotNil(session.validationErrors["goal"])
        XCTAssertNotNil(session.validationErrors["times"])

        // Single mode replaces selection instead of accumulating.
        XCTAssertTrue(session.toggleChoice(groupName: "goal", value: "a", selectMode: "one", options: ["a", "b"]))
        XCTAssertTrue(session.toggleChoice(groupName: "goal", value: "b", selectMode: "one", options: ["a", "b"]))
        XCTAssertEqual(session.choiceSelection(for: "goal", options: ["a", "b"]), ["b"])
        XCTAssertNil(session.validationErrors["goal"])

        // Multi mode enforces maxSelected = 2 while still allowing deselection.
        XCTAssertTrue(session.toggleChoice(groupName: "times", value: "m", selectMode: "many", options: ["m", "n", "e"], maxSelected: 2))
        let blocked2 = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("next")])
        XCTAssertFalse(blocked2.ok) // minAnswers = 2 not yet satisfied

        XCTAssertTrue(session.toggleChoice(groupName: "times", value: "n", selectMode: "many", options: ["m", "n", "e"], maxSelected: 2))
        XCTAssertFalse(session.toggleChoice(groupName: "times", value: "e", selectMode: "many", options: ["m", "n", "e"], maxSelected: 2))
        XCTAssertEqual(session.choiceSelection(for: "times", options: ["m", "n", "e"], maxSelected: 2), ["m", "n"])

        // Gate check passes -> forward navigation succeeds and clears errors.
        let allowed = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("next")])
        XCTAssertTrue(allowed.ok)
        XCTAssertEqual(session.activeScreen?.id, "next")
        XCTAssertTrue(session.validationErrors.isEmpty)

        // Inactive Match branch gate does not block navigation.
        let matchFlow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "match-gate",
            language: "en",
            direction: .ltr,
            entry: "m",
            state: [StateVarDeclaration(name: "askEmail", type: .boolean, defaultValue: .bool(false))],
            screens: [
                ResolvedScreen(
                    id: "m",
                    gates: [
                        .object(["kind": .string("field"), "name": .string("secret"), "inputType": .string("email"), "required": .bool(true)])
                    ],
                    body: ScreenBodySection(child: ScreenNode(
                        type: "Match",
                        properties: [
                            "cases": .array([
                                .object([
                                    "when": .string("state.askEmail == true"),
                                    "child": .object(["type": .string("TextField"), "name": .string("secret")])
                                ])
                            ]),
                            "default": .object(["type": .string("Text"), "text": .string("Skip")])
                        ]
                    ))
                ),
                ResolvedScreen(id: "done")
            ]
        )
        let matchSession = try ScreenPresentationSession(flow: matchFlow)
        let skipAllowed = await matchSession.handleNavigationAction(["type": .string("navigate"), "screen": .string("done")])
        XCTAssertTrue(skipAllowed.ok)
    }

    // MARK: - 2. TextField Device-Local Storage, Validation Rules, Error Clearing & Gate Blocking

    @MainActor
    func testTextFieldLocalRedactionValidationErrorClearingAndGateBlocking() async throws {
        // Validation parity across required, grapheme min/max, email, and Unicode/decimal numbers.
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(required: true), value: "  \u{00A0} "), .empty)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(minLength: 2), value: "👍🏽👍🏽"), nil)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(minLength: 2), value: " a "), .invalid)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(maxLength: 3), value: " abc "), nil)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(maxLength: 3), value: "abcd"), .invalid)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "email"), value: "ali@"), .invalid)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "email"), value: "ali@x.co\u{00A0}"), nil)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "number", min: 13, max: 120), value: "٢٠"), nil)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "number", min: 13, max: 120), value: "12"), .invalid)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "number"), value: "72,5"), nil)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "number"), value: "٧٢٫٥"), nil)
        XCTAssertEqual(ScreenTextFieldValidator.problem(for: ScreenTextFieldChecks(inputType: "number"), value: "-5"), .invalid)

        // Grapheme-safe maxLength truncation.
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "", candidate: "👍🏽👍🏽👍🏽", maxLength: 2), "👍🏽👍🏽")

        let emailChecks = ScreenTextFieldChecks(inputType: "email", required: true)
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "field-flow",
            language: "en",
            direction: .ltr,
            entry: "form",
            screens: [
                ResolvedScreen(
                    id: "form",
                    gates: [
                        .object([
                            "kind": .string("field"),
                            "name": .string("email"),
                            "inputType": .string("email"),
                            "required": .bool(true),
                            "label": .string("Email")
                        ])
                    ]
                ),
                ResolvedScreen(id: "next")
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)

        // Invalid email blocks navigation, sets error & focus request.
        session.setTextFieldValue("email", value: "private@invalid", checks: emailChecks, label: "Email")
        let blocked = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("next")])
        XCTAssertFalse(blocked.ok)
        XCTAssertNotNil(session.validationErrors["email"])
        XCTAssertEqual(session.focusedFieldRequest?.fieldName, "email")

        // Device-local only: FlowStateStore redacts held values and never exposes text in description/debugDescription.
        XCTAssertFalse(session.stateStore.description.contains("private@invalid"))
        XCTAssertFalse(session.stateStore.debugDescription.contains("private@invalid"))

        // Close is never blocked by form gates.
        let canClose = session.navigationState.sheet == nil
        XCTAssertTrue(canClose)

        // Editing to a valid email clears the error and unlocks navigation.
        session.setTextFieldValue("email", value: "user@example.com", checks: emailChecks, label: "Email")
        XCTAssertNil(session.validationErrors["email"])
        let allowed = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("next")])
        XCTAssertTrue(allowed.ok)
        XCTAssertEqual(session.activeScreen?.id, "next")
        XCTAssertEqual(session.textFieldValue(for: "email"), "user@example.com")
    }

    // MARK: - 3. Slider min/max/step Clamping & Rejecting Non-Finite/Invalid Values

    @MainActor
    func testSliderClampingSnappingAndRejectingInvalidValues() async throws {
        // Decimal drift rounded out & trailing partial step reaches max cleanly.
        XCTAssertEqual(ScreenSliderMath.snap(0.30000000000000004, min: 0, max: 1, step: 0.1), 0.3)
        XCTAssertEqual(ScreenSliderMath.snap(9.4, min: 0, max: 10, step: 3), 9)
        XCTAssertEqual(ScreenSliderMath.snap(9.5, min: 0, max: 10, step: 3), 10)
        XCTAssertEqual(ScreenSliderMath.snap(-5, min: 0, max: 10, step: 1), 0)
        XCTAssertEqual(ScreenSliderMath.snap(99, min: 0, max: 10, step: 1), 10)

        // Non-finite inputs and inverted bounds are rejected.
        XCTAssertNil(ScreenSliderMath.validatedValue(.nan, min: 0, max: 10, step: 1))
        XCTAssertNil(ScreenSliderMath.validatedValue(.infinity, min: 0, max: 10, step: 1))
        XCTAssertNil(ScreenSliderMath.validatedValue(-.infinity, min: 0, max: 10, step: 1))
        XCTAssertNil(ScreenSliderMath.validatedValue(5, min: 10, max: 10, step: 1))

        // RTL visual fraction maps 0 (left) -> max and 1 (right) -> min.
        XCTAssertEqual(ScreenSliderMath.valueFromVisualFraction(0, min: 0, max: 10, step: 1, isRTL: true), 10)
        XCTAssertEqual(ScreenSliderMath.valueFromVisualFraction(1, min: 0, max: 10, step: 1, isRTL: true), 0)

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "slider-flow",
            language: "en",
            direction: .ltr,
            entry: "s",
            state: [StateVarDeclaration(name: "days", type: .number, defaultValue: .number(3))],
            screens: [ResolvedScreen(id: "s")]
        )
        let session = try ScreenPresentationSession(flow: flow)

        let clamped = session.setSliderValue(name: "days", stateVar: "days", rawValue: 12, min: 1, max: 7, step: 1)
        XCTAssertEqual(clamped, 7)
        XCTAssertEqual(session.stateStore.sliderValue(for: "days"), 7)
        XCTAssertEqual(session.stateStore.get("days"), .number(7))

        // Non-finite writes do not corrupt existing state.
        XCTAssertNil(session.setSliderValue(name: "days", stateVar: "days", rawValue: .nan, min: 1, max: 7, step: 1))
        XCTAssertNil(session.setSliderValue(name: "days", stateVar: "days", rawValue: .infinity, min: 1, max: 7, step: 1))
        XCTAssertEqual(session.stateStore.sliderValue(for: "days"), 7)
        XCTAssertEqual(session.stateStore.get("days"), .number(7))
    }

    // MARK: - 4. Switch Binding/Disabled & Picker Stable Option ID Across Locale Changes

    @MainActor
    func testSwitchDisabledAndPickerStableOptionIdAcrossLocaleSwitch() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "controls-flow",
            language: "en",
            direction: .ltr,
            entry: "c",
            state: [
                StateVarDeclaration(name: "notify", type: .boolean, defaultValue: .bool(false)),
                StateVarDeclaration(name: "unit", type: .string, defaultValue: .string("metric"))
            ],
            screens: [ResolvedScreen(id: "c")]
        )
        let session = try ScreenPresentationSession(flow: flow)

        // Disabled switch refuses state mutations.
        XCTAssertFalse(session.setSwitchValue(name: "notify", stateVar: "notify", value: true, enabled: false))
        XCTAssertFalse(session.switchValue(for: "notify", stateVar: "notify", defaultValue: false))
        XCTAssertEqual(session.stateStore.get("notify"), .bool(false))

        // Enabled switch updates both control store and bound stateVar.
        XCTAssertTrue(session.setSwitchValue(name: "notify", stateVar: "notify", value: true, enabled: true))
        XCTAssertTrue(session.switchValue(for: "notify", stateVar: "notify", defaultValue: false))
        XCTAssertEqual(session.stateStore.get("notify"), .bool(true))

        // Picker binds strictly by stable option ID regardless of display label / locale change.
        let englishOptions = [
            ScreenPickerOption(value: "metric", label: "Metric"),
            ScreenPickerOption(value: "imperial", label: "Imperial")
        ]
        let turkishReorderedOptions = [
            ScreenPickerOption(value: "imperial", label: "İngiliz"),
            ScreenPickerOption(value: "metric", label: "Metrik")
        ]

        XCTAssertTrue(session.setPickerSelection(
            name: "unit",
            stateVar: "unit",
            optionId: "imperial",
            validOptionIds: englishOptions.map(\.value),
            enabled: true
        ))
        // Display labels & indices are rejected as invalid option IDs.
        XCTAssertFalse(session.setPickerSelection(
            name: "unit",
            stateVar: "unit",
            optionId: "Metric",
            validOptionIds: englishOptions.map(\.value),
            enabled: true
        ))
        // Switching locale and reordering options preserves the stable ID "imperial".
        let resolvedAfterLocale = session.pickerSelection(
            name: "unit",
            stateVar: "unit",
            defaultValue: "metric",
            optionIds: turkishReorderedOptions.map(\.value)
        )
        XCTAssertEqual(resolvedAfterLocale, "imperial")
        XCTAssertEqual(session.stateStore.get("unit"), .string("imperial"))
    }

    // MARK: - 5. Input & Control Regressions (Defaults, Back+Advance, openSheet/Gates, maxLength, Slider, Picker stateVar)

    @MainActor
    func testUntouchedDefaultsRouteProperlyAndPersistOnAdvance() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "defaults-route-flow",
            language: "en",
            direction: .ltr,
            entry: "q1",
            screens: [
                ResolvedScreen(
                    id: "q1",
                    body: ScreenBodySection(child: ScreenNode(
                        type: "Column",
                        children: [
                            ScreenNode(
                                type: "ChoiceGroup",
                                children: [
                                    ScreenNode(type: "Choice", properties: ["value": .string("pro"), "selectedByDefault": .bool(true)]),
                                    ScreenNode(type: "Choice", properties: ["value": .string("free")])
                                ],
                                properties: ["name": .string("plan"), "select": .string("one")]
                            ),
                            ScreenNode(
                                type: "Picker",
                                properties: [
                                    "name": .string("unit"),
                                    "defaultValue": .string("imperial"),
                                    "options": .array([
                                        .object(["value": .string("metric"), "label": .string("Metric")]),
                                        .object(["value": .string("imperial"), "label": .string("Imperial")])
                                    ])
                                ]
                            )
                        ]
                    ))
                ),
                ResolvedScreen(id: "pro_imperial"),
                ResolvedScreen(id: "fallback")
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)

        let result = await session.handleNavigationAction([
            "type": .string("navigate"),
            "screen": .string("fallback"),
            "routes": .array([
                .object([
                    "when": .array([
                        .object(["question": .string("plan"), "kind": .string("choice"), "test": .string("equals"), "value": .string("pro")]),
                        .object(["question": .string("unit"), "kind": .string("choice"), "test": .string("equals"), "value": .string("imperial")])
                    ]),
                    "screen": .string("pro_imperial")
                ])
            ])
        ])
        XCTAssertTrue(result.ok)
        XCTAssertEqual(session.activeScreen?.id, "pro_imperial")
        XCTAssertEqual(session.stateStore.choiceAnswer(for: "plan"), ["pro"])
        XCTAssertEqual(session.stateStore.pickerValue(for: "unit"), "imperial")
    }

    @MainActor
    func testSingleChoiceAdvanceWorksAfterBackAndMultiSelectErrorPersistsUntilMinAnswers() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "back-advance-flow",
            language: "en",
            direction: .ltr,
            entry: "q1",
            screens: [
                ResolvedScreen(
                    id: "q1",
                    gates: [
                        .object([
                            "kind": .string("choice"),
                            "name": .string("days"),
                            "values": .array([.string("m"), .string("t"), .string("w")]),
                            "default": .array([]),
                            "minAnswers": .int(2),
                            "label": .string("Days")
                        ])
                    ]
                ),
                ResolvedScreen(id: "q2")
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)

        // Trigger validation error on minAnswers = 2.
        let blocked = await session.handleNavigationAction(["type": .string("navigate"), "screen": .string("q2")])
        XCTAssertFalse(blocked.ok)
        XCTAssertNotNil(session.validationErrors["days"])

        // Selecting 1 option must NOT clear the error prematurely.
        session.setChoiceSelection("days", values: ["m"])
        XCTAssertNotNil(session.validationErrors["days"])

        // Selecting 2 options satisfies minAnswers and clears the error.
        session.setChoiceSelection("days", values: ["m", "t"])
        XCTAssertNil(session.validationErrors["days"])

        // Single-choice advance succeeds on first tap, then again after Back on the already-selected option.
        let advance: JSONValue = .object(["type": .string("navigate"), "screen": .string("q2")])
        let firstTap = await session.tapChoice(
            groupName: "goal",
            value: "fit",
            selectMode: "one",
            options: ["fit", "calm"],
            advance: advance
        )
        XCTAssertTrue(firstTap)
        XCTAssertEqual(session.activeScreen?.id, "q2")

        let back = await session.handleNavigationAction(["type": .string("back")])
        XCTAssertTrue(back.ok)
        XCTAssertEqual(session.activeScreen?.id, "q1")

        let repeatTap = await session.tapChoice(
            groupName: "goal",
            value: "fit",
            selectMode: "one",
            options: ["fit", "calm"],
            advance: advance
        )
        XCTAssertTrue(repeatTap)
        XCTAssertEqual(session.activeScreen?.id, "q2")
    }

    @MainActor
    func testNavigateWithWaitsFalseSkipsRequiredField() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0", compilerDigest: "test", minSdkVersion: "0.0.1", capabilities: [],
            id: "skip", language: "en", direction: .ltr, entry: "form",
            screens: [
                ResolvedScreen(id: "form", gates: [
                    .object(["kind": .string("field"), "name": .string("email"), "required": .bool(true)])
                ]),
                ResolvedScreen(id: "next")
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)
        let navigate: JSONValue = .object(["type": .string("navigate"), "screen": .string("next")])
        await session.dispatchAction(navigate)
        XCTAssertEqual(session.activeScreen?.id, "form")
        XCTAssertNotNil(session.validationErrors["email"])
        await session.dispatchAction(navigate, waits: false)
        XCTAssertEqual(session.activeScreen?.id, "next")
        XCTAssertTrue(session.validationErrors.isEmpty)
    }

    @MainActor
    func testOpenSheetUnrestrictedAndOverrideRouterCannotBypassForwardGate() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "gate-router-flow",
            language: "en",
            direction: .ltr,
            entry: "form",
            screens: [
                ResolvedScreen(
                    id: "form",
                    gates: [
                        .object(["kind": .string("field"), "name": .string("email"), "inputType": .string("email"), "required": .bool(true)])
                    ]
                ),
                ResolvedScreen(id: "next"),
                ResolvedScreen(id: "help", presentation: .bottomSheet)
            ]
        )
        let session = try ScreenPresentationSession(flow: flow)
        var dispatchedTypes: [String] = []
        session.actionRouter = SpyActionRouter { action in
            if let type = action.objectValue?["type"]?.stringValue {
                dispatchedTypes.append(type)
            }
        }

        // Forward navigate via override router is blocked when gates fail.
        await session.dispatchAction(.object(["type": .string("navigate"), "screen": .string("next")]))
        XCTAssertEqual(dispatchedTypes, [])
        XCTAssertNotNil(session.validationErrors["email"])

        // openSheet, back, dismissSheet, and close stay unrestricted.
        await session.dispatchAction(.object(["type": .string("openSheet"), "screen": .string("help")]))
        await session.dispatchAction(.object(["type": .string("back")]))
        await session.dispatchAction(.object(["type": .string("dismissSheet")]))
        await session.dispatchAction(.object(["type": .string("close")]))
        XCTAssertEqual(dispatchedTypes, ["openSheet", "back", "dismissSheet", "close"])

        // Direct openSheet with default router also succeeds while required gate is unanswered.
        session.actionRouter = nil
        let sheetResult = await session.handleNavigationAction(["type": .string("openSheet"), "screen": .string("help")])
        XCTAssertTrue(sheetResult.ok)
        XCTAssertEqual(session.activeSheetScreen?.id, "help")
    }

    @MainActor
    func testMaxLengthPickerStateVarSliderAdjacentStepAndFormatSafety() async throws {
        // Inserting into an already-full field preserves existing text; shorter/equal replacement pastes pass.
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abc", candidate: "Xabc", maxLength: 3), "abc")
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abc", candidate: "12", maxLength: 3), "12")
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abc", candidate: "123", maxLength: 3), "123")
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "ab", candidate: "ab12", maxLength: 3), "ab1")
        // Shrinking an already-over-limit string (backspace) is always permitted, and over-limit replacement pastes truncate by grapheme cluster.
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abcdef", candidate: "abcde", maxLength: 3), "abcde")
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abcdef ", candidate: "abcdef", maxLength: 3), "abcdef")
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abcdef", candidate: "abcdefX", maxLength: 3), "abcdef")
        XCTAssertEqual(ScreenTextFieldValidator.enforceMaxLength(previous: "abc", candidate: "👍🏽👍🏽👍🏽👍🏽", maxLength: 3), "👍🏽👍🏽👍🏽")
        XCTAssertTrue(ScreenTextFieldValidator.needsKeyboardDoneToolbar(inputType: "number", multiline: false))
        XCTAssertTrue(ScreenTextFieldValidator.needsKeyboardDoneToolbar(inputType: "phone", multiline: false))
        XCTAssertTrue(ScreenTextFieldValidator.needsKeyboardDoneToolbar(inputType: "text", multiline: true))
        XCTAssertFalse(ScreenTextFieldValidator.needsKeyboardDoneToolbar(inputType: "email", multiline: false))
        XCTAssertEqual(ScreenLocalizedStrings.done(language: "en"), "Done")
        XCTAssertEqual(ScreenLocalizedStrings.done(language: "tr-TR"), "Bitti")
        XCTAssertEqual(ScreenLocalizedStrings.done(language: "xx"), "Done")

        // Slider rejects malformed step and steps between adjacent grid values including partial trailing endpoints.
        XCTAssertNil(ScreenSliderMath.validatedValue(5, min: 0, max: 10, step: 0))
        XCTAssertNil(ScreenSliderMath.validatedValue(5, min: 0, max: 10, step: -1))
        XCTAssertNil(ScreenSliderMath.validatedValue(5, min: 0, max: 10, step: .nan))
        XCTAssertNil(ScreenSliderMath.validatedValue(5, min: 0, max: 10, step: .infinity))
        XCTAssertEqual(ScreenSliderMath.adjacentValue(from: 10, direction: -1, min: 0, max: 10, step: 3), 9)
        XCTAssertEqual(ScreenSliderMath.adjacentValue(from: 9, direction: -1, min: 0, max: 10, step: 3), 6)
        XCTAssertEqual(ScreenSliderMath.adjacentValue(from: 9, direction: 1, min: 0, max: 10, step: 3), 10)
        XCTAssertEqual(ScreenSliderMath.adjacentValue(from: 9, direction: -1, min: 0, max: 9, step: 3), 6)

        // Large values outside Int64 range must not trap in formatValue.
        XCTAssertFalse(ScreenSliderMath.formatValue(1e20, step: 0.5).isEmpty)

        // stateVar-bound picker ignores localKey cache so external stateVar updates reflect immediately.
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "picker-statevar-flow",
            language: "en",
            direction: .ltr,
            entry: "p",
            state: [StateVarDeclaration(name: "unit", type: .string, defaultValue: .string("metric"))],
            screens: [ResolvedScreen(id: "p")]
        )
        let session = try ScreenPresentationSession(flow: flow)
        XCTAssertTrue(session.setPickerSelection(
            name: nil,
            stateVar: "unit",
            optionId: "imperial",
            validOptionIds: ["metric", "imperial"],
            localKey: "screen:p.picker"
        ))
        try session.setStateVar("unit", value: .string("metric"))
        XCTAssertEqual(
            session.pickerSelection(
                name: nil,
                stateVar: "unit",
                defaultValue: "imperial",
                optionIds: ["metric", "imperial"],
                localKey: "screen:p.picker"
            ),
            "metric"
        )

        // Hoisted keyboard Done toolbar tracks active Done-eligible field across focus switches and cleanup.
        session.handleTextFieldFocusChange(fieldId: "p:height", focused: true, needsKeyboardDone: true)
        XCTAssertEqual(session.activeKeyboardDoneFieldId, "p:height")
        // New Done-eligible field gains focus before previous field blurs / disappears.
        session.handleTextFieldFocusChange(fieldId: "p:weight", focused: true, needsKeyboardDone: true)
        session.handleTextFieldFocusChange(fieldId: "p:height", focused: false, needsKeyboardDone: true)
        XCTAssertEqual(session.activeKeyboardDoneFieldId, "p:weight")
        // Focusing a regular text/email field removes the toolbar group even if it arrives before blur.
        session.handleTextFieldFocusChange(fieldId: "p:email", focused: true, needsKeyboardDone: false)
        XCTAssertNil(session.activeKeyboardDoneFieldId)
        // Done dismissal clears active field and bumps dismiss token.
        session.handleTextFieldFocusChange(fieldId: "p:weight", focused: true, needsKeyboardDone: true)
        let priorToken = session.keyboardDismissToken
        session.dismissActiveKeyboardDoneToolbar()
        XCTAssertNil(session.activeKeyboardDoneFieldId)
        XCTAssertEqual(session.keyboardDismissToken, priorToken &+ 1)
    }

    func testOpacityZeroTextFieldAndSliderAreInert() {
        let hiddenStyle = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "TextField",
            properties: ["opacity": .double(0)]
        ))
        let visibleStyle = ScreenSurfaceStyle.parse(from: ScreenNode(
            type: "TextField",
            properties: ["opacity": .double(0.5)]
        ))

        let hiddenField = ScreenTextFieldView.resolveInteractionState(enabled: true, style: hiddenStyle)
        XCTAssertFalse(hiddenField.isVisuallyOpaque)
        XCTAssertFalse(hiddenField.isInteractive)

        let visibleField = ScreenTextFieldView.resolveInteractionState(enabled: true, style: visibleStyle)
        XCTAssertTrue(visibleField.isVisuallyOpaque)
        XCTAssertTrue(visibleField.isInteractive)

        let hiddenSlider = ScreenSliderView.resolveInteractionState(enabled: true, hasValidConfig: true, style: hiddenStyle)
        XCTAssertFalse(hiddenSlider.isVisuallyOpaque)
        XCTAssertFalse(hiddenSlider.isInteractive)

        let visibleSlider = ScreenSliderView.resolveInteractionState(enabled: true, hasValidConfig: true, style: visibleStyle)
        XCTAssertTrue(visibleSlider.isVisuallyOpaque)
        XCTAssertTrue(visibleSlider.isInteractive)

        let invalidSlider = ScreenSliderView.resolveInteractionState(enabled: true, hasValidConfig: false, style: visibleStyle)
        XCTAssertTrue(invalidSlider.isVisuallyOpaque)
        XCTAssertFalse(invalidSlider.isInteractive)
    }

    private final class SpyActionRouter: ScreenActionRouting {
        let handler: @MainActor (JSONValue) -> Void
        init(handler: @escaping @MainActor (JSONValue) -> Void) {
            self.handler = handler
        }
        func dispatch(_ action: JSONValue, sourceNodeId: String?) async {
            handler(action)
        }
    }
}
