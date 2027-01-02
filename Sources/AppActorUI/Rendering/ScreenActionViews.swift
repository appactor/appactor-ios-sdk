import SwiftUI
import AppActorScreens

// MARK: - Enclosing <Package> Environment Scope

struct ScreenPackageScope: Sendable, Equatable, Hashable {
    let offeringKey: String?
    let packageKey: String

    init(offeringKey: String?, packageKey: String) {
        self.offeringKey = Self.normalizedOffering(offeringKey)
        self.packageKey = packageKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedOffering(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func normalizedKey(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func normalized(offeringKey: String?, packageKey: String?) -> ScreenPackageScope? {
        guard let key = normalizedKey(packageKey) else { return nil }
        return ScreenPackageScope(offeringKey: offeringKey, packageKey: key)
    }
}

private struct ScreenPackageContextKey: EnvironmentKey {
    static let defaultValue: ScreenPackageScope? = nil
}

extension EnvironmentValues {
    /// Active `<Package>` scope propagated to descendant `Text`, `RichText`, and `Button` nodes.
    var screenPackageContext: ScreenPackageScope? {
        get { self[ScreenPackageContextKey.self] }
        set { self[ScreenPackageContextKey.self] = newValue }
    }
}

// MARK: - Full Button Renderer

struct ScreenButtonView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    let stableId: String

    @Environment(\.enclosingCarouselId) private var enclosingCarouselId
    @Environment(\.screenPackageContext) private var packageContext
    @Environment(\.screenSelectionContext) private var selectionContext
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.isContentActive) private var isContentActive
    @State private var isInViewport = true

    init(
        node: ScreenNode,
        session: ScreenPresentationSession,
        screenId: String,
        path: String,
        stableId: String
    ) {
        self.node = node
        self.session = session
        self.screenId = screenId
        self.path = path
        self.stableId = stableId
    }

    var body: some View {
        let _ = session.stateRevision
        let _ = session.selectedPackage
        let _ = session.isStoreActionInFlight
        let _ = session.activeBusyAction
        let _ = session.inFlightNodeIds

        let enabled = node.bool("enabled") ?? true
        let resolvedAction = Self.resolveAction(
            rawAction: node.properties["onTap"],
            enclosingCarouselId: enclosingCarouselId,
            packageContext: packageContext
        )
        let onTapDict = resolvedAction?.objectValue
        let actionType = onTapDict?["type"]?.stringValue
        let waits = node.bool("waits") ?? true
        let isClose = actionType == "close"
        let isStoreAction = actionType == "purchase" || actionType == "restore"
        let checksGates = enabled && ScreenActionEvent.requiresGateValidation(onTapDict, waits: waits)
        let gateResult = checksGates
            ? session.validateCurrentScreenGates(publishErrors: false, announceFailure: false)
            : .valid

        let nodeBusy = session.inFlightNodeIds.contains(stableId)
        let busy = nodeBusy || (isStoreAction && session.isMatchingStoreBusy(action: onTapDict))
        let blockedByStore = session.isStoreActionInFlight && !isClose && !busy
        let visuallyDisabled = !enabled || !gateResult.isValid || blockedByStore
        let reduceMotion = reduceMotionOverride ?? systemReduceMotion
        let isSelected = selectionContext.isActive && selectionContext.isSelected
        let effectiveNode = ScreenNodePatchHelper.apply(
            to: node,
            selected: isSelected,
            disabled: visuallyDisabled,
            busy: busy
        )
        let style = ScreenSurfaceStyle.parse(from: effectiveNode)
        let pressScale = CGFloat(effectiveNode.double("pressScale") ?? 1.0)
        let buttonShape = ScreenAnyShape(style.clipShape, cornerRadius: style.cornerRadius, layoutDirection: layoutDirection)
        let isTicking = ScreenMotionPolicy.shouldTick(
            isVisible: session.isVisible,
            isActiveScreen: session.activeScreen?.id == screenId,
            isBackgrounded: session.isBackgrounded,
            isCovered: session.isCovered,
            isContentActive: isContentActive,
            isInViewport: isInViewport,
            reduceMotion: reduceMotion
        )
        let interaction = Self.resolveInteractionState(
            style: style,
            enabled: enabled,
            busy: busy,
            nodeBusy: nodeBusy,
            visuallyDisabled: visuallyDisabled,
            isStoreActionInFlight: session.isStoreActionInFlight,
            isClose: isClose,
            shimmer: effectiveNode.shimmer,
            reduceMotion: reduceMotion,
            isTicking: isTicking
        )
        let isVisuallyOpaque = interaction.isVisuallyOpaque
        let isInteractive = interaction.isInteractive
        let canShimmer = interaction.canShimmer
        let childContext = ScreenSelectionContext(
            isActive: selectionContext.isActive || visuallyDisabled,
            isSelected: isSelected,
            mode: selectionContext.mode,
            isEnabled: !visuallyDisabled
        )

        let button = Button {
            guard isInteractive, let resolvedAction else { return }
            let capturedGeneration = session.screenGeneration
            if let hapticStyle = effectiveNode.string("haptic"), actionType != "haptic" {
                ScreenHaptics.trigger(hapticStyle)
            }
            Task { @MainActor in
                await session.dispatchAction(
                    resolvedAction,
                    sourceNodeId: stableId,
                    expectedGeneration: capturedGeneration,
                    waits: waits
                )
            }
        } label: {
            ZStack {
                Group {
                    if let child = effectiveNode.childNode {
                        ScreenNodeRenderer(
                            node: child,
                            session: session,
                            screenId: screenId,
                            path: "\(path).child"
                        )
                        .environment(\.screenSelectionContext, childContext)
                    } else {
                        Color.clear
                    }
                }
                .opacity(busy ? 0.45 : 1.0)

                if busy {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .accessibilityHidden(true)
                }
            }
            .screenSurface(style, contentAlignment: .center, deferEffects: true)
            .overlay {
                if canShimmer {
                    ScreenShimmerOverlay(
                        config: effectiveNode.shimmer,
                        shape: buttonShape,
                        isSuppressed: busy || visuallyDisabled,
                        isActive: canShimmer
                    )
                }
            }
            .contentShape(Rectangle())
            .screenSurfaceEffects(style, applyOffset: false)
        }
        .buttonStyle(
            ScreenPressButtonStyle(
                origin: style.plane.origin,
                pressScale: pressScale,
                isInteractive: isInteractive,
                reduceMotion: reduceMotion
            )
        )
        // Gate-held buttons remain tappable so tapping surfaces inline validation errors.
        .disabled(!enabled || blockedByStore || busy || nodeBusy || !isVisuallyOpaque)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityRemoveTraits(isSelected ? [] : .isSelected)
        .modifier(OptionalButtonA11yLabelModifier(label: effectiveNode.string("accessibilityLabel")))
        .modifier(OptionalButtonA11yHintModifier(hint: gateResult.hintSummary))
        .modifier(OptionalButtonBusyValueModifier(isBusy: busy, language: session.flow.language))
        .allowsHitTesting(isVisuallyOpaque)
        .accessibilityHidden(!isVisuallyOpaque)

        let trackedButton = button.modifier(
            ScreenViewportTrackerModifier(
                isInViewport: $isInViewport,
                isEnabled: effectiveNode.shimmer?.enabled == true
            )
        )

        if let testTag = style.testTag, !testTag.isEmpty {
            trackedButton
                .accessibilityIdentifier(testTag)
                .offset(x: style.offsetX, y: style.offsetY)
        } else {
            trackedButton
                .offset(x: style.offsetX, y: style.offsetY)
        }
    }

    static func resolveInteractionState(
        style: ScreenSurfaceStyle,
        enabled: Bool,
        busy: Bool,
        nodeBusy: Bool,
        visuallyDisabled: Bool,
        isStoreActionInFlight: Bool,
        isClose: Bool,
        shimmer: ResolvedShimmerConfig?,
        reduceMotion: Bool,
        isTicking: Bool
    ) -> (isVisuallyOpaque: Bool, isInteractive: Bool, canShimmer: Bool) {
        let isVisuallyOpaque = style.opacity > 0
        let isInteractive = enabled && !busy && !nodeBusy && isVisuallyOpaque && (!isStoreActionInFlight || isClose)
        let canShimmer = isVisuallyOpaque && ScreenMotionPolicy.shouldShowShimmer(
            config: shimmer,
            isSuppressed: busy || visuallyDisabled,
            reduceMotion: reduceMotion,
            isTicking: isTicking
        )
        return (isVisuallyOpaque, isInteractive, canShimmer)
    }

    static func resolveAction(
        rawAction: JSONValue?,
        enclosingCarouselId: String?,
        packageContext: ScreenPackageScope?
    ) -> JSONValue? {
        guard let rawAction, var dict = rawAction.objectValue, let actionType = dict["type"]?.stringValue else {
            return rawAction
        }
        if (actionType == "nextPage" || actionType == "previousPage"),
           dict["carousel"]?.stringValue == nil,
           dict["target"]?.stringValue == nil,
           let enclosingCarouselId {
            dict["carousel"] = .string(enclosingCarouselId)
        }
        if (actionType == "purchase" || actionType == "select" || actionType == "selectPackage"),
           let packageContext {
            if dict["package"]?.stringValue == nil && dict["packageKey"]?.stringValue == nil {
                dict["package"] = .string(packageContext.packageKey)
            }
            if dict["offering"]?.stringValue == nil, let offeringKey = packageContext.offeringKey {
                dict["offering"] = .string(offeringKey)
            }
        }
        return .object(dict)
    }
}

private struct ScreenPressButtonStyle: ButtonStyle {
    let origin: UnitPoint
    let pressScale: CGFloat
    let isInteractive: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = isInteractive && configuration.isPressed
        let scale = pressed ? max(0.5, min(1.5, pressScale)) : 1.0
        let opacity = pressed ? 0.82 : 1.0
        let view = configuration.label
            .scaleEffect(scale, anchor: origin)
            .opacity(opacity)
        if reduceMotion {
            view
        } else {
            view.animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

// MARK: - Package Renderer (No Wrapper Box)

struct ScreenPackageView: View {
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
        let _ = session.selectedPackage
        let _ = session.isStoreActionInFlight
        let _ = session.stateRevision

        let offeringKey = ScreenPackageScope.normalizedOffering(node.string("offering"))
        let packageKey = ScreenPackageScope.normalizedKey(node.string("key"))
        let drawnFor = node.string("drawnFor")

        if let packageKey,
           let summary = session.resolvePackageSummary(offering: offeringKey, key: packageKey),
           Self.matchesDrawnFor(drawnFor: drawnFor, summary: summary),
           let child = node.childNode {
            let _ = session.recordDisplayedPackageTerms(
                offeringKey: offeringKey,
                packageKey: packageKey,
                terms: summary.terms
            )
            let isSelected = session.isPackageSelected(offeringKey: offeringKey, packageKey: packageKey)
            let selectionContext = ScreenSelectionContext(
                isActive: true,
                isSelected: isSelected,
                mode: .single,
                isEnabled: !session.isStoreActionInFlight
            )
            let scope = ScreenPackageScope(offeringKey: offeringKey, packageKey: packageKey)
            let rendered = ScreenNodeRenderer(
                node: child,
                session: session,
                screenId: screenId,
                path: "\(path).child"
            )
            .environment(\.screenSelectionContext, selectionContext)
            .environment(\.screenPackageContext, scope)

            if let testTag = node.string("testTag"), !testTag.isEmpty {
                rendered.accessibilityIdentifier(testTag)
            } else {
                rendered
            }
        }
    }

    static func matchesDrawnFor(drawnFor: String?, summary: ScreenPackageSummary) -> Bool {
        guard let drawnFor, !drawnFor.isEmpty else { return true }
        switch drawnFor {
        case "offer": return summary.hasIntroOffer
        case "noOffer": return !summary.hasIntroOffer
        default: return false
        }
    }
}

// MARK: - Native Fresh-Price Confirmation Alert

struct ScreenPriceChangeAlertModifier: ViewModifier {
    @ObservedObject var session: ScreenPresentationSession
    let isActive: Bool

    init(session: ScreenPresentationSession, isActive: Bool = true) {
        self.session = session
        self.isActive = isActive
    }

    func body(content: Content) -> some View {
        content.alert(
            item: Binding(
                get: { isActive ? session.pendingPriceChangeConfirmation : nil },
                set: { newValue in
                    if isActive && newValue == nil {
                        session.pendingPriceChangeConfirmation = nil
                    }
                }
            )
        ) { confirmation in
            Alert(
                title: Text(confirmation.title),
                message: Text(confirmation.message),
                primaryButton: .default(Text(ScreenLocalizedStrings.confirmPurchase(language: confirmation.language))) {
                    Task { @MainActor in
                        await session.confirmPendingPriceChange()
                    }
                },
                secondaryButton: .cancel(Text(ScreenLocalizedStrings.cancel(language: confirmation.language))) {
                    session.cancelPendingPriceChange()
                }
            )
        }
    }
}

// MARK: - Accessibility Helper Modifiers

private struct OptionalButtonA11yLabelModifier: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label, !label.isEmpty {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}

private struct OptionalButtonA11yHintModifier: ViewModifier {
    let hint: String?

    func body(content: Content) -> some View {
        if let hint, !hint.isEmpty {
            content.accessibilityHint(hint)
        } else {
            content
        }
    }
}

private struct OptionalButtonBusyValueModifier: ViewModifier {
    let isBusy: Bool
    let language: String

    func body(content: Content) -> some View {
        if isBusy {
            content.accessibilityValue(ScreenLocalizedStrings.voiceOver(language: language).loading)
        } else {
            content
        }
    }
}
