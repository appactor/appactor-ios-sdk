import SwiftUI
import CoreGraphics
import AppActorScreens

// MARK: - Color Parsing & Adaptive Resolution

enum ScreenStyleParser {
    /// Parses `#RRGGBBAA` (canonical), `#RRGGBB`, or `#RGB` hex strings into sRGB `Color`.
    static func parseHexColor(_ raw: String) -> Color? {
        guard let rgba = parseHexRGBA(raw) else { return nil }
        return Color(.sRGB, red: rgba.r, green: rgba.g, blue: rgba.b, opacity: rgba.a)
    }

    /// Parses hex strings into normalized `(r, g, b, a)` components (`0...1`) for cross-platform testing.
    static func parseHexRGBA(_ raw: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard let value = UInt64(hex, radix: 16) else { return nil }

        switch hex.count {
        case 8: // RRGGBBAA (canonical)
            return (
                r: Double((value >> 24) & 0xFF) / 255.0,
                g: Double((value >> 16) & 0xFF) / 255.0,
                b: Double((value >> 8) & 0xFF) / 255.0,
                a: Double(value & 0xFF) / 255.0
            )
        case 6: // RRGGBB
            return (
                r: Double((value >> 16) & 0xFF) / 255.0,
                g: Double((value >> 8) & 0xFF) / 255.0,
                b: Double(value & 0xFF) / 255.0,
                a: 1.0
            )
        case 3: // RGB
            let r = (value >> 8) & 0xF
            let g = (value >> 4) & 0xF
            let b = value & 0xF
            return (
                r: Double((r << 4) | r) / 255.0,
                g: Double((g << 4) | g) / 255.0,
                b: Double((b << 4) | b) / 255.0,
                a: 1.0
            )
        default:
            return nil
        }
    }

    /// Resolves a canonical adaptive color object (`{ light, dark, opacity? }`) or bare hex string.
    static func resolveHex(from value: JSONValue?, colorScheme: ColorScheme) -> String? {
        guard let pair = value?.adaptiveHexPairValue else { return nil }
        return colorScheme == .dark ? pair.dark : pair.light
    }

    /// Resolves a canonical adaptive color object or bare hex string into normalized RGBA components.
    /// `light`/`dark` `#RRGGBBAA` hex values already include resolved token `opacity`.
    static func resolveRGBA(_ value: JSONValue?, colorScheme: ColorScheme) -> (r: Double, g: Double, b: Double, a: Double)? {
        guard let hex = resolveHex(from: value, colorScheme: colorScheme) else {
            return nil
        }
        return parseHexRGBA(hex)
    }

    /// Resolves a canonical adaptive color object or bare hex string into a SwiftUI `Color`.
    static func resolveColor(_ value: JSONValue?, colorScheme: ColorScheme) -> Color? {
        guard let rgba = resolveRGBA(value, colorScheme: colorScheme) else {
            return nil
        }
        return Color(.sRGB, red: rgba.r, green: rgba.g, blue: rgba.b, opacity: rgba.a)
    }

    static func resolveColor(_ pair: AdaptiveHexPair?, colorScheme: ColorScheme) -> Color? {
        guard let pair else { return nil }
        return parseHexColor(colorScheme == .dark ? pair.dark : pair.light)
    }

    /// Maps `blurStyle` values to SwiftUI `Material`.
    static func blurMaterial(for style: ScreenBlurStyle) -> Material? {
        switch style {
        case .none: return nil
        case .ultraThin: return .ultraThinMaterial
        case .thin: return .thinMaterial
        case .regular: return .regularMaterial
        case .thick: return .thickMaterial
        case .ultraThick: return .ultraThickMaterial
        }
    }

    /// Maps DSL 9-point alignment tokens (`topLeading` .. `bottomTrailing`) to SwiftUI `Alignment`.
    static func alignment(from raw: String?, default fallback: Alignment = .topLeading) -> Alignment {
        switch raw {
        case "topLeading": return .topLeading
        case "top": return .top
        case "topTrailing": return .topTrailing
        case "leading": return .leading
        case "center": return .center
        case "trailing": return .trailing
        case "bottomLeading": return .bottomLeading
        case "bottom": return .bottom
        case "bottomTrailing": return .bottomTrailing
        default: return fallback
        }
    }
}

// MARK: - Typed Box & Surface Style Descriptors

struct ScreenEdgeInsets: Sendable, Equatable {
    let top: CGFloat
    let leading: CGFloat
    let trailing: CGFloat
    let bottom: CGFloat

    static let zero = ScreenEdgeInsets(top: 0, leading: 0, trailing: 0, bottom: 0)

    init(top: CGFloat = 0, leading: CGFloat = 0, trailing: CGFloat = 0, bottom: CGFloat = 0) {
        self.top = top
        self.leading = leading
        self.trailing = trailing
        self.bottom = bottom
    }

    var isZero: Bool {
        top == 0 && leading == 0 && trailing == 0 && bottom == 0
    }

    var swiftUIInsets: EdgeInsets {
        EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: trailing)
    }

    static func parse(from properties: [String: JSONValue]) -> ScreenEdgeInsets {
        if let obj = properties["padding"]?.objectValue {
            return ScreenEdgeInsets(
                top: CGFloat(max(0, obj["top"]?.doubleValue ?? 0)),
                leading: CGFloat(max(0, obj["leading"]?.doubleValue ?? 0)),
                trailing: CGFloat(max(0, obj["trailing"]?.doubleValue ?? 0)),
                bottom: CGFloat(max(0, obj["bottom"]?.doubleValue ?? 0))
            )
        }
        let all = properties["padding"]?.doubleValue ?? 0
        let h = properties["paddingHorizontal"]?.doubleValue ?? all
        let v = properties["paddingVertical"]?.doubleValue ?? all
        return ScreenEdgeInsets(
            top: CGFloat(max(0, properties["paddingTop"]?.doubleValue ?? v)),
            leading: CGFloat(max(0, properties["paddingLeading"]?.doubleValue ?? h)),
            trailing: CGFloat(max(0, properties["paddingTrailing"]?.doubleValue ?? h)),
            bottom: CGFloat(max(0, properties["paddingBottom"]?.doubleValue ?? v))
        )
    }
}

struct ScreenCornerRadii: Sendable, Equatable {
    let topLeading: CGFloat
    let topTrailing: CGFloat
    let bottomLeading: CGFloat
    let bottomTrailing: CGFloat

    static let zero = ScreenCornerRadii(topLeading: 0, topTrailing: 0, bottomLeading: 0, bottomTrailing: 0)

    init(topLeading: CGFloat = 0, topTrailing: CGFloat = 0, bottomLeading: CGFloat = 0, bottomTrailing: CGFloat = 0) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
        self.bottomTrailing = bottomTrailing
    }

    var isZero: Bool {
        topLeading == 0 && topTrailing == 0 && bottomLeading == 0 && bottomTrailing == 0
    }

    static func parse(from properties: [String: JSONValue]) -> ScreenCornerRadii {
        if let obj = properties["cornerRadius"]?.objectValue {
            return ScreenCornerRadii(
                topLeading: CGFloat(max(0, obj["topLeading"]?.doubleValue ?? 0)),
                topTrailing: CGFloat(max(0, obj["topTrailing"]?.doubleValue ?? 0)),
                bottomLeading: CGFloat(max(0, obj["bottomLeading"]?.doubleValue ?? 0)),
                bottomTrailing: CGFloat(max(0, obj["bottomTrailing"]?.doubleValue ?? 0))
            )
        }
        let all = properties["cornerRadius"]?.doubleValue ?? 0
        let top = properties["cornerRadiusTop"]?.doubleValue ?? all
        let bottom = properties["cornerRadiusBottom"]?.doubleValue ?? all
        return ScreenCornerRadii(
            topLeading: CGFloat(max(0, properties["cornerRadiusTopLeading"]?.doubleValue ?? top)),
            topTrailing: CGFloat(max(0, properties["cornerRadiusTopTrailing"]?.doubleValue ?? top)),
            bottomLeading: CGFloat(max(0, properties["cornerRadiusBottomLeading"]?.doubleValue ?? bottom)),
            bottomTrailing: CGFloat(max(0, properties["cornerRadiusBottomTrailing"]?.doubleValue ?? bottom))
        )
    }
}

struct ScreenBorderStyle: Sendable, Equatable {
    let width: CGFloat
    let color: JSONValue?
    var pattern: ScreenStrokePattern = .solid

    static func parse(from properties: [String: JSONValue]) -> ScreenBorderStyle? {
        if let obj = properties["border"]?.objectValue,
           let width = obj["width"]?.doubleValue, width > 0 {
            let name = obj["style"]?.stringValue ?? properties["borderStyle"]?.stringValue
            return ScreenBorderStyle(width: CGFloat(width), color: obj["color"],
                                     pattern: name.flatMap(ScreenStrokePattern.init(rawValue:)) ?? .solid)
        }
        if let width = properties["borderWidth"]?.doubleValue, width > 0 {
            return ScreenBorderStyle(width: CGFloat(width), color: properties["borderColor"],
                                     pattern: properties["borderStyle"]?.stringValue.flatMap(ScreenStrokePattern.init(rawValue:)) ?? .solid)
        }
        return nil
    }
}

struct ScreenShadowStyle: Sendable, Equatable {
    let color: JSONValue?
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat

    static func parsePrimary(from properties: [String: JSONValue]) -> ScreenShadowStyle? {
        parseObject(properties["shadow"])
    }

    static func parseSecondary(from properties: [String: JSONValue]) -> ScreenShadowStyle? {
        parseObject(properties["shadow2"])
    }

    private static func parseObject(_ value: JSONValue?) -> ScreenShadowStyle? {
        guard let obj = value?.objectValue,
              let radius = obj["radius"]?.doubleValue,
              radius >= 0 else {
            return nil
        }
        let offset = obj["offset"]?.objectValue
        return ScreenShadowStyle(
            color: obj["color"],
            radius: CGFloat(radius),
            x: CGFloat(offset?["x"]?.doubleValue ?? 0),
            y: CGFloat(offset?["y"]?.doubleValue ?? 0)
        )
    }
}

enum ScreenBlurStyle: String, Sendable, Equatable {
    case none
    case ultraThin
    case thin
    case regular
    case thick
    case ultraThick

    static func parse(from raw: String?) -> ScreenBlurStyle {
        guard let raw else { return .none }
        return ScreenBlurStyle(rawValue: raw) ?? .none
    }
}

enum ScreenClipShape: String, Sendable, Equatable {
    case circle
    case capsule
    case roundedRect

    static func parse(from raw: String?) -> ScreenClipShape? {
        guard let raw else { return nil }
        return ScreenClipShape(rawValue: raw)
    }
}

struct ScreenGradientSpec: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case linear
        case radial
        case conic
    }

    let kind: Kind
    let colors: [JSONValue]
    let locations: [Double]?
    let start: CGPoint
    let end: CGPoint
    let center: CGPoint
    let angleDegrees: Double

    static func parse(from value: JSONValue?) -> ScreenGradientSpec? {
        guard let obj = value?.objectValue,
              let colorValues = obj["colors"]?.arrayValue,
              !colorValues.isEmpty else {
            return nil
        }
        let typeRaw = obj["type"]?.stringValue ?? obj["gradientType"]?.stringValue ?? "LinearGradient"
        let locations: [Double]? = obj["locations"]?.arrayValue?.compactMap(\.doubleValue)
        let validLocations = (locations?.count == colorValues.count) ? locations : nil

        switch typeRaw {
        case "RadialGradient", "radial":
            let center = parsePoint(obj["center"]) ?? CGPoint(x: 0.5, y: 0.5)
            return ScreenGradientSpec(
                kind: .radial,
                colors: colorValues,
                locations: validLocations,
                start: .zero,
                end: .zero,
                center: center,
                angleDegrees: 0
            )
        case "ConicGradient", "conic":
            let center = parsePoint(obj["center"]) ?? CGPoint(x: 0.5, y: 0.5)
            let angle = obj["angle"]?.doubleValue ?? 0
            return ScreenGradientSpec(
                kind: .conic,
                colors: colorValues,
                locations: validLocations,
                start: .zero,
                end: .zero,
                center: center,
                angleDegrees: angle
            )
        default:
            let (start, end) = resolveLinearPoints(from: obj)
            return ScreenGradientSpec(
                kind: .linear,
                colors: colorValues,
                locations: validLocations,
                start: start,
                end: end,
                center: CGPoint(x: 0.5, y: 0.5),
                angleDegrees: 0
            )
        }
    }

    private static func resolveLinearPoints(from obj: [String: JSONValue]) -> (CGPoint, CGPoint) {
        if let start = parsePoint(obj["start"]), let end = parsePoint(obj["end"]) {
            return (start, end)
        }
        switch obj["direction"]?.stringValue ?? "vertical" {
        case "horizontal":
            return (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
        case "diagonal":
            return (CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1))
        default:
            return (CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1))
        }
    }

    private static func parsePoint(_ value: JSONValue?) -> CGPoint? {
        guard let obj = value?.objectValue,
              let x = obj["x"]?.doubleValue,
              let y = obj["y"]?.doubleValue else {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    /// Computes CSS `radial-gradient(circle at cx cy, ...)` farthest-corner radius in points.
    func radialEndRadius(in size: CGSize) -> CGFloat {
        let cx = size.width * center.x
        let cy = size.height * center.y
        let dx = max(cx, size.width - cx)
        let dy = max(cy, size.height - cy)
        return max(1, hypot(dx, dy))
    }

    /// Aligns CSS/Android conic 0° (12 o'clock) with SwiftUI `AngularGradient` 0° (3 o'clock).
    var conicStartAngleDegrees: Double {
        angleDegrees - 90
    }

    func gradientStops(colorScheme: ColorScheme) -> [Gradient.Stop] {
        let resolved = colors.compactMap { ScreenStyleParser.resolveColor($0, colorScheme: colorScheme) }
        guard !resolved.isEmpty else { return [] }
        if let locations, locations.count == resolved.count {
            return zip(resolved, locations).map { Gradient.Stop(color: $0, location: CGFloat(max(0, min(1, $1)))) }
        }
        guard resolved.count > 1 else {
            return [Gradient.Stop(color: resolved[0], location: 0), Gradient.Stop(color: resolved[0], location: 1)]
        }
        return resolved.enumerated().map { idx, color in
            Gradient.Stop(color: color, location: CGFloat(idx) / CGFloat(resolved.count - 1))
        }
    }
}

enum ScreenImagePosition: Sendable, Equatable {
    case preset(String)
    case focalPoint(x: Double, y: Double)

    static let center = ScreenImagePosition.preset("center")

    static func parse(from value: JSONValue?) -> ScreenImagePosition {
        guard let value else { return .center }
        if let raw = value.stringValue {
            switch raw {
            case "top", "bottom", "leading", "trailing", "center":
                return .preset(raw)
            default:
                return .center
            }
        }
        if let obj = value.objectValue,
           let rawX = obj["x"]?.doubleValue,
           let rawY = obj["y"]?.doubleValue,
           rawX.isFinite, rawY.isFinite {
            let clampedX = min(1.0, max(0.0, rawX))
            let clampedY = min(1.0, max(0.0, rawY))
            return .focalPoint(x: clampedX, y: clampedY)
        }
        return .center
    }
}

struct ScreenBackgroundImageSpec: Sendable, Equatable {
    let source: String
    let contentMode: String
    let position: ScreenImagePosition

    init(source: String, contentMode: String = "cover", position: ScreenImagePosition = .center) {
        self.source = source
        self.contentMode = contentMode
        self.position = position
    }

    static func parse(from value: JSONValue?) -> ScreenBackgroundImageSpec? {
        guard let obj = value?.objectValue,
              let source = obj["source"]?.stringValue,
              !source.isEmpty else {
            return nil
        }
        return ScreenBackgroundImageSpec(
            source: source,
            contentMode: obj["contentMode"]?.stringValue ?? "cover",
            position: ScreenImagePosition.parse(from: obj["position"])
        )
    }
}

struct ScreenBackgroundSpec: Sendable, Equatable {
    let color: JSONValue?
    let gradient: ScreenGradientSpec?
    let image: ScreenBackgroundImageSpec?

    var hasPaint: Bool {
        color != nil || gradient != nil || image != nil
    }

    static func parse(from value: JSONValue?) -> ScreenBackgroundSpec? {
        guard let obj = value?.objectValue else { return nil }
        let color = obj["color"].flatMap { $0 == .null ? nil : $0 }
        let gradient = ScreenGradientSpec.parse(from: obj["gradient"])
        let image = ScreenBackgroundImageSpec.parse(from: obj["image"])
        guard color != nil || gradient != nil || image != nil else { return nil }
        return ScreenBackgroundSpec(color: color, gradient: gradient, image: image)
    }
}

struct ScreenSurfaceStyle: Sendable, Equatable {
    let padding: ScreenEdgeInsets
    let safeTop: Bool
    let safeBottom: Bool
    let cornerRadius: ScreenCornerRadii
    let border: ScreenBorderStyle?
    let shadow: ScreenShadowStyle?
    let shadow2: ScreenShadowStyle?
    let blurStyle: ScreenBlurStyle
    let background: ScreenBackgroundSpec?
    let opacity: Double
    let clip: Bool
    let clipShape: ScreenClipShape?
    let width: CGFloat?
    let height: CGFloat?
    let minWidth: CGFloat?
    let maxWidth: CGFloat?
    let minHeight: CGFloat?
    let maxHeight: CGFloat?
    let aspectRatio: CGFloat?
    let fillsWidth: Bool
    let fillsHeight: Bool
    let flex: Int?
    let offsetX: CGFloat
    let offsetY: CGFloat
    let rotation: Double
    let rotateX: Double
    let plane: ScreenPlaneTransform
    let rotateY: Double
    let reveal: Double
    let revealFrom: String
    let testTag: String?

    static func parse(from node: ScreenNode) -> ScreenSurfaceStyle {
        let props = node.properties
        let offset = props["offset"]?.objectValue
        let safeArea = props["safeArea"]?.objectValue
        return ScreenSurfaceStyle(
            padding: ScreenEdgeInsets.parse(from: props),
            safeTop: safeArea?["top"]?.boolValue ?? false,
            safeBottom: safeArea?["bottom"]?.boolValue ?? false,
            cornerRadius: ScreenCornerRadii.parse(from: props),
            border: ScreenBorderStyle.parse(from: props),
            shadow: ScreenShadowStyle.parsePrimary(from: props),
            shadow2: ScreenShadowStyle.parseSecondary(from: props),
            blurStyle: ScreenBlurStyle.parse(from: props["blurStyle"]?.stringValue),
            background: ScreenBackgroundSpec.parse(from: props["background"]),
            opacity: max(0, min(1, props["opacity"]?.doubleValue ?? 1.0)),
            clip: props["clip"]?.boolValue ?? false,
            clipShape: ScreenClipShape.parse(from: props["clipShape"]?.stringValue),
            width: props["width"]?.doubleValue.map { CGFloat($0) },
            height: props["height"]?.doubleValue.map { CGFloat($0) },
            minWidth: props["minWidth"]?.doubleValue.map { CGFloat($0) },
            maxWidth: props["maxWidth"]?.doubleValue.map { CGFloat($0) },
            minHeight: props["minHeight"]?.doubleValue.map { CGFloat($0) },
            maxHeight: props["maxHeight"]?.doubleValue.map { CGFloat($0) },
            aspectRatio: props["aspectRatio"]?.doubleValue.map { CGFloat($0) },
            fillsWidth: node.fillsWidth,
            fillsHeight: node.fillsHeight,
            flex: node.int("flex"),
            offsetX: CGFloat(offset?["x"]?.doubleValue ?? props["offsetX"]?.doubleValue ?? 0),
            offsetY: CGFloat(offset?["y"]?.doubleValue ?? props["offsetY"]?.doubleValue ?? 0),
            rotation: props["rotation"]?.doubleValue ?? 0,
            rotateX: props["rotateX"]?.doubleValue ?? 0,
            plane: ScreenPlaneTransform(node),
            rotateY: props["rotateY"]?.doubleValue ?? 0,
            reveal: max(0, min(1, props["reveal"]?.doubleValue ?? 1.0)),
            revealFrom: props["revealFrom"]?.stringValue ?? "leading",
            testTag: props["testTag"]?.stringValue
        )
    }

    var hasSurfaceLayer: Bool {
        (background?.hasPaint == true) || blurStyle != .none
    }

    var hasAnyClip: Bool {
        clip || clipShape != nil
    }

    func overriding(
        padding: ScreenEdgeInsets? = nil,
        background: ScreenBackgroundSpec? = nil,
        replaceBackground: Bool = false,
        border: ScreenBorderStyle? = nil,
        replaceBorder: Bool = false
    ) -> ScreenSurfaceStyle {
        ScreenSurfaceStyle(
            padding: padding ?? self.padding,
            safeTop: safeTop,
            safeBottom: safeBottom,
            cornerRadius: cornerRadius,
            border: replaceBorder ? border : self.border,
            shadow: shadow,
            shadow2: shadow2,
            blurStyle: blurStyle,
            background: replaceBackground ? background : self.background,
            opacity: opacity,
            clip: clip,
            clipShape: clipShape,
            width: width,
            height: height,
            minWidth: minWidth,
            maxWidth: maxWidth,
            minHeight: minHeight,
            maxHeight: maxHeight,
            aspectRatio: aspectRatio,
            fillsWidth: fillsWidth,
            fillsHeight: fillsHeight,
            flex: flex,
            offsetX: offsetX,
            offsetY: offsetY,
            rotation: rotation,
            rotateX: rotateX,
            plane: plane,
            rotateY: rotateY,
            reveal: reveal,
            revealFrom: revealFrom,
            testTag: testTag
        )
    }
}
