import SwiftUI
import AppActorScreens

// MARK: - Pure Testable Timeline Visibility Policy

enum TimelineVisibility {
    /// Evaluates `<TimelineItem drawnFor="...">` against the selected package.
    /// Unlike `Container.drawnFor`, a `nil` selected package hides both `offer` and `noOffer` items.
    static func isItemVisible(
        drawnFor: String?,
        selectedPackage: ScreenPackageSummary?
    ) -> Bool {
        guard let drawnFor, !drawnFor.isEmpty else {
            return true
        }
        guard let selectedPackage else {
            return false
        }
        switch drawnFor {
        case "offer":
            return selectedPackage.hasIntroOffer
        case "noOffer":
            return !selectedPackage.hasIntroOffer
        default:
            return false
        }
    }

    static func needsMotionWrapper(for item: ScreenNode) -> Bool {
        item.motion != nil || item.shimmer?.enabled == true
    }
}

// MARK: - ScreenTimelineView

struct ScreenTimelineView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.colorScheme) private var colorScheme

    init(
        node: ScreenNode,
        session: ScreenPresentationSession,
        screenId: String,
        path: String
    ) {
        self.node = node
        self.session = session
        self.screenId = screenId
        self.path = path
    }

    var body: some View {
        let _ = session.stateRevision
        let _ = session.selectedPackageKey
        let style = ScreenSurfaceStyle.parse(from: node)
        let spacing = CGFloat(max(0, node.double("spacing") ?? 16))
        let lineColor = ScreenStyleParser.resolveColor(node.properties["lineColor"], colorScheme: colorScheme)
            ?? Color.secondary.opacity(0.35)

        let geometry = node.object("geometry")
        let badgeSize = CGFloat(max(12, geometry?["badgeSize"]?.doubleValue ?? 32))
        let iconSize = CGFloat(max(8, geometry?["iconSize"]?.doubleValue ?? 18))
        let lineWidth = CGFloat(max(1, geometry?["lineWidth"]?.doubleValue ?? 2))
        let contentGap = CGFloat(max(0, geometry?["contentGap"]?.doubleValue ?? 12))
        let staggerMs = max(0, node.int("staggerMs") ?? 0)

        let selectedPackage = session.packageSummary(for: nil)
        let allItems = node.children ?? []
        let visibleItems = allItems.enumerated().compactMap { index, item -> (originalIndex: Int, node: ScreenNode, child: ScreenNode)? in
            guard item.type == "TimelineItem" else { return nil }
            guard TimelineVisibility.isItemVisible(drawnFor: item.string("drawnFor"), selectedPackage: selectedPackage) else {
                return nil
            }
            guard let child = item.childNode else { return nil }
            return (index, item, child)
        }

        if !visibleItems.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visibleItems.enumerated()), id: \.element.originalIndex) { position, entry in
                    let isLast = position == visibleItems.count - 1
                    timelineRow(
                        item: entry.node,
                        child: entry.child,
                        originalIndex: entry.originalIndex,
                        isLast: isLast,
                        spacing: spacing,
                        lineColor: lineColor,
                        badgeSize: badgeSize,
                        iconSize: iconSize,
                        lineWidth: lineWidth,
                        contentGap: contentGap
                    )
                    .environment(\.screenStaggerDelayMs, staggerMs > 0 ? position * staggerMs : 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .screenSurface(style)
        }
    }

    @ViewBuilder
    private func timelineRow(
        item: ScreenNode,
        child: ScreenNode,
        originalIndex: Int,
        isLast: Bool,
        spacing: CGFloat,
        lineColor: Color,
        badgeSize: CGFloat,
        iconSize: CGFloat,
        lineWidth: CGFloat,
        contentGap: CGFloat
    ) -> some View {
        let iconColor = ScreenStyleParser.resolveColor(item.properties["iconColor"], colorScheme: colorScheme) ?? .accentColor
        let badgeColor = ScreenStyleParser.resolveColor(item.properties["badgeColor"], colorScheme: colorScheme) ?? iconColor.opacity(0.12)
        let glyph = item.object("icon").flatMap { ScreenIconGlyph.parse(from: $0) }
        let testTag = item.string("testTag")
        let itemHandlesEnterStagger = item.motion?.enter != nil

        let row = HStack(alignment: .top, spacing: contentGap) {
            ZStack {
                Circle()
                    .fill(badgeColor)
                    .frame(width: badgeSize, height: badgeSize)
                if let glyph {
                    ScreenIconView(
                        glyph: glyph,
                        size: iconSize,
                        color: iconColor
                    )
                }
            }
            .frame(width: badgeSize, height: badgeSize)
            .accessibilityHidden(true)

            Group {
                if itemHandlesEnterStagger {
                    ScreenNodeRenderer(
                        node: child,
                        session: session,
                        screenId: screenId,
                        path: "\(path).children[\(originalIndex)].child"
                    )
                    .environment(\.screenStaggerDelayMs, 0)
                } else {
                    ScreenNodeRenderer(
                        node: child,
                        session: session,
                        screenId: screenId,
                        path: "\(path).children[\(originalIndex)].child"
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, isLast ? 0 : spacing)
        .background(alignment: .topLeading) {
            if !isLast {
                Rectangle()
                    .fill(lineColor)
                    .frame(width: lineWidth)
                    .padding(.leading, max(0, (badgeSize - lineWidth) / 2.0))
                    .padding(.top, badgeSize)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)

        let taggedRow: AnyView = {
            if let testTag, !testTag.isEmpty {
                return AnyView(row.accessibilityIdentifier(testTag))
            }
            return AnyView(row)
        }()

        if TimelineVisibility.needsMotionWrapper(for: item) {
            taggedRow.modifier(
                ScreenMotionModifier(
                    node: item,
                    sourceNode: item,
                    partState: nil,
                    includeShimmer: item.shimmer?.enabled == true,
                    session: session,
                    screenId: screenId
                )
            )
        } else {
            taggedRow
        }
    }
}
