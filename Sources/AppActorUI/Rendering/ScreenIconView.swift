import SwiftUI
import CoreGraphics
import Foundation
import AppActorScreens

// MARK: - SVG Path Parser (Full Command Set + Elliptical Arcs + .01 Dots)

enum SVGPathParser {
    /// Parses an SVG path `d` string supporting `M m L l H h V v C c S s Q q T t A a Z z`,
    /// implicit repeated commands, scientific notation, tight arc flags, and `.01` dot segments.
    static func parse(_ raw: String) -> CGPath {
        var scanner = Scanner(raw)
        let path = CGMutablePath()

        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastCubicControl: CGPoint?
        var lastQuadControl: CGPoint?
        var currentCommand: Character?

        while true {
            scanner.skipSeparators()
            if scanner.isAtEnd { break }

            if let cmd = scanner.peekCommand() {
                currentCommand = cmd
                scanner.advance()
            }

            guard let command = currentCommand else { break }

            switch command {
            case "M", "m":
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let point = command == "m"
                    ? CGPoint(x: current.x + x, y: current.y + y)
                    : CGPoint(x: x, y: y)
                path.move(to: point)
                current = point
                subpathStart = point
                lastCubicControl = nil
                lastQuadControl = nil
                // SVG spec: implicit pairs following M/m are treated as L/l.
                currentCommand = (command == "m") ? "l" : "L"

            case "L", "l":
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let point = command == "l"
                    ? CGPoint(x: current.x + x, y: current.y + y)
                    : CGPoint(x: x, y: y)
                path.addLine(to: point)
                current = point
                lastCubicControl = nil
                lastQuadControl = nil

            case "H", "h":
                guard let x = scanner.nextNumber() else { return path }
                let targetX = command == "h" ? current.x + x : x
                let point = CGPoint(x: targetX, y: current.y)
                path.addLine(to: point)
                current = point
                lastCubicControl = nil
                lastQuadControl = nil

            case "V", "v":
                guard let y = scanner.nextNumber() else { return path }
                let targetY = command == "v" ? current.y + y : y
                let point = CGPoint(x: current.x, y: targetY)
                path.addLine(to: point)
                current = point
                lastCubicControl = nil
                lastQuadControl = nil

            case "C", "c":
                guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                      let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let isRel = command == "c"
                let c1 = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = isRel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: end, control1: c1, control2: c2)
                current = end
                lastCubicControl = c2
                lastQuadControl = nil

            case "S", "s":
                guard let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let isRel = command == "s"
                let c1: CGPoint
                if let prev = lastCubicControl {
                    c1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    c1 = current
                }
                let c2 = isRel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: end, control1: c1, control2: c2)
                current = end
                lastCubicControl = c2
                lastQuadControl = nil

            case "Q", "q":
                guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let isRel = command == "q"
                let c1 = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: end, control: c1)
                current = end
                lastQuadControl = c1
                lastCubicControl = nil

            case "T", "t":
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let isRel = command == "t"
                let c1: CGPoint
                if let prev = lastQuadControl {
                    c1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    c1 = current
                }
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: end, control: c1)
                current = end
                lastQuadControl = c1
                lastCubicControl = nil

            case "A", "a":
                guard let rx = scanner.nextNumber(), let ry = scanner.nextNumber(),
                      let rotation = scanner.nextNumber(),
                      let largeArcFlag = scanner.nextFlag(),
                      let sweepFlag = scanner.nextFlag(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return path }
                let isRel = command == "a"
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                addEllipticalArc(
                    to: path,
                    from: current,
                    to: end,
                    rx: abs(rx),
                    ry: abs(ry),
                    xAxisRotationDegrees: rotation,
                    largeArc: largeArcFlag,
                    sweep: sweepFlag
                )
                current = end
                lastCubicControl = nil
                lastQuadControl = nil

            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
                lastCubicControl = nil
                lastQuadControl = nil
                currentCommand = nil

            default:
                return path
            }
        }

        return path
    }

    /// W3C SVG 1.1 Appendix F.6.5/F.6.6 endpoint-to-center elliptical arc conversion into cubic Beziers.
    private static func addEllipticalArc(
        to path: CGMutablePath,
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        xAxisRotationDegrees: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) {
        if p1.x == p2.x && p1.y == p2.y {
            return
        }
        if rawRx == 0 || rawRy == 0 {
            path.addLine(to: p2)
            return
        }

        var rx = rawRx
        var ry = rawRy
        let phi = xAxisRotationDegrees * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        // Step 1: Compute (x1', y1')
        let dx2 = (p1.x - p2.x) / 2.0
        let dy2 = (p1.y - p2.y) / 2.0
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        // Ensure radii are large enough
        let x1pSq = x1p * x1p
        let y1pSq = y1p * y1p
        var rxSq = rx * rx
        var rySq = ry * ry
        let lambda = x1pSq / rxSq + y1pSq / rySq
        if lambda > 1.0 {
            let factor = sqrt(lambda)
            rx *= factor
            ry *= factor
            rxSq = rx * rx
            rySq = ry * ry
        }

        // Step 2: Compute (cx', cy')
        let sign: CGFloat = (largeArc == sweep) ? -1.0 : 1.0
        let numerator = max(0, rxSq * rySq - rxSq * y1pSq - rySq * x1pSq)
        let denominator = max(1e-12, rxSq * y1pSq + rySq * x1pSq)
        let coef = sign * sqrt(numerator / denominator)
        let cxp = coef * ((rx * y1p) / ry)
        let cyp = coef * (-(ry * x1p) / rx)

        // Step 3: Compute (cx, cy)
        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2.0

        // Step 4: Compute start angle & delta angle
        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry

        let startAngle = angleBetween(ux: 1, uy: 0, vx: ux, vy: uy)
        var deltaAngle = angleBetween(ux: ux, uy: uy, vx: vx, vy: vy)

        if !sweep && deltaAngle > 0 {
            deltaAngle -= 2.0 * .pi
        } else if sweep && deltaAngle < 0 {
            deltaAngle += 2.0 * .pi
        }

        // Split arc into segments <= 90 degrees for high cubic Bezier fidelity.
        let segments = max(1, Int(ceil(abs(deltaAngle) / (.pi / 2.0))))
        let step = deltaAngle / CGFloat(segments)
        let alpha = (4.0 / 3.0) * tan(step / 4.0)

        var theta = startAngle
        for _ in 0..<segments {
            let nextTheta = theta + step
            let cos1 = cos(theta)
            let sin1 = sin(theta)
            let cos2 = cos(nextTheta)
            let sin2 = sin(nextTheta)

            let e1x = cos1 - alpha * sin1
            let e1y = sin1 + alpha * cos1
            let e2x = cos2 + alpha * sin2
            let e2y = sin2 - alpha * cos2

            let cp1 = CGPoint(
                x: cx + rx * (cosPhi * e1x) - ry * (sinPhi * e1y),
                y: cy + rx * (sinPhi * e1x) + ry * (cosPhi * e1y)
            )
            let cp2 = CGPoint(
                x: cx + rx * (cosPhi * e2x) - ry * (sinPhi * e2y),
                y: cy + rx * (sinPhi * e2x) + ry * (cosPhi * e2y)
            )
            let endPt = CGPoint(
                x: cx + rx * (cosPhi * cos2) - ry * (sinPhi * sin2),
                y: cy + rx * (sinPhi * cos2) + ry * (cosPhi * sin2)
            )
            path.addCurve(to: endPt, control1: cp1, control2: cp2)
            theta = nextTheta
        }
    }

    private static func angleBetween(ux: CGFloat, uy: CGFloat, vx: CGFloat, vy: CGFloat) -> CGFloat {
        let dot = ux * vx + uy * vy
        let len = max(1e-12, sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy)))
        let clamped = max(-1.0, min(1.0, dot / len))
        let angle = acos(clamped)
        return (ux * vy - uy * vx) < 0 ? -angle : angle
    }

    private struct Scanner {
        private let bytes: [UInt8]
        private var index: Int = 0

        init(_ raw: String) {
            self.bytes = Array(raw.utf8)
        }

        var isAtEnd: Bool { index >= bytes.count }

        mutating func advance() {
            index += 1
        }

        mutating func skipSeparators() {
            while index < bytes.count {
                let b = bytes[index]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2C { // space, tab, LF, CR, comma
                    index += 1
                } else {
                    break
                }
            }
        }

        func peekCommand() -> Character? {
            guard index < bytes.count else { return nil }
            let b = bytes[index]
            switch b {
            case 0x4D, 0x6D, // M m
                 0x4C, 0x6C, // L l
                 0x48, 0x68, // H h
                 0x56, 0x76, // V v
                 0x43, 0x63, // C c
                 0x53, 0x73, // S s
                 0x51, 0x71, // Q q
                 0x54, 0x74, // T t
                 0x41, 0x61, // A a
                 0x5A, 0x7A: // Z z
                return Character(UnicodeScalar(b))
            default:
                return nil
            }
        }

        /// Reads a single SVG arc flag (`0` or `1`) supporting tightly packed tokens like `102`.
        mutating func nextFlag() -> Bool? {
            skipSeparators()
            guard index < bytes.count else { return nil }
            let b = bytes[index]
            if b == 0x30 {
                index += 1
                return false
            }
            if b == 0x31 {
                index += 1
                return true
            }
            return nil
        }

        mutating func nextNumber() -> CGFloat? {
            skipSeparators()
            guard index < bytes.count else { return nil }
            let start = index

            if bytes[index] == 0x2B || bytes[index] == 0x2D { // + -
                index += 1
            }

            var hasDigits = false
            while index < bytes.count && isDigit(bytes[index]) {
                hasDigits = true
                index += 1
            }

            if index < bytes.count && bytes[index] == 0x2E { // .
                index += 1
                while index < bytes.count && isDigit(bytes[index]) {
                    hasDigits = true
                    index += 1
                }
            }

            guard hasDigits else {
                index = start
                return nil
            }

            if index < bytes.count && (bytes[index] == 0x65 || bytes[index] == 0x45) { // e E
                let expStart = index
                index += 1
                if index < bytes.count && (bytes[index] == 0x2B || bytes[index] == 0x2D) {
                    index += 1
                }
                var hasExpDigits = false
                while index < bytes.count && isDigit(bytes[index]) {
                    hasExpDigits = true
                    index += 1
                }
                if !hasExpDigits {
                    index = expStart
                }
            }

            guard let slice = String(bytes: bytes[start..<index], encoding: .ascii),
                  let value = Double(slice),
                  value.isFinite else {
                index = start
                return nil
            }
            return CGFloat(value)
        }

        private func isDigit(_ b: UInt8) -> Bool {
            b >= 0x30 && b <= 0x39
        }
    }
}

// MARK: - NSCache-Backed Parsed Path Cache

private final class CGPathBox {
    let path: CGPath
    init(_ path: CGPath) { self.path = path }
}

final class SVGPathCache: @unchecked Sendable {
    static let shared = SVGPathCache()

    private let cache = NSCache<NSString, CGPathBox>()

    init(countLimit: Int = 512) {
        cache.countLimit = countLimit
    }

    func path(for raw: String) -> CGPath {
        let key = raw as NSString
        if let hit = cache.object(forKey: key) {
            return hit.path
        }
        let parsed = SVGPathParser.parse(raw)
        cache.setObject(CGPathBox(parsed), forKey: key, cost: raw.utf8.count)
        return parsed
    }
}

// MARK: - Reusable Glyph Descriptor & SwiftUI Icon View

struct ScreenIconGlyph: Sendable, Equatable {
    let path: String
    let isFilled: Bool
    let viewBox: CGFloat
    let strokeWidth: CGFloat
    let strokeCap: CGLineCap
    let strokeJoin: CGLineJoin
    let autoMirror: Bool

    init(
        path: String,
        isFilled: Bool = false,
        viewBox: CGFloat = 24,
        strokeWidth: CGFloat = 2,
        strokeCap: CGLineCap = .round,
        strokeJoin: CGLineJoin = .round,
        autoMirror: Bool = false
    ) {
        self.path = path
        self.isFilled = isFilled
        self.viewBox = max(1, viewBox)
        self.strokeWidth = max(0, strokeWidth)
        self.strokeCap = strokeCap
        self.strokeJoin = strokeJoin
        self.autoMirror = autoMirror
    }

    static func parse(from dict: [String: JSONValue]) -> ScreenIconGlyph? {
        guard let rawPath = dict["path"]?.stringValue, !rawPath.isEmpty else {
            return nil
        }
        let drawing = dict["drawing"]?.stringValue ?? "stroke"
        let viewBox = CGFloat(dict["viewBox"]?.doubleValue ?? 24)
        let strokeWidth = CGFloat(dict["strokeWidth"]?.doubleValue ?? 2)
        let strokeCap = mapCap(dict["strokeCap"]?.stringValue)
        let strokeJoin = mapJoin(dict["strokeJoin"]?.stringValue)
        let autoMirror = dict["autoMirror"]?.boolValue ?? false

        return ScreenIconGlyph(
            path: rawPath,
            isFilled: drawing == "fill",
            viewBox: viewBox,
            strokeWidth: strokeWidth,
            strokeCap: strokeCap,
            strokeJoin: strokeJoin,
            autoMirror: autoMirror
        )
    }

    private static func mapCap(_ raw: String?) -> CGLineCap {
        switch raw {
        case "butt": return .butt
        case "square": return .square
        default: return .round
        }
    }

    private static func mapJoin(_ raw: String?) -> CGLineJoin {
        switch raw {
        case "miter": return .miter
        case "bevel": return .bevel
        default: return .round
        }
    }
}

struct ScreenIconView: View {
    let glyph: ScreenIconGlyph
    let size: CGFloat
    let color: Color
    let accessibilityLabel: String?
    let style: ScreenSurfaceStyle?

    @Environment(\.layoutDirection) private var layoutDirection

    init(
        glyph: ScreenIconGlyph,
        size: CGFloat = 24,
        color: Color = .primary,
        accessibilityLabel: String? = nil,
        style: ScreenSurfaceStyle? = nil
    ) {
        self.glyph = glyph
        self.size = max(1, size)
        self.color = color
        self.accessibilityLabel = accessibilityLabel
        self.style = style
    }

    var body: some View {
        let iconCanvas = Canvas { context, canvasSize in
            let cachedPath = SVGPathCache.shared.path(for: glyph.path)
            let boxSize = min(canvasSize.width, canvasSize.height)
            let scale = boxSize / max(1, glyph.viewBox)
            var transform = CGAffineTransform(scaleX: scale, y: scale)
            guard let scaled = cachedPath.copy(using: &transform) else { return }

            let swiftUIPath = Path(scaled)
            if glyph.isFilled {
                context.fill(swiftUIPath, with: .color(color))
            } else {
                context.stroke(
                    swiftUIPath,
                    with: .color(color),
                    style: StrokeStyle(
                        lineWidth: glyph.strokeWidth * scale,
                        lineCap: glyph.strokeCap,
                        lineJoin: glyph.strokeJoin
                    )
                )
            }
        }
        .frame(width: size, height: size)
        .scaleEffect(x: (glyph.autoMirror && layoutDirection == .rightToLeft) ? -1 : 1, y: 1)

        let wrapped: AnyView = {
            if let style {
                return AnyView(iconCanvas.screenSurface(style))
            }
            return AnyView(iconCanvas)
        }()

        if let accessibilityLabel, !accessibilityLabel.isEmpty {
            wrapped
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityAddTraits(.isImage)
        } else {
            wrapped.accessibilityHidden(true)
        }
    }
}

struct ScreenIconNodeView: View {
    let node: ScreenNode
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let glyph = ScreenIconGlyph.parse(from: node.properties) {
            let size = CGFloat(node.double("size") ?? 24)
            let color = ScreenStyleParser.resolveColor(node.properties["color"], colorScheme: colorScheme) ?? .primary
            let style = ScreenSurfaceStyle.parse(from: node)
            ScreenIconView(
                glyph: glyph,
                size: size,
                color: color,
                accessibilityLabel: node.string("accessibilityLabel"),
                style: style
            )
        }
    }
}
