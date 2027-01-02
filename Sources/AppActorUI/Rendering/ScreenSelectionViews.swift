import SwiftUI
import AppActorScreens

// MARK: - Selection Environment Context (Choice -> SelectionIndicator & Patches)

enum ScreenSelectionMode: String, Sendable, Equatable {
    case single
    case multi
}

struct ScreenSelectionContext: Sendable, Equatable {
    let isActive: Bool
    let isSelected: Bool
    let mode: ScreenSelectionMode
    let isEnabled: Bool

    static let inactive = ScreenSelectionContext(
        isActive: false,
        isSelected: false,
        mode: .single,
        isEnabled: true
    )

    init(
        isActive: Bool = true,
        isSelected: Bool,
        mode: ScreenSelectionMode,
        isEnabled: Bool = true
    ) {
        self.isActive = isActive
        self.isSelected = isSelected
        self.mode = mode
        self.isEnabled = isEnabled
    }
}

private struct ScreenSelectionContextKey: EnvironmentKey {
    static let defaultValue: ScreenSelectionContext = .inactive
}

extension EnvironmentValues {
    var screenSelectionContext: ScreenSelectionContext {
        get { self[ScreenSelectionContextKey.self] }
        set { self[ScreenSelectionContextKey.self] = newValue }
    }
}

// MARK: - State Patch Merging Helper (selected / disabled / invalid)

enum ScreenNodePatchHelper {
    static func applySelection(to node: ScreenNode, context: ScreenSelectionContext) -> ScreenNode {
        guard context.isActive else { return node }
        return apply(
            to: node,
            selected: context.isSelected,
            disabled: !context.isEnabled,
            invalid: false
        )
    }

    static func apply(
        to node: ScreenNode,
        selected: Bool = false,
        disabled: Bool = false,
        invalid: Bool = false,
        busy: Bool = false
    ) -> ScreenNode {
        let selectedPatch = selected ? node.object("selected") : nil
        let disabledPatch = disabled ? node.object("disabled") : nil
        let invalidPatch = invalid ? node.object("invalid") : nil
        let busyPatch = busy ? node.object("busy") : nil
        guard selectedPatch != nil || disabledPatch != nil || invalidPatch != nil || busyPatch != nil else {
            return node
        }
        var merged = node.properties
        if let selectedPatch {
            for (key, value) in selectedPatch { merged[key] = value }
        }
        if let disabledPatch {
            for (key, value) in disabledPatch { merged[key] = value }
        }
        if let busyPatch {
            for (key, value) in busyPatch { merged[key] = value }
        }
        if let invalidPatch {
            for (key, value) in invalidPatch where key != "placeholderColor" {
                merged[key] = value
            }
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

// MARK: - Shared Selection Indicator Geometry

enum SelectionIndicatorGeometry {
    static let units: CGFloat = 24
    static let stroke: CGFloat = 2
    static let squareRadius: CGFloat = 6
    static let checkPath = "M7 12.5l3.5 3.5l6.5 -7"
    static let checkStroke: CGFloat = 2.5
    static let knobRadius: CGFloat = 10
    static let knobInset: CGFloat = 2
    static let switchAspect: CGFloat = 1.625
}

// MARK: - ChoiceGroup

struct ScreenChoiceGroupView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.layoutDirection) private var layoutDirection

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
        let style = ScreenSurfaceStyle.parse(from: node)
        let name = node.string("name") ?? ""
        let selectMode = node.string("select") ?? "one"
        let stateVar = selectMode == "one" ? node.string("stateVar") : nil
        let selectionMode: ScreenSelectionMode = selectMode == "many" ? .multi : .single
        let columns = max(1, node.int("columns") ?? 1)
        let spacing = CGFloat(max(0, node.double("spacing") ?? 0))
        let maxSelected = selectMode == "many" ? node.int("maxSelected") : nil
        let groupEnabled = node.bool("enabled") ?? true
        let children = node.children ?? []
        let options = Self.optionValues(from: node)
        let defaults = Self.defaultValues(from: node)
        let selectedValues = session.choiceSelection(
            for: name,
            options: options,
            defaults: defaults,
            maxSelected: maxSelected,
            stateVar: stateVar
        )
        let isFull = selectMode == "many" && maxSelected.map { selectedValues.count >= $0 } == true
        let errorMessage = name.isEmpty ? nil : session.validationErrors[name]

        let groupStack = VStack(alignment: .leading, spacing: 6) {
            groupContent(
                children: children,
                columns: columns,
                spacing: spacing,
                groupName: name,
                selectMode: selectMode,
                selectionMode: selectionMode,
                options: options,
                defaults: defaults,
                selectedValues: selectedValues,
                isFull: isFull,
                groupEnabled: groupEnabled,
                maxSelected: maxSelected,
                stateVar: stateVar
            )

            if let errorMessage, !errorMessage.isEmpty {
                ScreenInlineErrorText(message: errorMessage)
            }
        }
        .screenSurface(style)
        .accessibilityElement(children: .contain)

        if let label = node.string("accessibilityLabel"), !label.isEmpty {
            groupStack.accessibilityLabel(label)
        } else {
            groupStack
        }
    }

    @ViewBuilder
    private func groupContent(
        children: [ScreenNode],
        columns: Int,
        spacing: CGFloat,
        groupName: String,
        selectMode: String,
        selectionMode: ScreenSelectionMode,
        options: [String],
        defaults: [String],
        selectedValues: [String],
        isFull: Bool,
        groupEnabled: Bool,
        maxSelected: Int?,
        stateVar: String?
    ) -> some View {
        let wraps = node.bool("wrap") == true
        let layout = choiceLayout(wraps: wraps, columns: columns, spacing: spacing)
        layout {
            renderOptions(
                children: children,
                groupName: groupName,
                selectMode: selectMode,
                selectionMode: selectionMode,
                options: options,
                defaults: defaults,
                selectedValues: selectedValues,
                isFull: isFull,
                groupEnabled: groupEnabled,
                maxSelected: maxSelected,
                stateVar: stateVar
            )
        }
    }

    private func choiceLayout(wraps: Bool, columns: Int, spacing: CGFloat) -> AnyLayout {
        if wraps {
            return AnyLayout(ScreenWrapLayout(
                spacing: spacing, runSpacing: spacing,
                alignment: node.string("wrapAlignment") ?? "start",
                crossAxisAlignment: "start", layoutDirection: layoutDirection
            ))
        }
        if columns > 1 {
            return AnyLayout(ScreenGridTrackLayout(
                columns: columns, rowSpacing: spacing, columnSpacing: spacing,
                crossAxisAlignment: "start", layoutDirection: layoutDirection
            ))
        }
        return AnyLayout(FlexStackLayout(
            axis: .vertical, spacing: spacing, mainAxisAlignment: "start",
            crossAxisAlignment: "start", layoutDirection: layoutDirection
        ))
    }

    @ViewBuilder
    private func renderOptions(
        children: [ScreenNode],
        groupName: String,
        selectMode: String,
        selectionMode: ScreenSelectionMode,
        options: [String],
        defaults: [String],
        selectedValues: [String],
        isFull: Bool,
        groupEnabled: Bool,
        maxSelected: Int?,
        stateVar: String?
    ) -> some View {
        ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
            if child.type == "Choice" {
                let value = child.string("value") ?? ""
                let isSelected = selectedValues.contains(value)
                let choiceEnabled = groupEnabled && (child.bool("enabled") ?? true) && !(isFull && !isSelected)
                let flexValue = child.int("flex") ?? child.childNode?.int("flex")
                ScreenChoiceOptionView(
                    node: child,
                    groupName: groupName,
                    selectMode: selectMode,
                    selectionMode: selectionMode,
                    options: options,
                    defaults: defaults,
                    maxSelected: maxSelected,
                    stateVar: stateVar,
                    isSelected: isSelected,
                    isEnabled: choiceEnabled,
                    session: session,
                    screenId: screenId,
                    path: "\(path)[\(idx)]"
                )
                .transformEnvironment(\.screenStretchedHorizontally) { if node.bool("wrap") == true { $0 = false } }
                .transformEnvironment(\.screenStretchedVertically) { if node.bool("wrap") == true { $0 = false } }
                .layoutValue(key: FlexChildLayoutValueKey.self, value: flexValue)
            } else {
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "\(path)[\(idx)]"
                )
                .layoutValue(key: FlexChildLayoutValueKey.self, value: child.int("flex"))
            }
        }
    }

    nonisolated static func optionValues(from groupNode: ScreenNode) -> [String] {
        (groupNode.children ?? []).compactMap { child in
            guard child.type == "Choice", let value = child.string("value"), !value.isEmpty else {
                return nil
            }
            return value
        }
    }

    nonisolated static func defaultValues(from groupNode: ScreenNode) -> [String] {
        if let explicit = groupNode.array("default") {
            return explicit.compactMap(\.stringValue)
        }
        return (groupNode.children ?? []).compactMap { child in
            guard child.type == "Choice",
                  child.bool("selectedByDefault") == true,
                  let value = child.string("value"), !value.isEmpty else {
                return nil
            }
            return value
        }
    }
}

// MARK: - Choice Option Control

struct ScreenChoiceOptionView: View {
    let node: ScreenNode
    let groupName: String
    let selectMode: String
    let selectionMode: ScreenSelectionMode
    let options: [String]
    let defaults: [String]
    let maxSelected: Int?
    var stateVar: String? = nil
    let isSelected: Bool
    let isEnabled: Bool
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    var body: some View {
        let onTapDict = node.object("onTap")
        let effectiveGroup = groupName.isEmpty ? (onTapDict?["group"]?.stringValue ?? "") : groupName
        let value = node.string("value") ?? onTapDict?["value"]?.stringValue ?? ""
        let a11yLabel = node.string("accessibilityLabel")
        let role = node.string("role")
        let context = ScreenSelectionContext(
            isActive: true,
            isSelected: isSelected,
            mode: selectionMode,
            isEnabled: isEnabled
        )

        if let card = node.childNode {
            let button = Button {
                guard isEnabled, !effectiveGroup.isEmpty, !value.isEmpty else { return }
                let capturedGeneration = session.screenGeneration
                let sourceId = node.stableIdentity(screenId: screenId, path: path)
                Task { @MainActor in
                    _ = await session.tapChoice(
                        groupName: effectiveGroup,
                        value: value,
                        selectMode: selectMode,
                        options: options,
                        defaults: defaults,
                        maxSelected: maxSelected,
                        stateVar: stateVar,
                        enabled: isEnabled,
                        advance: node.properties["advance"],
                        sourceNodeId: sourceId,
                        expectedGeneration: capturedGeneration
                    )
                }
            } label: {
                ScreenNodeRenderer(
                    node: card,
                    session: session,
                    screenId: screenId,
                    path: "\(path).child"
                )
                .environment(\.screenSelectionContext, context)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(accessibilityTraits(isSelected: isSelected))
            .accessibilityRemoveTraits(isSelected ? [] : .isSelected)
            .modifier(OptionalChoiceA11yLabelModifier(label: a11yLabel))
            .modifier(OptionalChoiceA11yValueModifier(role: role, isSelected: isSelected, language: session.flow.language))

            if let testTag = node.string("testTag"), !testTag.isEmpty {
                button.accessibilityIdentifier(testTag)
            } else {
                button
            }
        }
    }

    private func accessibilityTraits(isSelected: Bool) -> AccessibilityTraits {
        isSelected ? [.isButton, .isSelected] : [.isButton]
    }
}

private struct OptionalChoiceA11yLabelModifier: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label, !label.isEmpty {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}

private struct OptionalChoiceA11yValueModifier: ViewModifier {
    let role: String?
    let isSelected: Bool
    let language: String

    func body(content: Content) -> some View {
        if role == "switch" {
            let labels = ScreenLocalizedStrings.voiceOver(language: language)
            content.accessibilityValue(isSelected ? labels.on : labels.off)
        } else {
            content
        }
    }
}

// MARK: - SelectionIndicator (Strictly Decorative Leaf)

struct ScreenSelectionIndicatorView: View {
    let node: ScreenNode
    @Environment(\.screenSelectionContext) private var selectionContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection

    init(node: ScreenNode) {
        self.node = node
    }

    var body: some View {
        let shape = node.string("shape") ?? (selectionContext.mode == .multi ? "square" : "circle")
        let height = CGFloat(max(1, node.double("height") ?? node.double("size") ?? Double(SelectionIndicatorGeometry.units)))
        let width: CGFloat = {
            if let explicitWidth = node.double("width"), explicitWidth > 0 {
                return CGFloat(explicitWidth)
            }
            return shape == "switch" ? height * SelectionIndicatorGeometry.switchAspect : height
        }()
        let selectedColor = ScreenStyleParser.resolveColor(node.properties["selectedColor"], colorScheme: colorScheme) ?? .accentColor
        let unselectedColor = ScreenStyleParser.resolveColor(node.properties["unselectedColor"], colorScheme: colorScheme) ?? Color.secondary.opacity(0.5)
        let markColor = ScreenStyleParser.resolveColor(node.properties["markColor"], colorScheme: colorScheme) ?? .white
        let isSelected = selectionContext.isSelected
        let style = ScreenSurfaceStyle.parse(from: node)

        let canvas = Canvas { context, size in
            let scale = size.height / SelectionIndicatorGeometry.units
            if shape == "switch" {
                drawSwitch(
                    context: &context,
                    size: size,
                    scale: scale,
                    isOn: isSelected,
                    onColor: selectedColor,
                    offColor: unselectedColor,
                    knobColor: markColor
                )
            } else {
                drawMark(
                    context: &context,
                    size: size,
                    scale: scale,
                    isSquare: shape == "square",
                    isSelected: isSelected,
                    selectedColor: selectedColor,
                    unselectedColor: unselectedColor,
                    markColor: markColor
                )
            }
        }
        .frame(width: width, height: height)
        .scaleEffect(x: (shape == "switch" && layoutDirection == .rightToLeft) ? -1 : 1, y: 1)
        .opacity(selectionContext.isEnabled ? 1.0 : 0.45)
        .animation(.easeInOut(duration: 0.16), value: isSelected)
        .allowsHitTesting(false)
        .accessibilityHidden(true)

        if let testTag = style.testTag, !testTag.isEmpty {
            canvas.accessibilityIdentifier(testTag)
        } else {
            canvas
        }
    }

    private func drawMark(
        context: inout GraphicsContext,
        size: CGSize,
        scale: CGFloat,
        isSquare: Bool,
        isSelected: Bool,
        selectedColor: Color,
        unselectedColor: Color,
        markColor: Color
    ) {
        let stroke = SelectionIndicatorGeometry.stroke * scale
        let rect = CGRect(origin: .zero, size: size)
        let insetRect = rect.insetBy(dx: stroke / 2, dy: stroke / 2)

        if isSquare {
            let filledRadius = SelectionIndicatorGeometry.squareRadius * scale
            let outlineRadius = max(0, filledRadius - stroke / 2)
            if isSelected {
                context.fill(Path(roundedRect: rect, cornerRadius: filledRadius), with: .color(selectedColor))
            } else {
                context.stroke(
                    Path(roundedRect: insetRect, cornerRadius: outlineRadius),
                    with: .color(unselectedColor),
                    lineWidth: stroke
                )
            }
        } else {
            if isSelected {
                context.fill(Path(ellipseIn: rect), with: .color(selectedColor))
            } else {
                context.stroke(Path(ellipseIn: insetRect), with: .color(unselectedColor), lineWidth: stroke)
            }
        }

        if isSelected {
            let checkCG = SVGPathCache.shared.path(for: SelectionIndicatorGeometry.checkPath)
            var transform = CGAffineTransform(scaleX: scale, y: scale)
            if let scaled = checkCG.copy(using: &transform) {
                context.stroke(
                    Path(scaled),
                    with: .color(markColor),
                    style: StrokeStyle(
                        lineWidth: SelectionIndicatorGeometry.checkStroke * scale,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            }
        }
    }

    private func drawSwitch(
        context: inout GraphicsContext,
        size: CGSize,
        scale: CGFloat,
        isOn: Bool,
        onColor: Color,
        offColor: Color,
        knobColor: Color
    ) {
        let trackRect = CGRect(origin: .zero, size: size)
        let trackRadius = size.height / 2
        context.fill(
            Path(roundedRect: trackRect, cornerRadius: trackRadius),
            with: .color(isOn ? onColor : offColor)
        )

        let inset = SelectionIndicatorGeometry.knobInset * scale
        let diameter = SelectionIndicatorGeometry.knobRadius * 2 * scale
        let knobX = isOn ? (size.width - inset - diameter) : inset
        let knobY = (size.height - diameter) / 2
        let knobRect = CGRect(x: knobX, y: knobY, width: diameter, height: diameter)
        context.fill(Path(ellipseIn: knobRect), with: .color(knobColor))
    }
}

// MARK: - Inline Validation Error Label

struct ScreenInlineErrorText: View {
    let message: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(message)
            .font(.caption)
            .foregroundColor(colorScheme == .dark ? Color(red: 1.0, green: 0.27, blue: 0.23) : Color(red: 0.85, green: 0.14, blue: 0.14))
            .multilineTextAlignment(.leading)
            .accessibilityElement(children: .combine)
    }
}
