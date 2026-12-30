import Foundation
import AppActorScreens

// MARK: - Field Focus Request

struct ScreenFieldFocusRequest: Sendable, Equatable {
    let fieldName: String
    let nonce: UInt64

    init(fieldName: String, nonce: UInt64) {
        self.fieldName = fieldName
        self.nonce = nonce
    }
}

// MARK: - TextField Validation Engine

enum ScreenTextFieldProblem: String, Sendable, Equatable {
    case empty
    case invalid
}

struct ScreenTextFieldChecks: Sendable, Equatable {
    let inputType: String
    let required: Bool
    let minLength: Int?
    let maxLength: Int?
    let min: Double?
    let max: Double?

    init(
        inputType: String = "text",
        required: Bool = false,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        min: Double? = nil,
        max: Double? = nil
    ) {
        self.inputType = inputType
        self.required = required
        self.minLength = minLength
        self.maxLength = maxLength
        self.min = min
        self.max = max
    }

    init(node: ScreenNode) {
        self.init(
            inputType: node.string("inputType") ?? node.string("type") ?? "text",
            required: node.bool("required") ?? false,
            minLength: node.int("minLength"),
            maxLength: node.int("maxLength"),
            min: node.double("min"),
            max: node.double("max")
        )
    }

    init(gate: [String: JSONValue]) {
        self.init(
            inputType: gate["inputType"]?.stringValue ?? "text",
            required: gate["required"]?.boolValue ?? false,
            minLength: gate["minLength"]?.intValue,
            maxLength: gate["maxLength"]?.intValue,
            min: gate["min"]?.doubleValue,
            max: gate["max"]?.doubleValue
        )
    }

    var canBeInvalid: Bool {
        inputType == "email" || inputType == "number" || minLength != nil || maxLength != nil
    }
}

enum ScreenTextFieldValidator {
    /// Returns `.empty`, `.invalid`, or `nil` for the given text field checks and input value.
    static func problem(for checks: ScreenTextFieldChecks, value: String) -> ScreenTextFieldProblem? {
        let typed = RouteEvaluator.trimSpaces(value)
        if typed.isEmpty {
            return checks.required ? .empty : nil
        }

        if checks.inputType == "number" {
            guard let number = parseDecimalNumber(typed) else { return .invalid }
            if let min = checks.min, number < min { return .invalid }
            if let max = checks.max, number > max { return .invalid }
            return nil
        }

        if checks.inputType == "email", !isValidEmail(typed) {
            return .invalid
        }

        let count = typed.count // Swift Character count = grapheme clusters
        if let minLength = checks.minLength, count < minLength { return .invalid }
        if let maxLength = checks.maxLength, count > maxLength { return .invalid }
        return nil
    }

    /// Limits input text using grapheme count after trimming Unicode whitespace.
    /// Permits shrinking already-over-limit text (backspace), preserves text on pure insertion into a full field,
    /// and truncates replacement pastes safely by `Character` (grapheme cluster).
    static func enforceMaxLength(
        previous: String,
        candidate: String,
        maxLength: Int?
    ) -> String {
        guard let maxLength, maxLength >= 0 else { return candidate }
        let trimmed = RouteEvaluator.trimSpaces(candidate)
        if trimmed.count <= maxLength {
            return candidate
        }
        let previousTrimmed = RouteEvaluator.trimSpaces(previous)
        if trimmed.count < previousTrimmed.count
            || (trimmed.count == previousTrimmed.count && candidate.count < previous.count) {
            return candidate
        }
        if previousTrimmed.count >= maxLength, isPureInsertion(of: previousTrimmed, into: trimmed) {
            return previous
        }
        return String(trimmed.prefix(maxLength))
    }

    static func needsKeyboardDoneToolbar(inputType: String, multiline: Bool) -> Bool {
        multiline || inputType == "number" || inputType == "phone"
    }

    private static func isPureInsertion(of previous: String, into candidate: String) -> Bool {
        let prevChars = Array(previous)
        let candChars = Array(candidate)
        guard candChars.count > prevChars.count else { return true }
        var prefixCount = 0
        while prefixCount < prevChars.count && prevChars[prefixCount] == candChars[prefixCount] {
            prefixCount += 1
        }
        var suffixCount = 0
        let maxSuffix = prevChars.count - prefixCount
        while suffixCount < maxSuffix
            && prevChars[prevChars.count - 1 - suffixCount] == candChars[candChars.count - 1 - suffixCount] {
            suffixCount += 1
        }
        return prefixCount + suffixCount == prevChars.count
    }

    /// Parses decimal digits in any Unicode script (`Nd`) with `.`, `,`, or Arabic decimal separator `٫`.
    /// Negative signs are rejected.
    static func parseDecimalNumber(_ typed: String) -> Double? {
        var ascii = String()
        ascii.reserveCapacity(typed.count)
        var sawSeparator = false
        var digitsBefore = 0
        var digitsAfter = 0

        for character in typed {
            if character.unicodeScalars.count == 1,
               let scalar = character.unicodeScalars.first,
               scalar.properties.numericType == .decimal,
               let digit = character.wholeNumberValue {
                ascii.append(String(digit))
                if sawSeparator {
                    digitsAfter += 1
                } else {
                    digitsBefore += 1
                }
            } else if character == "." || character == "," || character == "\u{066B}" {
                if sawSeparator || digitsBefore == 0 {
                    return nil
                }
                sawSeparator = true
                ascii.append(".")
            } else {
                return nil
            }
        }

        if digitsBefore == 0 { return nil }
        if sawSeparator && digitsAfter == 0 { return nil }
        guard let number = Double(ascii), number.isFinite else { return nil }
        return number == 0 ? 0 : number
    }

    /// Loose email validation matching `^[^\p{White_Space}@]+@[^\p{White_Space}@.]+(?:\.[^\p{White_Space}@.]+)+$`.
    static func isValidEmail(_ typed: String) -> Bool {
        if typed.unicodeScalars.contains(where: { $0.properties.isWhitespace }) {
            return false
        }
        let parts = typed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty, !domain.isEmpty else { return false }
        let domainLabels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return domainLabels.count >= 2 && domainLabels.allSatisfy { !$0.isEmpty }
    }

    static func errorMessage(
        for checks: ScreenTextFieldChecks,
        problem: ScreenTextFieldProblem,
        label: String?,
        language: String = "en"
    ) -> String {
        switch problem {
        case .empty:
            return ScreenLocalizedStrings.requiredField(label: label, language: language)
        case .invalid:
            if checks.inputType == "email" {
                return ScreenLocalizedStrings.invalidEmail(language: language)
            }
            if checks.inputType == "number" {
                if let min = checks.min, let max = checks.max {
                    return ScreenLocalizedStrings.numberRange(
                        min: formatBound(min),
                        max: formatBound(max),
                        language: language
                    )
                }
                if let min = checks.min {
                    return ScreenLocalizedStrings.numberMin(min: formatBound(min), language: language)
                }
                if let max = checks.max {
                    return ScreenLocalizedStrings.numberMax(max: formatBound(max), language: language)
                }
                return ScreenLocalizedStrings.invalidNumber(language: language)
            }
            if let minLength = checks.minLength, let maxLength = checks.maxLength {
                return ScreenLocalizedStrings.lengthRange(min: minLength, max: maxLength, language: language)
            }
            if let minLength = checks.minLength {
                return ScreenLocalizedStrings.lengthMin(min: minLength, language: language)
            }
            if let maxLength = checks.maxLength {
                return ScreenLocalizedStrings.lengthMax(max: maxLength, language: language)
            }
            return ScreenLocalizedStrings.invalidValue(language: language)
        }
    }

    private static func formatBound(_ value: Double) -> String {
        if let exact = Int64(exactly: value) { return String(exact) }
        return String(value)
    }
}

// MARK: - Screen Gate Validation Engine

struct ScreenGateFailure: Sendable, Equatable {
    let name: String
    let kind: String
    let problem: String
    let label: String?
    let minAnswers: Int?
    let message: String

    init(
        name: String,
        kind: String,
        problem: String,
        label: String? = nil,
        minAnswers: Int? = nil,
        message: String
    ) {
        self.name = name
        self.kind = kind
        self.problem = problem
        self.label = label
        self.minAnswers = minAnswers
        self.message = message
    }
}

struct ScreenGateValidationResult: Sendable, Equatable {
    let failures: [ScreenGateFailure]

    static let valid = ScreenGateValidationResult(failures: [])

    init(failures: [ScreenGateFailure]) {
        self.failures = failures
    }

    var isValid: Bool { failures.isEmpty }
    var firstFailure: ScreenGateFailure? { failures.first }
    var firstInvalidFieldName: String? {
        failures.first(where: { $0.kind == "field" })?.name
    }

    var errorMessagesByName: [String: String] {
        var map: [String: String] = [:]
        for failure in failures where map[failure.name] == nil {
            map[failure.name] = failure.message
        }
        return map
    }

    var hintSummary: String? {
        guard let first = failures.first else { return nil }
        if failures.count == 1 {
            return first.message
        }
        return "\(first.message) (\(failures.count) items remaining)"
    }
}

enum ScreenGateValidator {
    struct ActiveControls {
        let choices: [String: ScreenNode]
        let fields: [String: ScreenNode]
        let pickers: [String: ScreenNode]
        let switches: [String: ScreenNode]
        let sliders: [String: ScreenNode]
    }

    static func activeControls(
        in screen: ResolvedScreen,
        context: ConditionContext
    ) -> ActiveControls {
        var choices: [String: ScreenNode] = [:]
        var fields: [String: ScreenNode] = [:]
        var pickers: [String: ScreenNode] = [:]
        var switches: [String: ScreenNode] = [:]
        var sliders: [String: ScreenNode] = [:]

        if let bodyChild = screen.body?.child {
            collectActiveControls(
                bodyChild,
                context: context,
                choices: &choices,
                fields: &fields,
                pickers: &pickers,
                switches: &switches,
                sliders: &sliders
            )
        }
        if let footerChild = screen.footer?.child {
            collectActiveControls(
                footerChild,
                context: context,
                choices: &choices,
                fields: &fields,
                pickers: &pickers,
                switches: &switches,
                sliders: &sliders
            )
        }
        return ActiveControls(choices: choices, fields: fields, pickers: pickers, switches: switches, sliders: sliders)
    }

    static func evaluate(
        screen: ResolvedScreen,
        stateStore: FlowStateStore,
        conditionContext: ConditionContext,
        language: String = "en"
    ) -> ScreenGateValidationResult {
        let active = activeControls(in: screen, context: conditionContext)
        let activeChoices = active.choices
        let activeFields = active.fields
        let hasRenderedContent = screen.body?.child != nil || screen.footer?.child != nil

        var failures: [ScreenGateFailure] = []

        if !screen.gates.isEmpty {
            for gateVal in screen.gates {
                guard let gate = gateVal.objectValue,
                      let kind = gate["kind"]?.stringValue,
                      let name = gate["name"]?.stringValue, !name.isEmpty else {
                    continue
                }
                let label = gate["label"]?.stringValue
                switch kind {
                case "choice":
                    if hasRenderedContent && activeChoices[name] == nil { continue }
                    let values = gate["values"]?.arrayValue?.compactMap(\.stringValue)
                        ?? activeChoices[name].map(ScreenChoiceGroupView.optionValues(from:))
                        ?? []
                    let defaults = gate["default"]?.arrayValue?.compactMap(\.stringValue)
                        ?? activeChoices[name].map(ScreenChoiceGroupView.defaultValues(from:))
                        ?? []
                    let minAnswers = max(1, gate["minAnswers"]?.intValue ?? 1)
                    let stateVarValue: String? = {
                        guard let group = activeChoices[name],
                              (group.string("select") ?? "one") == "one",
                              let sv = group.string("stateVar"), !sv.isEmpty else {
                            return nil
                        }
                        return stateStore.get(sv)?.stringValue
                    }()
                    let selected = resolvedChoiceValues(
                        stored: stateStore.choiceAnswer(for: name),
                        options: values,
                        defaults: defaults,
                        maxSelected: nil,
                        stateVarValue: stateVarValue
                    )
                    if selected.count < minAnswers {
                        let problem = minAnswers > 1 ? "tooFew" : "unanswered"
                        let msg = minAnswers > 1
                            ? ScreenLocalizedStrings.choiceMinCount(count: minAnswers, label: label, language: language)
                            : ScreenLocalizedStrings.choiceMinOne(label: label, language: language)
                        failures.append(ScreenGateFailure(
                            name: name,
                            kind: "choice",
                            problem: problem,
                            label: label,
                            minAnswers: minAnswers,
                            message: msg
                        ))
                    }
                case "field":
                    if hasRenderedContent && activeFields[name] == nil { continue }
                    if let fieldNode = activeFields[name], fieldNode.bool("enabled") == false { continue }
                    let checks = ScreenTextFieldChecks(gate: gate)
                    let current = stateStore.textFieldValue(for: name) ?? ""
                    if let problem = ScreenTextFieldValidator.problem(for: checks, value: current) {
                        let msg = ScreenTextFieldValidator.errorMessage(
                            for: checks,
                            problem: problem,
                            label: label,
                            language: language
                        )
                        failures.append(ScreenGateFailure(
                            name: name,
                            kind: "field",
                            problem: problem.rawValue,
                            label: label,
                            minAnswers: nil,
                            message: msg
                        ))
                    }
                default:
                    continue
                }
            }
            return ScreenGateValidationResult(failures: failures)
        }

        // Fallback for hand-built screens without precompiled `gates`: inspect active nodes in body/footer.
        var orderedChoices: [ScreenNode] = []
        var orderedFields: [ScreenNode] = []
        if let bodyChild = screen.body?.child {
            collectOrderedActiveControls(bodyChild, context: conditionContext, choices: &orderedChoices, fields: &orderedFields)
        }
        if let footerChild = screen.footer?.child {
            collectOrderedActiveControls(footerChild, context: conditionContext, choices: &orderedChoices, fields: &orderedFields)
        }

        var seenChoices = Set<String>()
        for group in orderedChoices {
            guard let name = group.string("name"), !name.isEmpty, seenChoices.insert(name).inserted else { continue }
            let selectMode = group.string("select") ?? "one"
            let required = group.bool("required") ?? false
            let minSelected = (selectMode == "many" ? group.int("minSelected") : nil).flatMap { $0 >= 2 ? $0 : nil }
            guard required || minSelected != nil else { continue }
            let minAnswers = minSelected ?? 1
            let stateVarValue: String? = {
                guard selectMode == "one",
                      let sv = group.string("stateVar"), !sv.isEmpty else {
                    return nil
                }
                return stateStore.get(sv)?.stringValue
            }()
            let selected = resolvedChoiceValues(
                stored: stateStore.choiceAnswer(for: name),
                options: ScreenChoiceGroupView.optionValues(from: group),
                defaults: ScreenChoiceGroupView.defaultValues(from: group),
                maxSelected: nil,
                stateVarValue: stateVarValue
            )
            if selected.count < minAnswers {
                let label = group.string("accessibilityLabel")
                failures.append(ScreenGateFailure(
                    name: name,
                    kind: "choice",
                    problem: minAnswers > 1 ? "tooFew" : "unanswered",
                    label: label,
                    minAnswers: minAnswers,
                    message: minAnswers > 1
                        ? ScreenLocalizedStrings.choiceMinCount(count: minAnswers, label: label, language: language)
                        : ScreenLocalizedStrings.choiceMinOne(label: label, language: language)
                ))
            }
        }

        var seenFields = Set<String>()
        for field in orderedFields {
            guard let name = field.string("name"), !name.isEmpty, seenFields.insert(name).inserted else { continue }
            if field.bool("enabled") == false { continue }
            let checks = ScreenTextFieldChecks(node: field)
            guard checks.required || checks.canBeInvalid else { continue }
            let current = stateStore.textFieldValue(for: name) ?? ""
            if let problem = ScreenTextFieldValidator.problem(for: checks, value: current) {
                let label = field.string("accessibilityLabel") ?? field.string("placeholder")
                failures.append(ScreenGateFailure(
                    name: name,
                    kind: "field",
                    problem: problem.rawValue,
                    label: label,
                    minAnswers: nil,
                    message: ScreenTextFieldValidator.errorMessage(
                        for: checks,
                        problem: problem,
                        label: label,
                        language: language
                    )
                ))
            }
        }

        return ScreenGateValidationResult(failures: failures)
    }

    static func resolvedChoiceValues(
        stored: [String]?,
        options: [String],
        defaults: [String],
        maxSelected: Int?,
        stateVarValue: String? = nil
    ) -> [String] {
        let validSet = Set(options)
        let source: [String]
        if let stored {
            source = stored
        } else if let stateVarValue, !stateVarValue.isEmpty, (validSet.isEmpty || validSet.contains(stateVarValue)) {
            source = [stateVarValue]
        } else {
            source = defaults
        }
        var seen = Set<String>()
        var result: [String] = []
        for value in source {
            if !validSet.isEmpty && !validSet.contains(value) { continue }
            if seen.insert(value).inserted {
                result.append(value)
            }
        }
        if let maxSelected, maxSelected >= 0, result.count > maxSelected {
            return Array(result.prefix(maxSelected))
        }
        return result
    }

    private static func collectActiveControls(
        _ node: ScreenNode,
        context: ConditionContext,
        choices: inout [String: ScreenNode],
        fields: inout [String: ScreenNode],
        pickers: inout [String: ScreenNode],
        switches: inout [String: ScreenNode],
        sliders: inout [String: ScreenNode]
    ) {
        if node.type == "Match" {
            switch MatchBranchSelector.select(matchNode: node, context: context) {
            case .case(_, _, let childVal), .default(let childVal):
                if let branch = childVal?.decodeScreenNode() {
                    collectActiveControls(
                        branch,
                        context: context,
                        choices: &choices,
                        fields: &fields,
                        pickers: &pickers,
                        switches: &switches,
                        sliders: &sliders
                    )
                }
            case .none:
                break
            }
            return
        }
        if node.type == "ChoiceGroup", let name = node.string("name"), !name.isEmpty, choices[name] == nil {
            choices[name] = node
        } else if node.type == "TextField", let name = node.string("name"), !name.isEmpty, fields[name] == nil {
            fields[name] = node
        } else if node.type == "Picker", let name = node.string("name"), !name.isEmpty, pickers[name] == nil {
            pickers[name] = node
        } else if node.type == "Switch", let name = node.string("name"), !name.isEmpty, switches[name] == nil {
            switches[name] = node
        } else if node.type == "Slider", let name = node.string("name"), !name.isEmpty, sliders[name] == nil {
            sliders[name] = node
        }
        if let child = node.childNode {
            collectActiveControls(
                child,
                context: context,
                choices: &choices,
                fields: &fields,
                pickers: &pickers,
                switches: &switches,
                sliders: &sliders
            )
        }
        if let children = node.children {
            for child in children {
                collectActiveControls(
                    child,
                    context: context,
                    choices: &choices,
                    fields: &fields,
                    pickers: &pickers,
                    switches: &switches,
                    sliders: &sliders
                )
            }
        }
    }

    private static func collectOrderedActiveControls(
        _ node: ScreenNode,
        context: ConditionContext,
        choices: inout [ScreenNode],
        fields: inout [ScreenNode]
    ) {
        if node.type == "Match" {
            switch MatchBranchSelector.select(matchNode: node, context: context) {
            case .case(_, _, let childVal), .default(let childVal):
                if let branch = childVal?.decodeScreenNode() {
                    collectOrderedActiveControls(branch, context: context, choices: &choices, fields: &fields)
                }
            case .none:
                break
            }
            return
        }
        if node.type == "ChoiceGroup" {
            choices.append(node)
        } else if node.type == "TextField" {
            fields.append(node)
        }
        if let child = node.childNode {
            collectOrderedActiveControls(child, context: context, choices: &choices, fields: &fields)
        }
        if let children = node.children {
            for child in children {
                collectOrderedActiveControls(child, context: context, choices: &choices, fields: &fields)
            }
        }
    }
}

// MARK: - Slider Math Engine

enum ScreenSliderMath {
    /// Rejects non-finite inputs, non-positive/non-finite `step`, or invalid bounds by returning `nil` (never corrupts state).
    /// Clamps finite out-of-range inputs to `[min, max]` and snaps onto `step`, keeping both endpoints reachable.
    static func validatedValue(_ raw: Double, min: Double, max: Double, step: Double) -> Double? {
        guard min.isFinite, max.isFinite, max > min, step.isFinite, step > 0, raw.isFinite else {
            return nil
        }
        return snap(raw, min: min, max: max, step: step)
    }

    /// Moves to the adjacent valid grid value (`min + k * step` or `max`), keeping partial trailing endpoints reachable
    /// (e.g. `min=0, max=10, step=3`: `0 <-> 3 <-> 6 <-> 9 <-> 10`).
    static func adjacentValue(
        from current: Double,
        direction: Int,
        min: Double,
        max: Double,
        step: Double
    ) -> Double? {
        guard let snapped = validatedValue(current, min: min, max: max, step: step) else {
            return nil
        }
        let places = Swift.max(decimalPlaces(min), Swift.max(decimalPlaces(max), decimalPlaces(step)))
        let span = max - min
        guard span.isFinite else { return nil }

        if direction > 0 {
            if snapped >= max { return normalizeZero(max) }
            if step >= span { return normalizeZero(max) }
            let next = roundPrecision(snapped + step, places: places)
            return next >= max ? normalizeZero(max) : next
        } else if direction < 0 {
            if snapped <= min { return normalizeZero(min) }
            if step >= span { return normalizeZero(min) }
            if snapped == max {
                let ratio = span / step
                if ratio.isFinite {
                    let lastFullIndex = ratio.rounded(.down)
                    let candidate = roundPrecision(min + lastFullIndex * step, places: places)
                    if candidate.isFinite && candidate < max && candidate >= min {
                        return normalizeZero(candidate)
                    }
                    let prev = roundPrecision(min + (lastFullIndex - 1) * step, places: places)
                    return prev.isFinite && prev > min ? normalizeZero(prev) : normalizeZero(min)
                }
            }
            let prev = roundPrecision(snapped - step, places: places)
            return prev <= min ? normalizeZero(min) : prev
        }
        return snapped
    }

    static func snap(_ raw: Double, min: Double, max: Double, step: Double) -> Double {
        guard min.isFinite, max.isFinite, max > min else {
            return min.isFinite ? normalizeZero(min) : 0
        }
        guard raw.isFinite, raw > min else { return normalizeZero(min) }
        if raw >= max { return normalizeZero(max) }
        guard step.isFinite, step > 0 else { return normalizeZero(raw) }

        let places = Swift.max(decimalPlaces(min), Swift.max(decimalPlaces(max), decimalPlaces(step)))
        let span = max - min
        guard span.isFinite else { return normalizeZero(raw) }
        if step >= span {
            return normalizeZero(raw >= min + span / 2.0 ? max : min)
        }

        let index = ((raw - min) / step).rounded()
        let snapped = roundPrecision(min + index * step, places: places)
        if snapped <= min { return normalizeZero(min) }
        if snapped >= max { return normalizeZero(max) }

        if raw > snapped, roundPrecision(snapped + step, places: places) > max, raw >= (snapped + max) / 2.0 {
            return normalizeZero(max)
        }
        return snapped
    }

    static func progressFraction(_ value: Double, min: Double, max: Double) -> Double {
        guard min.isFinite, max.isFinite, max > min, value.isFinite else { return 0 }
        if value <= min { return 0 }
        if value >= max { return 1 }
        return normalizeZero((value - min) / (max - min))
    }

    static func valueFromVisualFraction(
        _ visualFraction: Double,
        min: Double,
        max: Double,
        step: Double,
        isRTL: Bool
    ) -> Double? {
        guard visualFraction.isFinite else { return nil }
        let clamped = Swift.min(1.0, Swift.max(0.0, visualFraction))
        let logical = isRTL ? (1.0 - clamped) : clamped
        if logical == 0 { return validatedValue(min, min: min, max: max, step: step) }
        if logical == 1 { return validatedValue(max, min: min, max: max, step: step) }
        return validatedValue(min + logical * (max - min), min: min, max: max, step: step)
    }

    static func formatValue(_ value: Double, step: Double) -> String {
        let places = decimalPlaces(step)
        let rounded = roundPrecision(value, places: places)
        if let exact = Int64(exactly: rounded) {
            return String(exact)
        }
        return String(format: "%.\(Swift.min(6, places))f", rounded)
    }

    private static func normalizeZero(_ value: Double) -> Double {
        value == 0 ? 0 : value
    }

    private static func decimalPlaces(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let text = String(value)
        if let expIdx = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            let mantissa = text[..<expIdx]
            let exp = Int(text[text.index(after: expIdx)...]) ?? 0
            let frac: Int
            if let dot = mantissa.firstIndex(of: ".") {
                let rawFrac = mantissa[mantissa.index(after: dot)...]
                let trimmed = rawFrac.reversed().drop(while: { $0 == "0" }).count
                frac = trimmed
            } else {
                frac = 0
            }
            return Swift.max(0, frac - exp)
        }
        guard let dot = text.firstIndex(of: ".") else { return 0 }
        let frac = text[text.index(after: dot)...]
        return frac.reversed().drop(while: { $0 == "0" }).count
    }

    private static func roundPrecision(_ value: Double, places: Int) -> Double {
        guard value.isFinite, places > 0, places <= 15 else { return normalizeZero(value) }
        let factor = pow(10.0, Double(places))
        guard factor.isFinite else { return normalizeZero(value) }
        return normalizeZero((value * factor).rounded() / factor)
    }
}

// MARK: - Picker Stable Option ID Resolver

struct ScreenPickerOption: Sendable, Equatable, Identifiable {
    let value: String
    let label: String
    var id: String { value }

    init(value: String, label: String) {
        self.value = value
        self.label = label
    }

    static func parse(from node: ScreenNode) -> [ScreenPickerOption] {
        if let rawOptions = node.array("options") {
            return rawOptions.compactMap { item in
                guard let obj = item.objectValue,
                      let value = obj["value"]?.stringValue, !value.isEmpty else {
                    return nil
                }
                return ScreenPickerOption(value: value, label: obj["label"]?.stringValue ?? value)
            }
        }
        return (node.children ?? []).compactMap { child in
            guard child.type == "PickerOption",
                  let value = child.string("value"), !value.isEmpty else {
                return nil
            }
            return ScreenPickerOption(value: value, label: child.string("label") ?? value)
        }
    }
}

enum ScreenPickerResolver {
    /// Resolves strictly by option ID (`value`), never by displayed label or array index.
    static func resolveSelection(
        optionIds: [String],
        answerValue: String?,
        stateValue: String?,
        defaultValue: String?
    ) -> String? {
        guard !optionIds.isEmpty else { return nil }
        let valid = Set(optionIds)
        if let answerValue, valid.contains(answerValue) { return answerValue }
        if let stateValue, valid.contains(stateValue) { return stateValue }
        if let defaultValue, valid.contains(defaultValue) { return defaultValue }
        return optionIds[0]
    }
}

// MARK: - Flow Answer Catalog & Locale-Aware `{answer.<name>}` Formatter

struct ScreenAnswerOptionLabel: Sendable, Equatable {
    let value: String
    let label: String
}

struct ScreenAnswerCatalogEntry: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case choice
        case picker
    }

    let kind: Kind
    let select: String // "one" | "many"
    let stateVar: String?
    let choices: [ScreenAnswerOptionLabel]
}

enum ScreenAnswerCatalog {
    /// Collects the first `ChoiceGroup` (declaration order with `label ?? value`) and first named `Picker` per answer name.
    static func build(from screens: [ResolvedScreen]) -> [String: ScreenAnswerCatalogEntry] {
        var catalog: [String: ScreenAnswerCatalogEntry] = [:]

        func visit(_ node: ScreenNode) {
            if node.type == "ChoiceGroup",
               let name = node.string("name"), !name.isEmpty,
               catalog[name] == nil {
                let select = node.string("select") == "many" ? "many" : "one"
                let stateVar: String? = {
                    guard select == "one", let raw = node.string("stateVar"), !raw.isEmpty else { return nil }
                    return raw
                }()
                let choices: [ScreenAnswerOptionLabel] = (node.children ?? []).compactMap { child in
                    guard child.type == "Choice", let value = child.string("value"), !value.isEmpty else {
                        return nil
                    }
                    let label = child.string("label").flatMap { $0.isEmpty ? nil : $0 } ?? value
                    return ScreenAnswerOptionLabel(value: value, label: label)
                }
                catalog[name] = ScreenAnswerCatalogEntry(
                    kind: .choice,
                    select: select,
                    stateVar: stateVar,
                    choices: choices
                )
            } else if node.type == "Picker",
                      let name = node.string("name"), !name.isEmpty,
                      catalog[name] == nil {
                let stateVar = node.string("stateVar").flatMap { $0.isEmpty ? nil : $0 }
                let choices = ScreenPickerOption.parse(from: node).map {
                    ScreenAnswerOptionLabel(value: $0.value, label: $0.label.isEmpty ? $0.value : $0.label)
                }
                catalog[name] = ScreenAnswerCatalogEntry(
                    kind: .picker,
                    select: "one",
                    stateVar: stateVar,
                    choices: choices
                )
            }

            if node.type == "Match" {
                if let cases = node.array("cases") {
                    for item in cases {
                        if let branch = item.objectValue?["child"]?.decodeScreenNode() {
                            visit(branch)
                        }
                    }
                }
                if let defaultBranch = node.properties["default"]?.decodeScreenNode() {
                    visit(defaultBranch)
                }
                return
            }

            if let child = node.childNode { visit(child) }
            if let children = node.children {
                for child in children { visit(child) }
            }
        }

        for screen in screens {
            if let body = screen.body?.child { visit(body) }
            if let footer = screen.footer?.child { visit(footer) }
        }
        return catalog
    }

    /// Collects every `answer.<name>` key used on the left-hand side of `includes` in `<Match>` / `<Route>`.
    static func includesAnswerKeys(in screen: ResolvedScreen) -> Set<String> {
        var keys = Set<String>()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        func walkAst(_ ast: ConditionAST) {
            switch ast {
            case .literal, .selector:
                break
            case .unaryNot(let operand):
                walkAst(operand)
            case .binary(let op, let left, let right):
                if op == .includes, case .selector(.answer, let key) = left {
                    keys.insert(key)
                } else {
                    walkAst(left)
                    walkAst(right)
                }
            }
        }

        func scanCondition(exprValue: JSONValue?, whenString: String?) {
            if let exprValue, exprValue != .null,
               let data = try? encoder.encode(exprValue),
               let ast = try? decoder.decode(ConditionAST.self, from: data) {
                walkAst(ast)
            } else if let whenString, !whenString.isEmpty,
                      case .ok(let ast, _, _, _) = ConditionEvaluator.parse(whenString) {
                walkAst(ast)
            }
        }

        func scanRoutes(_ action: JSONValue?) {
            guard let routes = action?.objectValue?["routes"]?.arrayValue else { return }
            for route in routes {
                guard let whenItems = route.objectValue?["when"]?.arrayValue else { continue }
                for cond in whenItems {
                    guard let obj = cond.objectValue else { continue }
                    scanCondition(exprValue: obj["expr"], whenString: obj["when"]?.stringValue)
                }
            }
        }

        func visit(_ node: ScreenNode) {
            if node.type == "Match" {
                if let cases = node.array("cases") {
                    for item in cases {
                        guard let obj = item.objectValue else { continue }
                        scanCondition(exprValue: obj["expr"], whenString: obj["when"]?.stringValue)
                        if let branch = obj["child"]?.decodeScreenNode() { visit(branch) }
                    }
                }
                if let defaultBranch = node.properties["default"]?.decodeScreenNode() {
                    visit(defaultBranch)
                }
                return
            }
            scanRoutes(node.properties["onTap"])
            scanRoutes(node.properties["advance"])
            if let child = node.childNode { visit(child) }
            if let children = node.children {
                for child in children { visit(child) }
            }
        }

        if let body = screen.body?.child { visit(body) }
        if let footer = screen.footer?.child { visit(footer) }
        if let autoAction = screen.autoNavigate?.action { scanRoutes(.object(autoAction)) }
        if let leading = screen.header?.leading { scanRoutes(leading.properties["onTap"]) }
        if let trailing = screen.header?.trailing { scanRoutes(trailing.properties["onTap"]) }
        return keys
    }
}

enum ScreenAnswerFormatter {
    static func format(
        raw: JSONValue?,
        meta: ScreenAnswerCatalogEntry?,
        language: String
    ) -> String? {
        guard let raw, raw != .null else { return nil }

        if let meta, meta.kind == .choice {
            let selected: [String]
            switch raw {
            case .array(let items):
                selected = items.compactMap { item in
                    guard let s = item.stringValue, !s.isEmpty else { return nil }
                    return s
                }
            case .string(let s) where !s.isEmpty:
                selected = [s]
            default:
                selected = []
            }
            guard !selected.isEmpty else { return nil }

            let chosen = Set(selected)
            var labels: [String] = []
            for option in meta.choices where chosen.contains(option.value) {
                labels.append(option.label.isEmpty ? option.value : option.label)
            }
            guard !labels.isEmpty else { return nil }
            return meta.select == "many" ? formatConjunctionList(labels, language: language) : labels[0]
        }

        if let meta, meta.kind == .picker {
            guard case .string(let rawString) = raw else { return nil }
            let trimmed = RouteEvaluator.trimSpaces(rawString)
            guard !trimmed.isEmpty else { return nil }
            if let found = meta.choices.first(where: { $0.value == rawString }) {
                return found.label.isEmpty ? found.value : found.label
            }
            return trimmed
        }

        switch raw {
        case .array(let items):
            var seen = Set<String>()
            var cleaned: [String] = []
            for item in items {
                guard let s = item.stringValue else { continue }
                let trimmed = RouteEvaluator.trimSpaces(s)
                if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                    cleaned.append(trimmed)
                }
            }
            return formatConjunctionList(cleaned, language: language)
        case .string(let s):
            let trimmed = RouteEvaluator.trimSpaces(s)
            return trimmed.isEmpty ? nil : trimmed
        case .int(let i):
            return String(i)
        case .double(let d):
            guard d.isFinite else { return nil }
            let normalized = d == 0 ? 0 : d
            if let exact = Int64(exactly: normalized) { return String(exact) }
            return String(normalized)
        case .bool(let b):
            return b ? "true" : "false"
        case .object, .null:
            return nil
        }
    }

    static func formatConjunctionList(_ items: [String], language: String) -> String? {
        guard !items.isEmpty else { return nil }
        if items.count == 1 { return items[0] }
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: language.isEmpty ? "en-US" : language)
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }
}
