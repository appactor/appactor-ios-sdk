import SwiftUI
import CoreGraphics
import AppActorScreens

// MARK: - Shapes (iOS 16+ safe per-corner radii with RTL mirroring)

struct ScreenRoundedCornersShape: InsettableShape {
    let radii: ScreenCornerRadii
    let layoutDirection: LayoutDirection
    var insetAmount: CGFloat = 0

    init(radii: ScreenCornerRadii, layoutDirection: LayoutDirection = .leftToRight, insetAmount: CGFloat = 0) {
        self.radii = radii
        self.layoutDirection = layoutDirection
        self.insetAmount = insetAmount
    }

    func inset(by amount: CGFloat) -> ScreenRoundedCornersShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let insetRect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard insetRect.width > 0, insetRect.height > 0 else { return Path() }
        let isRTL = layoutDirection == .rightToLeft
        let rawTL = max(0, (isRTL ? radii.topTrailing : radii.topLeading) - insetAmount)
        let rawTR = max(0, (isRTL ? radii.topLeading : radii.topTrailing) - insetAmount)
        let rawBL = max(0, (isRTL ? radii.bottomTrailing : radii.bottomLeading) - insetAmount)
        let rawBR = max(0, (isRTL ? radii.bottomLeading : radii.bottomTrailing) - insetAmount)
        let (tl, tr, bl, br) = Self.resolvedCornerRadii(tl: rawTL, tr: rawTR, bl: rawBL, br: rawBR, in: insetRect)

        var path = Path()
        path.move(to: CGPoint(x: insetRect.minX + tl, y: insetRect.minY))
        path.addLine(to: CGPoint(x: insetRect.maxX - tr, y: insetRect.minY))
        if tr > 0 {
            path.addArc(
                center: CGPoint(x: insetRect.maxX - tr, y: insetRect.minY + tr),
                radius: tr,
                startAngle: .degrees(-90),
                endAngle: .degrees(0),
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: insetRect.maxX, y: insetRect.maxY - br))
        if br > 0 {
            path.addArc(
                center: CGPoint(x: insetRect.maxX - br, y: insetRect.maxY - br),
                radius: br,
                startAngle: .degrees(0),
                endAngle: .degrees(90),
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: insetRect.minX + bl, y: insetRect.maxY))
        if bl > 0 {
            path.addArc(
                center: CGPoint(x: insetRect.minX + bl, y: insetRect.maxY - bl),
                radius: bl,
                startAngle: .degrees(90),
                endAngle: .degrees(180),
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: insetRect.minX, y: insetRect.minY + tl))
        if tl > 0 {
            path.addArc(
                center: CGPoint(x: insetRect.minX + tl, y: insetRect.minY + tl),
                radius: tl,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
        }
        path.closeSubpath()
        return path
    }

    /// CSS Borders Level 3 / Jetpack Compose proportional corner-radius scaling:
    /// scales radii together only when two adjacent corners on the same edge exceed
    /// that edge's length, preserving asymmetric single-corner radii (e.g. a 22pt
    /// badge with 16pt topTrailing and 18pt bottomLeading).
    static func resolvedCornerRadii(
        tl: CGFloat,
        tr: CGFloat,
        bl: CGFloat,
        br: CGFloat,
        in rect: CGRect
    ) -> (tl: CGFloat, tr: CGFloat, bl: CGFloat, br: CGFloat) {
        let cTL = max(0, tl)
        let cTR = max(0, tr)
        let cBL = max(0, bl)
        let cBR = max(0, br)
        var factor: CGFloat = 1
        if cTL + cTR > 0 { factor = min(factor, rect.width / (cTL + cTR)) }
        if cBL + cBR > 0 { factor = min(factor, rect.width / (cBL + cBR)) }
        if cTL + cBL > 0 { factor = min(factor, rect.height / (cTL + cBL)) }
        if cTR + cBR > 0 { factor = min(factor, rect.height / (cTR + cBR)) }
        let scale = max(0, min(1, factor))
        return (cTL * scale, cTR * scale, cBL * scale, cBR * scale)
    }
}

struct ScreenAnyShape: InsettableShape {
    private let pathBuilder: @Sendable (CGRect, CGFloat) -> Path
    var insetAmount: CGFloat = 0

    init(_ clipShape: ScreenClipShape?, cornerRadius: ScreenCornerRadii, layoutDirection: LayoutDirection) {
        switch clipShape {
        case .circle:
            self.pathBuilder = { rect, inset in Circle().inset(by: inset).path(in: rect) }
        case .capsule:
            self.pathBuilder = { rect, inset in Capsule(style: .continuous).inset(by: inset).path(in: rect) }
        case .roundedRect, .none:
            self.pathBuilder = { rect, inset in
                ScreenRoundedCornersShape(radii: cornerRadius, layoutDirection: layoutDirection, insetAmount: inset).path(in: rect)
            }
        }
    }

    func inset(by amount: CGFloat) -> ScreenAnyShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        pathBuilder(rect, insetAmount)
    }
}

// MARK: - Background View

struct ScreenBackgroundLayer: View {
    let spec: ScreenBackgroundSpec?
    let blurStyle: ScreenBlurStyle
    let shape: ScreenAnyShape
    @Environment(\.colorScheme) private var colorScheme

    init(spec: ScreenBackgroundSpec?, blurStyle: ScreenBlurStyle = .none, shape: ScreenAnyShape) {
        self.spec = spec
        self.blurStyle = blurStyle
        self.shape = shape
    }

    var body: some View {
        ZStack {
            if let material = ScreenStyleParser.blurMaterial(for: blurStyle) {
                shape.fill(material)
            }
            if let gradient = spec?.gradient {
                gradientView(gradient)
                    .clipShape(shape)
            } else if let color = ScreenStyleParser.resolveColor(spec?.color, colorScheme: colorScheme) {
                shape.fill(color)
            }
            if let bgImage = spec?.image {
                GeometryReader { proxy in
                    ScreenAsyncStaticImage(
                        urlString: bgImage.source,
                        contentMode: bgImage.contentMode,
                        position: bgImage.position,
                        targetPointSize: proxy.size
                    ) {
                        Color.clear
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipShape(shape)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func gradientView(_ gradient: ScreenGradientSpec) -> some View {
        let stops = gradient.gradientStops(colorScheme: colorScheme)
        switch gradient.kind {
        case .linear:
            LinearGradient(
                stops: stops,
                startPoint: UnitPoint(x: gradient.start.x, y: gradient.start.y),
                endPoint: UnitPoint(x: gradient.end.x, y: gradient.end.y)
            )
        case .radial:
            GeometryReader { proxy in
                RadialGradient(
                    stops: stops,
                    center: UnitPoint(x: gradient.center.x, y: gradient.center.y),
                    startRadius: 0,
                    endRadius: gradient.radialEndRadius(in: proxy.size)
                )
            }
        case .conic:
            AngularGradient(
                stops: stops,
                center: UnitPoint(x: gradient.center.x, y: gradient.center.y),
                angle: .degrees(gradient.conicStartAngleDegrees)
            )
        }
    }
}

// MARK: - Stretch Propagation Environment Keys

private struct ScreenStretchedHorizontallyKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct ScreenStretchedVerticallyKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct ScreenSafeAreaInsetsKey: EnvironmentKey {
    static let defaultValue: EdgeInsets = EdgeInsets()
}

private struct ScreenFlexAxisKey: EnvironmentKey {
    static let defaultValue: Axis? = nil
}

extension EnvironmentValues {
    var screenStretchedHorizontally: Bool {
        get { self[ScreenStretchedHorizontallyKey.self] }
        set { self[ScreenStretchedHorizontallyKey.self] = newValue }
    }

    var screenStretchedVertically: Bool {
        get { self[ScreenStretchedVerticallyKey.self] }
        set { self[ScreenStretchedVerticallyKey.self] = newValue }
    }

    /// Available unclaimed device safe-area insets for inner elements opting into
    /// `safeTop="true"` / `safeBottom="true"` inside a full-bleed `ScreenBody`.
    var screenSafeAreaInsets: EdgeInsets {
        get { self[ScreenSafeAreaInsetsKey.self] }
        set { self[ScreenSafeAreaInsetsKey.self] = newValue }
    }

    /// Primary flex axis of the enclosing `FlexStackLayout` (`Row` or `Column`), or `nil` outside one.
    var screenFlexAxis: Axis? {
        get { self[ScreenFlexAxisKey.self] }
        set { self[ScreenFlexAxisKey.self] = newValue }
    }
}

// MARK: - Surface Modifier

struct ScreenSurfaceModifier: ViewModifier {
    let style: ScreenSurfaceStyle
    let sizeBeforePadding: Bool
    let contentAlignment: Alignment
    let applyOffset: Bool
    let deferEffects: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.screenStretchedHorizontally) private var stretchedHorizontally
    @Environment(\.screenStretchedVertically) private var stretchedVertically
    @Environment(\.screenSafeAreaInsets) private var screenSafeAreaInsets

    init(
        style: ScreenSurfaceStyle,
        sizeBeforePadding: Bool = false,
        contentAlignment: Alignment = .topLeading,
        applyOffset: Bool = true,
        deferEffects: Bool = false
    ) {
        self.style = style
        self.sizeBeforePadding = sizeBeforePadding
        self.contentAlignment = contentAlignment
        self.applyOffset = applyOffset
        self.deferEffects = deferEffects
    }

    func body(content: Content) -> some View {
        let shape = ScreenAnyShape(style.clipShape, cornerRadius: style.cornerRadius, layoutDirection: layoutDirection)
        let effectiveFillsWidth = style.fillsWidth || (stretchedHorizontally && style.width == nil)
        let effectiveFillsHeight = style.fillsHeight || (stretchedVertically && style.height == nil)
        let framed = framedContent(
            content,
            effectiveFillsWidth: effectiveFillsWidth,
            effectiveFillsHeight: effectiveFillsHeight
        )

        let clipped = framed
            .modifier(OptionalClipModifier(shouldClip: style.hasAnyClip, shape: shape))

        let decorated = clipped
            .background {
                ZStack {
                    if style.shadow != nil || style.shadow2 != nil {
                        ScreenOuterShadowsLayer(
                            primary: style.shadow,
                            secondary: style.shadow2,
                            shape: shape,
                            colorScheme: colorScheme
                        )
                    }
                    if style.hasSurfaceLayer {
                        ScreenBackgroundLayer(spec: style.background, blurStyle: style.blurStyle, shape: shape)
                    }
                }
            }
            .overlay {
                if let border = style.border,
                   let borderColor = ScreenStyleParser.resolveColor(border.color, colorScheme: colorScheme) {
                    shape.strokeBorder(borderColor, style: border.pattern.stroke(width: border.width))
                }
            }
            .screenSurfaceEffects(style, enabled: !deferEffects, applyOffset: applyOffset)

        if let testTag = style.testTag, !testTag.isEmpty {
            decorated.accessibilityIdentifier(testTag)
        } else {
            decorated
        }
    }

    @ViewBuilder
    private func framedContent(
        _ content: Content,
        effectiveFillsWidth: Bool,
        effectiveFillsHeight: Bool
    ) -> some View {
        let basePadding = style.padding.swiftUIInsets
        let effectivePadding = EdgeInsets(
            top: basePadding.top + (style.safeTop ? screenSafeAreaInsets.top : 0),
            leading: basePadding.leading,
            bottom: basePadding.bottom + (style.safeBottom ? screenSafeAreaInsets.bottom : 0),
            trailing: basePadding.trailing
        )
        let remainingSafeArea = EdgeInsets(
            top: style.safeTop ? 0 : screenSafeAreaInsets.top,
            leading: screenSafeAreaInsets.leading,
            bottom: style.safeBottom ? 0 : screenSafeAreaInsets.bottom,
            trailing: screenSafeAreaInsets.trailing
        )
        let isolated = content
            .environment(\.screenStretchedHorizontally, false)
            .environment(\.screenStretchedVertically, false)
            .environment(\.screenFlexAxis, nil)
            .environment(\.screenSafeAreaInsets, remainingSafeArea)
        if sizeBeforePadding {
            isolated
                .modifier(ScreenFrameModifier(
                    style: style,
                    effectiveFillsWidth: effectiveFillsWidth,
                    effectiveFillsHeight: effectiveFillsHeight,
                    contentAlignment: contentAlignment
                ))
                .padding(effectivePadding)
        } else {
            isolated
                .padding(effectivePadding)
                .modifier(ScreenFrameModifier(
                    style: style,
                    effectiveFillsWidth: effectiveFillsWidth,
                    effectiveFillsHeight: effectiveFillsHeight,
                    contentAlignment: contentAlignment
                ))
        }
    }
}

private struct ScreenFrameModifier: ViewModifier {
    let style: ScreenSurfaceStyle
    let effectiveFillsWidth: Bool
    let effectiveFillsHeight: Bool
    let contentAlignment: Alignment

    func body(content: Content) -> some View {
        let ratio = style.aspectRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let fixedWidth: CGFloat? = {
            if let w = style.width { return w }
            if let h = style.height, let ratio {
                return Self.clamp(h * ratio, min: style.minWidth, max: style.maxWidth)
            }
            return nil
        }()
        let fixedHeight: CGFloat? = {
            if let h = style.height { return h }
            if let w = style.width, let ratio {
                return Self.clamp(w / ratio, min: style.minHeight, max: style.maxHeight)
            }
            return nil
        }()
        let minW = fixedWidth == nil ? style.minWidth : nil
        let minH = fixedHeight == nil ? style.minHeight : nil
        let maxWCap = fixedWidth == nil ? style.maxWidth : nil
        let maxHCap = fixedHeight == nil ? style.maxHeight : nil
        let usesAspectRatioBox = ratio != nil && fixedWidth == nil && fixedHeight == nil

        content
            .frame(width: fixedWidth, height: fixedHeight, alignment: contentAlignment)
            .frame(
                minWidth: minW,
                maxWidth: (fixedWidth == nil && effectiveFillsWidth && !usesAspectRatioBox) ? .infinity : nil,
                minHeight: minH,
                maxHeight: (fixedHeight == nil && effectiveFillsHeight && !usesAspectRatioBox) ? .infinity : nil,
                alignment: contentAlignment
            )
            .modifier(OptionalAspectRatioBoxModifier(
                ratio: usesAspectRatioBox ? ratio : nil,
                alignment: contentAlignment
            ))
            .modifier(OptionalMaxSizeCapModifier(
                maxWidth: maxWCap,
                maxHeight: maxHCap,
                alignment: contentAlignment
            ))
    }

    private static func clamp(_ value: CGFloat, min minBound: CGFloat?, max maxBound: CGFloat?) -> CGFloat {
        var result = value
        if let maxBound, maxBound.isFinite, maxBound >= 0 {
            result = min(result, maxBound)
        }
        if let minBound, minBound.isFinite, minBound >= 0 {
            result = max(result, minBound)
        }
        return result
    }
}

private struct OptionalAspectRatioBoxModifier: ViewModifier {
    let ratio: CGFloat?
    let alignment: Alignment

    func body(content: Content) -> some View {
        if let ratio, ratio.isFinite, ratio > 0 {
            ScreenAspectRatioBoxLayout(ratio: ratio, alignment: alignment) {
                content
            }
        } else {
            content
        }
    }
}

struct ScreenAspectRatioBoxLayout: Layout {
    let ratio: CGFloat
    let alignment: Alignment

    init(ratio: CGFloat, alignment: Alignment = .center) {
        self.ratio = ratio
        self.alignment = alignment
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width.flatMap { $0.isFinite && $0 < 1_000_000 ? max(0, $0) : nil }
        let h = proposal.height.flatMap { $0.isFinite && $0 < 1_000_000 ? max(0, $0) : nil }
        if let w, let h {
            if h == 0 || w / h > ratio {
                return CGSize(width: h * ratio, height: h)
            }
            return CGSize(width: w, height: w / ratio)
        }
        if let w {
            return CGSize(width: w, height: w / ratio)
        }
        if let h {
            return CGSize(width: h * ratio, height: h)
        }
        guard let subview = subviews.first else { return .zero }
        let natural = subview.sizeThatFits(.unspecified)
        let targetW = max(max(0, natural.width), max(0, natural.height) * ratio)
        return CGSize(width: targetW, height: targetW / ratio)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let childProposal = ProposedViewSize(width: bounds.width, height: bounds.height)
        let childSize = subview.sizeThatFits(childProposal)
        let placedW = min(bounds.width, max(0, childSize.width.isFinite ? childSize.width : 0))
        let placedH = min(bounds.height, max(0, childSize.height.isFinite ? childSize.height : 0))
        let origin = alignedOrigin(in: bounds, width: placedW, height: placedH, alignment: alignment)
        subview.place(
            at: origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: placedW, height: placedH)
        )
    }
}

private struct OptionalMaxSizeCapModifier: ViewModifier {
    let maxWidth: CGFloat?
    let maxHeight: CGFloat?
    let alignment: Alignment

    func body(content: Content) -> some View {
        let validMaxW = maxWidth.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let validMaxH = maxHeight.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if validMaxW != nil || validMaxH != nil {
            ScreenMaxSizeCapLayout(maxWidth: validMaxW, maxHeight: validMaxH, alignment: alignment) {
                content
            }
        } else {
            content
        }
    }
}

/// Caps proposed and reported width/height without expanding hugging children up to the cap.
struct ScreenMaxSizeCapLayout: Layout {
    let maxWidth: CGFloat?
    let maxHeight: CGFloat?
    let alignment: Alignment

    init(maxWidth: CGFloat? = nil, maxHeight: CGFloat? = nil, alignment: Alignment = .topLeading) {
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.alignment = alignment
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cappedProposal = ProposedViewSize(
            width: capDimension(proposal.width, by: maxWidth),
            height: capDimension(proposal.height, by: maxHeight)
        )
        let size = subview.sizeThatFits(cappedProposal)
        return CGSize(
            width: capValue(size.width, by: maxWidth),
            height: capValue(size.height, by: maxHeight)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let cappedProposal = ProposedViewSize(
            width: capDimension(bounds.width, by: maxWidth),
            height: capDimension(bounds.height, by: maxHeight)
        )
        let childSize = subview.sizeThatFits(cappedProposal)
        let placedW = capValue(childSize.width, by: maxWidth)
        let placedH = capValue(childSize.height, by: maxHeight)
        let origin = alignedOrigin(in: bounds, width: placedW, height: placedH, alignment: alignment)
        subview.place(
            at: origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: placedW, height: placedH)
        )
    }

    private func capDimension(_ proposed: CGFloat?, by limit: CGFloat?) -> CGFloat? {
        guard let limit, limit.isFinite, limit >= 0 else { return proposed }
        guard let proposed, proposed.isFinite else { return limit }
        return min(proposed, limit)
    }

    private func capValue(_ value: CGFloat, by limit: CGFloat?) -> CGFloat {
        guard value.isFinite, value > 0 else { return 0 }
        guard let limit, limit.isFinite, limit >= 0 else { return value }
        return min(value, limit)
    }
}

private func alignedOrigin(in bounds: CGRect, width: CGFloat, height: CGFloat, alignment: Alignment) -> CGPoint {
    let x: CGFloat
    switch alignment.horizontal {
    case .center:
        x = bounds.midX - width / 2.0
    case .trailing:
        x = bounds.maxX - width
    default:
        x = bounds.minX
    }
    let y: CGFloat
    switch alignment.vertical {
    case .center:
        y = bounds.midY - height / 2.0
    case .bottom:
        y = bounds.maxY - height
    default:
        y = bounds.minY
    }
    return CGPoint(x: x, y: y)
}

private struct OptionalClipModifier: ViewModifier {
    let shouldClip: Bool
    let shape: ScreenAnyShape

    func body(content: Content) -> some View {
        if shouldClip {
            content.clipShape(shape)
        } else {
            content
        }
    }
}

/// Renders primary and secondary outer surface shadows as independent sibling layers masked outside
/// the card silhouette so translucent fills and backgroundless child text are never tinted or chained.
private struct ScreenOuterShadowsLayer: View {
    let primary: ScreenShadowStyle?
    let secondary: ScreenShadowStyle?
    let shape: ScreenAnyShape
    let colorScheme: ColorScheme

    var body: some View {
        ZStack {
            shadowLayer(primary)
            shadowLayer(secondary)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func shadowLayer(_ shadow: ScreenShadowStyle?) -> some View {
        if let shadow,
           shadow.radius > 0 || shadow.x != 0 || shadow.y != 0,
           let color = ScreenStyleParser.resolveColor(shadow.color, colorScheme: colorScheme) {
            let bleed = max(16, shadow.radius * 3 + max(abs(shadow.x), abs(shadow.y)) + 8)
            Canvas { context, size in
                let cardRect = CGRect(
                    x: bleed,
                    y: bleed,
                    width: max(0, size.width - bleed * 2),
                    height: max(0, size.height - bleed * 2)
                )
                guard cardRect.width > 0, cardRect.height > 0 else { return }
                let shapePath = shape.path(in: cardRect)
                context.clip(to: shapePath, options: .inverse)
                context.drawLayer { layer in
                    layer.addFilter(.shadow(color: color, radius: shadow.radius, x: shadow.x, y: shadow.y, options: .shadowOnly))
                    layer.fill(shapePath, with: .color(.black))
                }
            }
            .padding(-bleed)
        }
    }
}

private struct ScreenOpacityModifier: ViewModifier {
    let opacity: Double

    func body(content: Content) -> some View {
        if opacity <= 0 {
            content
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if opacity < 1.0 {
            content.compositingGroup().opacity(opacity)
        } else {
            content
        }
    }
}

struct ScreenTransformModifier: ViewModifier {
    /// Normalized SwiftUI `rotation3DEffect` perspective matching CSS `perspective(800px)` visually.
    static let defaultPerspective: CGFloat = 0.5

    let rotation: Double
    let rotateX: Double
    let rotateY: Double
    let plane: ScreenPlaneTransform
    let alwaysApplyRotateX: Bool
    let alwaysApplyRotateY: Bool

    init(
        rotation: Double,
        rotateX: Double,
        rotateY: Double,
        plane: ScreenPlaneTransform = .init(),
        alwaysApplyRotateX: Bool = false,
        alwaysApplyRotateY: Bool = false
    ) {
        self.plane = plane
        self.rotation = rotation
        self.rotateX = rotateX
        self.rotateY = rotateY
        self.alwaysApplyRotateX = alwaysApplyRotateX
        self.alwaysApplyRotateY = alwaysApplyRotateY
    }

    /// Returns sequential 3D rotations so combined `rotateX` and `rotateY` are both applied.
    static func resolved3DRotations(
        rotateX: Double,
        rotateY: Double,
        alwaysApplyRotateX: Bool = false,
        alwaysApplyRotateY: Bool = false
    ) -> [(degrees: Double, axis: (x: CGFloat, y: CGFloat, z: CGFloat), perspective: CGFloat)] {
        var rotations: [(degrees: Double, axis: (x: CGFloat, y: CGFloat, z: CGFloat), perspective: CGFloat)] = []
        if rotateX != 0 || alwaysApplyRotateX {
            rotations.append((degrees: rotateX, axis: (x: 1, y: 0, z: 0), perspective: defaultPerspective))
        }
        if rotateY != 0 || alwaysApplyRotateY {
            rotations.append((degrees: rotateY, axis: (x: 0, y: 1, z: 0), perspective: defaultPerspective))
        }
        return rotations
    }

    func body(content: Content) -> some View {
        let shouldRotateX = rotateX != 0 || alwaysApplyRotateX
        let shouldRotateY = rotateY != 0 || alwaysApplyRotateY
        Group {
            if plane.skewX == 0 && plane.skewY == 0 {
                content
            } else {
                content.modifier(ScreenShear(plane: plane))
            }
        }
        .modifier(OptionalRotation3DModifier(
            enabled: shouldRotateY, degrees: rotateY, axis: (x: 0, y: 1, z: 0),
            perspective: Self.defaultPerspective, anchor: plane.origin
        ))
        .modifier(OptionalRotation3DModifier(
            enabled: shouldRotateX, degrees: rotateX, axis: (x: 1, y: 0, z: 0),
            perspective: Self.defaultPerspective, anchor: plane.origin
        ))
        .modifier(OptionalRotation2DModifier(degrees: rotation, anchor: plane.origin))
    }
}

private struct OptionalRotation2DModifier: ViewModifier {
    let degrees: Double
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        if degrees != 0 {
            content.rotationEffect(.degrees(degrees), anchor: anchor)
        } else {
            content
        }
    }
}

private struct OptionalRotation3DModifier: ViewModifier {
    let enabled: Bool
    let degrees: Double
    let axis: (x: CGFloat, y: CGFloat, z: CGFloat)
    let perspective: CGFloat
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        if enabled {
            content.rotation3DEffect(.degrees(degrees), axis: axis, anchor: anchor, perspective: perspective)
        } else {
            content
        }
    }
}

struct ScreenRevealModifier: ViewModifier {
    let reveal: Double
    let from: String

    func body(content: Content) -> some View {
        if reveal < 1.0 {
            content.mask {
                GeometryReader { proxy in
                    let size = proxy.size
                    let fraction = CGFloat(max(0, min(1, reveal)))
                    switch from {
                    case "trailing":
                        Rectangle()
                            .frame(width: size.width * fraction, height: size.height)
                            .frame(width: size.width, height: size.height, alignment: .trailing)
                    case "top":
                        Rectangle()
                            .frame(width: size.width, height: size.height * fraction)
                            .frame(width: size.width, height: size.height, alignment: .top)
                    case "bottom":
                        Rectangle()
                            .frame(width: size.width, height: size.height * fraction)
                            .frame(width: size.width, height: size.height, alignment: .bottom)
                    default:
                        Rectangle()
                            .frame(width: size.width * fraction, height: size.height)
                            .frame(width: size.width, height: size.height, alignment: .leading)
                    }
                }
            }
        } else {
            content
        }
    }
}

private struct OptionalOffsetModifier: ViewModifier {
    let enabled: Bool
    let x: CGFloat
    let y: CGFloat

    func body(content: Content) -> some View {
        if enabled && (x != 0 || y != 0) {
            content.offset(x: x, y: y)
        } else {
            content
        }
    }
}

extension View {
    @ViewBuilder
    func screenSurfaceEffects(_ style: ScreenSurfaceStyle, enabled: Bool = true, applyOffset: Bool = true) -> some View {
        if enabled {
            self
                .modifier(ScreenRevealModifier(reveal: style.reveal, from: style.revealFrom))
                .modifier(ScreenTransformModifier(rotation: style.rotation, rotateX: style.rotateX, rotateY: style.rotateY, plane: style.plane))
                .modifier(ScreenOpacityModifier(opacity: style.opacity))
                .modifier(OptionalOffsetModifier(enabled: applyOffset, x: style.offsetX, y: style.offsetY))
        } else {
            self
        }
    }

    func screenSurface(
        _ style: ScreenSurfaceStyle,
        sizeBeforePadding: Bool = false,
        contentAlignment: Alignment = .topLeading,
        applyOffset: Bool = true,
        deferEffects: Bool = false
    ) -> some View {
        modifier(ScreenSurfaceModifier(
            style: style,
            sizeBeforePadding: sizeBeforePadding,
            contentAlignment: contentAlignment,
            applyOffset: applyOffset,
            deferEffects: deferEffects
        ))
    }
}
