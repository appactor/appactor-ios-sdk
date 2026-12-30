import Foundation
@_spi(AppActorScreens) import AppActorScreens
#if os(iOS)
import UIKit
#endif

extension ScreenPresentationSession {
    // MARK: - Selection, Inputs & Gate Validation (Device-Local Only)

    /// Resolves the active selection list for a `ChoiceGroup`, honoring `choices[name] > valid state[stateVar] > default`.
    func choiceSelection(
        for groupName: String,
        options: [String],
        defaults: [String] = [],
        maxSelected: Int? = nil,
        stateVar: String? = nil
    ) -> [String] {
        let effectiveStateVar = resolvedChoiceStateVar(for: groupName, explicit: stateVar, maxSelected: maxSelected)
        let stateVal = effectiveStateVar.flatMap { stateStore.get($0)?.stringValue }
        return ScreenGateValidator.resolvedChoiceValues(
            stored: stateStore.choiceAnswer(for: groupName),
            options: options,
            defaults: defaults,
            maxSelected: maxSelected,
            stateVarValue: stateVal
        )
    }

    /// Writes a `ChoiceGroup` answer into device-local `FlowStateStore`, syncs `stateVar` for single-select groups,
    /// and clears validation errors once satisfied.
    func setChoiceSelection(_ groupName: String, values: [String], stateVar: String? = nil) {
        guard !groupName.isEmpty else { return }
        stateStore.setChoice(groupName, values: values)
        if values.count == 1,
           let sv = resolvedChoiceStateVar(for: groupName, explicit: stateVar, maxSelected: 1) {
            try? stateStore.set(sv, value: .string(values[0]))
        }
        if validationErrors[groupName] != nil {
            if let screen = activeScreen {
                let result = ScreenGateValidator.evaluate(
                    screen: screen,
                    stateStore: stateStore,
                    conditionContext: conditionContext(),
                    language: flow.language
                )
                if let remaining = result.errorMessagesByName[groupName] {
                    validationErrors[groupName] = remaining
                } else {
                    validationErrors.removeValue(forKey: groupName)
                }
            } else if !values.isEmpty {
                validationErrors.removeValue(forKey: groupName)
            }
        }
        notifyStateChanged()
    }

    /// Toggles or selects a `Choice` option while respecting single/multi mode, `stateVar`, and `maxSelected`.
    @discardableResult
    func toggleChoice(
        groupName: String,
        value: String,
        selectMode: String,
        options: [String],
        defaults: [String] = [],
        maxSelected: Int? = nil,
        stateVar: String? = nil
    ) -> Bool {
        guard !groupName.isEmpty, !value.isEmpty else { return false }
        let singleStateVar = selectMode == "many" ? nil : resolvedChoiceStateVar(for: groupName, explicit: stateVar, maxSelected: 1)
        let current = choiceSelection(
            for: groupName,
            options: options,
            defaults: defaults,
            maxSelected: selectMode == "many" ? maxSelected : 1,
            stateVar: singleStateVar
        )
        let next: [String]
        if selectMode == "many" {
            if let existingIndex = current.firstIndex(of: value) {
                var copy = current
                copy.remove(at: existingIndex)
                next = copy
            } else {
                if let maxSelected, current.count >= maxSelected {
                    return false
                }
                next = current + [value]
            }
        } else {
            next = [value]
        }
        guard next != current else { return false }
        setChoiceSelection(groupName, values: next, stateVar: singleStateVar)
        return true
    }

    /// Handles a `Choice` tap end-to-end: updates selection, syncs `stateVar`, and dispatches `advance` on every accepted single-choice tap.
    @discardableResult
    func tapChoice(
        groupName: String,
        value: String,
        selectMode: String,
        options: [String],
        defaults: [String] = [],
        maxSelected: Int? = nil,
        stateVar: String? = nil,
        enabled: Bool = true,
        advance: JSONValue? = nil,
        sourceNodeId: String? = nil,
        expectedGeneration: UInt64? = nil
    ) async -> Bool {
        guard enabled, !isDismissed, !groupName.isEmpty, !value.isEmpty else { return false }
        if let expectedGeneration, expectedGeneration != screenGeneration {
            suppressedStaleActionCount += 1
            return false
        }
        let singleStateVar = selectMode == "many" ? nil : resolvedChoiceStateVar(for: groupName, explicit: stateVar, maxSelected: 1)
        let changed = toggleChoice(
            groupName: groupName,
            value: value,
            selectMode: selectMode,
            options: options,
            defaults: defaults,
            maxSelected: maxSelected,
            stateVar: singleStateVar
        )
        let accepted = selectMode != "many" || changed
        guard accepted else { return false }
        if selectMode != "many", !changed {
            if stateStore.choiceAnswer(for: groupName) == nil {
                setChoiceSelection(groupName, values: [value], stateVar: singleStateVar)
            } else if let sv = singleStateVar, stateStore.get(sv)?.stringValue != value {
                try? stateStore.set(sv, value: .string(value))
                notifyStateChanged()
            }
        }
        if let advance, advance != .null {
            await dispatchAction(advance, sourceNodeId: sourceNodeId, expectedGeneration: expectedGeneration)
        }
        return true
    }

    private func resolvedChoiceStateVar(for groupName: String, explicit: String?, maxSelected: Int?) -> String? {
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        if let maxSelected, maxSelected != 1 {
            return nil
        }
        guard let meta = answerCatalog[groupName], meta.kind == .choice, meta.select == "one" else {
            return nil
        }
        return meta.stateVar
    }

    /// Reads the device-local string value for a `TextField` (never sent to telemetry).
    func textFieldValue(for name: String) -> String {
        guard !name.isEmpty else { return "" }
        return stateStore.textFieldValue(for: name) ?? ""
    }

    /// Updates a `TextField` strictly in memory, clears its validation error once valid, and notifies observers.
    func setTextFieldValue(
        _ name: String,
        value: String,
        checks: ScreenTextFieldChecks? = nil,
        label: String? = nil
    ) {
        guard !name.isEmpty else { return }
        stateStore.setTextField(name, value: value)
        if let checks {
            let problem = ScreenTextFieldValidator.problem(for: checks, value: value)
            if problem == nil {
                validationErrors.removeValue(forKey: name)
            } else if validationErrors[name] != nil, let problem {
                validationErrors[name] = ScreenTextFieldValidator.errorMessage(
                    for: checks,
                    problem: problem,
                    label: label,
                    language: flow.language
                )
            }
        } else if validationErrors[name] != nil {
            validationErrors.removeValue(forKey: name)
        }
        notifyStateChanged()
    }

    /// Resolves a `Switch` boolean value using answer > `stateVar` > local key > `defaultValue`.
    func switchValue(
        for name: String?,
        stateVar: String?,
        defaultValue: Bool,
        localKey: String? = nil
    ) -> Bool {
        if let name, !name.isEmpty, let answer = stateStore.switchValue(for: name) {
            return answer
        }
        if let stateVar, !stateVar.isEmpty, let stateVal = stateStore.get(stateVar)?.boolValue {
            return stateVal
        }
        if let localKey, !localKey.isEmpty, let local = stateStore.localSwitchValue(for: localKey) {
            return local
        }
        return defaultValue
    }

    /// Toggles/sets a `Switch` when `enabled` is true; disabled switches never mutate state.
    @discardableResult
    func setSwitchValue(
        name: String?,
        stateVar: String?,
        value: Bool,
        enabled: Bool = true,
        localKey: String? = nil
    ) -> Bool {
        guard enabled else { return false }
        if let name, !name.isEmpty {
            stateStore.setSwitch(name, value: value)
        } else if let localKey, !localKey.isEmpty {
            stateStore.setLocalSwitch(localKey, value: value)
        }
        if let stateVar, !stateVar.isEmpty {
            try? stateStore.set(stateVar, value: .bool(value))
        }
        notifyStateChanged()
        return true
    }

    /// Resolves and snaps a `Slider` numeric value using answer > `stateVar` > local key > `defaultValue`.
    func sliderValue(
        for name: String?,
        stateVar: String?,
        min: Double,
        max: Double,
        step: Double,
        defaultValue: Double,
        localKey: String? = nil
    ) -> Double {
        let raw: Double
        if let name, !name.isEmpty, let answer = stateStore.sliderValue(for: name), answer.isFinite {
            raw = answer
        } else if let stateVar, !stateVar.isEmpty, let stateVal = stateStore.get(stateVar)?.numberValue, stateVal.isFinite {
            raw = stateVal
        } else if let localKey, !localKey.isEmpty, let local = stateStore.localSliderValue(for: localKey), local.isFinite {
            raw = local
        } else {
            raw = defaultValue
        }
        return ScreenSliderMath.snap(raw, min: min, max: max, step: step)
    }

    /// Validates, clamps, and snaps a `Slider` candidate; rejects non-finite inputs or invalid bounds without mutating state.
    @discardableResult
    func setSliderValue(
        name: String?,
        stateVar: String?,
        rawValue: Double,
        min: Double,
        max: Double,
        step: Double,
        enabled: Bool = true,
        localKey: String? = nil
    ) -> Double? {
        guard enabled,
              let snapped = ScreenSliderMath.validatedValue(rawValue, min: min, max: max, step: step) else {
            return nil
        }
        if let name, !name.isEmpty {
            stateStore.setSlider(name, value: snapped)
        } else if let localKey, !localKey.isEmpty {
            stateStore.setLocalSlider(localKey, value: snapped)
        }
        if let stateVar, !stateVar.isEmpty {
            try? stateStore.set(stateVar, value: .number(snapped))
        }
        notifyStateChanged()
        return snapped
    }

    /// Resolves a `Picker` selection strictly by stable option ID (`value`), never label or index.
    func pickerSelection(
        name: String?,
        stateVar: String?,
        defaultValue: String?,
        optionIds: [String],
        localKey: String? = nil
    ) -> String? {
        let hasName = name?.isEmpty == false
        let hasStateVar = stateVar?.isEmpty == false
        let isUnbound = !hasName && !hasStateVar
        let answerVal: String?
        if hasName {
            answerVal = stateStore.pickerValue(for: name!)
        } else if isUnbound, let localKey, !localKey.isEmpty {
            answerVal = stateStore.localPickerValue(for: localKey)
        } else {
            answerVal = nil
        }
        let stateVal = hasStateVar ? stateStore.get(stateVar!)?.stringValue : nil
        return ScreenPickerResolver.resolveSelection(
            optionIds: optionIds,
            answerValue: answerVal,
            stateValue: stateVal,
            defaultValue: defaultValue
        )
    }

    /// Sets a `Picker` selection strictly when enabled and `optionId` belongs to `validOptionIds`.
    @discardableResult
    func setPickerSelection(
        name: String?,
        stateVar: String?,
        optionId: String,
        validOptionIds: [String],
        enabled: Bool = true,
        localKey: String? = nil
    ) -> Bool {
        guard enabled, validOptionIds.contains(optionId) else { return false }
        let hasName = name?.isEmpty == false
        let hasStateVar = stateVar?.isEmpty == false
        let isUnbound = !hasName && !hasStateVar
        if hasName {
            stateStore.setPicker(name!, value: optionId)
        } else if isUnbound, let localKey, !localKey.isEmpty {
            stateStore.setLocalPicker(localKey, value: optionId)
        }
        if hasStateVar {
            try? stateStore.set(stateVar!, value: .string(optionId))
        }
        notifyStateChanged()
        return true
    }

    func handleTextFieldFocusChange(fieldId: String, focused: Bool, needsKeyboardDone: Bool) {
        if focused {
            activeKeyboardDoneFieldId = needsKeyboardDone ? fieldId : nil
        } else if activeKeyboardDoneFieldId == fieldId {
            activeKeyboardDoneFieldId = nil
        }
    }

    func dismissActiveKeyboardDoneToolbar() {
        activeKeyboardDoneFieldId = nil
        keyboardDismissToken &+= 1
    }

    /// Evaluates active gates on `activeScreen` without side effects when `publishErrors` is false.
    @discardableResult
    func validateCurrentScreenGates(
        publishErrors: Bool = true,
        announceFailure: Bool = false
    ) -> ScreenGateValidationResult {
        guard let screen = activeScreen else {
            return .valid
        }
        let result = ScreenGateValidator.evaluate(
            screen: screen,
            stateStore: stateStore,
            conditionContext: conditionContext(),
            language: flow.language
        )
        if publishErrors {
            validationErrors = result.errorMessagesByName
            if let firstField = result.firstInvalidFieldName {
                focusRequestNonce &+= 1
                focusedFieldRequest = ScreenFieldFocusRequest(fieldName: firstField, nonce: focusRequestNonce)
            } else if result.isValid {
                focusedFieldRequest = nil
            }
        }
        if announceFailure, let message = result.firstFailure?.message {
            postAccessibilityAnnouncement(message)
        }
        return result
    }

    private func postAccessibilityAnnouncement(_ message: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: message)
        #else
        _ = message
        #endif
    }

    // MARK: - Default Route, Answer Formatting & Input Persistence

    /// Syncs active single-select `ChoiceGroup.stateVar` values into `stateStore` without bumping `stateRevision`.
    func syncActiveChoiceGroupStateVars(for screen: ResolvedScreen?) {
        guard let screen else { return }
        let context = conditionContext(for: screen, seedActiveControls: true)
        let controls = ScreenGateValidator.activeControls(in: screen, context: context)
        for (name, group) in controls.choices {
            let selectMode = group.string("select") ?? "one"
            guard selectMode == "one", let stateVar = group.string("stateVar"), !stateVar.isEmpty else {
                continue
            }
            let resolved = choiceSelection(
                for: name,
                options: ScreenChoiceGroupView.optionValues(from: group),
                defaults: ScreenChoiceGroupView.defaultValues(from: group),
                maxSelected: 1,
                stateVar: stateVar
            )
            if resolved.count == 1, stateStore.get(stateVar)?.stringValue != resolved[0] {
                try? stateStore.set(stateVar, value: .string(resolved[0]))
            }
        }
    }

    /// Resolves `{answer.<name>}` using drawn screen defaults and stored answers, formatted for the active screen locale.
    func formattedAnswerValue(for name: String) -> String? {
        guard !name.isEmpty else { return nil }
        let raw = rawAnswerValue(for: name)
        return ScreenAnswerFormatter.format(
            raw: raw,
            meta: answerCatalog[name],
            language: flow.language
        )
    }

    /// Returns the raw in-memory `JSONValue` for `answer.<name>`, including seeded drawn defaults on `activeScreen`.
    func rawAnswerValue(for name: String) -> JSONValue? {
        let context = conditionContext(for: activeScreen, seedActiveControls: true)
        return context.answer?[name]
    }

    func displayedDefaultRouteAnswers(for screen: ResolvedScreen) -> [String: RouteAnswer] {
        let controls = ScreenGateValidator.activeControls(in: screen, context: conditionContext(for: screen))
        var answers: [String: RouteAnswer] = [:]

        for (name, group) in controls.choices where stateStore.choiceAnswer(for: name) == nil {
            let selectMode = group.string("select") ?? "one"
            let maxSelected = selectMode == "many" ? group.int("maxSelected") : 1
            let stateVar = selectMode == "one" ? group.string("stateVar") : nil
            let resolved = choiceSelection(
                for: name,
                options: ScreenChoiceGroupView.optionValues(from: group),
                defaults: ScreenChoiceGroupView.defaultValues(from: group),
                maxSelected: maxSelected,
                stateVar: stateVar
            )
            if !resolved.isEmpty {
                answers[name] = .choice(resolved)
            }
        }

        for (name, picker) in controls.pickers where stateStore.pickerValue(for: name) == nil {
            let optionIds = ScreenPickerOption.parse(from: picker).map(\.value)
            if let selected = pickerSelection(
                name: name,
                stateVar: picker.string("stateVar"),
                defaultValue: picker.string("defaultValue"),
                optionIds: optionIds
            ) {
                answers[name] = .choice([selected])
            }
        }

        for (name, sw) in controls.switches where stateStore.switchValue(for: name) == nil {
            let val = switchValue(
                for: name,
                stateVar: sw.string("stateVar"),
                defaultValue: sw.bool("defaultValue") ?? false
            )
            answers[name] = .boolean(val)
        }

        for (name, slider) in controls.sliders where stateStore.sliderValue(for: name) == nil {
            let minVal = slider.double("min") ?? 0
            let maxVal = slider.double("max") ?? 100
            let step = slider.double("step") ?? 1
            let defaultVal = slider.double("defaultValue") ?? minVal
            let val = sliderValue(
                for: name,
                stateVar: slider.string("stateVar"),
                min: minVal,
                max: maxVal,
                step: step,
                defaultValue: defaultVal
            )
            answers[name] = .number(val)
        }

        return answers
    }

    func persistActiveScreenDefaults(for screen: ResolvedScreen) {
        let controls = ScreenGateValidator.activeControls(in: screen, context: conditionContext(for: screen))

        for (name, group) in controls.choices {
            let selectMode = group.string("select") ?? "one"
            let maxSelected = selectMode == "many" ? group.int("maxSelected") : 1
            let stateVar = selectMode == "one" ? group.string("stateVar") : nil
            let resolved = choiceSelection(
                for: name,
                options: ScreenChoiceGroupView.optionValues(from: group),
                defaults: ScreenChoiceGroupView.defaultValues(from: group),
                maxSelected: maxSelected,
                stateVar: stateVar
            )
            if stateStore.choiceAnswer(for: name) == nil, !resolved.isEmpty {
                stateStore.setChoice(name, values: resolved)
            }
            if selectMode == "one", let stateVar, !stateVar.isEmpty, resolved.count == 1 {
                try? stateStore.set(stateVar, value: .string(resolved[0]))
            }
        }

        for (name, picker) in controls.pickers where stateStore.pickerValue(for: name) == nil {
            if picker.bool("enabled") == false { continue }
            let stateVar = picker.string("stateVar")
            let optionIds = ScreenPickerOption.parse(from: picker).map(\.value)
            guard let selected = pickerSelection(
                name: name,
                stateVar: stateVar,
                defaultValue: picker.string("defaultValue"),
                optionIds: optionIds
            ) else {
                continue
            }
            if let stateVar, !stateVar.isEmpty {
                // Keep `stringControls[name]` clear so `stateVar` remains reactive if the user navigates back.
                stateStore.setChoice(name, values: [selected])
            } else {
                stateStore.setPicker(name, value: selected)
            }
        }

        for (name, sw) in controls.switches where stateStore.switchValue(for: name) == nil {
            if sw.bool("enabled") == false { continue }
            let val = switchValue(
                for: name,
                stateVar: sw.string("stateVar"),
                defaultValue: sw.bool("defaultValue") ?? false
            )
            stateStore.setSwitch(name, value: val)
        }

        for (name, slider) in controls.sliders where stateStore.sliderValue(for: name) == nil {
            if slider.bool("enabled") == false { continue }
            let minVal = slider.double("min") ?? 0
            let maxVal = slider.double("max") ?? 100
            let step = slider.double("step") ?? 1
            let defaultVal = slider.double("defaultValue") ?? minVal
            let val = sliderValue(
                for: name,
                stateVar: slider.string("stateVar"),
                min: minVal,
                max: maxVal,
                step: step,
                defaultValue: defaultVal
            )
            stateStore.setSlider(name, value: val)
        }
    }
}
