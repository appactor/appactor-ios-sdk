import SwiftUI
import AppActorScreens
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

enum ScreenSafeAreaInsetHelper {
    /// Computes unclaimed container safe-area insets while clamping bottom inset to the window chrome
    /// inset so IME keyboard height never leaks into `safeBottom="true"` element padding.
    static func resolvedAvailableSafeInsets(
        proxyInsets: EdgeInsets,
        windowBottomInset: CGFloat?,
        hasVisibleHeader: Bool,
        bodySafeTop: Bool,
        hasFooter: Bool,
        bodySafeBottom: Bool
    ) -> EdgeInsets {
        let top = (!hasVisibleHeader && !bodySafeTop) ? max(0, proxyInsets.top) : 0
        let rawBottom = max(0, proxyInsets.bottom)
        let clampedBottom = windowBottomInset.map { min(rawBottom, max(0, $0)) } ?? rawBottom
        let bottom = (!hasFooter && !bodySafeBottom) ? clampedBottom : 0
        return EdgeInsets(top: top, leading: 0, bottom: bottom, trailing: 0)
    }

    @MainActor
    static func currentWindowBottomSafeAreaInset() -> CGFloat? {
        #if os(iOS) && canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first
        return keyWindow?.safeAreaInsets.bottom
        #else
        return nil
        #endif
    }
}

/// Renders the active `ScreenPresentationSession` screen stack and single-depth `bottomSheet`.
struct ScreenFlowView: View {
    @ObservedObject var session: ScreenPresentationSession
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride

    init(session: ScreenPresentationSession) {
        self.session = session
    }

    var body: some View {
        let hasUnderlyingScreen = session.underlyingScreen != nil
        let nestedSheetScreen = hasUnderlyingScreen ? session.activeSheetScreen : nil
        stackContent
            .task(id: session.id) { await session.loadFonts() }
            .sheet(
                isPresented: Binding(
                    get: { session.underlyingScreen != nil && session.activeSheetScreen != nil },
                    set: { isPresented in
                        if !isPresented && session.underlyingScreen != nil {
                            Task { @MainActor in
                                await session.handleInteractiveSheetDismiss()
                            }
                        }
                    }
                )
            ) {
                if let sheetScreen = nestedSheetScreen {
                    ScreenSectionScaffoldView(screen: sheetScreen, session: session)
                        .id(sheetScreen.id)
                        .interactiveDismissDisabled(session.isStoreActionInFlight)
                        .environment(\.layoutDirection, session.layoutDirection)
                        .environment(\.screenReduceMotionOverride, reduceMotionOverride)
                        .modifier(ScreenPriceChangeAlertModifier(session: session, isActive: true))
                        #if os(iOS)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                        #endif
                }
            }
    }

    @ViewBuilder
    private var stackContent: some View {
        #if os(iOS)
        ScreenNavigationHost(session: session)
            .id(session.id)
            .ignoresSafeArea(.container)
        #else
        if let screen = session.underlyingScreen ?? session.activeScreen {
            ScreenSectionScaffoldView(screen: screen, session: session)
                .id(screen.id)
        }
        #endif
    }
}

/// Renders one `ResolvedScreen` (`ScreenHeader`, `ScreenBody`, pinned `ScreenFooter`) with safe-area rules.
struct ScreenSectionScaffoldView: View {
    let screen: ResolvedScreen
    @ObservedObject var session: ScreenPresentationSession
    @Environment(\.colorScheme) private var colorScheme

    init(screen: ResolvedScreen, session: ScreenPresentationSession) {
        self.screen = screen
        self.session = session
    }

    var body: some View {
        let bodyBackground = ScreenBackgroundSpec.parse(from: screen.body?.properties["background"])
        let hasVisibleHeader = (screen.header != nil) && (screen.header?.visible ?? true)
        let bodySafeArea = screen.body?.properties["safeArea"]?.objectValue
        let bodySafeTop = bodySafeArea?["top"]?.boolValue ?? true
        let bodySafeBottom = bodySafeArea?["bottom"]?.boolValue ?? true

        GeometryReader { proxy in
            let availableSafeInsets = ScreenSafeAreaInsetHelper.resolvedAvailableSafeInsets(
                proxyInsets: proxy.safeAreaInsets,
                windowBottomInset: ScreenSafeAreaInsetHelper.currentWindowBottomSafeAreaInset(),
                hasVisibleHeader: hasVisibleHeader,
                bodySafeTop: bodySafeTop,
                hasFooter: screen.footer != nil,
                bodySafeBottom: bodySafeBottom
            )

            ZStack {
                if let bodyBackground {
                    ScreenBackgroundLayer(
                        spec: bodyBackground,
                        blurStyle: .none,
                        shape: ScreenAnyShape(.roundedRect, cornerRadius: .zero, layoutDirection: session.layoutDirection)
                    )
                    .ignoresSafeArea()
                } else {
                    defaultBackgroundColor
                        .ignoresSafeArea()
                }

                VStack(spacing: 0) {
                    if let header = screen.header, header.visible ?? true {
                        ScreenHeaderView(
                            header: header,
                            canImplyBack: session.navigationState.stack.count > 1 || session.navigationState.sheet != nil,
                            session: session,
                            screenId: screen.id
                        )
                    }

                    if let bodySection = screen.body {
                        ScreenBodyView(bodySection: bodySection, session: session, screenId: screen.id)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let footer = screen.footer {
                        ScreenFooterView(footer: footer, session: session, screenId: screen.id)
                    }
                }
                .modifier(ScreenViewportContainerModifier())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.screenSafeAreaInsets, availableSafeInsets)
        }
        .modifier(ScreenKeyboardAvoidanceModifier(mode: screen.body?.properties["keyboardAvoidance"]?.stringValue))
        #if os(iOS)
        .toolbar {
            if session.activeScreen?.id == screen.id, session.activeKeyboardDoneFieldId != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(ScreenLocalizedStrings.done(language: session.flow.language)) {
                        session.dismissActiveKeyboardDoneToolbar()
                        ScreenTextFieldView.dismissKeyboard()
                    }
                }
            }
        }
        #endif
    }

    private var defaultBackgroundColor: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        colorScheme == .dark ? Color.black : Color.white
        #endif
    }
}

// MARK: - ScreenHeader

struct ScreenHeaderView: View {
    let header: ScreenHeaderSection
    let canImplyBack: Bool
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    @Environment(\.colorScheme) private var colorScheme

    init(
        header: ScreenHeaderSection,
        canImplyBack: Bool,
        session: ScreenPresentationSession,
        screenId: String
    ) {
        self.header = header
        self.canImplyBack = canImplyBack
        self.session = session
        self.screenId = screenId
    }

    var body: some View {
        let chrome = header.properties["chrome"]?.objectValue
        let bgColor = ScreenStyleParser.resolveColor(chrome?["background"], colorScheme: colorScheme)
        let inkColor = ScreenStyleParser.resolveColor(chrome?["ink"], colorScheme: colorScheme) ?? .primary
        let separatorColor = ScreenStyleParser.resolveColor(chrome?["separator"], colorScheme: colorScheme) ?? Color.secondary.opacity(0.25)
        let height = CGFloat(header.properties["height"]?.doubleValue ?? 52)
        let titleText = resolveTitle(header.title)
        let alignLeading = header.properties["titleAlignment"]?.stringValue == "leading"
        let implyLeading = header.properties["automaticallyImplyLeading"]?.boolValue ?? true

        VStack(spacing: 0) {
            ScreenHeaderRowLayout(minHeight: height, alignLeading: alignLeading) {
                headerLeadingSlot(implyLeading: implyLeading, inkColor: inkColor)
                    .layoutValue(key: ScreenHeaderSlotKey.self, value: .leading)

                if let titleText, !titleText.isEmpty {
                    Text(titleText)
                        .font(.headline)
                        .foregroundColor(inkColor)
                        .lineLimit(1)
                        .layoutValue(key: ScreenHeaderSlotKey.self, value: .title)
                } else {
                    Color.clear
                        .frame(width: 0, height: 0)
                        .layoutValue(key: ScreenHeaderSlotKey.self, value: .title)
                }

                if let trailing = header.trailing {
                    ScreenNodeRenderer(
                        node: trailing,
                        session: session,
                        screenId: screenId,
                        path: "header.trailing"
                    )
                    .fixedSize()
                    .layoutValue(key: ScreenHeaderSlotKey.self, value: .trailing)
                } else {
                    Color.clear
                        .frame(width: 0, height: 0)
                        .layoutValue(key: ScreenHeaderSlotKey.self, value: .trailing)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)

            Rectangle()
                .fill(separatorColor)
                .frame(height: 0.5)
                .ignoresSafeArea(.container, edges: .horizontal)
                .accessibilityHidden(true)
        }
        .background(
            (bgColor ?? Color.clear)
                .ignoresSafeArea(.container, edges: [.top, .horizontal])
        )
    }

    @ViewBuilder
    private func headerLeadingSlot(implyLeading: Bool, inkColor: Color) -> some View {
        if let leading = header.leading {
            ScreenNodeRenderer(
                node: leading,
                session: session,
                screenId: screenId,
                path: "header.leading"
            )
            .fixedSize()
        } else if implyLeading && canImplyBack {
            Button {
                let capturedGeneration = session.screenGeneration
                Task { @MainActor in
                    await session.dispatchAction(
                        .object(["type": .string("back")]),
                        sourceNodeId: "\(screenId):header.back",
                        expectedGeneration: capturedGeneration
                    )
                }
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.body.weight(.semibold))
                    .foregroundColor(inkColor)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ScreenLocalizedStrings.back(language: session.flow.language))
        } else {
            Color.clear
                .frame(width: 0, height: 0)
        }
    }

    private func resolveTitle(_ value: JSONValue?) -> String? {
        if let text = value?.stringValue {
            return text
        }
        if let segments = value?.arrayValue {
            let joined = segments.compactMap { $0.objectValue?["value"]?.stringValue }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }
}

// MARK: - ScreenBody

struct ScreenBodyView: View {
    let bodySection: ScreenBodySection
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String

    init(bodySection: ScreenBodySection, session: ScreenPresentationSession, screenId: String) {
        self.bodySection = bodySection
        self.session = session
        self.screenId = screenId
    }

    var body: some View {
        let padding = ScreenEdgeInsets.parse(from: bodySection.properties)
        let scrollable = bodySection.scrollable ?? false
        let safeArea = bodySection.properties["safeArea"]?.objectValue
        let ignoredEdges = ignoredSafeAreaEdges(from: safeArea)

        Group {
            if scrollable {
                ScrollView(.vertical, showsIndicators: true) {
                    bodyChild(padding: padding)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
                .modifier(ScreenViewportContainerModifier())
            } else {
                bodyChild(padding: padding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .modifier(ScreenViewportContainerModifier())
            }
        }
        .ignoresSafeArea(.container, edges: ignoredEdges)
    }

    @ViewBuilder
    private func bodyChild(padding: ScreenEdgeInsets) -> some View {
        if let child = bodySection.child {
            ScreenNodeRenderer(
                node: child,
                session: session,
                screenId: screenId,
                path: "body"
            )
            .padding(padding.swiftUIInsets)
        } else {
            Color.clear.padding(padding.swiftUIInsets)
        }
    }

    private func ignoredSafeAreaEdges(from safeArea: [String: JSONValue]?) -> Edge.Set {
        guard let safeArea else { return [] }
        var edges: Edge.Set = []
        if safeArea["top"]?.boolValue == false { edges.insert(.top) }
        if safeArea["leading"]?.boolValue == false { edges.insert(.leading) }
        if safeArea["trailing"]?.boolValue == false { edges.insert(.trailing) }
        if safeArea["bottom"]?.boolValue == false { edges.insert(.bottom) }
        return edges
    }
}

// MARK: - ScreenFooter

struct ScreenFooterView: View {
    let footer: ScreenFooterSection
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String

    init(footer: ScreenFooterSection, session: ScreenPresentationSession, screenId: String) {
        self.footer = footer
        self.session = session
        self.screenId = screenId
    }

    var body: some View {
        let padding = ScreenEdgeInsets.parse(from: footer.properties)
        let background = ScreenBackgroundSpec.parse(from: footer.properties["background"])

        Group {
            if let child = footer.child {
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "footer"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(padding.swiftUIInsets)
        .background {
            if let background {
                ScreenBackgroundLayer(
                    spec: background,
                    blurStyle: .none,
                    shape: ScreenAnyShape(.roundedRect, cornerRadius: .zero, layoutDirection: session.layoutDirection)
                )
                .ignoresSafeArea(.container, edges: [.bottom, .horizontal])
            }
        }
    }
}

// MARK: - Symmetric 3-Column Header Layout

enum ScreenHeaderSlot: Sendable {
    case leading
    case title
    case trailing
}

struct ScreenHeaderSlotKey: LayoutValueKey {
    static let defaultValue: ScreenHeaderSlot = .title
}

struct ScreenHeaderRowLayout: Layout {
    let minHeight: CGFloat
    let alignLeading: Bool

    init(minHeight: CGFloat, alignLeading: Bool) {
        self.minHeight = max(0, minHeight)
        self.alignLeading = alignLeading
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        let measured = measure(availableWidth: width, subviews: subviews)
        return CGSize(
            width: proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? measured.naturalWidth,
            height: measured.height
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measured = measure(availableWidth: bounds.width, subviews: subviews)

        if let leading = measured.leading {
            let size = measured.leadingSize
            let y = bounds.midY - size.height / 2.0
            leading.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
        }

        if let trailing = measured.trailing {
            let size = measured.trailingSize
            let y = bounds.midY - size.height / 2.0
            trailing.place(
                at: CGPoint(x: bounds.maxX - size.width, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
        }

        if let title = measured.title {
            let size = measured.titleSize
            let x: CGFloat
            if alignLeading {
                let leadingUsed = measured.leadingSize.width > 0 ? measured.leadingSize.width + 8 : 8
                x = bounds.minX + leadingUsed
            } else {
                x = bounds.midX - size.width / 2.0
            }
            let y = bounds.midY - size.height / 2.0
            title.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
        }
    }

    private struct Measurement {
        let leading: LayoutSubview?
        let title: LayoutSubview?
        let trailing: LayoutSubview?
        let leadingSize: CGSize
        let titleSize: CGSize
        let trailingSize: CGSize
        let height: CGFloat
        let naturalWidth: CGFloat
    }

    private func measure(availableWidth: CGFloat, subviews: Subviews) -> Measurement {
        let leading = subviews.first { $0[ScreenHeaderSlotKey.self] == .leading }
        let title = subviews.first { $0[ScreenHeaderSlotKey.self] == .title }
        let trailing = subviews.first { $0[ScreenHeaderSlotKey.self] == .trailing }

        let leadingSize = leading?.sizeThatFits(.unspecified) ?? .zero
        let trailingSize = trailing?.sizeThatFits(.unspecified) ?? .zero

        let titleMaxWidth: CGFloat
        if alignLeading {
            let leadingUsed = leadingSize.width > 0 ? leadingSize.width + 8 : 8
            let trailingUsed = trailingSize.width > 0 ? trailingSize.width + 8 : 8
            titleMaxWidth = max(0, availableWidth - leadingUsed - trailingUsed)
        } else {
            let sideReservation = max(leadingSize.width, trailingSize.width)
            let sideInset = sideReservation > 0 ? sideReservation + 8 : 8
            titleMaxWidth = max(0, availableWidth - sideInset * 2)
        }

        let titleProposal: ProposedViewSize = availableWidth > 0
            ? ProposedViewSize(width: titleMaxWidth, height: nil)
            : .unspecified
        let rawTitleSize = title?.sizeThatFits(titleProposal) ?? .zero
        let clampedTitleWidth = availableWidth > 0 ? min(rawTitleSize.width, titleMaxWidth) : rawTitleSize.width
        let titleSize = CGSize(width: max(0, clampedTitleWidth), height: max(0, rawTitleSize.height))

        let height = max(minHeight, leadingSize.height, titleSize.height, trailingSize.height)
        let naturalWidth: CGFloat
        if alignLeading {
            let leadingUsed = leadingSize.width > 0 ? leadingSize.width + 8 : 8
            let trailingUsed = trailingSize.width > 0 ? trailingSize.width + 8 : 8
            naturalWidth = leadingUsed + titleSize.width + trailingUsed
        } else {
            let sideReservation = max(leadingSize.width, trailingSize.width)
            let sideInset = sideReservation > 0 ? sideReservation + 8 : 8
            naturalWidth = sideInset * 2 + titleSize.width
        }

        return Measurement(
            leading: leading,
            title: title,
            trailing: trailing,
            leadingSize: leadingSize,
            titleSize: titleSize,
            trailingSize: trailingSize,
            height: height,
            naturalWidth: naturalWidth
        )
    }
}

// MARK: - Keyboard Modifier

private struct ScreenKeyboardAvoidanceModifier: ViewModifier {
    let mode: String?

    func body(content: Content) -> some View {
        if mode == "none" {
            content.ignoresSafeArea(.keyboard)
        } else {
            content
        }
    }
}
