import SwiftUI
import CoreGraphics
import AppActorScreens

// MARK: - Layout Component Views

enum ScreenStaggerHelper {
    /// Computes per-child stagger delays (ms), incrementing the stagger index only for rendered children.
    static func delaysMs(
        for children: [ScreenNode],
        staggerMs: Int,
        isRendered: (ScreenNode) -> Bool
    ) -> [Int] {
        guard staggerMs > 0 else { return Array(repeating: 0, count: children.count) }
        var visibleIndex = 0
        return children.map { child in
            guard isRendered(child) else { return 0 }
            defer { visibleIndex += 1 }
            return visibleIndex * staggerMs
        }
    }

    @MainActor
    static func isChildRendered(
        _ child: ScreenNode,
        session: ScreenPresentationSession,
        packageContext: ScreenPackageScope?
    ) -> Bool {
        switch child.type {
        case "Container":
            return ScreenContainerView.shouldRender(node: child, session: session, packageContext: packageContext)
        case "Match":
            switch MatchBranchSelector.select(matchNode: child, context: session.conditionContext()) {
            case .case(_, _, let childValue), .default(let childValue):
                return childValue?.decodeScreenNode() != nil
            case .none:
                return false
            }
        default:
            return true
        }
    }

    @MainActor
    static func resolveActiveChild(_ child: ScreenNode, session: ScreenPresentationSession) -> ScreenNode? {
        var current = child
        for _ in 0..<8 {
            guard current.type == "Match" else { return current }
            switch MatchBranchSelector.select(matchNode: current, context: session.conditionContext()) {
            case .case(_, _, let childVal), .default(let childVal):
                guard let next = childVal?.decodeScreenNode() else { return nil }
                current = next
            case .none:
                return nil
            }
        }
        return current
    }
}

/// Axis-aware spacer expanding strictly along the enclosing `FlexStackLayout`'s primary axis.
struct ScreenSpacerView: View {
    let node: ScreenNode
    @Environment(\.screenFlexAxis) private var flexAxis

    var body: some View {
        let explicitWidth = node.double("width").map { CGFloat(max(0, $0)) }
        let explicitHeight = node.double("height").map { CGFloat(max(0, $0)) }
        let explicitSize = node.double("size").map { CGFloat(max(0, $0)) }
        let explicitMinSize = node.double("minSize").map { CGFloat(max(0, $0)) }
        let explicitMinWidth = node.double("minWidth").map { CGFloat(max(0, $0)) }
        let explicitMinHeight = node.double("minHeight").map { CGFloat(max(0, $0)) }
        let explicitFlex = node.int("flex")
        let actsAsFlex = (explicitFlex.map { $0 > 0 } ?? true)

        let mainIsHorizontal = flexAxis == .horizontal
        let mainIsVertical = flexAxis == .vertical

        let mainFixedWidth: CGFloat? = mainIsHorizontal
            ? (actsAsFlex && explicitFlex != nil ? nil : (explicitWidth ?? explicitSize))
            : (explicitWidth ?? (mainIsVertical ? nil : explicitSize))
        let mainFixedHeight: CGFloat? = mainIsVertical
            ? (actsAsFlex && explicitFlex != nil ? nil : (explicitHeight ?? explicitSize))
            : (explicitHeight ?? (mainIsHorizontal ? nil : explicitSize))

        let minWidth: CGFloat = explicitMinWidth
            ?? (mainIsHorizontal ? (explicitMinSize ?? ((actsAsFlex && explicitFlex != nil) ? (explicitWidth ?? explicitSize) : nil)) : (mainIsVertical ? nil : explicitMinSize))
            ?? 0
        let minHeight: CGFloat = explicitMinHeight
            ?? (mainIsVertical ? (explicitMinSize ?? ((actsAsFlex && explicitFlex != nil) ? (explicitHeight ?? explicitSize) : nil)) : (mainIsHorizontal ? nil : explicitMinSize))
            ?? 0

        let finalWidth: CGFloat? = mainFixedWidth ?? (mainIsHorizontal ? nil : minWidth)
        let finalHeight: CGFloat? = mainFixedHeight ?? (mainIsVertical ? nil : minHeight)

        Color.clear
            .frame(
                minWidth: mainIsHorizontal ? (mainFixedWidth ?? minWidth) : finalWidth,
                idealWidth: finalWidth ?? minWidth,
                maxWidth: mainIsHorizontal ? (mainFixedWidth ?? .infinity) : finalWidth,
                minHeight: mainIsVertical ? (mainFixedHeight ?? minHeight) : finalHeight,
                idealHeight: finalHeight ?? minHeight,
                maxHeight: mainIsVertical ? (mainFixedHeight ?? .infinity) : finalHeight
            )
            .accessibilityHidden(true)
    }
}

struct ScreenFlexStackView: View {
    let node: ScreenNode
    let axis: Axis
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.screenPackageContext) private var packageContext
    @Environment(\.screenStretchedHorizontally) private var stretchedHorizontally
    @Environment(\.screenStretchedVertically) private var stretchedVertically

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let spacing = CGFloat(node.double("spacing") ?? 0)
        let mainAxis = node.string("mainAxisAlignment") ?? "start"
        let crossAxis = node.string("crossAxisAlignment") ?? (axis == .horizontal ? "center" : "start")
        let children = node.children ?? []
        let effectiveFillsWidth = style.fillsWidth || style.width != nil || stretchedHorizontally
        let effectiveFillsHeight = style.fillsHeight || style.height != nil || stretchedVertically

        FlexStackLayout(
            axis: axis,
            spacing: spacing,
            mainAxisAlignment: mainAxis,
            crossAxisAlignment: crossAxis,
            layoutDirection: layoutDirection,
            fillsMainAxis: axis == .horizontal ? effectiveFillsWidth : effectiveFillsHeight,
            fillsCrossAxis: axis == .horizontal ? effectiveFillsHeight : effectiveFillsWidth
        ) {
            renderChildren(children, crossAxis: crossAxis)
        }
        .screenSurface(style)
    }

    @ViewBuilder
    private func renderChildren(_ children: [ScreenNode], crossAxis: String) -> some View {
        let staggerMs = max(0, node.int("staggerMs") ?? 0)
        let hasMatchChild = children.contains(where: { $0.type == "Match" })
        let _ = (staggerMs > 0 || hasMatchChild) ? session.stateRevision : 0
        let _ = hasMatchChild ? session.selectedPackage : nil
        let delays = ScreenStaggerHelper.delaysMs(for: children, staggerMs: staggerMs) { child in
            ScreenStaggerHelper.isChildRendered(child, session: session, packageContext: packageContext)
        }
        ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
            let effective = ScreenStaggerHelper.resolveActiveChild(child, session: session)
            let isSpacer = effective?.type == "Spacer"
            let flexValue: Int? = {
                guard let effective else { return nil }
                if isSpacer {
                    if let explicitFlex = effective.int("flex") {
                        return explicitFlex > 0 ? explicitFlex : nil
                    }
                    let hasExplicitMainSize = axis == .horizontal
                        ? (effective.double("width") ?? effective.double("size")) != nil
                        : (effective.double("height") ?? effective.double("size")) != nil
                    return hasExplicitMainSize ? nil : 1
                }
                if effective.type == "Package" {
                    return effective.int("flex") ?? effective.childNode?.int("flex")
                }
                return effective.int("flex")
            }()
            let hasFlex = (flexValue ?? 0) > 0
            let hasAlignSelf = effective?.string("alignSelf") != nil
            let stretchesH = !isSpacer && ((axis == .vertical && crossAxis == "stretch" && !hasAlignSelf) || (axis == .horizontal && hasFlex))
            let stretchesV = !isSpacer && ((axis == .horizontal && crossAxis == "stretch" && !hasAlignSelf) || (axis == .vertical && hasFlex))
            ScreenNodeRenderer(
                node: child,
                session: session,
                screenId: screenId,
                path: "\(path)[\(idx)]"
            )
            .environment(\.screenFlexAxis, axis)
            .environment(\.screenStaggerDelayMs, delays[idx])
            .environment(\.screenStretchedHorizontally, stretchesH)
            .environment(\.screenStretchedVertically, stretchesV)
            .layoutValue(key: FlexChildLayoutValueKey.self, value: flexValue)
        }
    }
}

struct ScreenStackView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.screenPackageContext) private var packageContext
    @Environment(\.screenStretchedHorizontally) private var stretchedHorizontally
    @Environment(\.screenStretchedVertically) private var stretchedVertically

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let defaultAlignment = ScreenStyleParser.alignment(from: node.string("alignment"), default: .topLeading)
        let children = node.children ?? []
        let staggerMs = max(0, node.int("staggerMs") ?? 0)
        let hasMatchChild = children.contains(where: { $0.type == "Match" })
        let _ = (staggerMs > 0 || hasMatchChild) ? session.stateRevision : 0
        let _ = hasMatchChild ? session.selectedPackage : nil
        let delays = ScreenStaggerHelper.delaysMs(for: children, staggerMs: staggerMs) { child in
            ScreenStaggerHelper.isChildRendered(child, session: session, packageContext: packageContext)
        }
        let effectiveFillsWidth = style.fillsWidth || style.width != nil || stretchedHorizontally
        let effectiveFillsHeight = style.fillsHeight || style.height != nil || stretchedVertically

        StackOverlayLayout(
            defaultAlignment: defaultAlignment,
            layoutDirection: layoutDirection,
            fillsWidth: effectiveFillsWidth,
            fillsHeight: effectiveFillsHeight
        ) {
            ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                let effective = ScreenStaggerHelper.resolveActiveChild(child, session: session)
                let selfAlignment = effective.flatMap { $0.string("alignSelf") ?? child.string("alignSelf") }.map {
                    ScreenStyleParser.alignment(from: $0, default: defaultAlignment)
                }
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "\(path)[\(idx)]"
                )
                .environment(\.screenFlexAxis, nil)
                .environment(\.screenStaggerDelayMs, delays[idx])
                .environment(\.screenStretchedHorizontally, false)
                .environment(\.screenStretchedVertically, false)
                .layoutValue(key: StackAlignSelfLayoutValueKey.self, value: selfAlignment)
            }
        }
        .screenSurface(style, contentAlignment: defaultAlignment)
    }
}

struct ScreenContainerView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.screenPackageContext) private var packageContext

    var body: some View {
        let _ = session.stateRevision
        if Self.shouldRender(node: node, session: session, packageContext: packageContext) {
            let style = ScreenSurfaceStyle.parse(from: node)
            Group {
                if let child = node.childNode {
                    ScreenNodeRenderer(
                        node: child,
                        session: session,
                        screenId: screenId,
                        path: "\(path).child"
                    )
                } else if style.aspectRatio.map({ $0.isFinite && $0 > 0 }) == true {
                    Color.clear
                } else {
                    Color.clear
                        .frame(width: 0, height: 0)
                }
            }
            .screenSurface(style)
        } else {
            EmptyView()
        }
    }

    @MainActor
    static func shouldRender(
        node: ScreenNode,
        session: ScreenPresentationSession,
        packageContext: ScreenPackageScope?
    ) -> Bool {
        guard let drawnFor = node.string("drawnFor"),
              !drawnFor.isEmpty,
              let packageContext else {
            return true
        }
        guard let summary = session.resolvePackageSummary(
            offering: packageContext.offeringKey,
            key: packageContext.packageKey
        ) else {
            return false
        }
        return ScreenPackageView.matchesDrawnFor(drawnFor: drawnFor, summary: summary)
    }
}

struct ScreenMatchView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    var body: some View {
        let _ = session.stateRevision
        let _ = session.selectedPackage
        let selection = MatchBranchSelector.select(
            matchNode: node,
            context: session.conditionContext()
        )
        switch selection {
        case .case(let index, _, let childValue):
            if let childNode = childValue?.decodeScreenNode() {
                ScreenNodeRenderer(
                    node: childNode,
                    session: session,
                    screenId: screenId,
                    path: "\(path).case[\(index)]"
                )
            }
        case .default(let childValue):
            if let childNode = childValue?.decodeScreenNode() {
                ScreenNodeRenderer(
                    node: childNode,
                    session: session,
                    screenId: screenId,
                    path: "\(path).default"
                )
            }
        case .none:
            EmptyView()
        }
    }
}

struct ScreenHScrollView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let spacing = CGFloat(node.double("spacing") ?? 0)
        let showsIndicators = node.bool("showsIndicators") ?? false
        let crossAxis = node.string("crossAxisAlignment") ?? "center"
        let stretchesVertically = crossAxis == "stretch"
        let hugsHeight = style.height == nil && !style.fillsHeight
        let children = node.children ?? []

        let scrollContent = FlexStackLayout(
            axis: .horizontal,
            spacing: spacing,
            mainAxisAlignment: "start",
            crossAxisAlignment: crossAxis,
            layoutDirection: layoutDirection
        ) {
            ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                let effective = ScreenStaggerHelper.resolveActiveChild(child, session: session)
                let isSpacer = effective?.type == "Spacer"
                let hasAlignSelf = effective?.string("alignSelf") != nil
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "\(path)[\(idx)]"
                )
                .environment(\.screenFlexAxis, nil)
                .environment(\.screenStretchedHorizontally, false)
                .environment(\.screenStretchedVertically, stretchesVertically && !isSpacer && !hasAlignSelf)
            }
        }
        .padding(style.padding.swiftUIInsets)
        .fixedSize(horizontal: false, vertical: stretchesVertically && hugsHeight)

        let scrollView = ScrollView(.horizontal, showsIndicators: showsIndicators) {
            scrollContent
        }
        .modifier(ScreenViewportContainerModifier())
        .screenSurface(style.overriding(padding: .zero))

        if let label = node.string("accessibilityLabel"), !label.isEmpty {
            scrollView.accessibilityLabel(label)
        } else {
            scrollView
        }
    }
}

struct ScreenGridView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.screenPackageContext) private var packageContext

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let columns = node.int("columns") ?? 2
        let spacing = CGFloat(node.double("spacing") ?? 0)
        let rowSpacing = CGFloat(node.double("rowSpacing") ?? Double(spacing))
        let columnSpacing = CGFloat(node.double("columnSpacing") ?? Double(spacing))
        let crossAxis = node.string("crossAxisAlignment") ?? "stretch"
        let children = node.children ?? []
        let staggerMs = max(0, node.int("staggerMs") ?? 0)
        let _ = staggerMs > 0 ? session.stateRevision : 0
        let delays = ScreenStaggerHelper.delaysMs(for: children, staggerMs: staggerMs) { child in
            ScreenStaggerHelper.isChildRendered(child, session: session, packageContext: packageContext)
        }

        let gridView = ScreenGridTrackLayout(
            columns: columns,
            rowSpacing: rowSpacing,
            columnSpacing: columnSpacing,
            crossAxisAlignment: crossAxis,
            layoutDirection: layoutDirection
        ) {
            ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "\(path)[\(idx)]"
                )
                .environment(\.screenStaggerDelayMs, delays[idx])
                .environment(\.screenStretchedHorizontally, true)
                .environment(\.screenStretchedVertically, crossAxis == "stretch")
            }
        }
        .screenSurface(style)

        if let label = node.string("accessibilityLabel"), !label.isEmpty {
            gridView.accessibilityLabel(label)
        } else {
            gridView
        }
    }
}

struct ScreenWrapView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.screenPackageContext) private var packageContext

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let spacing = CGFloat(node.double("spacing") ?? 0)
        let runSpacing = CGFloat(node.double("runSpacing") ?? Double(spacing))
        let alignment = node.string("alignment") ?? "start"
        let crossAxis = node.string("crossAxisAlignment") ?? "center"
        let children = node.children ?? []
        let staggerMs = max(0, node.int("staggerMs") ?? 0)
        let _ = staggerMs > 0 ? session.stateRevision : 0
        let delays = ScreenStaggerHelper.delaysMs(for: children, staggerMs: staggerMs) { child in
            ScreenStaggerHelper.isChildRendered(child, session: session, packageContext: packageContext)
        }

        let wrapView = ScreenWrapLayout(
            spacing: spacing,
            runSpacing: runSpacing,
            alignment: alignment,
            crossAxisAlignment: crossAxis,
            layoutDirection: layoutDirection
        ) {
            ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "\(path)[\(idx)]"
                )
                .environment(\.screenStaggerDelayMs, delays[idx])
                .environment(\.screenStretchedHorizontally, false)
                .environment(\.screenStretchedVertically, crossAxis == "stretch")
            }
        }
        .screenSurface(style)

        if let label = node.string("accessibilityLabel"), !label.isEmpty {
            wrapView.accessibilityLabel(label)
        } else {
            wrapView
        }
    }
}

struct ScreenDividerView: View {
    let node: ScreenNode
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isVertical = node.string("orientation") == "vertical"
        let thickness = CGFloat(max(0.5, node.double("thickness") ?? 1.0))
        let insetLeading = CGFloat(max(0, node.double("insetLeading") ?? 0))
        let insetTrailing = CGFloat(max(0, node.double("insetTrailing") ?? 0))
        let pattern = ScreenStrokePattern.divider(node)
        let style = ScreenSurfaceStyle.parse(from: node)
        let color = ScreenStyleParser.resolveColor(node.properties["color"], colorScheme: colorScheme)
            ?? Color.secondary.opacity(0.35)

        Group {
            if pattern != .solid {
                DividerPatternLine(pattern: pattern, isVertical: isVertical, thickness: thickness, color: color)
            } else if isVertical {
                Rectangle()
                    .fill(color)
                    .frame(width: thickness)
                    .frame(maxHeight: .infinity)
            } else {
                Rectangle()
                    .fill(color)
                    .frame(height: thickness)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(
            isVertical
                ? EdgeInsets(top: insetLeading, leading: 0, bottom: insetTrailing, trailing: 0)
                : EdgeInsets(top: 0, leading: insetLeading, bottom: 0, trailing: insetTrailing)
        )
        .modifier(ScreenRevealModifier(reveal: style.reveal, from: style.revealFrom))
        .modifier(ScreenTransformModifier(rotation: style.rotation, rotateX: style.rotateX,
                                          rotateY: style.rotateY, plane: style.plane))
        .accessibilityHidden(true)
    }
}

private struct DividerPatternLine: View {
    let pattern: ScreenStrokePattern
    let isVertical: Bool
    let thickness: CGFloat
    let color: Color

    var body: some View {
        Canvas { context, size in
            var path = Path()
            if isVertical {
                let x = size.width / 2
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            } else {
                let y = size.height / 2
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(
                path,
                with: .color(color),
                style: pattern.stroke(width: thickness)
            )
        }
        .frame(
            width: isVertical ? thickness : nil,
            height: isVertical ? nil : thickness
        )
        .frame(
            maxWidth: isVertical ? nil : .infinity,
            maxHeight: isVertical ? .infinity : nil
        )
    }
}
