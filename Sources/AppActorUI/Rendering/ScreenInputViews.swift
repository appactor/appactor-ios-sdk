import SwiftUI
import AppActorScreens
#if os(iOS)
import UIKit
#endif

// MARK: - TextField View

struct ScreenTextFieldView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @FocusState private var isFocused: Bool
    @State private var didBlur: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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

    static func resolveInteractionState(
        enabled: Bool,
        style: ScreenSurfaceStyle
    ) -> (isVisuallyOpaque: Bool, isInteractive: Bool) {
        let isVisuallyOpaque = style.opacity > 0
        return (isVisuallyOpaque, enabled && isVisuallyOpaque)
    }

    var body: some View {
        let _ = session.stateRevision
        let name = node.string("name") ?? ""
        let fieldId = node.stableIdentity(screenId: screenId, path: path)
        let checks = ScreenTextFieldChecks(node: node)
        let enabled = node.bool("enabled") ?? true
        let multiline = node.bool("multiline") ?? false
        let needsKeyboardDone = ScreenTextFieldValidator.needsKeyboardDoneToolbar(
            inputType: checks.inputType,
            multiline: multiline
        )
        let minLines = max(1, node.int("minLines") ?? 1)
        let maxLines = max(minLines, node.int("maxLines") ?? max(minLines, 4))
        let placeholder = node.string("placeholder") ?? ""
        let a11yLabel = node.string("accessibilityLabel") ?? (placeholder.isEmpty ? nil : placeholder)
        let currentValue = session.textFieldValue(for: name)
        let problem = ScreenTextFieldValidator.problem(for: checks, value: currentValue)
        let gateError = name.isEmpty ? nil : session.validationErrors[name]
        let showInvalidVisual = problem == .invalid && !isFocused
        let inlineError: String? = {
            if let gateError, !gateError.isEmpty {
                return gateError
            }
            if problem == .invalid && didBlur && !isFocused {
                return ScreenTextFieldValidator.errorMessage(
                    for: checks,
                    problem: .invalid,
                    label: a11yLabel,
                    language: session.flow.language
                )
            }
            return nil
        }()

        let effectiveNode = ScreenNodePatchHelper.apply(to: node, disabled: !enabled, invalid: showInvalidVisual)
        let style = ScreenSurfaceStyle.parse(from: effectiveNode)
        let interaction = Self.resolveInteractionState(enabled: enabled, style: style)
        let isVisuallyOpaque = interaction.isVisuallyOpaque
        let isInteractive = interaction.isInteractive
        let textColor = ScreenStyleParser.resolveColor(effectiveNode.properties["color"], colorScheme: colorScheme) ?? .primary
        let placeholderColor = ScreenStyleParser.resolveColor(node.properties["placeholderColor"], colorScheme: colorScheme) ?? Color.secondary.opacity(0.6)
        let baseSize = node.double("fontSize").map { CGFloat($0) }
        let textStyle = ScreenTypography.textStyle(from: node.string("style"))
        let weight = ScreenTypography.fontWeight(from: node.int("fontWeight"))
        let family = node.string("fontFamily")

        let binding = Binding<String>(
            get: { session.textFieldValue(for: name) },
            set: { newValue in
                let clamped = ScreenTextFieldValidator.enforceMaxLength(
                    previous: session.textFieldValue(for: name),
                    candidate: newValue,
                    maxLength: checks.maxLength
                )
                session.setTextFieldValue(name, value: clamped, checks: checks, label: a11yLabel)
            }
        )

        VStack(alignment: .leading, spacing: 6) {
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
                fieldControl(
                    binding: binding,
                    placeholder: placeholder,
                    placeholderColor: placeholderColor,
                    inputType: checks.inputType,
                    multiline: multiline,
                    minLines: minLines,
                    maxLines: maxLines,
                    isSecure: node.bool("secure") ?? false,
                    font: font,
                    textColor: textColor,
                    enabled: enabled
                )
            }
            .textFieldStyle(.plain)
            .multilineTextAlignment(.leading)
            .focused($isFocused)
            .onSubmit {
                isFocused = false
                Self.dismissKeyboard()
            }
            .onChange(of: isFocused) { focused in
                if !focused {
                    didBlur = true
                }
                #if os(iOS)
                session.handleTextFieldFocusChange(
                    fieldId: fieldId,
                    focused: focused,
                    needsKeyboardDone: needsKeyboardDone
                )
                #endif
            }
            .onChange(of: isVisuallyOpaque) { opaque in
                if !opaque && isFocused {
                    isFocused = false
                }
            }
            .onChange(of: session.focusedFieldRequest) { request in
                if let request, !name.isEmpty, request.fieldName == name, isInteractive {
                    isFocused = true
                }
            }
            #if os(iOS)
            .onChange(of: session.keyboardDismissToken) { _ in
                if isFocused {
                    isFocused = false
                }
            }
            .onDisappear {
                session.handleTextFieldFocusChange(
                    fieldId: fieldId,
                    focused: false,
                    needsKeyboardDone: needsKeyboardDone
                )
            }
            #endif
            .screenSurface(style, applyOffset: false)
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded {
                    guard isInteractive, !isFocused else { return }
                    isFocused = true
                }
            )
            .modifier(OptionalTextFieldA11yModifier(
                label: a11yLabel,
                currentValue: currentValue,
                errorMessage: inlineError,
                isInvalid: showInvalidVisual || inlineError != nil,
                isRequired: checks.required,
                language: session.flow.language
            ))
            .disabled(!isInteractive)
            .allowsHitTesting(isVisuallyOpaque)
            .accessibilityHidden(!isVisuallyOpaque)
            .offset(x: style.offsetX, y: style.offsetY)

            if let inlineError, !inlineError.isEmpty {
                ScreenInlineErrorText(message: inlineError)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func fieldControl(
        binding: Binding<String>,
        placeholder: String,
        placeholderColor: Color,
        inputType: String,
        multiline: Bool,
        minLines: Int,
        maxLines: Int,
        isSecure: Bool,
        font: Font,
        textColor: Color,
        enabled: Bool
    ) -> some View {
        let prompt = Text(placeholder).foregroundColor(placeholderColor)
        Group {
            if isSecure && !multiline {
                SecureField(text: binding, prompt: prompt) { EmptyView() }
            } else if multiline {
                TextField(text: binding, prompt: prompt, axis: .vertical) { EmptyView() }
                    .lineLimit(minLines...maxLines)
            } else {
                TextField(text: binding, prompt: prompt) { EmptyView() }
            }
        }
        .font(font)
        .foregroundColor(enabled ? textColor : textColor.opacity(0.5))
        #if os(iOS)
        .keyboardType(keyboardType(for: inputType))
        .textContentType(inputType == "email" ? .emailAddress : nil)
        .textInputAutocapitalization(inputType == "email" || inputType == "url" ? .never : .sentences)
        .autocorrectionDisabled(inputType == "email" || inputType == "url" || inputType == "number")
        .submitLabel(.done)
        #endif
    }

    #if os(iOS)
    private func keyboardType(for inputType: String) -> UIKeyboardType {
        switch inputType {
        case "email": return .emailAddress
        case "number": return .decimalPad
        case "phone": return .phonePad
        case "url": return .URL
        default: return .default
        }
    }
    #endif

    static func dismissKeyboard() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

private struct OptionalTextFieldA11yModifier: ViewModifier {
    let label: String?
    let currentValue: String
    let errorMessage: String?
    let isInvalid: Bool
    let isRequired: Bool
    let language: String

    func body(content: Content) -> some View {
        let labels = ScreenLocalizedStrings.voiceOver(language: language)
        let labeled: AnyView = {
            if let label, !label.isEmpty {
                return AnyView(content.accessibilityLabel(label))
            }
            return AnyView(content)
        }()

        let valued: AnyView = {
            if isInvalid, let errorMessage, !errorMessage.isEmpty {
                let invalid = labels.invalid(errorMessage)
                let text = currentValue.isEmpty ? invalid : "\(currentValue), \(invalid)"
                return AnyView(labeled.accessibilityValue(text))
            }
            return labeled
        }()

        if let errorMessage, !errorMessage.isEmpty {
            valued.accessibilityHint(errorMessage)
        } else if isRequired {
            valued.accessibilityHint(labels.required)
        } else {
            valued
        }
    }
}

// MARK: - Switch View (Standalone Interactive Boolean Control)

struct ScreenSwitchView: View {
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
        let name = node.string("name")
        let stateVar = node.string("stateVar")
        let defaultValue = node.bool("defaultValue") ?? false
        let enabled = node.bool("enabled") ?? true
        let label = node.string("label")
        let a11yLabel = node.string("accessibilityLabel") ?? label
        let localKey = node.stableIdentity(screenId: screenId, path: path)
        let onColor = ScreenStyleParser.resolveColor(node.properties["onColor"], colorScheme: colorScheme) ?? .accentColor
        let offColor = ScreenStyleParser.resolveColor(node.properties["offColor"], colorScheme: colorScheme) ?? Color.secondary.opacity(0.35)
        let thumbColor = ScreenStyleParser.resolveColor(node.properties["thumbColor"], colorScheme: colorScheme) ?? .white
        let style = ScreenSurfaceStyle.parse(from: node)

        let binding = Binding<Bool>(
            get: {
                session.switchValue(for: name, stateVar: stateVar, defaultValue: defaultValue, localKey: localKey)
            },
            set: { next in
                _ = session.setSwitchValue(name: name, stateVar: stateVar, value: next, enabled: enabled, localKey: localKey)
            }
        )

        let toggle = Toggle(isOn: binding) {
            if let label, !label.isEmpty {
                Text(label)
                    .font(.body)
                    .foregroundColor(enabled ? .primary : .secondary)
                    .multilineTextAlignment(.leading)
            }
        }
        .toggleStyle(ScreenSwitchToggleStyle(
            onColor: onColor,
            offColor: offColor,
            thumbColor: thumbColor,
            enabled: enabled
        ))
        .disabled(!enabled)
        .screenSurface(style)

        if let a11yLabel, !a11yLabel.isEmpty {
            toggle.accessibilityLabel(a11yLabel)
        } else {
            toggle
        }
    }
}

private struct ScreenSwitchToggleStyle: ToggleStyle {
    let onColor: Color
    let offColor: Color
    let thumbColor: Color
    let enabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 8)
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? onColor : offColor)
                    .frame(width: 52, height: 32)
                Circle()
                    .fill(thumbColor)
                    .frame(width: 28, height: 28)
                    .padding(2)
                    .shadow(color: Color.black.opacity(0.15), radius: 1, x: 0, y: 1)
            }
            .opacity(enabled ? 1.0 : 0.45)
            .animation(.easeInOut(duration: 0.16), value: configuration.isOn)
            .contentShape(Rectangle())
            .onTapGesture {
                guard enabled else { return }
                configuration.isOn.toggle()
            }
        }
    }
}

// MARK: - Slider View (RTL-Aware, Endpoint-Safe, Adjustable Accessibility)

struct ScreenSliderView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.colorScheme) private var colorScheme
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

    static func resolveInteractionState(
        enabled: Bool,
        hasValidConfig: Bool,
        style: ScreenSurfaceStyle
    ) -> (isVisuallyOpaque: Bool, isInteractive: Bool) {
        let isVisuallyOpaque = style.opacity > 0
        return (isVisuallyOpaque, enabled && hasValidConfig && isVisuallyOpaque)
    }

    var body: some View {
        let _ = session.stateRevision
        let minVal = node.double("min") ?? 0
        let maxVal = node.double("max") ?? 100
        let step = node.double("step") ?? 1
        let defaultValue = node.double("defaultValue") ?? minVal
        let name = node.string("name")
        let stateVar = node.string("stateVar")
        let enabled = node.bool("enabled") ?? true
        let label = node.string("label")
        let a11yLabel = node.string("accessibilityLabel") ?? label ?? ScreenLocalizedStrings.voiceOver(language: session.flow.language).slider
        let localKey = node.stableIdentity(screenId: screenId, path: path)
        let trackColor = ScreenStyleParser.resolveColor(node.properties["trackColor"], colorScheme: colorScheme) ?? Color.secondary.opacity(0.3)
        let fillColor = ScreenStyleParser.resolveColor(node.properties["fillColor"], colorScheme: colorScheme) ?? .accentColor
        let thumbColor = ScreenStyleParser.resolveColor(node.properties["thumbColor"], colorScheme: colorScheme) ?? .white
        let style = ScreenSurfaceStyle.parse(from: node)

        let hasValidConfig = minVal.isFinite && maxVal.isFinite && maxVal > minVal && step.isFinite && step > 0
        let interaction = Self.resolveInteractionState(enabled: enabled, hasValidConfig: hasValidConfig, style: style)
        let isVisuallyOpaque = interaction.isVisuallyOpaque
        let interactive = interaction.isInteractive
        let currentValue = session.sliderValue(
            for: name,
            stateVar: stateVar,
            min: minVal,
            max: maxVal,
            step: step,
            defaultValue: defaultValue,
            localKey: localKey
        )
        let fraction = CGFloat(ScreenSliderMath.progressFraction(currentValue, min: minVal, max: maxVal))
        let formattedValue = ScreenSliderMath.formatValue(currentValue, step: step)
        let isRTL = layoutDirection == .rightToLeft

        VStack(alignment: .leading, spacing: 8) {
            if let label, !label.isEmpty {
                HStack {
                    Text(label)
                        .font(.body)
                        .foregroundColor(enabled ? .primary : .secondary)
                    Spacer()
                    Text(formattedValue)
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }

            GeometryReader { proxy in
                let thumbDiameter: CGFloat = 24
                let usableWidth = max(1, proxy.size.width - thumbDiameter)
                let fillWidth = max(6, min(proxy.size.width, thumbDiameter / 2 + usableWidth * fraction))
                let visualFraction = isRTL ? (1 - fraction) : fraction
                let thumbOffset = usableWidth * visualFraction

                ZStack(alignment: isRTL ? .trailing : .leading) {
                    Capsule()
                        .fill(trackColor)
                        .frame(height: 6)
                    Capsule()
                        .fill(fillColor)
                        .frame(width: fillWidth, height: 6)
                    Circle()
                        .fill(thumbColor)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .shadow(color: Color.black.opacity(0.2), radius: 2, x: 0, y: 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .offset(x: thumbOffset)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { gesture in
                            guard interactive, proxy.size.width > 0 else { return }
                            let rawFraction = Double((gesture.location.x - thumbDiameter / 2) / usableWidth)
                            let candidate = ScreenSliderMath.valueFromVisualFraction(
                                rawFraction,
                                min: minVal,
                                max: maxVal,
                                step: step,
                                isRTL: isRTL
                            )
                            if let candidate {
                                _ = session.setSliderValue(
                                    name: name,
                                    stateVar: stateVar,
                                    rawValue: candidate,
                                    min: minVal,
                                    max: maxVal,
                                    step: step,
                                    enabled: interactive,
                                    localKey: localKey
                                )
                            }
                        }
                )
            }
            .environment(\.layoutDirection, .leftToRight)
            .frame(height: 32)
            .opacity(interactive ? 1.0 : 0.45)
        }
        .screenSurface(style)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11yLabel)
        .accessibilityValue(formattedValue)
        .accessibilityAdjustableAction { direction in
            guard interactive else { return }
            let stepDirection: Int
            switch direction {
            case .increment:
                stepDirection = 1
            case .decrement:
                stepDirection = -1
            @unknown default:
                return
            }
            guard let candidate = ScreenSliderMath.adjacentValue(
                from: currentValue,
                direction: stepDirection,
                min: minVal,
                max: maxVal,
                step: step
            ) else {
                return
            }
            _ = session.setSliderValue(
                name: name,
                stateVar: stateVar,
                rawValue: candidate,
                min: minVal,
                max: maxVal,
                step: step,
                enabled: interactive,
                localKey: localKey
            )
        }
        .disabled(!interactive)
        .allowsHitTesting(isVisuallyOpaque)
        .accessibilityHidden(!isVisuallyOpaque)
    }
}

// MARK: - Picker View (Stable Option IDs Across Locale Changes)

struct ScreenPickerView: View {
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
        let _ = session.stateRevision
        let name = node.string("name")
        let stateVar = node.string("stateVar")
        let variant = node.string("variant") ?? "menu"
        let defaultValue = node.string("defaultValue")
        let enabled = node.bool("enabled") ?? true
        let label = node.string("label")
        let a11yLabel = node.string("accessibilityLabel") ?? label ?? ScreenLocalizedStrings.voiceOver(language: session.flow.language).picker
        let options = ScreenPickerOption.parse(from: node)
        let optionIds = options.map(\.value)
        let localKey = node.stableIdentity(screenId: screenId, path: path)
        let style = ScreenSurfaceStyle.parse(from: node)

        let selectedId = session.pickerSelection(
            name: name,
            stateVar: stateVar,
            defaultValue: defaultValue,
            optionIds: optionIds,
            localKey: localKey
        ) ?? ""

        let binding = Binding<String>(
            get: {
                session.pickerSelection(
                    name: name,
                    stateVar: stateVar,
                    defaultValue: defaultValue,
                    optionIds: optionIds,
                    localKey: localKey
                ) ?? ""
            },
            set: { nextId in
                _ = session.setPickerSelection(
                    name: name,
                    stateVar: stateVar,
                    optionId: nextId,
                    validOptionIds: optionIds,
                    enabled: enabled,
                    localKey: localKey
                )
            }
        )

        Group {
            if variant == "wheel" {
                VStack(alignment: .leading, spacing: 6) {
                    if let label, !label.isEmpty {
                        Text(label)
                            .font(.body)
                            .foregroundColor(enabled ? .primary : .secondary)
                    }
                    wheelPicker(binding: binding, a11yLabel: a11yLabel, options: options)
                }
            } else {
                HStack(spacing: 12) {
                    if let label, !label.isEmpty {
                        Text(label)
                            .font(.body)
                            .foregroundColor(enabled ? .primary : .secondary)
                        Spacer(minLength: 8)
                    }
                    Picker(a11yLabel, selection: binding) {
                        ForEach(options) { option in
                            Text(option.label).tag(option.value)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.45)
        .accessibilityLabel(a11yLabel)
        .accessibilityValue(options.first(where: { $0.value == selectedId })?.label ?? selectedId)
        .screenSurface(style)
    }

    @ViewBuilder
    private func wheelPicker(
        binding: Binding<String>,
        a11yLabel: String,
        options: [ScreenPickerOption]
    ) -> some View {
        let picker = Picker(a11yLabel, selection: binding) {
            ForEach(options) { option in
                Text(option.label).tag(option.value)
            }
        }
        .labelsHidden()
        #if os(iOS)
        picker.pickerStyle(.wheel)
            .frame(maxHeight: 160)
        #else
        picker.pickerStyle(.menu)
        #endif
    }
}
