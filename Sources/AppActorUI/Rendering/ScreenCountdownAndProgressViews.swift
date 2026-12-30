import SwiftUI
import AppActorScreens

enum ScreenCountdownFormatter {
    static func units(for format: String) -> [Int] {
        switch format {
        case "dhms": return [86_400, 3_600, 60, 1]
        case "ms": return [60, 1]
        default: return [3_600, 60, 1]
        }
    }

    static func elapsedSeconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Double {
        let duration = start.duration(to: end)
        return Double(duration.components.seconds) + (Double(duration.components.attoseconds) / 1e18)
    }

    static func secondsLeft(from remainingSeconds: Double) -> Int {
        guard remainingSeconds.isFinite, remainingSeconds > 0 else { return 0 }
        return Int(ceil(remainingSeconds))
    }

    static func initialFirstFieldWidth(
        remainingSeconds: Double,
        format: String
    ) -> Int {
        let firstUnit = units(for: format)[0]
        let firstValue = secondsLeft(from: remainingSeconds) / firstUnit
        return max(2, String(firstValue).count)
    }

    /// Formats remaining seconds into fixed-width colon-separated Latin digits.
    static func format(
        remainingSeconds: Double,
        format: String,
        initialFirstFieldWidth: Int
    ) -> String {
        var left = secondsLeft(from: remainingSeconds)
        let unitList = units(for: format)
        let leadWidth = max(2, initialFirstFieldWidth)

        return unitList.enumerated().map { index, unit in
            let value = left / unit
            left -= value * unit
            let width = index == 0 ? leadWidth : 2
            let digits = String(value)
            if digits.count >= width {
                return digits
            }
            return String(repeating: "0", count: width - digits.count) + digits
        }.joined(separator: ":")
    }

    /// Seconds to sleep until the next whole-second visual boundary.
    static func sleepSecondsToNextTick(remainingSeconds: Double) -> Double {
        guard remainingSeconds.isFinite, remainingSeconds > 0 else { return 0 }
        let remainingMs = (remainingSeconds * 1000.0).rounded(.up)
        guard remainingMs.isFinite, remainingMs >= 1 else { return 0.001 }
        let remainderMs = remainingMs.truncatingRemainder(dividingBy: 1000.0)
        let delayMs = remainderMs == 0 ? 1000.0 : remainderMs
        return delayMs / 1000.0
    }
}

enum ScreenProgressBarMath {
    /// Resolves a finite numeric value from `value`/`progress` and optional `min`..`total`/`max`, clamped to `0...1`.
    /// Supports direct numbers as well as simple state variable bindings (`"state.foo"` or `"{state.foo}"`).
    static func evaluate(
        node: ScreenNode,
        stateStore: FlowStateStore? = nil
    ) -> Double {
        if node.bool("indeterminate") == true {
            return 0
        }
        let rawValue = node.properties["value"] ?? node.properties["progress"]
        guard let numericValue = resolveNumber(rawValue, stateStore: stateStore) else {
            return 0
        }
        let minValue = resolveNumber(node.properties["min"], stateStore: stateStore) ?? 0
        let totalValue = resolveNumber(node.properties["total"] ?? node.properties["max"], stateStore: stateStore)

        guard numericValue.isFinite, minValue.isFinite else {
            return 0
        }

        let ratio: Double
        if let totalValue {
            guard totalValue.isFinite, totalValue > minValue else { return 0 }
            ratio = (numericValue - minValue) / (totalValue - minValue)
        } else {
            ratio = numericValue
        }

        guard ratio.isFinite else { return 0 }
        return max(0, min(1, ratio))
    }

    static func clamp(_ value: Double, min lower: Double = 0, max upper: Double = 1) -> Double {
        guard value.isFinite, lower.isFinite, upper.isFinite, upper >= lower else { return lower }
        return max(lower, min(upper, value))
    }

    static func percentage(for ratio: Double) -> Int {
        Int((clamp(ratio) * 100.0).rounded())
    }

    private static func resolveNumber(_ value: JSONValue?, stateStore: FlowStateStore?) -> Double? {
        guard let value else { return nil }
        if let direct = value.doubleValue {
            return direct.isFinite ? direct : nil
        }
        guard let rawString = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawString.isEmpty else {
            return nil
        }
        if let parsed = Double(rawString), parsed.isFinite {
            return parsed
        }
        guard let stateStore else { return nil }
        let stripped: String
        if rawString.hasPrefix("{"), rawString.hasSuffix("}"), rawString.count > 2 {
            stripped = String(rawString.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            stripped = rawString
        }
        let varName = stripped.hasPrefix("state.") ? String(stripped.dropFirst(6)) : stripped
        guard let stateValue = stateStore.get(varName) else { return nil }
        switch stateValue {
        case .number(let number):
            return number.isFinite ? number : nil
        case .string(let text):
            guard let parsed = Double(text), parsed.isFinite else { return nil }
            return parsed
        case .bool:
            return nil
        }
    }
}

// MARK: - Countdown

struct ScreenCountdownView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isContentActive) private var isContentActive

    @State private var tickInstant: ContinuousClock.Instant = .now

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
        let format = node.string("format") ?? "hms"
        let until = node.double("until")
        let durationSeconds = node.double("durationSeconds") ?? node.double("duration")
        let stateKey = session.containerStateKey(screenId: screenId, node: node, path: path)
        let anchor = session.countdownAnchor(
            key: stateKey,
            until: until,
            durationSeconds: durationSeconds,
            format: format,
            at: tickInstant
        )
        let remaining = anchor.remainingSeconds(at: tickInstant)
        let isEnded = remaining <= 0
        let digits = ScreenCountdownFormatter.format(
            remainingSeconds: remaining,
            format: format,
            initialFirstFieldWidth: anchor.initialFormatWidth
        )
        let effectiveNode = isEnded ? Self.applyEndedPatch(to: node) : node
        let style = ScreenSurfaceStyle.parse(from: effectiveNode)
        let baseSize = effectiveNode.double("fontSize").map { CGFloat($0) }
        let textStyle = ScreenTypography.textStyle(from: effectiveNode.string("style"))
        let weight = ScreenTypography.fontWeight(from: effectiveNode.int("fontWeight"))
        let family = effectiveNode.string("fontFamily")
        let align = ScreenTypography.textAlignment(from: effectiveNode.string("align"))
        let color = ScreenStyleParser.resolveColor(effectiveNode.properties["color"], colorScheme: colorScheme) ?? .primary
        let accessibilityLabel = node.string("accessibilityLabel")
        let completionAction = node.properties["onComplete"] ?? node.properties["onEnd"]

        let isScreenActive = session.activeScreen?.id == screenId
        let taskKey = "\(stateKey)|\(isContentActive)|\(isScreenActive)|\(session.isVisible)|\(session.isBackgrounded)|\(session.isCovered)|\(session.isDismissed)"
        DynamicTypeScaledTextWrapper(
            baseSize: baseSize ?? 17,
            hasExplicitSize: baseSize != nil,
            textStyle: textStyle,
            dynamicTypeSize: dynamicTypeSize
        ) { scaledSize in
            let font = ScreenTypography.makeFont(
                size: baseSize,
                weight: weight,
                family: family,
                design: .default,
                textStyle: textStyle,
                scaledSize: baseSize != nil ? scaledSize : nil
            )

            let base = Text(digits)
                .font(font)
                .monospacedDigit()
                .foregroundColor(color)
                .multilineTextAlignment(align)
                .environment(\.layoutDirection, .leftToRight)
                .screenSurface(style, contentAlignment: ScreenTypography.frameAlignment(for: align))
                .accessibilityElement(children: .ignore)
                .accessibilityValue(digits)
                .accessibilityAddTraits(.updatesFrequently)

            if let accessibilityLabel, !accessibilityLabel.isEmpty {
                base.accessibilityLabel(accessibilityLabel)
            } else {
                base
            }
        }
            .task(id: taskKey) {
                guard !session.isDismissed,
                      session.isVisible,
                      !session.isBackgrounded,
                      !session.isCovered,
                      isContentActive,
                      session.activeScreen?.id == screenId else {
                    return
                }
                let now = ContinuousClock.now
                tickInstant = now
                await session.handleCountdownCompletionIfNeeded(
                    key: stateKey,
                    screenId: screenId,
                    until: until,
                    durationSeconds: durationSeconds,
                    format: format,
                    action: completionAction,
                    sourceNodeId: stateKey,
                    at: now
                )

                while !Task.isCancelled
                        && !session.isDismissed
                        && session.isVisible
                        && !session.isBackgrounded
                        && !session.isCovered
                        && isContentActive
                        && session.activeScreen?.id == screenId {
                    let currentNow = ContinuousClock.now
                    let left = anchor.remainingSeconds(at: currentNow)
                    if left <= 0 {
                        tickInstant = currentNow
                        await session.handleCountdownCompletionIfNeeded(
                            key: stateKey,
                            screenId: screenId,
                            until: until,
                            durationSeconds: durationSeconds,
                            format: format,
                            action: completionAction,
                            sourceNodeId: stateKey,
                            at: currentNow
                        )
                        break
                    }
                    let sleepSec = ScreenCountdownFormatter.sleepSecondsToNextTick(remainingSeconds: left)
                    do {
                        try await Task.sleep(for: .seconds(sleepSec), clock: .continuous)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    let wakeNow = ContinuousClock.now
                    tickInstant = wakeNow
                    if anchor.remainingSeconds(at: wakeNow) <= 0 {
                        await session.handleCountdownCompletionIfNeeded(
                            key: stateKey,
                            screenId: screenId,
                            until: until,
                            durationSeconds: durationSeconds,
                            format: format,
                            action: completionAction,
                            sourceNodeId: stateKey,
                            at: wakeNow
                        )
                        break
                    }
                }
            }
    }

    private static func applyEndedPatch(to node: ScreenNode) -> ScreenNode {
        guard let patch = node.object("ended") else { return node }
        var merged = node.properties
        for (key, value) in patch {
            merged[key] = value
        }
        return ScreenNode(
            type: node.type,
            id: node.id,
            part: node.part,
            motion: node.motion,
            shimmer: node.shimmer,
            sequence: node.sequence,
            children: node.children,
            child: node.childNode,
            properties: merged
        )
    }
}

// MARK: - ProgressBar (Linear & Ring)

struct ScreenProgressBarView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let decorative: Bool
    let screenId: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.screenInsideSequence) private var insideSequence
    @Environment(\.isContentActive) private var isContentActive

    @State private var indeterminatePhase: CGFloat = 0
    @State private var isInViewport = true

    private var reduceMotion: Bool {
        reduceMotionOverride ?? systemReduceMotion
    }

    init(
        node: ScreenNode,
        session: ScreenPresentationSession,
        decorative: Bool = false,
        screenId: String? = nil
    ) {
        self.node = node
        self.session = session
        self.decorative = decorative
        self.screenId = screenId
    }

    var body: some View {
        let _ = session.stateRevision
        let isDecorative = decorative || insideSequence || (node.bool("decorative") == true)
        let isRing = node.string("variant") == "ring"
        let indeterminate = node.bool("indeterminate") == true
        let effectiveReduceMotion = reduceMotion
        let isActiveScreen = screenId.map { session.activeScreen?.id == $0 } ?? true
        let isActiveForTick = ScreenMotionPolicy.shouldTick(
            isVisible: session.isVisible,
            isActiveScreen: isActiveScreen,
            isBackgrounded: session.isBackgrounded,
            isCovered: session.isCovered,
            isContentActive: isContentActive,
            isInViewport: isInViewport,
            reduceMotion: effectiveReduceMotion
        )
        let ratio = indeterminate ? 0.0 : ScreenProgressBarMath.evaluate(node: node, stateStore: session.stateStore)
        let pct = ScreenProgressBarMath.percentage(for: ratio)
        let fillColor = ScreenStyleParser.resolveColor(node.properties["fillColor"], colorScheme: colorScheme) ?? .accentColor
        let trackColor = ScreenStyleParser.resolveColor(node.properties["trackColor"], colorScheme: colorScheme)
            ?? Color.secondary.opacity(0.22)
        let accessibilityLabel = node.string("accessibilityLabel")
        let style = ScreenSurfaceStyle.parse(from: node)

        let rawBar: AnyView = isRing
            ? AnyView(ringView(ratio: ratio, indeterminate: indeterminate, fillColor: fillColor, trackColor: trackColor))
            : AnyView(linearView(ratio: ratio, indeterminate: indeterminate, fillColor: fillColor, trackColor: trackColor))

        let surfaced = rawBar
            .screenSurface(style)
            .modifier(ScreenViewportTrackerModifier(isInViewport: $isInViewport, isEnabled: indeterminate))
            .task(id: "\(indeterminate)|\(effectiveReduceMotion)|\(isActiveForTick)") {
                var resetTransaction = Transaction(animation: nil)
                resetTransaction.disablesAnimations = true
                withTransaction(resetTransaction) {
                    indeterminatePhase = 0
                }
                guard indeterminate, !effectiveReduceMotion, isActiveForTick else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                    indeterminatePhase = 1.0
                }
            }
            .onDisappear {
                var resetTransaction = Transaction(animation: nil)
                resetTransaction.disablesAnimations = true
                withTransaction(resetTransaction) {
                    indeterminatePhase = 0
                }
            }

        if isDecorative {
            surfaced.accessibilityHidden(true)
        } else {
            let accessible = surfaced
                .accessibilityElement(children: .ignore)
                .modifier(OptionalProgressLabelModifier(label: accessibilityLabel))
            if indeterminate {
                accessible
            } else {
                accessible.accessibilityValue("\(pct)%")
            }
        }
    }

    @ViewBuilder
    private func linearView(
        ratio: Double,
        indeterminate: Bool,
        fillColor: Color,
        trackColor: Color
    ) -> some View {
        let height = CGFloat(max(1, node.double("height") ?? 4))
        let cornerRadius = CGFloat(max(0, node.double("cornerRadius") ?? Double(height / 2)))
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        GeometryReader { proxy in
            let fullWidth = max(0, proxy.size.width)
            let isStaticIndeterminate = indeterminate && reduceMotion
            let fillWidth = isStaticIndeterminate
                ? fullWidth * 0.25
                : (indeterminate ? fullWidth * 0.35 : fullWidth * CGFloat(ratio))
            let isRTL = layoutDirection == .rightToLeft
            let leadingShift: CGFloat = {
                if isStaticIndeterminate {
                    let centered = (fullWidth - fillWidth) / 2
                    return isRTL ? -centered : centered
                }
                if indeterminate {
                    return ((fullWidth + fillWidth) * indeterminatePhase - fillWidth) * (isRTL ? -1 : 1)
                }
                return 0
            }()

            ZStack(alignment: .leading) {
                shape.fill(trackColor)
                if fillWidth > 0 {
                    shape
                        .fill(fillColor)
                        .frame(width: fillWidth, height: height)
                        .offset(x: leadingShift)
                }
            }
            .clipShape(shape)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func ringView(
        ratio: Double,
        indeterminate: Bool,
        fillColor: Color,
        trackColor: Color
    ) -> some View {
        let size = CGFloat(max(8, node.double("size") ?? 32))
        let strokeWidth = CGFloat(max(1, min(Double(size / 2 - 0.5), node.double("strokeWidth") ?? 4)))
        let startTrim: CGFloat = 0
        let endTrim: CGFloat = indeterminate ? 0.25 : CGFloat(ratio)

        ZStack {
            Circle()
                .stroke(trackColor, lineWidth: strokeWidth)
            if endTrim > 0 {
                Circle()
                    .trim(from: startTrim, to: endTrim)
                    .stroke(
                        fillColor,
                        style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(indeterminate ? Double(indeterminatePhase * 360) - 90 : -90))
            }
        }
        .padding(strokeWidth / 2)
        .frame(width: size, height: size)
    }
}
