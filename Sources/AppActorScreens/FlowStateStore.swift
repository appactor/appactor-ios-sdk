import Foundation

public enum FlowStateStoreError: Error, Sendable, Equatable {
    case invalidVariableName(String)
    case duplicateVariable(String)
    case unknownVariable(String)
    case typeMismatch(name: String, expected: StateVarType)
}

/// Strictly in-memory, device-local transient state container for a single Flow presentation.
///
/// SECURITY CONTRACT:
/// - Intentionally NOT `Codable` and exposes NO disk, logging, or telemetry serialization methods.
/// - `description` and `debugDescription` redact all held values so `TextField` strings and user
///   answers can never leak into logs, analytics, or crash breadcrumbs.
public final class FlowStateStore: CustomStringConvertible, CustomDebugStringConvertible {
    private static let varNameRegex = try! NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]*$"#)

    private let declarations: [String: StateVarDeclaration]
    private var stateValues: [String: StateVarValue]
    private var choiceAnswers: [String: [String]] = [:]
    private var textFieldValues: [String: String] = [:]
    private var booleanControls: [String: Bool] = [:]
    private var accordionExpanded: [String: Bool] = [:]
    private var numberControls: [String: Double] = [:]
    private var stringControls: [String: String] = [:]
    private var localBooleanControls: [String: Bool] = [:]
    private var localNumberControls: [String: Double] = [:]
    private var localStringControls: [String: String] = [:]

    public var description: String {
        "FlowStateStore(redacted: \(declarations.count) vars)"
    }

    public var debugDescription: String {
        description
    }

    public init(declarations: [StateVarDeclaration] = []) throws {
        var schema: [String: StateVarDeclaration] = [:]
        var initialValues: [String: StateVarValue] = [:]

        for decl in declarations {
            let range = NSRange(decl.name.startIndex..<decl.name.endIndex, in: decl.name)
            guard Self.varNameRegex.firstMatch(in: decl.name, range: range) != nil else {
                throw FlowStateStoreError.invalidVariableName(decl.name)
            }
            guard schema[decl.name] == nil else {
                throw FlowStateStoreError.duplicateVariable(decl.name)
            }
            let normalized = decl.defaultValue.normalized()
            guard normalized.matches(decl.type) else {
                throw FlowStateStoreError.typeMismatch(name: decl.name, expected: decl.type)
            }
            schema[decl.name] = StateVarDeclaration(name: decl.name, type: decl.type, defaultValue: normalized)
            initialValues[decl.name] = normalized
        }

        self.declarations = schema
        self.stateValues = initialValues
    }

    // MARK: - <State><Var> values

    public func get(_ name: String) -> StateVarValue? {
        stateValues[name]
    }

    public func set(_ name: String, value: StateVarValue) throws {
        guard let decl = declarations[name] else {
            throw FlowStateStoreError.unknownVariable(name)
        }
        let normalized = value.normalized()
        guard normalized.matches(decl.type) else {
            throw FlowStateStoreError.typeMismatch(name: name, expected: decl.type)
        }
        stateValues[name] = normalized
    }

    /// Returns a pure in-memory dictionary copy of declared `<Var>` values for local condition evaluation.
    public func stateSnapshot() -> [String: JSONValue] {
        var copy: [String: JSONValue] = [:]
        copy.reserveCapacity(stateValues.count)
        for (key, value) in stateValues {
            copy[key] = value.jsonValue
        }
        return copy
    }

    /// Build a `ConditionContext` combining external read-only scopes with this store's in-memory `state`.
    public func conditionContext(
        remoteConfig: [String: JSONValue]? = nil,
        entitlement: [String: JSONValue]? = nil,
        user: [String: JSONValue]? = nil,
        package: [String: JSONValue]? = nil,
        answer: [String: JSONValue]? = nil
    ) -> ConditionContext {
        ConditionContext(
            remoteConfig: remoteConfig,
            entitlement: entitlement,
            state: stateSnapshot(),
            user: user,
            package: package,
            answer: answer
        )
    }

    /// Returns pure in-memory copies of named interactive answers for local condition and text evaluation.
    public func answerSnapshots() -> (
        choices: [String: [String]],
        textFields: [String: String],
        switches: [String: Bool],
        sliders: [String: Double],
        pickers: [String: String]
    ) {
        (choiceAnswers, textFieldValues, booleanControls, numberControls, stringControls)
    }

    // MARK: - Local Interactive Controls (In-Memory Only)

    public func setChoice(_ question: String, values: [String]) {
        choiceAnswers[question] = values
    }

    public func choiceAnswer(for question: String) -> [String]? {
        choiceAnswers[question]
    }

    public func setTextField(_ name: String, value: String) {
        textFieldValues[name] = value
    }

    public func textFieldValue(for name: String) -> String? {
        textFieldValues[name]
    }

    public func setSwitch(_ name: String, value: Bool) {
        booleanControls[name] = value
    }

    public func switchValue(for name: String) -> Bool? {
        booleanControls[name]
    }

    public func setSlider(_ name: String, value: Double) {
        guard value.isFinite else { return }
        numberControls[name] = value == 0 ? 0 : value
    }

    public func sliderValue(for name: String) -> Double? {
        numberControls[name]
    }

    public func setPicker(_ name: String, value: String) {
        stringControls[name] = value
        choiceAnswers[name] = value.isEmpty ? [] : [value]
    }

    public func pickerValue(for name: String) -> String? {
        stringControls[name]
    }

    public func setLocalSwitch(_ key: String, value: Bool) {
        localBooleanControls[key] = value
    }

    public func localSwitchValue(for key: String) -> Bool? {
        localBooleanControls[key]
    }

    public func setLocalSlider(_ key: String, value: Double) {
        guard value.isFinite else { return }
        localNumberControls[key] = value == 0 ? 0 : value
    }

    public func localSliderValue(for key: String) -> Double? {
        localNumberControls[key]
    }

    public func setLocalPicker(_ key: String, value: String) {
        localStringControls[key] = value
    }

    public func localPickerValue(for key: String) -> String? {
        localStringControls[key]
    }

    public func setAccordionExpanded(_ name: String, expanded: Bool) {
        accordionExpanded[name] = expanded
    }

    public func isAccordionExpanded(_ name: String) -> Bool? {
        accordionExpanded[name]
    }

    /// Resolve a `RouteQuestionCondition` answer strictly from local in-memory state.
    public func routeAnswer(for condition: RouteQuestionCondition) -> RouteAnswer? {
        switch condition.kind {
        case .choice:
            return choiceAnswers[condition.question].map(RouteAnswer.choice)
        case .field:
            return textFieldValues[condition.question].map(RouteAnswer.field)
        case .boolean:
            return booleanControls[condition.question].map(RouteAnswer.boolean)
        case .number:
            return numberControls[condition.question].map(RouteAnswer.number)
        }
    }

    /// Clear all transient inputs and reset declared `<Var>` values back to their defaults.
    public func reset() {
        for (key, decl) in declarations {
            stateValues[key] = decl.defaultValue
        }
        choiceAnswers.removeAll()
        textFieldValues.removeAll()
        booleanControls.removeAll()
        accordionExpanded.removeAll()
        numberControls.removeAll()
        stringControls.removeAll()
        localBooleanControls.removeAll()
        localNumberControls.removeAll()
        localStringControls.removeAll()
    }
}

// MARK: - <Match> Branch Selector

public enum MatchBranchSelection: Sendable, Equatable {
    case `case`(index: Int, when: String, child: JSONValue?)
    case `default`(child: JSONValue?)
}

/// Pure top-to-bottom `<Match>` branch selector.
public enum MatchBranchSelector {
    public static func select(
        matchNode: ScreenNode,
        context: ConditionContext? = nil
    ) -> MatchBranchSelection? {
        guard let casesValue = matchNode.properties["cases"],
              case .array(let caseItems) = casesValue else {
            if let defaultVal = matchNode.properties["default"], defaultVal != .null {
                return .default(child: defaultVal)
            }
            return nil
        }

        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()

        for (index, item) in caseItems.enumerated() {
            guard case .object(let dict) = item else { continue }
            let whenText = dict["when"]?.stringValue ?? ""
            let matched: Bool
            if let exprVal = dict["expr"], exprVal != .null,
               let ast = try? jsonDecoder.decode(ConditionAST.self, from: jsonEncoder.encode(exprVal)) {
                matched = ConditionEvaluator.evaluate(ast: ast, context: context).matched
            } else if !whenText.isEmpty {
                matched = ConditionEvaluator.evaluate(whenText, context: context).matched
            } else {
                continue
            }

            if matched {
                return .case(index: index, when: whenText, child: dict["child"])
            }
        }

        if let defaultVal = matchNode.properties["default"], defaultVal != .null {
            return .default(child: defaultVal)
        }
        return nil
    }
}

// MARK: - <Route> Evaluator

public enum RouteQuestionKind: String, Codable, Sendable, Equatable {
    case choice
    case field
    case boolean
    case number
}

public enum RouteTest: String, Codable, Sendable, Equatable {
    case equals
    case notEquals
    case includes
    case answered
    case unanswered
}

public struct RouteQuestionCondition: Codable, Sendable, Equatable {
    public let question: String
    public let kind: RouteQuestionKind
    public let test: RouteTest
    public let value: String?

    public init(question: String, kind: RouteQuestionKind, test: RouteTest, value: String? = nil) {
        self.question = question
        self.kind = kind
        self.test = test
        self.value = value
    }
}

public enum RouteCondition: Sendable, Equatable {
    case question(RouteQuestionCondition)
    case expr(when: String, ast: ConditionAST)
}

public struct ResolvedRoute: Sendable, Equatable {
    public let when: [RouteCondition]
    public let screen: String?
    public let flow: String?

    public init(when: [RouteCondition], screen: String? = nil, flow: String? = nil) {
        self.when = when
        self.screen = screen
        self.flow = flow
    }
}

public enum RouteAnswer: Sendable, Equatable {
    case choice([String])
    case field(String)
    case boolean(Bool)
    case number(Double)
}

public enum RouteTarget: Sendable, Equatable {
    case screen(String)
    case flow(String)
}

/// Pure `<Route>` evaluator supporting multi-select `choice` `includes` matching and unanswered-question rules.
public enum RouteEvaluator {
    /// Trims leading and trailing Unicode `White_Space` characters.
    public static func trimSpaces(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && scalars[start].properties.isWhitespace {
            start += 1
        }
        while end > start && scalars[end - 1].properties.isWhitespace {
            end -= 1
        }
        return String(String.UnicodeScalarView(scalars[start..<end]))
    }

    public static func conditionHolds(
        _ condition: RouteCondition,
        answer: RouteAnswer? = nil,
        context: ConditionContext? = nil
    ) -> Bool {
        switch condition {
        case .expr(_, let ast):
            return ConditionEvaluator.evaluate(ast: ast, context: context).matched

        case .question(let q):
            let values: [String]
            if q.kind == .choice, case .choice(let chosen) = answer {
                values = chosen
            } else {
                values = []
            }

            let answered: Bool
            switch q.kind {
            case .field:
                if case .field(let text) = answer {
                    answered = !trimSpaces(text).isEmpty
                } else {
                    answered = false
                }
            case .boolean:
                if case .boolean = answer {
                    answered = true
                } else {
                    answered = false
                }
            case .number:
                if case .number(let num) = answer {
                    answered = num.isFinite
                } else {
                    answered = false
                }
            case .choice:
                answered = !values.isEmpty
            }

            switch q.test {
            case .answered:
                return answered
            case .unanswered:
                return !answered
            case .equals, .includes:
                guard let expected = q.value else { return false }
                return values.contains(expected)
            case .notEquals:
                guard let expected = q.value else { return false }
                return answered && !values.contains(expected)
            }
        }
    }

    public static func routeTarget(
        routes: [ResolvedRoute],
        fallbackScreen: String? = nil,
        fallbackFlow: String? = nil,
        answerOf: (RouteQuestionCondition) -> RouteAnswer?,
        context: ConditionContext? = nil
    ) -> RouteTarget? {
        for route in routes {
            let allHold = route.when.allSatisfy { condition in
                switch condition {
                case .expr(_, let ast):
                    return ConditionEvaluator.evaluate(ast: ast, context: context).matched
                case .question(let q):
                    return conditionHolds(condition, answer: answerOf(q), context: context)
                }
            }
            if allHold {
                if let screen = route.screen { return .screen(screen) }
                if let flow = route.flow { return .flow(flow) }
            }
        }
        if let fallbackScreen { return .screen(fallbackScreen) }
        if let fallbackFlow { return .flow(fallbackFlow) }
        return nil
    }
}

// MARK: - Basic `{placeholder}` Template Resolver

/// Lightweight `{placeholder}` template resolver using `StoreWords` and local caller-supplied values.
public enum TemplateResolver {
    private static let placeholderRegex = try! NSRegularExpression(pattern: #"\{([A-Za-z0-9_.-]+)\}"#)

    /// Replaces `{key}` tokens using `values`; unresolved placeholders remain intact.
    public static func resolve(_ template: String, values: [String: String]) -> String {
        let range = NSRange(template.startIndex..<template.endIndex, in: template)
        let matches = placeholderRegex.matches(in: template, range: range)
        guard !matches.isEmpty else { return template }

        var output = template
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range(at: 0), in: output),
                  let keyRange = Range(match.range(at: 1), in: output) else {
                continue
            }
            let key = String(output[keyRange])
            if let replacement = values[key] {
                output.replaceSubrange(fullRange, with: replacement)
            }
        }
        return output
    }

    /// Formats a `{price} / {period}` string using localized `StoreWords`.
    public static func formatPricePerPeriod(
        price: String,
        period: String,
        storeWords: StoreWords?
    ) -> String {
        let template = storeWords?.pricePerPeriod ?? "{price} / {period}"
        return resolve(template, values: ["price": price, "period": period])
    }

    /// Formats a localized percent string using `StoreWords.percent` and optional `StoreWords.digits`.
    public static func formatPercent(_ value: String, storeWords: StoreWords?) -> String {
        let template = storeWords?.percent ?? "{value}%"
        return resolve(template, values: ["value": localizeDigits(value, digits: storeWords?.digits)])
    }

    /// Computes the integer CLDR plural category across all 13 supported rules.
    public static func pluralCategory(rule: String?, count: Int) -> String {
        guard count >= 0, let rule else { return "other" }
        let mod10 = count % 10
        let mod100 = count % 100
        let slavicOne = mod10 == 1 && mod100 != 11
        let slavicFew = (2...4).contains(mod10) && !(12...14).contains(mod100)
        let isMillion = count != 0 && count % 1_000_000 == 0
        switch rule {
        case "other":
            return "other"
        case "one":
            return count == 1 ? "one" : "other"
        case "zeroOne":
            return count <= 1 ? "one" : "other"
        case "oneMany":
            return count == 1 ? "one" : (isMillion ? "many" : "other")
        case "zeroOneMany":
            return count <= 1 ? "one" : (isMillion ? "many" : "other")
        case "eastSlavic":
            return slavicOne ? "one" : (slavicFew ? "few" : "many")
        case "polish":
            return count == 1 ? "one" : (slavicFew ? "few" : "many")
        case "czech":
            return count == 1 ? "one" : ((2...4).contains(count) ? "few" : "other")
        case "croatian":
            return slavicOne ? "one" : (slavicFew ? "few" : "other")
        case "slovenian":
            switch mod100 {
            case 1: return "one"
            case 2: return "two"
            case 3, 4: return "few"
            default: return "other"
            }
        case "romanian":
            return count == 1 ? "one" : (count == 0 || (1...19).contains(mod100) ? "few" : "other")
        case "arabic":
            if count == 0 { return "zero" }
            if count == 1 { return "one" }
            if count == 2 { return "two" }
            if (3...10).contains(mod100) { return "few" }
            if (11...99).contains(mod100) { return "many" }
            return "other"
        case "hebrew":
            return count == 1 ? "one" : (count == 2 ? "two" : "other")
        default:
            return "other"
        }
    }

    /// Maps ASCII digits `0`–`9` to the 10-character localized digit table from `StoreWords.digits`.
    public static func formatCount(_ count: Int, digits: String? = nil) -> String {
        localizeDigits(String(count), digits: digits)
    }

    private static func localizeDigits(_ raw: String, digits: String?) -> String {
        guard let digits else { return raw }
        let table = Array(digits)
        guard table.count == 10 else { return raw }
        var output = String()
        output.reserveCapacity(raw.count)
        for ch in raw {
            if let ascii = ch.asciiValue, ascii >= 0x30 && ascii <= 0x39 {
                output.append(table[Int(ascii - 0x30)])
            } else {
                output.append(ch)
            }
        }
        return output
    }

    /// Formats a localized duration unit using all 13 CLDR plural rules and optional `StoreWords.digits`.
    public static func formatUnit(
        count: Int,
        unit: StoreWordUnit?,
        fallbackSingular: String,
        fallbackPlural: String,
        pluralRule: String? = "one",
        digits: String? = nil
    ) -> String {
        let formattedCount = formatCount(count, digits: digits)
        guard let unit else {
            return count == 1 ? "\(formattedCount) \(fallbackSingular)" : "\(formattedCount) \(fallbackPlural)"
        }
        let category = pluralCategory(rule: pluralRule, count: count)
        let template = unit.forms[category] ?? unit.other ?? unit.one
        guard let resolvedTemplate = template else {
            return count == 1 ? "\(formattedCount) \(fallbackSingular)" : "\(formattedCount) \(fallbackPlural)"
        }
        return resolve(resolvedTemplate, values: ["count": formattedCount])
    }
}
