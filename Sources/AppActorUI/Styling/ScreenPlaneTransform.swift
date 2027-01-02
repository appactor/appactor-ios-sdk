import SwiftUI
import AppActorScreens

enum ScreenStrokePattern: String, Sendable {
    case solid, dashed, dotted

    func stroke(width: CGFloat) -> StrokeStyle {
        switch self {
        case .solid: return StrokeStyle(lineWidth: width)
        case .dashed: return StrokeStyle(lineWidth: width, dash: [4 * width, 3 * width])
        case .dotted: return StrokeStyle(lineWidth: width, lineCap: .round, dash: [0.01, 2 * width])
        }
    }

    static func divider(_ node: ScreenNode) -> Self {
        node.string("borderStyle").flatMap(Self.init(rawValue:))
            ?? (node.bool("dashed") == true ? .dashed : .solid)
    }
}

struct ScreenPlaneTransform: Sendable, Equatable {
    let skewX: Double
    let skewY: Double
    let origin: UnitPoint

    init(_ node: ScreenNode? = nil, includeShear: Bool = true) {
        skewX = includeShear ? min(85, max(-85, node?.double("skewX") ?? 0)) : 0
        skewY = includeShear ? min(85, max(-85, node?.double("skewY") ?? 0)) : 0
        origin = Self.anchor(node?.string("transformOrigin"))
    }

    static func anchor(_ name: String?) -> UnitPoint {
        switch name {
        case "topLeft": return UnitPoint(x: 0, y: 0)
        case "top": return .top
        case "topRight": return UnitPoint(x: 1, y: 0)
        case "left": return UnitPoint(x: 0, y: 0.5)
        case "right": return UnitPoint(x: 1, y: 0.5)
        case "bottomLeft": return UnitPoint(x: 0, y: 1)
        case "bottom": return .bottom
        case "bottomRight": return UnitPoint(x: 1, y: 1)
        default: return .center
        }
    }

    // CSS skewX() skewY() applies Y first. Keep the physical pivot fixed.
    func shear(in size: CGSize) -> CGAffineTransform {
        let x = CGFloat(tan(skewX * .pi / 180))
        let y = CGFloat(tan(skewY * .pi / 180))
        let px = size.width * origin.x
        let py = size.height * origin.y
        return CGAffineTransform(a: 1 + x * y, b: y, c: x, d: 1,
                                 tx: -x * (y * px + py), ty: -y * px)
    }
}

struct ScreenShear: GeometryEffect {
    let plane: ScreenPlaneTransform

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(plane.shear(in: size))
    }
}
