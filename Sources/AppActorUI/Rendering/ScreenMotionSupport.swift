import SwiftUI
import CoreGraphics
import Foundation
import AppActorScreens

// MARK: - Environment Keys

private struct ScreenReduceMotionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct ScreenStaggerDelayMsKey: EnvironmentKey {
    static let defaultValue: Int = 0
}

private struct ScreenSequenceSampleKey: EnvironmentKey {
    static let defaultValue: SequenceSample? = nil
}

private struct ScreenInsideSequenceKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

struct ScreenViewportScope: Sendable, Equatable {
    let id: UUID
    let size: CGSize

    init(id: UUID, size: CGSize) {
        self.id = id
        self.size = size
    }
}

private struct ScreenViewportScopesKey: EnvironmentKey {
    static let defaultValue: [ScreenViewportScope] = []
}

extension EnvironmentValues {
    /// Optional explicit Reduce Motion override.
    var screenReduceMotionOverride: Bool? {
        get { self[ScreenReduceMotionOverrideKey.self] }
        set { self[ScreenReduceMotionOverrideKey.self] = newValue }
    }

    /// Additional `enter` delay (ms) assigned by an enclosing staggered container.
    var screenStaggerDelayMs: Int {
        get { self[ScreenStaggerDelayMsKey.self] }
        set { self[ScreenStaggerDelayMsKey.self] = newValue }
    }

    /// Active sampled `<Sequence>` state propagated to descendant stage nodes.
    var screenSequenceSample: SequenceSample? {
        get { self[ScreenSequenceSampleKey.self] }
        set { self[ScreenSequenceSampleKey.self] = newValue }
    }

    /// `true` for descendants inside a `<Sequence>` stage (automatically marks `<ProgressBar>` decorative).
    var screenInsideSequence: Bool {
        get { self[ScreenInsideSequenceKey.self] }
        set { self[ScreenInsideSequenceKey.self] = newValue }
    }

    /// Enclosing clipped viewport coordinate spaces used to pause off-screen motion accurately.
    var screenViewportScopes: [ScreenViewportScope] {
        get { self[ScreenViewportScopesKey.self] }
        set { self[ScreenViewportScopesKey.self] = newValue }
    }
}

// MARK: - Pure Testable Motion Policy & Math

struct ScreenMotionTransform: Sendable, Equatable {
    var opacity: Double
    var offsetX: CGFloat
    var offsetY: CGFloat
    var scaleX: CGFloat
    var scaleY: CGFloat
    var rotation: Double

    static let identity = ScreenMotionTransform(
        opacity: 1,
        offsetX: 0,
        offsetY: 0,
        scaleX: 1,
        scaleY: 1,
        rotation: 0
    )

    init(
        opacity: Double = 1,
        offsetX: CGFloat = 0,
        offsetY: CGFloat = 0,
        scaleX: CGFloat = 1,
        scaleY: CGFloat = 1,
        rotation: Double = 0
    ) {
        self.opacity = opacity
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.rotation = rotation
    }

    func combined(with other: ScreenMotionTransform) -> ScreenMotionTransform {
        ScreenMotionTransform(
            opacity: opacity * other.opacity,
            offsetX: offsetX + other.offsetX,
            offsetY: offsetY + other.offsetY,
            scaleX: scaleX * other.scaleX,
            scaleY: scaleY * other.scaleY,
            rotation: rotation + other.rotation
        )
    }
}

enum ScreenMotionPolicy {
    /// Returns `true` only when frame-driven motion may tick actively.
    static func shouldTick(
        isVisible: Bool,
        isActiveScreen: Bool,
        isBackgrounded: Bool,
        isCovered: Bool,
        isContentActive: Bool,
        isInViewport: Bool,
        reduceMotion: Bool
    ) -> Bool {
        !reduceMotion
            && isVisible
            && isActiveScreen
            && !isBackgrounded
            && !isCovered
            && isContentActive
            && isInViewport
    }

    /// Sequence playback gate — always suspends off-viewport regardless of `playWhenVisible`.
    static func shouldPlaySequence(
        sequence: CompiledSequence,
        hasCompleted: Bool,
        isVisible: Bool,
        isActiveScreen: Bool,
        isBackgrounded: Bool,
        isCovered: Bool,
        isContentActive: Bool,
        isInViewport: Bool,
        reduceMotion: Bool
    ) -> Bool {
        sequence.totalDurationMs > 0
            && !hasCompleted
            && shouldTick(
                isVisible: isVisible,
                isActiveScreen: isActiveScreen,
                isBackgrounded: isBackgrounded,
                isCovered: isCovered,
                isContentActive: isContentActive,
                isInViewport: isInViewport,
                reduceMotion: reduceMotion
            )
    }

    /// Rejects empty, zero-sized, or non-finite frames and checks intersection with `viewportBounds`.
    static func isFrameVisible(_ frame: CGRect, in viewportBounds: CGRect) -> Bool {
        guard !frame.isEmpty,
              frame.width > 0,
              frame.height > 0,
              frame.minX.isFinite,
              frame.minY.isFinite,
              frame.width.isFinite,
              frame.height.isFinite,
              !viewportBounds.isEmpty,
              viewportBounds.width > 0,
              viewportBounds.height > 0 else {
            return false
        }
        return frame.intersects(viewportBounds)
    }

    /// Autoplay gate for `<Carousel>` matching background/cover/inactive/viewport/drag/Reduce Motion rules.
    static func shouldAutoPlayCarousel(
        intervalMs: Int?,
        pageCount: Int,
        loop: Bool,
        activeIndex: Int,
        isDragging: Bool,
        isVisible: Bool,
        isActiveScreen: Bool,
        isBackgrounded: Bool,
        isCovered: Bool,
        isContentActive: Bool,
        isInViewport: Bool,
        reduceMotion: Bool
    ) -> Bool {
        guard let intervalMs, intervalMs > 0, pageCount > 1, !isDragging else {
            return false
        }
        guard shouldTick(
            isVisible: isVisible,
            isActiveScreen: isActiveScreen,
            isBackgrounded: isBackgrounded,
            isCovered: isCovered,
            isContentActive: isContentActive,
            isInViewport: isInViewport,
            reduceMotion: reduceMotion
        ) else {
            return false
        }
        return loop || activeIndex < pageCount - 1
    }

    static func enterDelayMs(baseDelayMs: Int, staggerDelayMs: Int, reduceMotion: Bool) -> Int {
        guard !reduceMotion else { return 0 }
        return max(0, baseDelayMs) + max(0, staggerDelayMs)
    }

    /// Returns `false` while an active `enter` animation is still waiting in its delay window
    /// or nearly invisible (`opacity <= 0.05`), blocking blind taps and VoiceOver focus.
    static func isEnterInteractive(
        enter: ResolvedEnterMotion?,
        hasActiveEnter: Bool = true,
        elapsedMs: Double,
        staggerDelayMs: Int,
        reduceMotion: Bool,
        enterOpacity: Double
    ) -> Bool {
        guard !reduceMotion, let enter, hasActiveEnter, enter.preset != .none else {
            return true
        }
        let totalDelayMs = enterDelayMs(
            baseDelayMs: enter.delayMs,
            staggerDelayMs: staggerDelayMs,
            reduceMotion: false
        )
        return elapsedMs >= Double(totalDelayMs) && enterOpacity > 0.05
    }

    static func shouldShowShimmer(
        config: ResolvedShimmerConfig?,
        isSuppressed: Bool,
        reduceMotion: Bool,
        isTicking: Bool,
        opacity: Double = 1.0
    ) -> Bool {
        guard let config, config.enabled, config.shimmerMs > 0 else { return false }
        return !isSuppressed && !reduceMotion && isTicking && opacity.isFinite && opacity > 0.05
    }

    /// Normalized shimmer sweep progress (`-1` to `1`, reversed in RTL).
    static func shimmerProgress(elapsedMs: Double, shimmerMs: Int, isRTL: Bool) -> CGFloat {
        guard shimmerMs > 0, elapsedMs.isFinite, elapsedMs >= 0 else { return 0 }
        let period = Double(shimmerMs)
        let phase = elapsedMs.truncatingRemainder(dividingBy: period) / period
        let linear = (phase * 2.0) - 1.0
        return CGFloat(isRTL ? -linear : linear)
    }

    /// Samples an `enter` preset at eased progress `0...1`, flipping horizontal slides in RTL.
    static func enterTransform(
        preset: EnterMotionPreset,
        progress: Double,
        isRTL: Bool
    ) -> ScreenMotionTransform {
        let p = max(0, min(1, progress.isFinite ? progress : 1))
        let inv = 1.0 - p
        switch preset {
        case .none, .other:
            return .identity
        case .fade:
            return ScreenMotionTransform(opacity: p)
        case .rise:
            return ScreenMotionTransform(opacity: p, offsetY: CGFloat(16.0 * inv))
        case .drop:
            return ScreenMotionTransform(opacity: p, offsetY: CGFloat(-16.0 * inv))
        case .scale:
            let s = CGFloat(0.92 + 0.08 * p)
            return ScreenMotionTransform(opacity: p, scaleX: s, scaleY: s)
        case .slideLeading:
            let base: Double = isRTL ? 24.0 : -24.0
            return ScreenMotionTransform(opacity: p, offsetX: CGFloat(base * inv))
        case .slideTrailing:
            let base: Double = isRTL ? -24.0 : 24.0
            return ScreenMotionTransform(opacity: p, offsetX: CGFloat(base * inv))
        }
    }

    /// Samples an `ambient` loop preset at `elapsedMs`.
    static func ambientTransform(
        preset: AmbientMotionPreset,
        elapsedMs: Double,
        periodMs: Int
    ) -> ScreenMotionTransform {
        guard periodMs > 0, elapsedMs.isFinite, elapsedMs >= 0 else { return .identity }
        let period = Double(periodMs)
        let phase = elapsedMs.truncatingRemainder(dividingBy: period) / period
        // Symmetric smooth wave peaking at 0.5 (`0 -> 1 -> 0`).
        let wave = 0.5 - 0.5 * cos(phase * 2.0 * .pi)

        switch preset {
        case .none, .other:
            return .identity
        case .float:
            return ScreenMotionTransform(offsetY: CGFloat(-6.0 * wave))
        case .pulse:
            return ScreenMotionTransform(opacity: 1.0 - 0.28 * wave)
        case .breathe:
            let s = CGFloat(1.0 + 0.03 * wave)
            return ScreenMotionTransform(scaleX: s, scaleY: s)
        case .spin:
            return ScreenMotionTransform(rotation: phase * 360.0)
        }
    }
}

// MARK: - Internal Non-Publishing Frame Clock Box

final class FrameClockBox {
    var lastInstant: ContinuousClock.Instant?
    var elapsedMs: Double = 0
    var offsetPx: CGFloat = 0
    var sequenceClock = ScreenSequenceClockState()

    func resetLastInstant() {
        lastInstant = nil
    }

    func deltaMs(at now: ContinuousClock.Instant) -> Double {
        defer { lastInstant = now }
        guard let previous = lastInstant else { return 0 }
        let elapsed = previous.duration(to: now)
        return max(0, Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15)
    }
}

// MARK: - Viewport Visibility Tracker

struct ScreenViewportContainerModifier: ViewModifier {
    @Environment(\.screenViewportScopes) private var parentScopes
    @State private var spaceId = UUID()
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        let nextScopes = (size.width > 0 && size.height > 0)
            ? parentScopes + [ScreenViewportScope(id: spaceId, size: size)]
            : parentScopes

        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { updateSize(proxy.size) }
                        .onChange(of: proxy.size) { updateSize($0) }
                }
            }
            .coordinateSpace(name: spaceId)
            .environment(\.screenViewportScopes, nextScopes)
    }

    private func updateSize(_ newSize: CGSize) {
        guard newSize.width.isFinite, newSize.height.isFinite else { return }
        if abs(size.width - newSize.width) > 0.5 || abs(size.height - newSize.height) > 0.5 {
            size = newSize
        }
    }
}

struct ScreenViewportTrackerModifier: ViewModifier {
    @Binding var isInViewport: Bool
    var isEnabled: Bool = true
    @Environment(\.screenViewportScopes) private var viewportScopes

    func body(content: Content) -> some View {
        if isEnabled {
            content.background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            update(proxy: proxy)
                        }
                        .onChange(of: proxy.size) { _ in
                            update(proxy: proxy)
                        }
                        .onChange(of: proxy.frame(in: .global)) { _ in
                            update(proxy: proxy)
                        }
                        .onChange(of: viewportScopes) { _ in
                            update(proxy: proxy)
                        }
                }
            }
        } else {
            content
        }
    }

    private func update(proxy: GeometryProxy) {
        let globalFrame = proxy.frame(in: .global)
        guard !globalFrame.isEmpty, globalFrame.width > 0, globalFrame.height > 0 else {
            if isInViewport { isInViewport = false }
            return
        }

        let visible: Bool
        if !viewportScopes.isEmpty {
            visible = viewportScopes.allSatisfy { scope in
                let localFrame = proxy.frame(in: .named(scope.id))
                return ScreenMotionPolicy.isFrameVisible(localFrame, in: CGRect(origin: .zero, size: scope.size))
            }
        } else {
            #if os(iOS) && canImport(UIKit)
            visible = ScreenMotionPolicy.isFrameVisible(globalFrame, in: UIScreen.main.bounds)
            #else
            visible = true
            #endif
        }

        if isInViewport != visible {
            isInViewport = visible
        }
    }
}

// MARK: - Shimmer Overlay

struct ScreenShimmerOverlay: View {
    let config: ResolvedShimmerConfig?
    let shape: ScreenAnyShape
    let isSuppressed: Bool
    let isActive: Bool
    let visibleOpacity: Double

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var clockBox = FrameClockBox()

    init(
        config: ResolvedShimmerConfig?,
        shape: ScreenAnyShape,
        isSuppressed: Bool = false,
        isActive: Bool = true,
        visibleOpacity: Double = 1.0
    ) {
        self.config = config
        self.shape = shape
        self.isSuppressed = isSuppressed
        self.isActive = isActive
        self.visibleOpacity = visibleOpacity
    }

    var body: some View {
        let reduceMotion = reduceMotionOverride ?? systemReduceMotion
        let shouldAnimate = ScreenMotionPolicy.shouldShowShimmer(
            config: config,
            isSuppressed: isSuppressed,
            reduceMotion: reduceMotion,
            isTicking: isActive,
            opacity: visibleOpacity
        )

        if let config, shouldAnimate {
            TimelineView(.animation(minimumInterval: nil, paused: !shouldAnimate)) { _ in
                let delta = clockBox.deltaMs(at: .now)
                let elapsed: Double = {
                    clockBox.elapsedMs += delta
                    return clockBox.elapsedMs
                }()
                let progress = ScreenMotionPolicy.shimmerProgress(
                    elapsedMs: elapsed,
                    shimmerMs: config.shimmerMs,
                    isRTL: layoutDirection == .rightToLeft
                )

                GeometryReader { proxy in
                    let width = max(1, proxy.size.width)
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.3),
                            .init(color: Color.white.opacity(0.36), location: 0.5),
                            .init(color: .clear, location: 0.7)
                        ],
                        startPoint: UnitPoint(x: 0, y: 0.35),
                        endPoint: UnitPoint(x: 1, y: 0.65)
                    )
                    .offset(x: width * progress)
                }
            }
            .clipShape(shape)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: shouldAnimate) { active in
                if !active {
                    clockBox.resetLastInstant()
                }
            }
            .onDisappear {
                clockBox.resetLastInstant()
            }
        }
    }
}

// MARK: - Reusable Motion Modifier (`enter`, `ambient`, `shimmer`, Sequence `partIndex`)

struct ScreenMotionModifier: ViewModifier {
    let node: ScreenNode
    let sourceNode: ScreenNode
    let partState: ScreenSequencePartState?
    let includeShimmer: Bool
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.screenStaggerDelayMs) private var staggerDelayMs
    @Environment(\.isContentActive) private var isContentActive
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var isInViewport = true
    @State private var enterFinished = false
    @State private var clockBox = FrameClockBox()

    init(
        node: ScreenNode,
        sourceNode: ScreenNode,
        partState: ScreenSequencePartState?,
        includeShimmer: Bool,
        session: ScreenPresentationSession,
        screenId: String
    ) {
        self.node = node
        self.sourceNode = sourceNode
        self.partState = partState
        self.includeShimmer = includeShimmer
        self.session = session
        self.screenId = screenId
    }

    func body(content: Content) -> some View {
        let reduceMotion = reduceMotionOverride ?? systemReduceMotion
        let enter = node.motion?.enter
        let ambient = node.motion?.ambient
        let shimmer = includeShimmer ? node.shimmer : nil
        let isActiveScreen = session.activeScreen?.id == screenId
        let canTick = ScreenMotionPolicy.shouldTick(
            isVisible: session.isVisible,
            isActiveScreen: isActiveScreen,
            isBackgrounded: session.isBackgrounded,
            isCovered: session.isCovered,
            isContentActive: isContentActive,
            isInViewport: isInViewport,
            reduceMotion: reduceMotion
        )

        let hasActiveEnter = !reduceMotion && enter != nil && enter!.preset != .none && !enterFinished
        let hasActiveAmbient = !reduceMotion && ambient != nil && ambient!.preset != .none
        let shouldTimelineTick = canTick && (hasActiveEnter || hasActiveAmbient)

        let totalEnterDelayMs = enter.map {
            ScreenMotionPolicy.enterDelayMs(
                baseDelayMs: $0.delayMs,
                staggerDelayMs: staggerDelayMs,
                reduceMotion: reduceMotion
            )
        } ?? 0
        let totalEnterEndMs = Double(totalEnterDelayMs + (enter?.durationMs ?? 0))

        let style = ScreenSurfaceStyle.parse(from: node)
        let shape = ScreenAnyShape(style.clipShape, cornerRadius: style.cornerRadius, layoutDirection: layoutDirection)

        TimelineView(.animation(minimumInterval: nil, paused: !shouldTimelineTick)) { _ in
            let elapsed: Double = {
                if shouldTimelineTick {
                    clockBox.elapsedMs += clockBox.deltaMs(at: .now)
                }
                return clockBox.elapsedMs
            }()
            let enterTransform: ScreenMotionTransform = {
                guard let enter, hasActiveEnter else { return .identity }
                let progress = (try? MotionCurves.sampleProgress(
                    elapsedMs: elapsed,
                    delayMs: Double(totalEnterDelayMs),
                    durationMs: Double(max(1, enter.durationMs)),
                    curve: enter.curve,
                    loop: false
                )) ?? 1.0
                return ScreenMotionPolicy.enterTransform(
                    preset: enter.preset,
                    progress: progress,
                    isRTL: layoutDirection == .rightToLeft
                )
            }()
            let ambientTransform: ScreenMotionTransform = {
                guard let ambient, hasActiveAmbient else { return .identity }
                let ambientElapsed = enter != nil ? max(0, elapsed - totalEnterEndMs) : elapsed
                if enter != nil && hasActiveEnter && elapsed < totalEnterEndMs {
                    return .identity
                }
                return ScreenMotionPolicy.ambientTransform(
                    preset: ambient.preset,
                    elapsedMs: ambientElapsed,
                    periodMs: ambient.periodMs
                )
            }()
            let combined = enterTransform.combined(with: ambientTransform)
            let isEntranceInteractive = ScreenMotionPolicy.isEnterInteractive(
                enter: enter,
                hasActiveEnter: hasActiveEnter,
                elapsedMs: elapsed,
                staggerDelayMs: staggerDelayMs,
                reduceMotion: reduceMotion,
                enterOpacity: enterTransform.opacity
            )

            content
                .overlay {
                    if let shimmer {
                        ScreenShimmerOverlay(
                            config: shimmer,
                            shape: shape,
                            isSuppressed: node.bool("enabled") == false,
                            isActive: canTick,
                            visibleOpacity: combined.opacity * style.opacity
                        )
                        .screenSurfaceEffects(style)
                    }
                }
                .modifier(ScreenSequencePartTransformModifier(sourceNode: sourceNode, state: partState))
                .scaleEffect(x: combined.scaleX, y: combined.scaleY, anchor: style.plane.origin)
                .rotationEffect(.degrees(combined.rotation), anchor: style.plane.origin)
                .offset(x: combined.offsetX, y: combined.offsetY)
                .opacity(combined.opacity)
                .allowsHitTesting(isEntranceInteractive)
                .accessibilityHidden(!isEntranceInteractive)
        }
        .task(id: "\(hasActiveEnter)|\(canTick)|\(Int(totalEnterEndMs))") {
            guard hasActiveEnter, canTick else { return }
            while !Task.isCancelled && clockBox.elapsedMs < totalEnterEndMs {
                let remainingMs = max(16.0, totalEnterEndMs - clockBox.elapsedMs)
                do {
                    try await Task.sleep(for: .milliseconds(Int(ceil(remainingMs))), clock: .continuous)
                } catch {
                    return
                }
            }
            if !Task.isCancelled && clockBox.elapsedMs >= totalEnterEndMs {
                enterFinished = true
            }
        }
        .modifier(ScreenViewportTrackerModifier(isInViewport: $isInViewport))
        .onChange(of: shouldTimelineTick) { ticking in
            if !ticking {
                clockBox.resetLastInstant()
            }
        }
        .onChange(of: reduceMotion) { reduced in
            if reduced {
                clockBox.resetLastInstant()
            }
        }
        .onDisappear {
            clockBox.resetLastInstant()
        }
    }
}
