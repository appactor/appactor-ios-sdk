import Foundation

/// Allowed condition selector roots.
/// The `experiment` scope is unsupported and rejected during parsing.
public enum ConditionScope: String, Codable, Sendable, Equatable, CaseIterable {
    case remoteConfig
    case entitlement
    case state
    case user
    case package
    case answer
}

public struct ConditionSelector: Codable, Sendable, Equatable, Hashable {
    public let scope: ConditionScope
    public let key: String

    public init(scope: ConditionScope, key: String) {
        self.scope = scope
        self.key = key
    }
}

public enum ConditionBinaryOperator: String, Codable, Sendable, Equatable {
    case and = "&&"
    case or = "||"
    case equal = "=="
    case notEqual = "!="
    case lessThan = "<"
    case lessThanOrEqual = "<="
    case greaterThan = ">"
    case greaterThanOrEqual = ">="
    case includes = "includes"

    var isComparison: Bool {
        switch self {
        case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .includes:
            return true
        case .and, .or:
            return false
        }
    }

    var isOrdering: Bool {
        switch self {
        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            return true
        default:
            return false
        }
    }
}

public enum ConditionLiteral: Sendable, Equatable {
    case bool(Bool)
    case number(Double)
    case string(String)
    case null

    var jsonValue: JSONValue {
        switch self {
        case .bool(let value):
            return .bool(value)
        case .number(let value):
            let normalized = value == 0 ? 0 : value
            if let exact = Int64(exactly: normalized) {
                return .int(exact)
            }
            return .double(normalized)
        case .string(let value):
            return .string(value)
        case .null:
            return .null
        }
    }
}

extension ConditionLiteral: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .number(Double(int) == 0 ? 0 : Double(int))
        } else if let double = try? container.decode(Double.self) {
            guard double.isFinite else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Condition number must be finite")
            }
            self = .number(double == 0 ? 0 : double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported condition literal")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .number(let value):
            let normalized = value == 0 ? 0 : value
            if let exact = Int64(exactly: normalized) {
                try container.encode(exact)
            } else {
                try container.encode(normalized)
            }
        case .string(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// Recursive AST representing a parsed condition expression.
public indirect enum ConditionAST: Sendable, Equatable {
    case literal(ConditionLiteral)
    case selector(ConditionScope, String)
    case unaryNot(ConditionAST)
    case binary(ConditionBinaryOperator, ConditionAST, ConditionAST)
}

extension ConditionAST: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, value, scope, key, `operator`, operand, left, right
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "literal":
            self = .literal(try container.decode(ConditionLiteral.self, forKey: .value))
        case "selector":
            let scope = try container.decode(ConditionScope.self, forKey: .scope)
            let key = try container.decode(String.self, forKey: .key)
            self = .selector(scope, key)
        case "unary":
            let op = try container.decode(String.self, forKey: .operator)
            guard op == "!" else {
                throw DecodingError.dataCorruptedError(forKey: .operator, in: container, debugDescription: "Unsupported unary operator '\(op)'")
            }
            self = .unaryNot(try container.decode(ConditionAST.self, forKey: .operand))
        case "binary":
            let op = try container.decode(ConditionBinaryOperator.self, forKey: .operator)
            let left = try container.decode(ConditionAST.self, forKey: .left)
            let right = try container.decode(ConditionAST.self, forKey: .right)
            self = .binary(op, left, right)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unsupported condition AST node type '\(type)'")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .literal(let literal):
            try container.encode("literal", forKey: .type)
            try container.encode(literal, forKey: .value)
        case .selector(let scope, let key):
            try container.encode("selector", forKey: .type)
            try container.encode(scope, forKey: .scope)
            try container.encode(key, forKey: .key)
        case .unaryNot(let operand):
            try container.encode("unary", forKey: .type)
            try container.encode("!", forKey: .operator)
            try container.encode(operand, forKey: .operand)
        case .binary(let op, let left, let right):
            try container.encode("binary", forKey: .type)
            try container.encode(op, forKey: .operator)
            try container.encode(left, forKey: .left)
            try container.encode(right, forKey: .right)
        }
    }
}

public enum ConditionParseResult: Sendable, Equatable {
    case ok(ast: ConditionAST, depth: Int, nodeCount: Int, selectors: [ConditionSelector])
    case failure(error: String, position: Int)
}

/// Public three-valued Kleene result; never collides with runtime string `"unknown"`.
public enum ConditionValue: Sendable, Equatable {
    case bool(Bool)
    case unknown

    public var markerString: String? {
        if case .unknown = self { return ConditionEvaluator.unknownMarker }
        return nil
    }
}

public struct ConditionEvalResult: Sendable, Equatable {
    public let value: ConditionValue
    public let matched: Bool
    public let error: String?

    public init(value: ConditionValue, matched: Bool, error: String? = nil) {
        self.value = value
        self.matched = matched
        self.error = error
    }
}

/// Scoped lookup context supplied to `ConditionEvaluator`.
public struct ConditionContext: Sendable, Equatable {
    public let remoteConfig: [String: JSONValue]?
    public let entitlement: [String: JSONValue]?
    public let state: [String: JSONValue]?
    public let user: [String: JSONValue]?
    public let package: [String: JSONValue]?
    public let answer: [String: JSONValue]?

    public init(
        remoteConfig: [String: JSONValue]? = nil,
        entitlement: [String: JSONValue]? = nil,
        state: [String: JSONValue]? = nil,
        user: [String: JSONValue]? = nil,
        package: [String: JSONValue]? = nil,
        answer: [String: JSONValue]? = nil
    ) {
        self.remoteConfig = remoteConfig
        self.entitlement = entitlement
        self.state = state
        self.user = user
        self.package = package
        self.answer = answer
    }

    func bucket(for scope: ConditionScope) -> [String: JSONValue]? {
        switch scope {
        case .remoteConfig: return remoteConfig
        case .entitlement: return entitlement
        case .state: return state
        case .user: return user
        case .package: return package
        case .answer: return answer
        }
    }
}

/// Pure Kleene three-valued condition expression parser and evaluator.
public enum ConditionEvaluator {
    public static let scopes: [ConditionScope] = ConditionScope.allCases
    public static let maxDepth = 6
    public static let maxNodes = 32
    public static let unknownMarker = "unknown"

    private static let maxParenDepth = 64
    private static let scopesList = ConditionScope.allCases.map(\.rawValue).joined(separator: ", ")
    private static let packageFieldTypes: [String: String] = [
        "key": "string",
        "hasOffer": "boolean",
        "offerType": "string"
    ]
    private static let packageFieldsList = "key, hasOffer, offerType"
    private static let packageOfferTypes: Set<String> = ["freeTrial", "introDiscount", "none"]
    private static let packageOfferTypesList = "freeTrial, introDiscount, none"

    private enum Token {
        case literal(ConditionLiteral, position: Int)
        case selector(ConditionScope, String, position: Int)
        case op(String, position: Int)
        case leftParen(position: Int)
        case rightParen(position: Int)
        case eof(position: Int)

        var position: Int {
            switch self {
            case .literal(_, let pos),
                 .selector(_, _, let pos),
                 .op(_, let pos),
                 .leftParen(let pos),
                 .rightParen(let pos),
                 .eof(let pos):
                return pos
            }
        }
    }

    private struct ParseFailure: Error {
        let message: String
        let position: Int
    }

    private enum EvalValue {
        case unknown
        case value(JSONValue)
    }

    /// Collect deduplicated `{ scope, key }` selectors in first-seen order.
    public static func selectors(of ast: ConditionAST) -> [ConditionSelector] {
        var result: [ConditionSelector] = []
        var seen: Set<ConditionSelector> = []
        func visit(_ node: ConditionAST) {
            switch node {
            case .literal:
                break
            case .selector(let scope, let key):
                let selector = ConditionSelector(scope: scope, key: key)
                if seen.insert(selector).inserted {
                    result.append(selector)
                }
            case .unaryNot(let operand):
                visit(operand)
            case .binary(_, let left, let right):
                visit(left)
                visit(right)
            }
        }
        visit(ast)
        return result
    }

    /// Parse a condition expression string into a bounded AST.
    public static func parse(_ input: String) -> ConditionParseResult {
        let source = trimJSSpaces(input)
        if source.isEmpty {
            return .failure(error: "must not be empty", position: 0)
        }

        do {
            let tokens = try tokenize(Array(source.utf16))
            var parser = Parser(tokens: tokens)
            let parsed = try parser.parseRoot()
            try validateIncludesAst(parsed.ast)
            try validatePackageAst(parsed.ast, expectsBoolean: true)
            return .ok(
                ast: parsed.ast,
                depth: parsed.depth,
                nodeCount: parser.nodeCount,
                selectors: selectors(of: parsed.ast)
            )
        } catch let failure as ParseFailure {
            return .failure(error: failure.message, position: failure.position)
        } catch {
            return .failure(error: String(describing: error), position: 0)
        }
    }

    /// Validate a condition expression string, returning an error message or `nil`.
    public static func validate(_ input: String) -> String? {
        if case .failure(let error, _) = parse(input) {
            return error
        }
        return nil
    }

    /// Evaluate a condition expression string using symmetric Kleene three-valued logic.
    public static func evaluate(_ expr: String, context: ConditionContext? = nil) -> ConditionEvalResult {
        switch parse(expr) {
        case .failure(let error, _):
            return ConditionEvalResult(value: .unknown, matched: false, error: error)
        case .ok(let ast, _, _, _):
            return evaluate(ast: ast, context: context)
        }
    }

    /// Evaluate a pre-parsed condition AST using symmetric Kleene three-valued logic.
    public static func evaluate(ast: ConditionAST, context: ConditionContext? = nil) -> ConditionEvalResult {
        switch evalNode(ast, context: context) {
        case .value(.bool(true)):
            return ConditionEvalResult(value: .bool(true), matched: true)
        case .value(.bool(false)):
            return ConditionEvalResult(value: .bool(false), matched: false)
        default:
            return ConditionEvalResult(value: .unknown, matched: false)
        }
    }

    // MARK: - Evaluation Helpers

    private static func readScopeValue(context: ConditionContext?, scope: ConditionScope, key: String) -> EvalValue {
        guard let bucket = context?.bucket(for: scope), let value = bucket[key] else {
            return .unknown
        }
        if case .double(let d) = value, !d.isFinite {
            return .unknown
        }
        return .value(value)
    }

    private static func evalNode(_ node: ConditionAST, context: ConditionContext?) -> EvalValue {
        switch node {
        case .literal(let literal):
            return .value(literal.jsonValue)

        case .selector(let scope, let key):
            return readScopeValue(context: context, scope: scope, key: key)

        case .unaryNot(let operand):
            guard case .value(.bool(let bool)) = evalNode(operand, context: context) else {
                return .unknown
            }
            return .value(.bool(!bool))

        case .binary(let op, let leftNode, let rightNode):
            let left = evalNode(leftNode, context: context)
            let right = evalNode(rightNode, context: context)
            switch op {
            case .and:
                if case .value(.bool(false)) = left { return .value(.bool(false)) }
                if case .value(.bool(false)) = right { return .value(.bool(false)) }
                if case .value(.bool(true)) = left, case .value(.bool(true)) = right {
                    return .value(.bool(true))
                }
                return .unknown

            case .or:
                if case .value(.bool(true)) = left { return .value(.bool(true)) }
                if case .value(.bool(true)) = right { return .value(.bool(true)) }
                if case .value(.bool(false)) = left, case .value(.bool(false)) = right {
                    return .value(.bool(false))
                }
                return .unknown

            case .includes:
                guard case .selector(.answer, _) = leftNode,
                      case .value(.string(let needle)) = right else {
                    return .unknown
                }
                guard case .value(.array(let items)) = left else {
                    return .value(.bool(false))
                }
                let contains = items.contains { item in
                    if case .string(let s) = item {
                        return s.utf16.elementsEqual(needle.utf16)
                    }
                    return false
                }
                return .value(.bool(contains))

            case .equal:
                guard case .value(let lhs) = left, case .value(let rhs) = right else {
                    return .unknown
                }
                return .value(.bool(strictEquals(lhs, rhs)))

            case .notEqual:
                guard case .value(let lhs) = left, case .value(let rhs) = right else {
                    return .unknown
                }
                return .value(.bool(!strictEquals(lhs, rhs)))

            case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
                guard case .value(let lhs) = left, case .value(let rhs) = right else {
                    return .unknown
                }
                guard let comparison = compareOrderable(lhs, rhs) else {
                    return .unknown
                }
                let result: Bool
                switch op {
                case .lessThan: result = comparison == .orderedAscending
                case .lessThanOrEqual: result = comparison != .orderedDescending
                case .greaterThan: result = comparison == .orderedDescending
                case .greaterThanOrEqual: result = comparison != .orderedAscending
                default: result = false
                }
                return .value(.bool(result))
            }
        }
    }

    private static func strictEquals(_ lhs: JSONValue, _ rhs: JSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.string(let a), .string(let b)):
            return a.utf16.elementsEqual(b.utf16)
        case (.int(let a), .int(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            return a.isFinite && b.isFinite && a == b
        case (.int(let a), .double(let b)):
            return b.isFinite && Int64(exactly: b) == a
        case (.double(let a), .int(let b)):
            return a.isFinite && Int64(exactly: a) == b
        case (.array(let a), .array(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { strictEquals($0, $1) }
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            return a.allSatisfy { key, value in
                guard let other = b[key] else { return false }
                return strictEquals(value, other)
            }
        default:
            return false
        }
    }

    private static func compareOrderable(_ lhs: JSONValue, _ rhs: JSONValue) -> ComparisonResult? {
        switch (lhs, rhs) {
        case (.int(let a), .int(let b)):
            if a < b { return .orderedAscending }
            if a > b { return .orderedDescending }
            return .orderedSame
        case (.double(let a), .double(let b)):
            guard a.isFinite && b.isFinite else { return nil }
            if a < b { return .orderedAscending }
            if a > b { return .orderedDescending }
            return .orderedSame
        case (.int(let a), .double(let b)):
            guard b.isFinite else { return nil }
            let ad = Double(a)
            if ad < b { return .orderedAscending }
            if ad > b { return .orderedDescending }
            return .orderedSame
        case (.double(let a), .int(let b)):
            guard a.isFinite else { return nil }
            let bd = Double(b)
            if a < bd { return .orderedAscending }
            if a > bd { return .orderedDescending }
            return .orderedSame
        case (.string(let a), .string(let b)):
            let au = Array(a.utf16)
            let bu = Array(b.utf16)
            if au.lexicographicallyPrecedes(bu) { return .orderedAscending }
            if bu.lexicographicallyPrecedes(au) { return .orderedDescending }
            return .orderedSame
        default:
            return nil
        }
    }

    // MARK: - Tokenizer

    private static func isDigit(_ code: UInt16) -> Bool { code >= 0x30 && code <= 0x39 }
    private static func isIdentStart(_ code: UInt16) -> Bool {
        (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A) || code == 0x5F
    }
    private static func isIdentPart(_ code: UInt16) -> Bool {
        isIdentStart(code) || isDigit(code) || code == 0x2E || code == 0x3A || code == 0x2D
    }
    private static func isTokenWhitespace(_ code: UInt16) -> Bool {
        code == 0x20 || code == 0x09 || code == 0x0A || code == 0x0D
    }
    private static func isSelectorKeyChar(_ code: UInt16) -> Bool {
        isIdentPart(code)
    }

    static func trimJSSpaces(_ input: String) -> String {
        let units = Array(input.utf16)
        var start = 0
        var end = units.count
        while start < end, let scalar = Unicode.Scalar(units[start]), CharacterSet.whitespacesAndNewlines.contains(scalar) || units[start] == 0xFEFF {
            start += 1
        }
        while end > start, let scalar = Unicode.Scalar(units[end - 1]), CharacterSet.whitespacesAndNewlines.contains(scalar) || units[end - 1] == 0xFEFF {
            end -= 1
        }
        return String(utf16CodeUnits: Array(units[start..<end]), count: end - start)
    }

    private static func utf16String(_ units: ArraySlice<UInt16>) -> String {
        String(decoding: units, as: UTF16.self)
    }

    private static func tokenize(_ source: [UInt16]) throws -> [Token] {
        var tokens: [Token] = []
        var index = 0

        while index < source.count {
            let ch = source[index]
            if isTokenWhitespace(ch) {
                index += 1
                continue
            }

            if index + 1 < source.count {
                let two = utf16String(source[index..<(index + 2)])
                if two == "&&" || two == "||" || two == "==" || two == "!=" || two == "<=" || two == ">=" {
                    tokens.append(.op(two, position: index))
                    index += 2
                    continue
                }
            }

            if ch == 0x21 || ch == 0x3C || ch == 0x3E { // ! < >
                tokens.append(.op(utf16String(source[index...index]), position: index))
                index += 1
                continue
            }

            if ch == 0x28 { // (
                tokens.append(.leftParen(position: index))
                index += 1
                continue
            }
            if ch == 0x29 { // )
                tokens.append(.rightParen(position: index))
                index += 1
                continue
            }

            if ch == 0x22 || ch == 0x27 { // " '
                let (token, next) = try readString(source, start: index)
                tokens.append(token)
                index = next
                continue
            }

            if isDigit(ch) || ch == 0x2D { // digit or -
                let (token, next) = try readNumber(source, start: index)
                tokens.append(token)
                index = next
                continue
            }

            if isIdentStart(ch) {
                let (token, next) = try readIdentifier(source, start: index)
                tokens.append(token)
                index = next
                continue
            }

            if ch == 0x26 || ch == 0x7C || ch == 0x3D { // & | =
                let sym = utf16String(source[index...index])
                throw ParseFailure(message: "unexpected \"\(sym)\"; did you mean \"\(sym)\(sym)\"?", position: index)
            }

            let sym = utf16String(source[index...index])
            throw ParseFailure(message: "unexpected character \"\(sym)\"", position: index)
        }

        tokens.append(.eof(position: source.count))
        return tokens
    }

    private static func readString(_ source: [UInt16], start: Int) throws -> (Token, Int) {
        let quote = source[start]
        var index = start + 1
        var out: [UInt16] = []

        while index < source.count {
            let ch = source[index]
            if ch == quote {
                return (.literal(.string(String(decoding: out, as: UTF16.self)), position: start), index + 1)
            }
            if ch == 0x5C { // \
                guard index + 1 < source.count else {
                    throw ParseFailure(message: "unterminated string escape", position: index)
                }
                let next = source[index + 1]
                switch next {
                case 0x5C, 0x27, 0x22: // \ ' "
                    out.append(next)
                case 0x6E: // n
                    out.append(0x0A)
                case 0x74: // t
                    out.append(0x09)
                default:
                    let escaped = utf16String(source[(index + 1)...(index + 1)])
                    throw ParseFailure(message: "unsupported escape sequence \"\\\(escaped)\"", position: index)
                }
                index += 2
                continue
            }
            out.append(ch)
            index += 1
        }

        throw ParseFailure(message: "unterminated string literal", position: start)
    }

    private static func readNumber(_ source: [UInt16], start: Int) throws -> (Token, Int) {
        var index = start
        if source[index] == 0x2D { // -
            index += 1
            guard index < source.count, isDigit(source[index]) else {
                throw ParseFailure(message: "unexpected '-' in condition expression", position: start)
            }
        }

        while index < source.count, isDigit(source[index]) {
            index += 1
        }

        if index < source.count, source[index] == 0x2E { // .
            index += 1
            guard index < source.count, isDigit(source[index]) else {
                throw ParseFailure(message: "invalid number literal", position: start)
            }
            while index < source.count, isDigit(source[index]) {
                index += 1
            }
        }

        if index < source.count, source[index] == 0x2E || isIdentStart(source[index]) {
            throw ParseFailure(message: "invalid number literal", position: start)
        }

        let raw = utf16String(source[start..<index])
        guard let parsed = Double(raw), parsed.isFinite else {
            throw ParseFailure(message: "number literal \"\(raw)\" is out of range", position: start)
        }
        return (.literal(.number(parsed == 0 ? 0 : parsed), position: start), index)
    }

    private static func readIdentifier(_ source: [UInt16], start: Int) throws -> (Token, Int) {
        var index = start + 1
        while index < source.count, isIdentPart(source[index]) {
            index += 1
        }
        let raw = utf16String(source[start..<index])

        if raw == "true" { return (.literal(.bool(true), position: start), index) }
        if raw == "false" { return (.literal(.bool(false), position: start), index) }
        if raw == "null" { return (.literal(.null, position: start), index) }
        if raw == "includes" { return (.op("includes", position: start), index) }

        guard let firstDot = raw.firstIndex(of: ".") else {
            throw ParseFailure(
                message: "unknown identifier \"\(raw)\"; selectors must use <scope>.<key> where scope is one of: \(scopesList)",
                position: start
            )
        }

        let scopeRaw = String(raw[..<firstDot])
        let key = String(raw[raw.index(after: firstDot)...])
        guard let scope = ConditionScope(rawValue: scopeRaw) else {
            throw ParseFailure(
                message: "unknown condition scope \"\(scopeRaw)\"; expected one of: \(scopesList)",
                position: start
            )
        }
        if key.isEmpty {
            throw ParseFailure(message: "missing selector key after \"\(scopeRaw).\"", position: start)
        }
        let keyPos = start + scopeRaw.utf16.count + 1
        if key.hasPrefix(".") || key.hasSuffix(".") {
            throw ParseFailure(message: "selector key \"\(key)\" must not start or end with \".\"", position: keyPos)
        }
        if key.contains("..") {
            throw ParseFailure(message: "selector key \"\(key)\" must not contain \"..\"", position: keyPos)
        }
        if !key.utf16.allSatisfy(isSelectorKeyChar) {
            throw ParseFailure(message: "invalid selector key \"\(key)\"", position: keyPos)
        }
        if scope == .package && packageFieldTypes[key] == nil {
            throw ParseFailure(
                message: "unknown package field \"\(key)\"; supported package fields: \(packageFieldsList)",
                position: keyPos
            )
        }

        return (.selector(scope, key, position: start), index)
    }

    // MARK: - Semantic Validation (`includes` & `package.*`)

    private static func staticType(of node: ConditionAST) -> String {
        switch node {
        case .literal(let lit):
            switch lit {
            case .null: return "null"
            case .bool: return "boolean"
            case .number: return "number"
            case .string: return "string"
            }
        case .selector(.package, let key):
            return packageFieldTypes[key] ?? "unknown"
        case .selector:
            return "unknown"
        case .unaryNot, .binary:
            return "boolean"
        }
    }

    private static func formatLiteralForError(_ literal: ConditionLiteral) -> String {
        switch literal {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            let normalized = n == 0 ? 0 : n
            if let exact = Int64(exactly: normalized) { return String(exact) }
            return String(normalized)
        case .string(let s):
            if let data = try? JSONEncoder().encode(s), let encoded = String(data: data, encoding: .utf8) {
                return encoded
            }
            return "\"\(s)\""
        }
    }

    private static func validatePackageLiteral(
        field: String,
        literal: ConditionLiteral,
        operator op: ConditionBinaryOperator
    ) throws {
        if field == "offerType" {
            guard case .string(let strVal) = literal else {
                let kind: String
                switch literal {
                case .null: kind = "null"
                case .bool: kind = "boolean"
                case .number: kind = "number"
                case .string: kind = "string"
                }
                throw ParseFailure(
                    message: "compares \"package.offerType\" against \(kind) literal \(formatLiteralForError(literal)); expected one of: \(packageOfferTypesList)",
                    position: 0
                )
            }
            if !packageOfferTypes.contains(strVal) {
                throw ParseFailure(
                    message: "invalid package.offerType value \(formatLiteralForError(literal)); expected one of: \(packageOfferTypesList)",
                    position: 0
                )
            }
            return
        }

        let fieldType = packageFieldTypes[field] ?? "unknown"
        if case .null = literal {
            if field == "hasOffer" {
                throw ParseFailure(
                    message: "compares \"package.hasOffer\" (boolean) against null literal null; expected true or false",
                    position: 0
                )
            }
            if op.isOrdering {
                throw ParseFailure(
                    message: "cannot order \"package.\(field)\" (\(fieldType)) against null",
                    position: 0
                )
            }
            return
        }
        let litType: String
        switch literal {
        case .bool: litType = "boolean"
        case .number: litType = "number"
        case .string: litType = "string"
        case .null: litType = "null"
        }
        if litType != fieldType {
            throw ParseFailure(
                message: "compares \"package.\(field)\" (\(fieldType)) against \(litType) literal \(formatLiteralForError(literal))",
                position: 0
            )
        }
    }

    private static func validatePackageAst(_ node: ConditionAST, expectsBoolean: Bool) throws {
        switch node {
        case .literal:
            return
        case .selector(let scope, let key):
            guard expectsBoolean, scope == .package else { return }
            let fieldType = packageFieldTypes[key] ?? "unknown"
            if fieldType != "boolean" {
                throw ParseFailure(message: "cannot use \"package.\(key)\" (\(fieldType)) as a boolean", position: 0)
            }
        case .unaryNot(let operand):
            if case .selector(.package, let key) = operand {
                let fieldType = packageFieldTypes[key] ?? "unknown"
                if fieldType != "boolean" {
                    throw ParseFailure(message: "cannot negate \"package.\(key)\" (\(fieldType)); expected boolean", position: 0)
                }
                return
            }
            try validatePackageAst(operand, expectsBoolean: true)
        case .binary(let op, let left, let right):
            if op == .and || op == .or {
                try validatePackageAst(left, expectsBoolean: true)
                try validatePackageAst(right, expectsBoolean: true)
                return
            }
            let leftPkgKey: String? = {
                if case .selector(.package, let key) = left { return key }
                return nil
            }()
            let rightPkgKey: String? = {
                if case .selector(.package, let key) = right { return key }
                return nil
            }()
            if op.isOrdering {
                for key in [leftPkgKey, rightPkgKey].compactMap({ $0 }) {
                    if key == "hasOffer" {
                        throw ParseFailure(message: "cannot order \"package.hasOffer\" (boolean) with \"\(op.rawValue)\"", position: 0)
                    }
                    if key == "offerType" {
                        throw ParseFailure(message: "cannot order \"package.offerType\" with \"\(op.rawValue)\"; use == or !=", position: 0)
                    }
                }
            }
            if let lKey = leftPkgKey, case .literal(let lit) = right {
                try validatePackageLiteral(field: lKey, literal: lit, operator: op)
            } else if let rKey = rightPkgKey, case .literal(let lit) = left {
                try validatePackageLiteral(field: rKey, literal: lit, operator: op)
            } else if let lKey = leftPkgKey, let rKey = rightPkgKey {
                let lt = packageFieldTypes[lKey] ?? "unknown"
                let rt = packageFieldTypes[rKey] ?? "unknown"
                if lt != rt {
                    throw ParseFailure(message: "compares \"package.\(lKey)\" (\(lt)) against \"package.\(rKey)\" (\(rt))", position: 0)
                }
            } else if let lKey = leftPkgKey {
                let rt = staticType(of: right)
                let lt = packageFieldTypes[lKey] ?? "unknown"
                if rt != "unknown" && rt != "null" && rt != lt {
                    throw ParseFailure(message: "compares \"package.\(lKey)\" (\(lt)) against \(rt) expression", position: 0)
                }
            } else if let rKey = rightPkgKey {
                let lt = staticType(of: left)
                let rt = packageFieldTypes[rKey] ?? "unknown"
                if lt != "unknown" && lt != "null" && lt != rt {
                    throw ParseFailure(message: "compares \"package.\(rKey)\" (\(rt)) against \(lt) expression", position: 0)
                }
            }
            try validatePackageAst(left, expectsBoolean: false)
            try validatePackageAst(right, expectsBoolean: false)
        }
    }

    private static func validateIncludesAst(_ node: ConditionAST) throws {
        switch node {
        case .literal, .selector:
            return
        case .unaryNot(let operand):
            try validateIncludesAst(operand)
        case .binary(let op, let left, let right):
            if op == .includes {
                guard case .selector(let scope, let key) = left else {
                    throw ParseFailure(message: "operator \"includes\" requires an answer.<name> selector on the left", position: 0)
                }
                guard scope == .answer else {
                    throw ParseFailure(
                        message: "operator \"includes\" only supports the answer scope, not \"\(scope.rawValue).\(key)\"",
                        position: 0
                    )
                }
                guard case .literal(.string) = right else {
                    let got: String
                    switch right {
                    case .literal(let lit):
                        switch lit {
                        case .null: got = "null"
                        case .bool: got = "boolean literal \(formatLiteralForError(lit))"
                        case .number: got = "number literal \(formatLiteralForError(lit))"
                        case .string: got = "string literal"
                        }
                    case .selector: got = "selector expression"
                    case .unaryNot: got = "unary expression"
                    case .binary: got = "binary expression"
                    }
                    throw ParseFailure(message: "operator \"includes\" requires a string literal on the right, not \(got)", position: 0)
                }
                return
            }
            try validateIncludesAst(left)
            try validateIncludesAst(right)
        }
    }

    // MARK: - Parser

    private struct Parser {
        let tokens: [Token]
        var cursor = 0
        var nodeCount = 0
        var parenDepth = 0
        var unaryDepth = 0

        func peek() -> Token { tokens[cursor] }

        mutating func consume() -> Token {
            let token = tokens[cursor]
            cursor += 1
            return token
        }

        mutating func countNode(position: Int) throws {
            nodeCount += 1
            if nodeCount > ConditionEvaluator.maxNodes {
                throw ParseFailure(
                    message: "condition expression exceeds maximum of \(ConditionEvaluator.maxNodes) nodes",
                    position: position
                )
            }
        }

        func checkDepth(_ depth: Int, position: Int) throws -> Int {
            if depth > ConditionEvaluator.maxDepth {
                throw ParseFailure(
                    message: "condition expression exceeds maximum depth of \(ConditionEvaluator.maxDepth)",
                    position: position
                )
            }
            return depth
        }

        mutating func parseRoot() throws -> (ast: ConditionAST, depth: Int) {
            let result = try parseOr()
            guard case .eof = peek() else {
                let token = peek()
                let label: String
                switch token {
                case .op(let v, _): label = v
                case .rightParen: label = ")"
                case .leftParen: label = "("
                default: label = ""
                }
                throw ParseFailure(message: "unexpected token \"\(label)\"", position: token.position)
            }
            return result
        }

        mutating func parseOr() throws -> (ast: ConditionAST, depth: Int) {
            var current = try parseAnd()
            while case .op("||", let pos) = peek() {
                _ = consume()
                try countNode(position: pos)
                let right = try parseAnd()
                let depth = try checkDepth(1 + max(current.depth, right.depth), position: pos)
                current = (.binary(.or, current.ast, right.ast), depth)
            }
            return current
        }

        mutating func parseAnd() throws -> (ast: ConditionAST, depth: Int) {
            var current = try parseComparison()
            while case .op("&&", let pos) = peek() {
                _ = consume()
                try countNode(position: pos)
                let right = try parseComparison()
                let depth = try checkDepth(1 + max(current.depth, right.depth), position: pos)
                current = (.binary(.and, current.ast, right.ast), depth)
            }
            return current
        }

        mutating func parseComparison() throws -> (ast: ConditionAST, depth: Int) {
            let left = try parseUnary()
            if case .op(let rawOp, let pos) = peek(),
               let op = ConditionBinaryOperator(rawValue: rawOp),
               op.isComparison {
                _ = consume()
                try countNode(position: pos)
                let right = try parseUnary()
                if case .op(let nextRaw, let nextPos) = peek(),
                   let nextOp = ConditionBinaryOperator(rawValue: nextRaw),
                   nextOp.isComparison {
                    throw ParseFailure(
                        message: "comparisons cannot be chained; combine them with && or ||",
                        position: nextPos
                    )
                }
                let depth = try checkDepth(1 + max(left.depth, right.depth), position: pos)
                return (.binary(op, left.ast, right.ast), depth)
            }
            return left
        }

        mutating func parseUnary() throws -> (ast: ConditionAST, depth: Int) {
            if case .op("!", let pos) = peek() {
                _ = consume()
                try countNode(position: pos)
                unaryDepth += 1
                defer { unaryDepth -= 1 }
                if unaryDepth >= ConditionEvaluator.maxDepth {
                    throw ParseFailure(
                        message: "condition expression exceeds maximum depth of \(ConditionEvaluator.maxDepth)",
                        position: pos
                    )
                }
                let operand = try parseUnary()
                let depth = try checkDepth(1 + operand.depth, position: pos)
                return (.unaryNot(operand.ast), depth)
            }
            return try parsePrimary()
        }

        mutating func parsePrimary() throws -> (ast: ConditionAST, depth: Int) {
            let token = peek()
            switch token {
            case .literal(let literal, let pos):
                _ = consume()
                try countNode(position: pos)
                return (.literal(literal), 1)

            case .selector(let scope, let key, let pos):
                _ = consume()
                try countNode(position: pos)
                return (.selector(scope, key), 1)

            case .leftParen(let pos):
                _ = consume()
                parenDepth += 1
                defer { parenDepth -= 1 }
                if parenDepth > ConditionEvaluator.maxParenDepth {
                    throw ParseFailure(
                        message: "condition expression parentheses are nested too deeply",
                        position: pos
                    )
                }
                let inner = try parseOr()
                guard case .rightParen = peek() else {
                    throw ParseFailure(message: "expected \")\"", position: peek().position)
                }
                _ = consume()
                return inner

            case .eof(let pos):
                throw ParseFailure(message: "unexpected end of condition expression", position: pos)

            case .op(let value, let pos):
                throw ParseFailure(message: "unexpected token \"\(value)\"", position: pos)

            case .rightParen(let pos):
                throw ParseFailure(message: "unexpected token \")\"", position: pos)
            }
        }
    }
}
