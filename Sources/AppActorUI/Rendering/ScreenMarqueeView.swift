import SwiftUI
import CoreGraphics
import Foundation
import AppActorScreens

enum ScreenMarqueeDragAxis: Sendable, Equatable {
    case undecided
    case horizontal
    case vertical
}

enum ScreenMarqueeMath {
    static let dragAxisSlop: CGFloat = 5

    static func resolveDragAxis(
        dx: CGFloat,
        dy: CGFloat,
        current: ScreenMarqueeDragAxis = .undecided,
        slop: CGFloat = dragAxisSlop
    ) -> ScreenMarqueeDragAxis {
        guard current == .undecided else { return current }
        let adx = abs(dx)
        let ady = abs(dy)
        guard adx >= slop || ady >= slop else { return .undecided }
        return adx > ady ? .horizontal : .vertical
    }

    /// Logical horizontal scroll sign accounting for reading direction.
    static func scrollSign(direction: MarqueeDirection, isRTL: Bool) -> CGFloat {
        let isLeading = direction == .leading
        if isRTL {
            return isLeading ? 1 : -1
        }
        return isLeading ? -1 : 1
    }

    static func spanWidth(contentWidth: CGFloat, spacing: CGFloat) -> CGFloat {
        guard contentWidth.isFinite, contentWidth > 0 else { return 0 }
        let gap = spacing.isFinite ? max(0, spacing) : 0
        return contentWidth + gap
    }

    static func wrappedOffset(_ rawOffset: CGFloat, span: CGFloat) -> CGFloat {
        guard rawOffset.isFinite, span.isFinite, span > 0 else { return 0 }
        let remainder = rawOffset.truncatingRemainder(dividingBy: span)
        return (remainder + span).truncatingRemainder(dividingBy: span)
    }

    static func advance(
        offsetPx: CGFloat,
        dtSeconds: Double,
        speed: Double,
        scrollSign: CGFloat,
        span: CGFloat
    ) -> CGFloat {
        guard dtSeconds.isFinite, dtSeconds > 0, speed.isFinite, speed > 0 else {
            return wrappedOffset(offsetPx, span: span)
        }
        let next = offsetPx + scrollSign * CGFloat(speed * dtSeconds)
        return span > 0 ? wrappedOffset(next, span: span) : next
    }

    /// Dual-track seamless offset for continuous marquee scrolling.
    static func renderOffset(
        offsetPx: CGFloat,
        span: CGFloat,
        scrollSign: CGFloat,
        isRTL: Bool
    ) -> CGFloat {
        guard span.isFinite, span > 0 else { return 0 }
        let wrapped = wrappedOffset(offsetPx, span: span)
        if isRTL {
            return wrapped
        }
        return (scrollSign < 0 && wrapped == 0) ? 0 : (wrapped - span)
    }

    static func repeatCount(containerWidth: CGFloat, span: CGFloat) -> Int {
        guard containerWidth.isFinite, containerWidth > 0, span.isFinite, span > 0 else {
            return 2
        }
        return max(2, Int(ceil(containerWidth / span)) + 1)
    }

    static func groupId(basePath: String, copyIndex: Int) -> String {
        copyIndex == 0 ? "\(basePath).primary" : "\(basePath).clone[\(copyIndex)]"
    }

    static func itemPath(basePath: String, index: Int, copyIndex: Int) -> String {
        copyIndex == 0
            ? "\(basePath).children[\(index)]"
            : "\(basePath).clone[\(copyIndex)].children[\(index)]"
    }

    static func itemId(basePath: String, index: Int, copyIndex: Int) -> String {
        "\(groupId(basePath: basePath, copyIndex: copyIndex))[\(index)]"
    }
}

// MARK: - <Marquee> Seamless Dual-Track Ticker

private struct MarqueeGroupSizeKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        value = CGSize(
            width: max(value.width, next.width),
            height: max(value.height, next.height)
        )
    }
}

struct ScreenMarqueeView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isContentActive) private var isContentActive

    @State private var containerWidth: CGFloat = 0
    @State private var groupSize: CGSize = .zero
    @State private var isInViewport = true
    @State private var isDragging = false
    @State private var lastDragTranslation: CGFloat = 0
    @State private var clockBox = FrameClockBox()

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
        let config = node.marquee ?? ResolvedMarqueeConfig()
        let style = ScreenSurfaceStyle.parse(from: node)
        let children = node.children ?? []
        let spacing = CGFloat(max(0, config.spacing))
        let isRTL = layoutDirection == .rightToLeft
        let reduceMotion = reduceMotionOverride ?? systemReduceMotion
        let isActiveScreen = session.activeScreen?.id == screenId
        let scrollSign = ScreenMarqueeMath.scrollSign(direction: config.direction, isRTL: isRTL)
        let span = ScreenMarqueeMath.spanWidth(contentWidth: groupSize.width, spacing: spacing)
        let shouldTick = !isDragging
            && span > 0
            && ScreenMotionPolicy.shouldTick(
                isVisible: session.isVisible,
                isActiveScreen: isActiveScreen,
                isBackgrounded: session.isBackgrounded,
                isCovered: session.isCovered,
                isContentActive: isContentActive,
                isInViewport: isInViewport,
                reduceMotion: reduceMotion
            )

        // Base viewport is independently constrained so the repeated track never widens containerWidth.
        let trackContent = Color.clear
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: groupSize.height > 0 ? groupSize.height : nil)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { updateContainerWidth(proxy.size.width) }
                        .onChange(of: proxy.size.width) { updateContainerWidth($0) }
                }
            }
            .overlay(alignment: .leading) {
                if reduceMotion {
                    marqueeGroup(children: children, spacing: spacing, measure: true, copyIndex: 0)
                        .id(ScreenMarqueeMath.groupId(basePath: path, copyIndex: 0))
                        .fixedSize(horizontal: true, vertical: true)
                } else {
                    let copies = ScreenMarqueeMath.repeatCount(containerWidth: containerWidth, span: span)
                    TimelineView(.animation(minimumInterval: nil, paused: !shouldTick)) { _ in
                        let offsetPx: CGFloat = {
                            if shouldTick {
                                let dtSeconds = clockBox.deltaMs(at: .now) / 1_000.0
                                clockBox.offsetPx = ScreenMarqueeMath.advance(
                                    offsetPx: clockBox.offsetPx,
                                    dtSeconds: dtSeconds,
                                    speed: config.speed,
                                    scrollSign: scrollSign,
                                    span: span
                                )
                            }
                            return ScreenMarqueeMath.renderOffset(
                                offsetPx: clockBox.offsetPx,
                                span: span,
                                scrollSign: scrollSign,
                                isRTL: isRTL
                            )
                        }()

                        HStack(spacing: spacing) {
                            marqueeGroup(children: children, spacing: spacing, measure: true, copyIndex: 0)
                                .id(ScreenMarqueeMath.groupId(basePath: path, copyIndex: 0))
                            ForEach(1..<copies, id: \.self) { copyIndex in
                                marqueeGroup(children: children, spacing: spacing, measure: false, copyIndex: copyIndex)
                                    .id(ScreenMarqueeMath.groupId(basePath: path, copyIndex: copyIndex))
                                    .accessibilityHidden(true)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: true)
                        .offset(x: offsetPx)
                    }
                }
            }
            .onPreferenceChange(MarqueeGroupSizeKey.self) { size in
                if abs(groupSize.width - size.width) > 0.5 || abs(groupSize.height - size.height) > 0.5 {
                    groupSize = size
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .modifier(MarqueeDragModifier(
                enabled: config.pauseOnTouch && !reduceMotion,
                onDragChanged: { translation in
                    if !isDragging {
                        isDragging = true
                        lastDragTranslation = translation
                        clockBox.resetLastInstant()
                        return
                    }
                    let delta = translation - lastDragTranslation
                    lastDragTranslation = translation
                    clockBox.resetLastInstant()
                    clockBox.offsetPx = span > 0
                        ? ScreenMarqueeMath.wrappedOffset(clockBox.offsetPx + delta, span: span)
                        : (clockBox.offsetPx + delta)
                },
                onDragEnded: {
                    guard isDragging || lastDragTranslation != 0 else { return }
                    lastDragTranslation = 0
                    isDragging = false
                    clockBox.resetLastInstant()
                }
            ))
            .screenSurface(style)
            .modifier(ScreenViewportTrackerModifier(isInViewport: $isInViewport))
            .onChange(of: shouldTick) { ticking in
                if !ticking {
                    clockBox.resetLastInstant()
                }
            }
            .onChange(of: reduceMotion) { reduced in
                if reduced {
                    clockBox.offsetPx = 0
                    clockBox.resetLastInstant()
                }
            }
            .onDisappear {
                lastDragTranslation = 0
                isDragging = false
                clockBox.resetLastInstant()
            }

        if let label = config.accessibilityLabel, !label.isEmpty {
            trackContent
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
        } else {
            trackContent
                .accessibilityElement(children: .contain)
        }
    }

    private func updateContainerWidth(_ width: CGFloat) {
        guard width.isFinite, width >= 0, abs(containerWidth - width) > 0.5 else { return }
        containerWidth = width
    }

    @ViewBuilder
    private func marqueeGroup(children: [ScreenNode], spacing: CGFloat, measure: Bool, copyIndex: Int) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: ScreenMarqueeMath.itemPath(basePath: path, index: idx, copyIndex: copyIndex)
                )
                .id(ScreenMarqueeMath.itemId(basePath: path, index: idx, copyIndex: copyIndex))
            }
        }
        .allowsHitTesting(false)
        .background {
            if measure {
                GeometryReader { proxy in
                    Color.clear.preference(key: MarqueeGroupSizeKey.self, value: proxy.size)
                }
            }
        }
    }
}

private struct MarqueeDragState: Equatable {
    var axis: ScreenMarqueeDragAxis = .undecided
    var translationX: CGFloat = 0
}

private struct MarqueeDragModifier: ViewModifier {
    let enabled: Bool
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    @GestureState private var dragState = MarqueeDragState()

    func body(content: Content) -> some View {
        Group {
            if enabled {
                content
                    .simultaneousGesture(
                        DragGesture(minimumDistance: ScreenMarqueeMath.dragAxisSlop)
                            .updating($dragState) { value, state, _ in
                                let resolved = ScreenMarqueeMath.resolveDragAxis(
                                    dx: value.translation.width,
                                    dy: value.translation.height,
                                    current: state.axis
                                )
                                state = MarqueeDragState(
                                    axis: resolved,
                                    translationX: resolved == .horizontal ? value.translation.width : 0
                                )
                            }
                            .onEnded { _ in
                                onDragEnded()
                            }
                    )
            } else {
                content
            }
        }
        .onChange(of: dragState) { state in
            if state.axis == .horizontal {
                onDragChanged(state.translationX)
            } else if state.axis == .undecided {
                onDragEnded()
            }
        }
        .onChange(of: enabled) { isEnabled in
            if !isEnabled {
                onDragEnded()
            }
        }
    }
}
