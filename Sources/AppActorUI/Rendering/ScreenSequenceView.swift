import SwiftUI
import CoreGraphics
import Foundation
import AppActorScreens

/// Pure clock accumulator keeping `<Sequence>` elapsed time consistent across pause/resume and viewport resets.
struct ScreenSequenceClockState: Sendable, Equatable {
    private(set) var elapsedMs: Double = 0
    private(set) var wasInViewport: Bool = true

    init(elapsedMs: Double = 0, wasInViewport: Bool = true) {
        self.elapsedMs = max(0, elapsedMs)
        self.wasInViewport = wasInViewport
    }

    mutating func advance(byDeltaMs deltaMs: Double, sequence: CompiledSequence) {
        guard deltaMs.isFinite, deltaMs > 0 else { return }
        let next = elapsedMs + deltaMs
        if !sequence.loop && sequence.totalDurationMs > 0 {
            elapsedMs = min(sequence.totalDurationMs, next)
        } else {
            elapsedMs = next
        }
    }

    mutating func updateViewport(isInViewport: Bool, playWhenVisible: Bool) {
        if playWhenVisible && !isInViewport {
            elapsedMs = 0
        } else if playWhenVisible && !wasInViewport && isInViewport {
            elapsedMs = 0
        }
        wasInViewport = isInViewport
    }

    mutating func reset() {
        elapsedMs = 0
    }

    func isCompleted(for sequence: CompiledSequence) -> Bool {
        !sequence.loop && sequence.totalDurationMs > 0 && elapsedMs >= sequence.totalDurationMs
    }
}

struct ScreenSequencePartState: Sendable, Equatable {
    let values: [String: SequenceSampleValue]

    init(values: [String: SequenceSampleValue]) {
        self.values = values
    }

    func number(_ key: String) -> Double? {
        values[key]?.numberValue
    }

    func string(_ key: String) -> String? {
        values[key]?.stringValue
    }

    var hasKey: (String) -> Bool {
        { values[$0] != nil }
    }

    var effectiveScaleX: CGFloat {
        let base = number("scale") ?? 1
        let sx = number("scaleX") ?? 1
        return CGFloat(max(0, base * sx))
    }

    var effectiveScaleY: CGFloat {
        let base = number("scale") ?? 1
        let sy = number("scaleY") ?? 1
        return CGFloat(max(0, base * sy))
    }
}

enum ScreenSequenceMath {
    /// Aspect-fit scale factor for a logical `viewWidth × viewHeight` stage inside `containerSize`.
    static func stageScale(viewWidth: Double, viewHeight: Double, containerSize: CGSize) -> CGFloat {
        guard viewWidth.isFinite, viewHeight.isFinite, viewWidth > 0, viewHeight > 0 else {
            return 1
        }
        let w = containerSize.width
        let h = containerSize.height
        guard w.isFinite, w > 0 else { return 1 }
        if h.isFinite, h > 0 {
            return min(w / CGFloat(viewWidth), h / CGFloat(viewHeight))
        }
        return w / CGFloat(viewWidth)
    }

    /// Samples `<Sequence>` via `AppActorScreens.MotionSampler` (uses `sampleStillSequence` under Reduce Motion).
    static func sample(
        sequence: CompiledSequence,
        elapsedMs: Double,
        reduceMotion: Bool,
        scheme: ColorSchemeMode
    ) -> SequenceSample? {
        if reduceMotion {
            return try? MotionSampler.sampleStillSequence(sequence, scheme: scheme)
        }
        return try? MotionSampler.sampleSequence(sequence, elapsedMs: elapsedMs, scheme: scheme)
    }

    static func partState(for partIndex: Int?, in sample: SequenceSample?) -> ScreenSequencePartState? {
        guard let partIndex,
              let sample,
              partIndex >= 0,
              partIndex < sample.parts.count else {
            return nil
        }
        return ScreenSequencePartState(values: sample.parts[partIndex])
    }

    /// Applies visual/content `<Sequence>` tracks onto a node before rendering,
    /// leaving spatial transform keys (`scale`/`scaleX`/`scaleY`, `rotation`/`rotateX`/`rotateY`,
    /// `offsetX`/`offsetY`, `opacity`) to `ScreenSequencePartTransformModifier` so `scale` never scales `offset`.
    static func applyPartState(to node: ScreenNode, state: ScreenSequencePartState) -> ScreenNode {
        var props = node.properties

        if let width = state.number("width") {
            props["width"] = .double(width)
        }
        if let height = state.number("height") {
            props["height"] = .double(height)
        }
        if let radius = state.number("cornerRadius") {
            props["cornerRadius"] = .object([
                "topLeading": .double(radius),
                "topTrailing": .double(radius),
                "bottomLeading": .double(radius),
                "bottomTrailing": .double(radius)
            ])
        }
        if let reveal = state.number("reveal") {
            props["reveal"] = .double(reveal)
        }
        if let progress = state.number("progress") {
            props["value"] = .double(progress)
            props["progress"] = .double(progress)
            props.removeValue(forKey: "min")
            props.removeValue(forKey: "max")
            props.removeValue(forKey: "total")
        }
        if let bgHex = state.string("background") {
            var bg = props["background"]?.objectValue ?? ["type": .string("Background")]
            bg["color"] = .string(bgHex)
            props["background"] = .object(bg)
        }
        if let colorHex = state.string("color") {
            props["color"] = .string(colorHex)
        }
        if let borderHex = state.string("borderColor") {
            if var border = props["border"]?.objectValue {
                border["color"] = .string(borderHex)
                props["border"] = .object(border)
            }
            props["borderColor"] = .string(borderHex)
        }

        // Clear all static spatial properties so ScreenSequencePartTransformModifier applies
        // each one (animated track value or static fallback) strictly once outside `scale`.
        props["opacity"] = .double(1)
        props["offset"] = .object(["x": .double(0), "y": .double(0)])
        props["offsetX"] = .double(0)
        props["offsetY"] = .double(0)
        props["rotation"] = .double(0)
        props["rotateX"] = .double(0)
        props["rotateY"] = .double(0)

        return ScreenNode(
            type: node.type,
            id: node.id,
            part: node.part,
            motion: node.motion,
            shimmer: node.shimmer,
            sequence: node.sequence,
            children: node.children,
            child: node.childNode,
            properties: props
        )
    }

    /// Resolves effective spatial transform for a `<Sequence>` part, preserving non-animated static transforms.
    static func partTransform(
        node: ScreenNode,
        state: ScreenSequencePartState
    ) -> (offsetX: CGFloat, offsetY: CGFloat, scaleX: CGFloat, scaleY: CGFloat, rotation: Double, rotateX: Double, rotateY: Double, opacity: Double) {
        let staticOffset = node.properties["offset"]?.objectValue
        let ox = CGFloat(state.number("offsetX") ?? staticOffset?["x"]?.doubleValue ?? node.double("offsetX") ?? 0)
        let oy = CGFloat(state.number("offsetY") ?? staticOffset?["y"]?.doubleValue ?? node.double("offsetY") ?? 0)
        let rot = state.number("rotation") ?? node.double("rotation") ?? 0
        let rotX = state.number("rotateX") ?? node.double("rotateX") ?? 0
        let rotY = state.number("rotateY") ?? node.double("rotateY") ?? 0
        let opacity = max(0, min(1, state.number("opacity") ?? node.double("opacity") ?? 1))
        return (ox, oy, state.effectiveScaleX, state.effectiveScaleY, rot, rotX, rotY, opacity)
    }
}

struct ScreenSequencePartTransformModifier: ViewModifier {
    let sourceNode: ScreenNode
    let state: ScreenSequencePartState?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let state {
            let t = ScreenSequenceMath.partTransform(node: sourceNode, state: state)
            let alwaysRotateX = state.values["rotateX"] != nil || (sourceNode.double("rotateX") ?? 0) != 0
            let alwaysRotateY = state.values["rotateY"] != nil || (sourceNode.double("rotateY") ?? 0) != 0
            let pivot = ScreenPlaneTransform(sourceNode, includeShear: false)
            content
                .modifier(ScreenTransformModifier(
                    rotation: t.rotation,
                    rotateX: t.rotateX,
                    rotateY: t.rotateY,
                    plane: pivot,
                    alwaysApplyRotateX: alwaysRotateX,
                    alwaysApplyRotateY: alwaysRotateY
                ))
                .scaleEffect(x: t.scaleX, y: t.scaleY, anchor: pivot.origin)
                .offset(x: t.offsetX, y: t.offsetY)
                .opacity(t.opacity)
                .allowsHitTesting(t.opacity > 0)
        } else {
            content
        }
    }
}

// MARK: - <Sequence> / <Phase> / <To> Frame-Clock Player

struct ScreenSequenceView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.isContentActive) private var isContentActive

    @State private var isInViewport = true
    @State private var hasCompletedNonLoop = false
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
        let style = ScreenSurfaceStyle.parse(from: node)
        let sequence = node.sequence ?? CompiledSequence()
        let viewWidth = max(1, CGFloat(sequence.viewWidth > 0 ? sequence.viewWidth : 1))
        let viewHeight = max(1, CGFloat(sequence.viewHeight > 0 ? sequence.viewHeight : 1))
        let reduceMotion = reduceMotionOverride ?? systemReduceMotion
        let schemeMode: ColorSchemeMode = colorScheme == .dark ? .dark : .light
        let isActiveScreen = session.activeScreen?.id == screenId
        let canPlay = ScreenMotionPolicy.shouldPlaySequence(
            sequence: sequence,
            hasCompleted: hasCompletedNonLoop,
            isVisible: session.isVisible,
            isActiveScreen: isActiveScreen,
            isBackgrounded: session.isBackgrounded,
            isCovered: session.isCovered,
            isContentActive: isContentActive,
            isInViewport: isInViewport,
            reduceMotion: reduceMotion
        )

        let stageContent: some View = Group {
            if reduceMotion {
                let stillSample = ScreenSequenceMath.sample(
                    sequence: sequence,
                    elapsedMs: 0,
                    reduceMotion: true,
                    scheme: schemeMode
                )
                stageCanvas(
                    sequence: sequence,
                    viewWidth: viewWidth,
                    viewHeight: viewHeight,
                    sample: stillSample
                )
            } else {
                TimelineView(.animation(minimumInterval: nil, paused: !canPlay)) { _ in
                    let sample: SequenceSample? = {
                        if canPlay {
                            let delta = clockBox.deltaMs(at: .now)
                            clockBox.sequenceClock.advance(byDeltaMs: delta, sequence: sequence)
                            if clockBox.sequenceClock.isCompleted(for: sequence) && !hasCompletedNonLoop {
                                Task { @MainActor in
                                    hasCompletedNonLoop = true
                                }
                            }
                        }
                        return ScreenSequenceMath.sample(
                            sequence: sequence,
                            elapsedMs: clockBox.sequenceClock.elapsedMs,
                            reduceMotion: false,
                            scheme: schemeMode
                        )
                    }()

                    stageCanvas(
                        sequence: sequence,
                        viewWidth: viewWidth,
                        viewHeight: viewHeight,
                        sample: sample
                    )
                }
            }
        }
        .aspectRatio(viewWidth / viewHeight, contentMode: .fit)
        .clipped()
        .screenSurface(style, sizeBeforePadding: true)
        .modifier(ScreenViewportTrackerModifier(isInViewport: $isInViewport))
        .onChange(of: canPlay) { playing in
            if !playing {
                clockBox.resetLastInstant()
            }
        }
        .onChange(of: isInViewport) { visible in
            if sequence.playWhenVisible {
                clockBox.sequenceClock.updateViewport(isInViewport: visible, playWhenVisible: true)
                clockBox.resetLastInstant()
                if hasCompletedNonLoop && !visible {
                    hasCompletedNonLoop = false
                }
            }
        }
        .onChange(of: reduceMotion) { _ in
            clockBox.resetLastInstant()
        }
        .onDisappear {
            clockBox.resetLastInstant()
        }

        if let label = node.string("accessibilityLabel"), !label.isEmpty {
            stageContent
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
        } else {
            stageContent
                .accessibilityHidden(true)
        }
    }

    private func stageCanvas(
        sequence: CompiledSequence,
        viewWidth: CGFloat,
        viewHeight: CGFloat,
        sample: SequenceSample?
    ) -> some View {
        GeometryReader { proxy in
            let scale = ScreenSequenceMath.stageScale(
                viewWidth: Double(viewWidth),
                viewHeight: Double(viewHeight),
                containerSize: proxy.size
            )
            VStack(alignment: .center, spacing: 0) {
                ForEach(Array(sequence.children.enumerated()), id: \.offset) { idx, child in
                    ScreenNodeRenderer(
                        node: child,
                        session: session,
                        screenId: screenId,
                        path: "\(path).children[\(idx)]"
                    )
                }
            }
            .frame(width: viewWidth, height: viewHeight, alignment: .center)
            .clipped()
            .environment(\.screenSequenceSample, sample)
            .environment(\.screenInsideSequence, true)
            .scaleEffect(scale)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }
}
