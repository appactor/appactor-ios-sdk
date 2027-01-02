import SwiftUI
import CoreGraphics
import CoreText
import AppActorScreens
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Text & RichText Pure Resolution Engine

struct ResolvedRichTextSpan: Sendable, Equatable {
    let text: String
    let color: JSONValue?
    let fontWeight: Int?
    let fontSize: Double?
    let italic: Bool?
    let decoration: String?
    let linkURL: URL?
}

enum ScreenTextValueResolver {
    /// Resolves a `Text` node's segments (or raw string), falling back to `fallbackText` if any segment is unanswered.
    /// Returns `nil` when neither `text` nor `fallbackText` can be answered (caller draws nothing).
    static func resolveText(
        node: ScreenNode,
        language: String,
        variableLookup: (_ packageKey: String?, _ name: String) -> String?,
        fieldLookup: (_ name: String) -> String?,
        stateLookup: (_ name: String) -> String?,
        answerLookup: (_ name: String) -> String? = { _ in nil }
    ) -> String? {
        let primary = resolveValue(
            node.properties["text"],
            skipMissingFields: false,
            variableLookup: variableLookup,
            fieldLookup: fieldLookup,
            stateLookup: stateLookup,
            answerLookup: answerLookup
        )
        let resolved: String?
        if let primary {
            resolved = primary
        } else {
            resolved = resolveValue(
                node.properties["fallbackText"],
                skipMissingFields: false,
                variableLookup: variableLookup,
                fieldLookup: fieldLookup,
                stateLookup: stateLookup,
                answerLookup: answerLookup
            )
        }
        guard let resolved else { return nil }
        return applyTextCase(resolved, textCase: node.string("textCase"), language: language)
    }

    /// Resolves a `RichText` node's inline `<Span>` list.
    /// Unanswered package variables drop only that span; missing `{field.x}` / `{answer.x}` / `{state.x}` reads are skipped within a span.
    static func resolveRichTextSpans(
        node: ScreenNode,
        language: String,
        variableLookup: (_ packageKey: String?, _ name: String) -> String?,
        fieldLookup: (_ name: String) -> String?,
        stateLookup: (_ name: String) -> String?,
        answerLookup: (_ name: String) -> String? = { _ in nil }
    ) -> [ResolvedRichTextSpan] {
        guard let rawSpans = node.array("spans"), !rawSpans.isEmpty else {
            return []
        }
        let parentDecoration = node.string("decoration") ?? "none"
        let textCase = node.string("textCase")
        var result: [ResolvedRichTextSpan] = []
        result.reserveCapacity(rawSpans.count)

        for item in rawSpans {
            guard let obj = item.objectValue else { continue }
            guard let rawText = resolveValue(
                obj["text"],
                skipMissingFields: true,
                variableLookup: variableLookup,
                fieldLookup: fieldLookup,
                stateLookup: stateLookup,
                answerLookup: answerLookup
            ), !rawText.isEmpty else {
                continue
            }

            let cased = applyTextCase(rawText, textCase: textCase, language: language)
            let linkURL: URL?
            if let linkString = obj["link"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = URL(string: linkString),
               parsed.scheme?.lowercased() == "https",
               parsed.host != nil {
                linkURL = parsed
            } else {
                linkURL = nil
            }

            let decoration = obj["decoration"]?.stringValue ?? parentDecoration
            result.append(
                ResolvedRichTextSpan(
                    text: cased,
                    color: obj["color"].flatMap { $0 == .null ? nil : $0 },
                    fontWeight: obj["fontWeight"]?.intValue,
                    fontSize: obj["fontSize"]?.doubleValue,
                    italic: obj["italic"]?.boolValue,
                    decoration: decoration,
                    linkURL: linkURL
                )
            )
        }

        if result.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return []
        }
        return result
    }

    /// Applies locale-sensitive casing using the screen model's `language` (not the device locale),
    /// preserving rules such as Turkish `i` -> `İ` / `I` -> `ı` and German `ß` -> `SS`.
    static func applyTextCase(_ text: String, textCase: String?, language: String) -> String {
        guard let textCase else { return text }
        let locale = Locale(identifier: language)
        switch textCase {
        case "uppercase":
            return text.uppercased(with: locale)
        case "lowercase":
            return text.lowercased(with: locale)
        default:
            return text
        }
    }

    private static func resolveValue(
        _ value: JSONValue?,
        skipMissingFields: Bool,
        variableLookup: (_ packageKey: String?, _ name: String) -> String?,
        fieldLookup: (_ name: String) -> String?,
        stateLookup: (_ name: String) -> String?,
        answerLookup: (_ name: String) -> String?
    ) -> String? {
        guard let value else { return nil }
        if let raw = value.stringValue {
            return raw
        }
        guard let segments = value.arrayValue else {
            return nil
        }

        var parts: [String] = []
        parts.reserveCapacity(segments.count)

        for seg in segments {
            guard let obj = seg.objectValue, let type = obj["type"]?.stringValue else {
                continue
            }
            switch type {
            case "literal":
                if let literal = obj["value"]?.stringValue {
                    parts.append(literal)
                }
            case "variable", "store":
                guard let name = obj["name"]?.stringValue, !name.isEmpty else { return nil }
                let packageKey = obj["package"]?.stringValue
                guard let resolved = variableLookup(packageKey, name), !resolved.isEmpty else {
                    return nil
                }
                parts.append(resolved)
            case "field":
                guard let name = obj["name"]?.stringValue, !name.isEmpty else {
                    if skipMissingFields { continue }
                    return nil
                }
                let trimmed = RouteEvaluator.trimSpaces(fieldLookup(name) ?? "")
                if trimmed.isEmpty {
                    if skipMissingFields { continue }
                    return nil
                }
                parts.append(trimmed)
            case "answer":
                guard let name = obj["name"]?.stringValue, !name.isEmpty else {
                    if skipMissingFields { continue }
                    return nil
                }
                guard let resolved = answerLookup(name), !resolved.isEmpty else {
                    if skipMissingFields { continue }
                    return nil
                }
                parts.append(resolved)
            case "state":
                guard let name = obj["name"]?.stringValue, !name.isEmpty else {
                    if skipMissingFields { continue }
                    return nil
                }
                guard let resolved = stateLookup(name), !resolved.isEmpty else {
                    if skipMissingFields { continue }
                    return nil
                }
                parts.append(resolved)
            default:
                continue
            }
        }

        return parts.joined()
    }
}

// MARK: - Typography Helpers

enum ScreenTypography {
    static func fontDesign(from raw: String?) -> Font.Design {
        switch raw {
        case "rounded": return .rounded
        case "serif": return .serif
        case "monospaced": return .monospaced
        default: return .default
        }
    }

    // Native weight coordinates are not evenly spaced. Interpolate between the
    // platform's actual named weights, and reserve the extremes for 1 and 1000.
    static func nativeWeight(_ weight: Int?) -> CGFloat {
        let value = min(1000, max(1, weight ?? 400))
        let stops: [CGFloat] = [-1, -0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62, 1]
        let i = min(9, value / 100)
        return stops[i] + (stops[i + 1] - stops[i]) * CGFloat(value - i * 100) / 100
    }

    private static func namedWeight(_ weight: Int) -> Font.Weight {
        let weights: [Font.Weight] = [.ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black]
        return weights[min(8, max(0, (weight + 50) / 100 - 1))]
    }

    static func resolvedFont(
        size: CGFloat?, weight: Int?, family: String?, design: Font.Design, textStyle: Font.TextStyle,
        scaledSize: CGFloat, fonts: ScreenFontSet, italic: Bool = false
    ) -> Font {
        let value = min(1000, max(1, weight ?? 400))
        if let family, let face = fonts.match(family, weight: value, italic: italic) {
            let font = Font(face.font(size: scaledSize, weight: value))
            return italic && !face.asset.italic ? font.italic() : font
        }
        let local = family.flatMap { fonts.contains($0) ? nil : $0 }
        let font: Font
        if let family = local, !family.isEmpty, let bundled = NativeFont(name: family, size: scaledSize),
           let range = ScreenFontFace.weightRange(bundled as CTFont) {
            font = Font(ScreenFontFace.variableFont(bundled as CTFont, weights: range, size: scaledSize, weight: value))
        } else if local?.isEmpty == false || (value.isMultiple(of: 100) && value <= 900) {
            font = makeFont(size: size, weight: namedWeight(value), family: local, design: design,
                            textStyle: textStyle, scaledSize: size == nil ? nil : scaledSize)
        } else {
            font = Font(systemFont(size: scaledSize, weight: value, design: design))
        }
        return italic ? font.italic() : font
    }

    static func textStyle(from raw: String?) -> Font.TextStyle {
        switch raw {
        case "extraLargeTitle", "largeTitle": return .largeTitle
        case "title", "title1": return .title
        case "title2": return .title2
        case "title3": return .title3
        case "headline": return .headline
        case "subheadline": return .subheadline
        case "callout": return .callout
        case "footnote": return .footnote
        case "caption", "caption1": return .caption
        case "caption2": return .caption2
        default: return .body
        }
    }

    static func textAlignment(from raw: String?) -> TextAlignment {
        switch raw {
        case "center": return .center
        case "trailing": return .trailing
        default: return .leading
        }
    }

    static func frameAlignment(for alignment: TextAlignment) -> Alignment {
        switch alignment {
        case .center: return .top
        case .trailing: return .topTrailing
        case .leading: return .topLeading
        }
    }

    static func defaultBasePointSize(for textStyle: Font.TextStyle) -> CGFloat {
        switch textStyle {
        case .largeTitle: return 34
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .body: return 17
        case .callout: return 16
        case .subheadline: return 15
        case .footnote: return 13
        case .caption: return 12
        case .caption2: return 11
        @unknown default: return 17
        }
    }

    static func makeFont(
        size: CGFloat?,
        weight: Font.Weight,
        family: String?,
        design: Font.Design,
        textStyle: Font.TextStyle,
        scaledSize: CGFloat? = nil
    ) -> Font {
        if let family, !family.isEmpty {
            if let scaledSize {
                // `scaledSize` is already scaled for Dynamic Type; never combine it with `relativeTo:`.
                return Font.custom(family, fixedSize: scaledSize).weight(weight)
            }
            return Font.custom(family, size: size ?? defaultBasePointSize(for: textStyle), relativeTo: textStyle).weight(weight)
        }
        if let effectiveSize = scaledSize ?? size {
            return Font.system(size: effectiveSize, weight: weight, design: design)
        }
        return Font.system(textStyle, design: design).weight(weight)
    }

    static func resolveTextGradient(from value: JSONValue?, colorScheme: ColorScheme) -> LinearGradient? {
        guard let obj = value?.objectValue,
              let colorValues = obj["colors"]?.arrayValue,
              !colorValues.isEmpty else {
            return nil
        }
        let colors = colorValues.compactMap { ScreenStyleParser.resolveColor($0, colorScheme: colorScheme) }
        guard !colors.isEmpty else { return nil }

        let start: UnitPoint
        let end: UnitPoint
        if let s = obj["start"]?.objectValue, let e = obj["end"]?.objectValue,
           let sx = s["x"]?.doubleValue, let sy = s["y"]?.doubleValue,
           let ex = e["x"]?.doubleValue, let ey = e["y"]?.doubleValue {
            start = UnitPoint(x: sx, y: sy)
            end = UnitPoint(x: ex, y: ey)
        } else {
            switch obj["direction"]?.stringValue ?? "horizontal" {
            case "vertical":
                start = UnitPoint(x: 0.5, y: 0)
                end = UnitPoint(x: 0.5, y: 1)
            case "diagonal":
                start = UnitPoint(x: 0, y: 0)
                end = UnitPoint(x: 1, y: 1)
            default:
                start = UnitPoint(x: 0, y: 0.5)
                end = UnitPoint(x: 1, y: 0.5)
            }
        }
        return LinearGradient(colors: colors, startPoint: start, endPoint: end)
    }

    #if canImport(UIKit)
    private typealias NativeFont = UIFont
    #else
    private typealias NativeFont = NSFont
    #endif

    private static func systemFont(size: CGFloat, weight: Int?, design: Font.Design) -> CTFont {
        let base = NativeFont.systemFont(ofSize: size, weight: .init(rawValue: nativeWeight(weight)))
        let descriptor = base.fontDescriptor
        let custom: NativeFont?
        switch design {
        case .rounded: custom = descriptor.withDesign(.rounded).flatMap { NativeFont(descriptor: $0, size: size) }
        case .serif: custom = descriptor.withDesign(.serif).flatMap { NativeFont(descriptor: $0, size: size) }
        case .monospaced: custom = descriptor.withDesign(.monospaced).flatMap { NativeFont(descriptor: $0, size: size) }
        default: custom = nil
        }
        return (custom ?? base) as CTFont
    }

    static func naturalLineHeight(
        scaledFontSize: CGFloat,
        weight: Int? = nil,
        family: String? = nil,
        design: Font.Design = .default,
        fonts: ScreenFontSet = .empty,
        italic: Bool = false
    ) -> CGFloat {
        let size = max(1, scaledFontSize.isFinite ? scaledFontSize : 17)
        let value = min(1000, max(1, weight ?? 400))
        let font: NativeFont
        if let family, let face = fonts.match(family, weight: value, italic: italic) {
            font = face.font(size: size, weight: value) as NativeFont
        } else if let family, !family.isEmpty, !fonts.contains(family), let local = NativeFont(name: family, size: size) {
            if let range = ScreenFontFace.weightRange(local as CTFont) {
                font = ScreenFontFace.variableFont(local as CTFont, weights: range, size: size, weight: value) as NativeFont
            } else {
                font = local
            }
        } else {
            font = systemFont(size: size, weight: weight, design: design) as NativeFont
        }
        #if canImport(UIKit)
        let height = font.lineHeight
        #else
        let height = font.ascender - font.descender + font.leading
        #endif
        return height > 0 ? height : size * 1.2
    }

    static func lineSpacing(
        scaledFontSize: CGFloat,
        lineHeight: CGFloat?,
        lineHeightMultiplier: CGFloat?,
        baseFontSize: CGFloat? = nil,
        weight: Int? = nil,
        family: String? = nil,
        design: Font.Design = .default,
        fonts: ScreenFontSet = .empty,
        italic: Bool = false
    ) -> CGFloat {
        let natural = naturalLineHeight(
            scaledFontSize: scaledFontSize,
            weight: weight,
            family: family,
            design: design, fonts: fonts, italic: italic
        )
        if let lineHeight, lineHeight > 0 {
            let scaleFactor = (baseFontSize.map { $0 > 0 ? scaledFontSize / $0 : 1.0 }) ?? 1.0
            return max(0, lineHeight * scaleFactor - natural)
        }
        if let lineHeightMultiplier, lineHeightMultiplier > 0 {
            return max(0, scaledFontSize * lineHeightMultiplier - natural)
        }
        return 0
    }

    static func effectiveLineHeight(
        scaledFontSize: CGFloat,
        lineHeight: CGFloat?,
        lineHeightMultiplier: CGFloat?,
        baseFontSize: CGFloat? = nil,
        weight: Int? = nil,
        family: String? = nil,
        design: Font.Design = .default,
        fonts: ScreenFontSet = .empty,
        italic: Bool = false
    ) -> CGFloat {
        let natural = naturalLineHeight(
            scaledFontSize: scaledFontSize,
            weight: weight,
            family: family,
            design: design, fonts: fonts, italic: italic
        )
        let spacing = lineSpacing(
            scaledFontSize: scaledFontSize,
            lineHeight: lineHeight,
            lineHeightMultiplier: lineHeightMultiplier,
            baseFontSize: baseFontSize,
            weight: weight,
            family: family,
            design: design, fonts: fonts, italic: italic
        )
        return natural + spacing
    }
}

// MARK: - ScreenTextView

struct ScreenTextView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.screenPackageContext) private var packageContext

    init(node: ScreenNode, session: ScreenPresentationSession) {
        self.node = node
        self.session = session
    }

    var body: some View {
        let _ = session.stateRevision
        let _ = session.selectedPackageKey
        let resolvedText = ScreenTextValueResolver.resolveText(
            node: node,
            language: session.flow.language,
            variableLookup: { pkg, name in
                session.packageVariableValue(
                    name,
                    packageKey: pkg ?? packageContext?.packageKey,
                    offeringKey: packageContext?.offeringKey
                )
            },
            fieldLookup: { name in session.stateStore.textFieldValue(for: name) },
            stateLookup: { name in session.stateStore.get(name).flatMap(Self.stringifyStateValue) },
            answerLookup: { name in session.formattedAnswerValue(for: name) }
        )

        if let resolvedText {
            let style = ScreenSurfaceStyle.parse(from: node)
            let baseSize = node.double("fontSize").map { CGFloat($0) }
            let textStyle = ScreenTypography.textStyle(from: node.string("style"))
            let weight = node.int("fontWeight")
            let design = ScreenTypography.fontDesign(from: node.string("fontDesign"))
            let family = node.string("fontFamily")
            let align = ScreenTypography.textAlignment(from: node.string("align"))
            let decoration = node.string("decoration") ?? "none"
            let italic = node.bool("italic") ?? false
            let tracking = CGFloat(node.double("letterSpacing") ?? 0)
            let tabular = node.string("numericVariant") == "tabular"
            let lineHeight = node.double("lineHeight").map { CGFloat($0) }
            let lineHeightMultiplier = node.double("lineHeightMultiplier").map { CGFloat($0) }
            let lines = node.int("lines")
            let truncation = node.string("truncation") ?? "ellipsis"
            let color = ScreenStyleParser.resolveColor(node.properties["color"], colorScheme: colorScheme) ?? .primary
            let gradient = ScreenTypography.resolveTextGradient(from: node.properties["gradient"], colorScheme: colorScheme)

            let referenceBaseSize = baseSize ?? ScreenTypography.defaultBasePointSize(for: textStyle)

            DynamicTypeScaledTextWrapper(
                baseSize: referenceBaseSize,
                hasExplicitSize: baseSize != nil,
                textStyle: textStyle,
                dynamicTypeSize: dynamicTypeSize
            ) { scaledSize in
                let font = ScreenTypography.resolvedFont(
                    size: baseSize,
                    weight: weight,
                    family: family,
                    design: design,
                    textStyle: textStyle,
                    scaledSize: scaledSize, fonts: session.fonts, italic: italic
                )
                let spacing = ScreenTypography.lineSpacing(
                    scaledFontSize: scaledSize,
                    lineHeight: lineHeight,
                    lineHeightMultiplier: lineHeightMultiplier,
                    baseFontSize: referenceBaseSize,
                    weight: node.int("fontWeight"),
                    family: family,
                    design: design, fonts: session.fonts, italic: italic
                )
                let boxLineHeight = ScreenTypography.effectiveLineHeight(
                    scaledFontSize: scaledSize,
                    lineHeight: lineHeight,
                    lineHeightMultiplier: lineHeightMultiplier,
                    baseFontSize: referenceBaseSize,
                    weight: node.int("fontWeight"),
                    family: family,
                    design: design, fonts: session.fonts, italic: italic
                )

                let textView = Self.buildStyledText(
                    resolvedText,
                    font: font,
                    tracking: tracking,
                    decoration: decoration,
                    tabular: tabular
                )

                let colored: AnyView = {
                    if let gradient {
                        return AnyView(textView.foregroundStyle(gradient))
                    }
                    return AnyView(textView.foregroundColor(color))
                }()

                let spaced = colored
                    .lineSpacing(spacing)
                    .multilineTextAlignment(align)

                let limited: AnyView = {
                    guard let lines, lines > 0 else {
                        return AnyView(
                            spaced
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                        )
                    }
                    if truncation == "clip" {
                        let maxHeight = CGFloat(lines) * boxLineHeight
                        return AnyView(
                            spaced
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxHeight: maxHeight, alignment: .top)
                                .clipped()
                        )
                    }
                    return AnyView(
                        spaced
                            .lineLimit(lines)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                    )
                }()

                limited
                    .screenSurface(style, contentAlignment: ScreenTypography.frameAlignment(for: align))
            }
        }
    }

    private static func buildStyledText(
        _ value: String,
        font: Font,
        tracking: CGFloat,
        decoration: String,
        tabular: Bool
    ) -> Text {
        var textView = Text(value)
            .font(font)
            .tracking(tracking)
        if decoration == "underline" { textView = textView.underline() }
        if decoration == "strikethrough" { textView = textView.strikethrough() }
        if tabular { textView = textView.monospacedDigit() }
        return textView
    }

    static func stringifyStateValue(_ value: StateVarValue) -> String? {
        switch value {
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            guard n.isFinite else { return nil }
            let normalized = n == 0 ? 0 : n
            if let exact = Int64(exactly: normalized) { return String(exact) }
            return String(normalized)
        case .string(let s):
            return RouteEvaluator.trimSpaces(s).isEmpty ? nil : s
        }
    }
}

// MARK: - ScreenRichTextView

struct ScreenRichTextView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let stableId: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.screenPackageContext) private var packageContext

    init(node: ScreenNode, session: ScreenPresentationSession, stableId: String) {
        self.node = node
        self.session = session
        self.stableId = stableId
    }

    var body: some View {
        let _ = session.stateRevision
        let _ = session.selectedPackageKey
        let spans = ScreenTextValueResolver.resolveRichTextSpans(
            node: node,
            language: session.flow.language,
            variableLookup: { pkg, name in
                session.packageVariableValue(
                    name,
                    packageKey: pkg ?? packageContext?.packageKey,
                    offeringKey: packageContext?.offeringKey
                )
            },
            fieldLookup: { name in session.stateStore.textFieldValue(for: name) },
            stateLookup: { name in session.stateStore.get(name).flatMap(ScreenTextView.stringifyStateValue) },
            answerLookup: { name in session.formattedAnswerValue(for: name) }
        )

        if !spans.isEmpty {
            let style = ScreenSurfaceStyle.parse(from: node)
            let baseSize = node.double("fontSize").map { CGFloat($0) }
            let textStyle = ScreenTypography.textStyle(from: node.string("style"))
            let baseWeight = node.int("fontWeight") ?? 400
            let design = ScreenTypography.fontDesign(from: node.string("fontDesign"))
            let family = node.string("fontFamily")
            let baseItalic = node.bool("italic") ?? false
            let baseColor = ScreenStyleParser.resolveColor(node.properties["color"], colorScheme: colorScheme) ?? .primary
            let align = ScreenTypography.textAlignment(from: node.string("align"))
            let tracking = CGFloat(node.double("letterSpacing") ?? 0)
            let tabular = node.string("numericVariant") == "tabular"
            let lineHeight = node.double("lineHeight").map { CGFloat($0) }
            let lineHeightMultiplier = node.double("lineHeightMultiplier").map { CGFloat($0) }
            let lines = node.int("lines")
            let truncation = node.string("truncation") ?? "ellipsis"
            let accessibilityLabel = node.string("accessibilityLabel")

            let referenceBaseSize = baseSize ?? ScreenTypography.defaultBasePointSize(for: textStyle)

            DynamicTypeScaledTextWrapper(
                baseSize: referenceBaseSize,
                hasExplicitSize: baseSize != nil,
                textStyle: textStyle,
                dynamicTypeSize: dynamicTypeSize
            ) { scaledSize in
                let scaleFactor = referenceBaseSize > 0 ? scaledSize / referenceBaseSize : 1.0
                let attributed = Self.buildAttributedString(
                    spans: spans,
                    baseSize: baseSize,
                    scaledBaseSize: scaledSize,
                    scaleFactor: scaleFactor,
                    baseWeight: baseWeight,
                    family: family,
                    design: design,
                    textStyle: textStyle,
                    baseItalic: baseItalic,
                    baseColor: baseColor,
                    colorScheme: colorScheme,
                    tabular: tabular, fonts: session.fonts
                )
                let linkTintColor = Self.resolvedLinkTintColor(
                    spans: spans,
                    baseColor: baseColor,
                    colorScheme: colorScheme
                )

                let spacing = ScreenTypography.lineSpacing(
                    scaledFontSize: scaledSize,
                    lineHeight: lineHeight,
                    lineHeightMultiplier: lineHeightMultiplier,
                    baseFontSize: referenceBaseSize,
                    weight: baseWeight,
                    family: family,
                    design: design, fonts: session.fonts, italic: baseItalic
                )
                let boxLineHeight = Self.resolvedBoxLineHeight(
                    spans: spans,
                    baseSize: baseSize,
                    scaledBaseSize: scaledSize,
                    scaleFactor: scaleFactor,
                    baseWeight: baseWeight,
                    family: family,
                    design: design,
                    textStyle: textStyle,
                    lineHeight: lineHeight,
                    lineHeightMultiplier: lineHeightMultiplier,
                    spacing: spacing, fonts: session.fonts, baseItalic: baseItalic
                )

                let baseText = Self.buildRichTextBase(attributed, tracking: tracking, tabular: tabular)
                let tintedText: AnyView = {
                    if let linkTintColor {
                        return AnyView(baseText.tint(linkTintColor))
                    }
                    return AnyView(baseText)
                }()

                let styled = tintedText
                    .lineSpacing(spacing)
                    .multilineTextAlignment(align)
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme?.lowercased() == "https", url.host != nil else {
                            return .discarded
                        }
                        Task { @MainActor in
                            await session.dispatchAction(
                                .object(["type": .string("openUrl"), "url": .string(url.absoluteString)]),
                                sourceNodeId: stableId
                            )
                        }
                        return .handled
                    })

                let limited: AnyView = {
                    guard let lines, lines > 0 else {
                        return AnyView(
                            styled
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                        )
                    }
                    if truncation == "clip" {
                        return AnyView(
                            styled
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxHeight: CGFloat(lines) * boxLineHeight, alignment: .top)
                                .clipped()
                        )
                    }
                    return AnyView(
                        styled
                            .lineLimit(lines)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                    )
                }()

                let labeled: AnyView = {
                    if let accessibilityLabel, !accessibilityLabel.isEmpty {
                        return AnyView(limited.accessibilityLabel(accessibilityLabel))
                    }
                    return limited
                }()

                labeled.screenSurface(style, contentAlignment: ScreenTypography.frameAlignment(for: align))
            }
        }
    }

    private static func buildRichTextBase(
        _ attributed: AttributedString,
        tracking: CGFloat,
        tabular: Bool
    ) -> Text {
        var baseText = Text(attributed).tracking(tracking)
        if tabular { baseText = baseText.monospacedDigit() }
        return baseText
    }

    static func resolvedScaledSpanSize(
        rawSpanSize: CGFloat?,
        baseSize: CGFloat?,
        scaledBaseSize: CGFloat,
        scaleFactor: CGFloat
    ) -> CGFloat? {
        if let rawSpanSize {
            return rawSpanSize * scaleFactor
        }
        return baseSize != nil ? scaledBaseSize : nil
    }

    static func resolvedBoxLineHeight(
        spans: [ResolvedRichTextSpan],
        baseSize: CGFloat?,
        scaledBaseSize: CGFloat,
        scaleFactor: CGFloat,
        baseWeight: Int,
        family: String?,
        design: Font.Design,
        textStyle: Font.TextStyle = .body,
        lineHeight: CGFloat?,
        lineHeightMultiplier: CGFloat?,
        spacing: CGFloat? = nil,
        fonts: ScreenFontSet = .empty,
        baseItalic: Bool = false
    ) -> CGFloat {
        let referenceBaseSize = baseSize ?? ScreenTypography.defaultBasePointSize(for: textStyle)
        let resolvedSpacing = spacing ?? ScreenTypography.lineSpacing(
            scaledFontSize: scaledBaseSize,
            lineHeight: lineHeight,
            lineHeightMultiplier: lineHeightMultiplier,
            baseFontSize: referenceBaseSize,
            weight: baseWeight,
            family: family,
            design: design, fonts: fonts, italic: baseItalic
        )
        let baseEffectiveLineHeight = ScreenTypography.naturalLineHeight(
            scaledFontSize: scaledBaseSize,
            weight: baseWeight,
            family: family,
            design: design, fonts: fonts, italic: baseItalic
        ) + resolvedSpacing
        let maxSpanNaturalLineHeight = spans.reduce(CGFloat(0)) { currentMax, span in
            let rawSpanSize = span.fontSize.map { CGFloat($0) }
            let effectiveSpanSize = Self.resolvedScaledSpanSize(
                rawSpanSize: rawSpanSize,
                baseSize: baseSize,
                scaledBaseSize: scaledBaseSize,
                scaleFactor: scaleFactor
            ) ?? scaledBaseSize
            let spanNatural = ScreenTypography.naturalLineHeight(
                scaledFontSize: effectiveSpanSize,
                weight: span.fontWeight ?? baseWeight,
                family: family,
                design: design, fonts: fonts, italic: span.italic ?? baseItalic
            )
            return max(currentMax, spanNatural)
        }
        return max(baseEffectiveLineHeight, maxSpanNaturalLineHeight + resolvedSpacing)
    }

    /// SwiftUI overrides `AttributedString.foregroundColor` on `.link` runs with `.tint` (system blue by default),
    /// so we resolve the link span's authored color (falling back to the base `RichText` color).
    static func resolvedLinkTintColor(
        spans: [ResolvedRichTextSpan],
        baseColor: Color,
        colorScheme: ColorScheme
    ) -> Color? {
        guard let firstLink = spans.first(where: { $0.linkURL != nil }) else {
            return nil
        }
        return ScreenStyleParser.resolveColor(firstLink.color, colorScheme: colorScheme) ?? baseColor
    }

    static func buildAttributedString(
        spans: [ResolvedRichTextSpan],
        baseSize: CGFloat?,
        scaledBaseSize: CGFloat,
        scaleFactor: CGFloat,
        baseWeight: Int,
        family: String?,
        design: Font.Design,
        textStyle: Font.TextStyle,
        baseItalic: Bool,
        baseColor: Color,
        colorScheme: ColorScheme,
        tabular: Bool = false,
        fonts: ScreenFontSet = .empty
    ) -> AttributedString {
        var combined = AttributedString()
        for span in spans {
            var part = AttributedString(span.text)
            let spanWeight = span.fontWeight ?? baseWeight
            let rawSpanSize = span.fontSize.map { CGFloat($0) }
            let scaledSpanSize = Self.resolvedScaledSpanSize(
                rawSpanSize: rawSpanSize,
                baseSize: baseSize,
                scaledBaseSize: scaledBaseSize,
                scaleFactor: scaleFactor
            )
            var font = ScreenTypography.resolvedFont(
                size: rawSpanSize ?? baseSize,
                weight: spanWeight,
                family: family,
                design: design,
                textStyle: textStyle,
                scaledSize: scaledSpanSize ?? scaledBaseSize,
                fonts: fonts, italic: span.italic ?? baseItalic
            )
            if tabular {
                font = font.monospacedDigit()
            }
            part.font = font
            part.foregroundColor = ScreenStyleParser.resolveColor(span.color, colorScheme: colorScheme) ?? baseColor
            if span.decoration == "underline" {
                part.underlineStyle = .single
            } else if span.decoration == "strikethrough" {
                part.strikethroughStyle = .single
            }
            if let linkURL = span.linkURL {
                part.link = linkURL
            }
            combined.append(part)
        }
        return combined
    }
}

// MARK: - Dynamic Type Scaling Wrapper

struct DynamicTypeScaledTextWrapper<Content: View>: View {
    @ScaledMetric private var scaledMetric: CGFloat
    private let baseSize: CGFloat
    private let hasExplicitSize: Bool
    private let dynamicTypeSize: DynamicTypeSize
    private let content: (CGFloat) -> Content

    init(
        baseSize: CGFloat,
        hasExplicitSize: Bool,
        textStyle: Font.TextStyle,
        dynamicTypeSize: DynamicTypeSize,
        @ViewBuilder content: @escaping (CGFloat) -> Content
    ) {
        self.baseSize = max(1, baseSize)
        self.hasExplicitSize = hasExplicitSize
        self.dynamicTypeSize = dynamicTypeSize
        self._scaledMetric = ScaledMetric(wrappedValue: max(1, baseSize), relativeTo: textStyle)
        self.content = content
    }

    var body: some View {
        content(max(1, scaledMetric))
    }
}
