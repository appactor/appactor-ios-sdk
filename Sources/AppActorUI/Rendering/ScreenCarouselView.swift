import SwiftUI
import AppActorScreens

// MARK: - Environment Keys (Active Visibility & Enclosing Carousel)

private struct ScreenContentActiveKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

private struct ScreenAdjacentPageKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ScreenEnclosingCarouselIDKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// `false` for inactive `Carousel` pages, inactive `Tabs` panels, and collapsed `Accordion` content.
    /// Hidden `<Video>` views pause playback and hidden content is excluded from hit-testing & accessibility.
    var isContentActive: Bool {
        get { self[ScreenContentActiveKey.self] }
        set { self[ScreenContentActiveKey.self] = newValue }
    }

    /// Neighboring pages may prepare a paused player without activating playback or interaction.
    var isAdjacentCarouselPage: Bool {
        get { self[ScreenAdjacentPageKey.self] }
        set { self[ScreenAdjacentPageKey.self] = newValue }
    }

    /// Stable ID of the nearest enclosing `Carousel`, used when `nextPage`/`previousPage` omits `carousel`.
    var enclosingCarouselId: String? {
        get { self[ScreenEnclosingCarouselIDKey.self] }
        set { self[ScreenEnclosingCarouselIDKey.self] = newValue }
    }
}

// MARK: - Pure Testable Container Engines

enum ScreenCarouselMath {
    static let defaultDotSize: CGFloat = 8
    static let defaultDotSpacing: CGFloat = 16
    static let defaultIndicatorHeight: CGFloat = 24

    /// Resolve a numeric flow variable identically during preload and presentation.
    /// Truncate before wrapping and only convert to Int after bounding the value.
    static func initialPage(_ value: Double?, count: Int, loop: Bool) -> Int {
        guard count > 0, let value, value.isFinite else { return 0 }
        let page = value.rounded(.towardZero)
        if loop {
            let remainder = page.truncatingRemainder(dividingBy: Double(count))
            return normalizePage(Int(remainder), count: count, loop: true)
        }
        if page <= 0 { return 0 }
        if page >= Double(count) { return count - 1 }
        return Int(page)
    }

    /// Normalizes a page index within `0..<count`, wrapping around when `loop` is `true`.
    static func normalizePage(_ page: Int, count: Int, loop: Bool) -> Int {
        guard count > 0 else { return 0 }
        if loop {
            let remainder = page % count
            return remainder < 0 ? remainder + count : remainder
        }
        return max(0, min(count - 1, page))
    }

    static func isNeighbor(_ index: Int, of activeIndex: Int, count: Int, loop: Bool) -> Bool {
        let distance = abs(index - activeIndex)
        return distance == 1 || (loop && count > 1 && distance == count - 1)
    }

    static func steppedPage(from current: Int, delta: Int, count: Int, loop: Bool) -> Int {
        normalizePage(current + delta, count: count, loop: loop)
    }

    /// Computes horizontal screen-space offset for a carousel page under LTR or RTL.
    static func pageOffsetX(
        index: Int,
        activeIndex: Int,
        pageWidth: CGFloat,
        dragTranslation: CGFloat,
        isRTL: Bool
    ) -> CGFloat {
        let sign: CGFloat = isRTL ? -1 : 1
        return (CGFloat(index - activeIndex) * pageWidth * sign) + dragTranslation
    }

    /// Returns `true` only when manual swiping is enabled and there is more than one page.
    static func shouldAttachDragGesture(swipeEnabled: Bool, pageCount: Int) -> Bool {
        swipeEnabled && pageCount > 1
    }

    /// Returns `true` when the gesture's translation exceeds slop and dominates horizontally.
    static func shouldCommitHorizontalDrag(translation: CGSize) -> Bool {
        let dx = abs(translation.width)
        let dy = abs(translation.height)
        return (dx > 6 || dy > 6) && dx > dy
    }

    /// Applies rubber-band edge damping on non-looping carousels.
    static func clampedDragOffset(
        translation: CGFloat,
        activeIndex: Int,
        pageCount: Int,
        loop: Bool,
        isRTL: Bool
    ) -> CGFloat {
        guard !loop, pageCount > 0 else { return translation }
        let sign: CGFloat = isRTL ? -1 : 1
        let logical = translation * sign
        if (activeIndex == 0 && logical > 0) || (activeIndex == pageCount - 1 && logical < 0) {
            return translation * 0.25
        }
        return translation
    }

    /// Determines page step (`-1`, `0`, or `+1`) when a horizontal drag ends.
    static func dragCommitDelta(
        translation: CGFloat,
        predictedEndTranslation: CGFloat,
        pageWidth: CGFloat,
        isRTL: Bool
    ) -> Int {
        guard pageWidth > 0 else { return 0 }
        let sign: CGFloat = isRTL ? -1 : 1
        let logicalDrag = translation * sign
        let logicalPredicted = predictedEndTranslation * sign
        let threshold = min(72, pageWidth * 0.22)
        let flickThreshold = max(threshold, pageWidth * 0.35)

        if logicalDrag < -threshold || logicalPredicted < -flickThreshold {
            return 1
        }
        if logicalDrag > threshold || logicalPredicted > flickThreshold {
            return -1
        }
        return 0
    }
}

// MARK: - Carousel & Page

private struct CarouselDragState: Equatable {
    var offset: CGFloat = 0
    var isHorizontalLocked: Bool? = nil
}

struct ScreenCarouselView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.isContentActive) private var parentIsContentActive

    @GestureState private var dragState = CarouselDragState()
    @State private var containerWidth: CGFloat = 0
    @State private var isInViewport = true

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
        let config = node.carousel ?? ResolvedCarouselConfig(id: node.id)
        let style = ScreenSurfaceStyle.parse(from: node)
        let fillsHeight = style.fillsHeight
        let pages = node.children ?? []
        let labels = ScreenLocalizedStrings.voiceOver(language: session.flow.language)
        let count = pages.count
        let stateKey = session.containerStateKey(screenId: screenId, node: node, path: path)
        let activeIndex = session.activeCarouselPage(
            key: stateKey,
            pageCount: count,
            loop: config.loop,
            stateVar: config.stateVar
        )
        let isRTL = layoutDirection == .rightToLeft
        let indicator = config.indicator
        let dotSize = CGFloat(indicator?.dotSize ?? Double(ScreenCarouselMath.defaultDotSize))
        let dotSpacing = CGFloat(indicator?.spacing ?? Double(ScreenCarouselMath.defaultDotSpacing))
        let indicatorHeight = CGFloat(indicator?.height ?? Double(ScreenCarouselMath.defaultIndicatorHeight))
        let dotColor = ScreenStyleParser.resolveColor(indicator?.color, colorScheme: colorScheme)
            ?? Color.secondary.opacity(0.35)
        let currentDotColor = ScreenStyleParser.resolveColor(indicator?.currentColor, colorScheme: colorScheme)
            ?? Color.primary
        let enclosingId = config.id ?? stateKey

        let isActiveScreen = session.activeScreen?.id == screenId
        let reduceMotion = reduceMotionOverride ?? systemReduceMotion
        let isDragging = dragState.isHorizontalLocked != nil || dragState.offset != 0
        let swipeGestureEnabled = ScreenCarouselMath.shouldAttachDragGesture(
            swipeEnabled: config.swipeEnabled,
            pageCount: count
        )
        let shouldAutoPlay = ScreenMotionPolicy.shouldAutoPlayCarousel(
            intervalMs: config.autoPlayIntervalMs,
            pageCount: count,
            loop: config.loop,
            activeIndex: activeIndex,
            isDragging: isDragging,
            isVisible: session.isVisible,
            isActiveScreen: isActiveScreen,
            isBackgrounded: session.isBackgrounded,
            isCovered: session.isCovered,
            isContentActive: parentIsContentActive,
            isInViewport: isInViewport,
            reduceMotion: reduceMotion
        )
        let autoPlayTaskKey = "\(stateKey)|\(activeIndex)|\(shouldAutoPlay)|\(config.autoPlayIntervalMs ?? 0)|\(config.loop)"

        let carouselContent = VStack(spacing: 8) {
            ZStack(alignment: .topLeading) {
                ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                    let isPageActive = index == activeIndex
                    let pageChild = page.type == "Page" ? page.childNode : page
                    let pagePath = "\(path).children[\(index)]"
                    let offsetX: CGFloat = config.transition == .fade
                        ? 0
                        : ScreenCarouselMath.pageOffsetX(
                            index: index,
                            activeIndex: activeIndex,
                            pageWidth: max(containerWidth, 1),
                            dragTranslation: dragState.offset,
                            isRTL: isRTL
                        )
                    let pageOpacity: Double = (config.transition == .fade || containerWidth == 0)
                        ? (isPageActive ? 1.0 : 0.0)
                        : 1.0
                    let pageFillsHeight = fillsHeight || page.fillsHeight

                    Group {
                        if let pageChild {
                            ScreenNodeRenderer(
                                node: pageChild,
                                session: session,
                                screenId: screenId,
                                path: page.type == "Page" ? "\(pagePath).child" : pagePath
                            )
                        } else {
                            Color.clear.frame(height: pageFillsHeight ? nil : 0)
                        }
                    }
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: pageFillsHeight ? .infinity : nil,
                        alignment: .topLeading
                    )
                    .opacity(pageOpacity)
                    .offset(x: offsetX)
                    .allowsHitTesting(isPageActive && parentIsContentActive)
                    .disabled(!isPageActive || !parentIsContentActive)
                    .accessibilityHidden(!isPageActive || !parentIsContentActive)
                    .environment(\.isContentActive, isPageActive && parentIsContentActive)
                    .transformEnvironment(\.isAdjacentCarouselPage) { adjacent in
                        if !isPageActive {
                            adjacent = parentIsContentActive && ScreenCarouselMath.isNeighbor(
                                index, of: activeIndex, count: count, loop: config.loop
                            )
                        }
                    }
                    .environment(\.enclosingCarouselId, enclosingId)
                    .modifier(OptionalTestTagModifier(tag: page.string("testTag")))
                }
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: fillsHeight ? .infinity : nil,
                alignment: .topLeading
            )
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            containerWidth = proxy.size.width
                        }
                        .onChange(of: proxy.size.width) { newWidth in
                            containerWidth = newWidth
                        }
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .modifier(CarouselDragGestureModifier(
                isEnabled: swipeGestureEnabled,
                dragState: $dragState,
                activeIndex: activeIndex,
                pageCount: count,
                containerWidth: containerWidth,
                loop: config.loop,
                isRTL: isRTL,
                onCommit: { nextIndex in
                    turnTo(nextIndex, stateKey: stateKey, count: count, config: config)
                }
            ))

            if config.showIndicators && count > 1 {
                HStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { index in
                        let isSelected = index == activeIndex
                        Button {
                            turnTo(
                                index,
                                stateKey: stateKey,
                                count: count,
                                config: config
                            )
                        } label: {
                            Circle()
                                .fill(isSelected ? currentDotColor : dotColor)
                                .frame(width: dotSize, height: dotSize)
                                .frame(width: dotSize + dotSpacing, height: indicatorHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(height: indicatorHeight)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(config.accessibilityLabel ?? labels.pages)
                .accessibilityValue(labels.page(index: activeIndex + 1, count: count))
                .accessibilityAdjustableAction { direction in
                    let delta = direction == .increment ? 1 : -1
                    let target = ScreenCarouselMath.steppedPage(
                        from: activeIndex,
                        delta: delta,
                        count: count,
                        loop: config.loop
                    )
                    turnTo(target, stateKey: stateKey, count: count, config: config)
                }
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: fillsHeight ? .infinity : nil,
            alignment: .topLeading
        )
        .screenSurface(style)
        .modifier(ScreenViewportTrackerModifier(isInViewport: $isInViewport))
        .onAppear {
            session.registerCarousel(
                screenId: screenId,
                key: stateKey,
                explicitId: config.id,
                pageCount: count,
                loop: config.loop,
                stateVar: config.stateVar
            )
        }
        .task(id: autoPlayTaskKey) {
            guard shouldAutoPlay, let intervalMs = config.autoPlayIntervalMs else { return }
            do {
                try await Task.sleep(for: .milliseconds(intervalMs), clock: .continuous)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let stillAllowed = ScreenMotionPolicy.shouldAutoPlayCarousel(
                intervalMs: config.autoPlayIntervalMs,
                pageCount: count,
                loop: config.loop,
                activeIndex: session.activeCarouselPage(
                    key: stateKey,
                    pageCount: count,
                    loop: config.loop,
                    stateVar: config.stateVar
                ),
                isDragging: dragState.isHorizontalLocked != nil || dragState.offset != 0,
                isVisible: session.isVisible,
                isActiveScreen: session.activeScreen?.id == screenId,
                isBackgrounded: session.isBackgrounded,
                isCovered: session.isCovered,
                isContentActive: parentIsContentActive,
                isInViewport: isInViewport,
                reduceMotion: reduceMotionOverride ?? systemReduceMotion
            )
            guard stillAllowed else { return }
            if let anim = transitionAnimation(config: config) {
                withAnimation(anim) {
                    _ = session.navigateCarousel(target: enclosingId, delta: 1)
                }
            } else {
                _ = session.navigateCarousel(target: enclosingId, delta: 1)
            }
        }
        .accessibilityElement(children: .contain)

        let accessibleLabel = (config.accessibilityLabel?.isEmpty == false) ? config.accessibilityLabel : nil
        if !config.showIndicators && count > 1 {
            carouselContent
                .accessibilityLabel(accessibleLabel ?? labels.pages)
                .accessibilityValue(labels.page(index: activeIndex + 1, count: count))
                .accessibilityAdjustableAction { direction in
                    let delta = direction == .increment ? 1 : -1
                    let target = ScreenCarouselMath.steppedPage(
                        from: activeIndex,
                        delta: delta,
                        count: count,
                        loop: config.loop
                    )
                    turnTo(target, stateKey: stateKey, count: count, config: config)
                }
        } else if let accessibleLabel {
            carouselContent.accessibilityLabel(accessibleLabel)
        } else {
            carouselContent
        }
    }

    private func turnTo(
        _ index: Int,
        stateKey: String,
        count: Int,
        config: ResolvedCarouselConfig
    ) {
        if let anim = transitionAnimation(config: config) {
            withAnimation(anim) {
                _ = session.setCarouselPage(
                    key: stateKey,
                    page: index,
                    pageCount: count,
                    loop: config.loop,
                    stateVar: config.stateVar
                )
            }
        } else {
            _ = session.setCarouselPage(
                key: stateKey,
                page: index,
                pageCount: count,
                loop: config.loop,
                stateVar: config.stateVar
            )
        }
    }

    private func transitionAnimation(config: ResolvedCarouselConfig) -> Animation? {
        guard !(reduceMotionOverride ?? systemReduceMotion) else { return nil }
        let seconds = Double(max(150, config.transitionMs)) / 1000.0
        return config.transition == .fade
            ? .easeInOut(duration: seconds)
            : .easeOut(duration: seconds)
    }
}

private struct CarouselDragGestureModifier: ViewModifier {
    let isEnabled: Bool
    let dragState: GestureState<CarouselDragState>
    let activeIndex: Int
    let pageCount: Int
    let containerWidth: CGFloat
    let loop: Bool
    let isRTL: Bool
    let onCommit: (Int) -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .updating(dragState) { value, state, _ in
                        if state.isHorizontalLocked == nil {
                            let dx = abs(value.translation.width)
                            let dy = abs(value.translation.height)
                            guard dx > 6 || dy > 6 else { return }
                            state.isHorizontalLocked = dx > dy
                        }
                        guard state.isHorizontalLocked == true else { return }
                        state.offset = ScreenCarouselMath.clampedDragOffset(
                            translation: value.translation.width,
                            activeIndex: activeIndex,
                            pageCount: pageCount,
                            loop: loop,
                            isRTL: isRTL
                        )
                    }
                    .onEnded { value in
                        guard ScreenCarouselMath.shouldCommitHorizontalDrag(translation: value.translation) else {
                            return
                        }
                        let delta = ScreenCarouselMath.dragCommitDelta(
                            translation: value.translation.width,
                            predictedEndTranslation: value.predictedEndTranslation.width,
                            pageWidth: containerWidth,
                            isRTL: isRTL
                        )
                        let nextIndex = ScreenCarouselMath.steppedPage(
                            from: activeIndex,
                            delta: delta,
                            count: pageCount,
                            loop: loop
                        )
                        onCommit(nextIndex)
                    }
            )
        } else {
            content
        }
    }
}

struct ScreenPageView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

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
        if let child = node.childNode {
            ScreenNodeRenderer(
                node: child,
                session: session,
                screenId: screenId,
                path: "\(path).child"
            )
            .frame(
                maxWidth: node.fillsWidth ? .infinity : nil,
                maxHeight: node.fillsHeight ? .infinity : nil,
                alignment: .topLeading
            )
        }
    }
}
