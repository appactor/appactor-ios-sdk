import SwiftUI
import AppActorScreens

enum ScreenTabsHelpers {
    /// Returns a locale-independent stable tab ID so changing tab titles never drops selection.
    static func stableTabId(for tab: ScreenNode, index: Int) -> String {
        if let nodeId = tab.nodeId {
            return nodeId
        }
        if let id = tab.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id
        }
        if let testTag = tab.string("testTag")?.trimmingCharacters(in: .whitespacesAndNewlines), !testTag.isEmpty {
            return testTag
        }
        return "tab-\(index)"
    }

    static func packageKeys(in tab: ScreenNode) -> [String] {
        tab.array("packages")?.compactMap(\.stringValue) ?? []
    }

    static func packageScopes(in tab: ScreenNode) -> [ScreenPackageScope] {
        var scopes: [ScreenPackageScope] = []
        var seen = Set<ScreenPackageScope>()
        var seenPackageKeys = Set<String>()

        func record(_ scope: ScreenPackageScope) {
            if seen.insert(scope).inserted {
                scopes.append(scope)
                seenPackageKeys.insert(scope.packageKey)
            }
        }

        func walk(_ node: ScreenNode) {
            if node.type == "Package" {
                if let key = ScreenPackageScope.normalizedKey(node.string("key")) {
                    record(ScreenPackageScope(offeringKey: node.string("offering"), packageKey: key))
                }
                return
            }
            if node.type == "Match" {
                if let cases = node.array("cases") {
                    for item in cases {
                        if let child = item.objectValue?["child"]?.decodeScreenNode() {
                            walk(child)
                        }
                    }
                }
                if let defaultChild = node.properties["default"]?.decodeScreenNode() {
                    walk(defaultChild)
                }
                return
            }
            if let child = node.childNode {
                walk(child)
            }
            if let children = node.children {
                for child in children {
                    walk(child)
                }
            }
        }

        walk(tab)
        for key in packageKeys(in: tab) {
            if let normalizedKey = ScreenPackageScope.normalizedKey(key),
               !seenPackageKeys.contains(normalizedKey) {
                record(ScreenPackageScope(offeringKey: nil, packageKey: normalizedKey))
            }
        }
        return scopes
    }

    static func defaultPackageKey(in tab: ScreenNode) -> String? {
        guard let raw = tab.string("defaultPackage")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    static func initialTabIndex(in tabs: [ScreenNode], explicitOpens: Int?) -> Int {
        guard !tabs.isEmpty else { return 0 }
        if let explicitOpens {
            return max(0, min(tabs.count - 1, explicitOpens))
        }
        if let defaultIdx = tabs.firstIndex(where: { $0.bool("selectedByDefault") == true }) {
            return defaultIdx
        }
        return 0
    }
}

// MARK: - Tabs & Tab

struct ScreenTabsView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isContentActive) private var parentIsContentActive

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
        let look = node.string("look") ?? "segment"
        let labels = ScreenLocalizedStrings.voiceOver(language: session.flow.language)
        let tabs = node.children ?? []
        let bar = node.object("bar")
        let minHeight = CGFloat(bar?["minHeight"]?.doubleValue ?? 44)
        let inset = CGFloat(bar?["inset"]?.doubleValue ?? 2)
        let cornerRadius = CGFloat(bar?["cornerRadius"]?.doubleValue ?? 10)
        let lineWidth = CGFloat(bar?["lineWidth"]?.doubleValue ?? 2)
        let hairlineWidth = CGFloat(bar?["hairlineWidth"]?.doubleValue ?? 1)
        let gap = CGFloat(bar?["gap"]?.doubleValue ?? 12)
        let titleInsetX = CGFloat(bar?["titleInsetX"]?.doubleValue ?? 8)
        let titleInsetY = CGFloat(bar?["titleInsetY"]?.doubleValue ?? 4)
        let refusedOpacity = bar?["refusedOpacity"]?.doubleValue ?? 0.4

        let titleSpec = bar?["title"]?.objectValue
        let titleSize = CGFloat(titleSpec?["fontSize"]?.doubleValue ?? 15)
        let titleWeight = ScreenTypography.fontWeight(from: titleSpec?["fontWeight"]?.intValue ?? 600)
        let titleFamily = titleSpec?["fontFamily"]?.stringValue

        let selectedColor = ScreenStyleParser.resolveColor(bar?["selectedColor"], colorScheme: colorScheme) ?? .primary
        let unselectedColor = ScreenStyleParser.resolveColor(bar?["unselectedColor"], colorScheme: colorScheme) ?? .secondary
        let trackColor = ScreenStyleParser.resolveColor(bar?["trackColor"], colorScheme: colorScheme)
            ?? Color.secondary.opacity(0.18)
        let thumbColor = ScreenStyleParser.resolveColor(bar?["thumbColor"], colorScheme: colorScheme)
            ?? defaultThumbColor
        let hairlineColor = ScreenStyleParser.resolveColor(bar?["hairlineColor"], colorScheme: colorScheme)
            ?? Color.secondary.opacity(0.35)

        let stateKey = session.containerStateKey(screenId: screenId, node: node, path: path)
        let defaultIndex = ScreenTabsHelpers.initialTabIndex(in: tabs, explicitOpens: node.int("opens"))
        let tabIds = tabs.enumerated().map { ScreenTabsHelpers.stableTabId(for: $1, index: $0) }
        let holdsPackages = tabs.contains { !ScreenTabsHelpers.packageScopes(in: $0).isEmpty }
        let activeTabId = session.activeTabId(
            key: stateKey,
            tabs: tabs,
            defaultIndex: defaultIndex,
            holdsPackages: holdsPackages
        )
        let activeIndex = tabIds.firstIndex(of: activeTabId) ?? defaultIndex

        let tabBar = DynamicTypeScaledTextWrapper(
            baseSize: titleSize,
            hasExplicitSize: true,
            textStyle: .subheadline,
            dynamicTypeSize: dynamicTypeSize
        ) { scaledTitleSize in
            let titleFont = ScreenTypography.makeFont(
                size: titleSize,
                weight: titleWeight,
                family: titleFamily,
                design: .default,
                textStyle: .subheadline,
                scaledSize: scaledTitleSize
            )
            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                    let tabId = tabIds[index]
                    let title = tab.string("title") ?? ""
                    let isSelected = tabId == activeTabId
                    let tabPackageScopes = ScreenTabsHelpers.packageScopes(in: tab)
                    let defaultPackage = ScreenTabsHelpers.defaultPackageKey(in: tab)
                    let isUnavailable: Bool = {
                        guard holdsPackages, session.hasAvailablePackageData else { return false }
                        return !tabPackageScopes.contains(where: {
                            session.resolvePackageSummary(offering: $0.offeringKey, key: $0.packageKey) != nil
                        })
                    }()
                    let isDisabled = isUnavailable || session.isStoreActionInFlight

                    Button {
                        guard !isDisabled, tabId != activeTabId else { return }
                        let targetScope = holdsPackages
                            ? session.preferredPackageScope(defaultPackage: defaultPackage, tabPackages: tabPackageScopes)
                            : ScreenPackageScope.normalized(offeringKey: nil, packageKey: defaultPackage)
                        let apply = {
                            session.selectTab(
                                key: stateKey,
                                tabId: tabId,
                                defaultPackage: targetScope?.packageKey,
                                defaultPackageOffering: targetScope?.offeringKey
                            )
                        }
                        if reduceMotion {
                            apply()
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                apply()
                            }
                        }
                    } label: {
                        Text(title)
                            .font(titleFont)
                            .foregroundColor(isSelected ? selectedColor : unselectedColor)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, titleInsetX)
                            .padding(.vertical, titleInsetY)
                            .frame(maxWidth: .infinity, minHeight: look == "segment" ? max(24, minHeight - inset * 2) : minHeight)
                            .background {
                                if look == "segment" && isSelected {
                                    RoundedRectangle(cornerRadius: max(0, cornerRadius - inset), style: .continuous)
                                        .fill(thumbColor)
                                        .shadow(color: Color.black.opacity(0.08), radius: 2, x: 0, y: 1)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if look == "underline" && isSelected {
                                    Rectangle()
                                        .fill(selectedColor)
                                        .frame(height: lineWidth)
                                }
                            }
                            .opacity(isDisabled ? refusedOpacity : 1.0)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isDisabled)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title)
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                    .accessibilityRemoveTraits(isSelected ? [] : .isSelected)
                    .accessibilityHint(labels.tab(index: index + 1, count: tabs.count))
                    .modifier(OptionalTestTagModifier(tag: tab.string("testTag")))
                }
            }
            .padding(look == "segment" ? inset : 0)
            .background {
                if look == "segment" {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(trackColor)
                }
            }
            .overlay(alignment: .bottom) {
                if look == "underline" {
                    Rectangle()
                        .fill(hairlineColor)
                        .frame(height: hairlineWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .contain)
        }

        VStack(alignment: .leading, spacing: gap) {
            if let label = node.string("accessibilityLabel"), !label.isEmpty {
                tabBar.accessibilityLabel(label)
            } else {
                tabBar
            }

            // Lay out every tab in one ZStack so height stays locked to the tallest tab.
            ZStack(alignment: .topLeading) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                    let isSelected = index == activeIndex
                    let tabChild = tab.type == "Tab" ? tab.childNode : tab
                    let tabPath = "\(path).children[\(index)]"

                    Group {
                        if let tabChild {
                            ScreenNodeRenderer(
                                node: tabChild,
                                session: session,
                                screenId: screenId,
                                path: tab.type == "Tab" ? "\(tabPath).child" : tabPath
                            )
                        } else {
                            Color.clear.frame(height: 0)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .opacity(isSelected ? 1.0 : 0.0)
                    .allowsHitTesting(isSelected && parentIsContentActive)
                    .disabled(!isSelected || !parentIsContentActive)
                    .accessibilityHidden(!isSelected || !parentIsContentActive)
                    .environment(\.isContentActive, isSelected && parentIsContentActive)
                    .transformEnvironment(\.isAdjacentCarouselPage) { adjacent in
                        adjacent = adjacent && isSelected
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .screenSurface(style)
    }

    private var defaultThumbColor: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        colorScheme == .dark ? Color.black : Color.white
        #endif
    }
}

struct ScreenTabView: View {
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
        }
    }
}

// MARK: - Accordion

enum ScreenAccordionStyleResolver {
    static let defaultIconSize: CGFloat = 14

    struct ResolvedStyle: Sendable, Equatable {
        let titleFont: String?
        let titleFontSize: CGFloat?
        let titleFontWeight: Int?
        let titleFontFamily: String?
        let titleColor: JSONValue?
        let iconColor: JSONValue?
        let iconSize: CGFloat
        let hasExplicitIconSize: Bool
        let hasCustomTitleFont: Bool
        let surfaceStyle: ScreenSurfaceStyle
    }

    static func resolve(node: ScreenNode, isExpanded: Bool) -> ResolvedStyle {
        let baseStyle = ScreenSurfaceStyle.parse(from: node)
        let titleFont = node.string("titleFont").flatMap { $0.isEmpty ? nil : $0 }
        let titleFontSize = node.double("titleFontSize").flatMap { $0 > 0 ? CGFloat($0) : nil }
        let titleFontWeight = node.int("titleFontWeight")
        let titleFontFamily = node.string("titleFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        let titleColor = node.properties["titleColor"].flatMap { $0 == .null ? nil : $0 }
        let iconColor = node.properties["iconColor"].flatMap { $0 == .null ? nil : $0 }
        let explicitIconSize = node.double("iconSize").flatMap { $0 > 0 ? CGFloat($0) : nil }
        let iconSize = explicitIconSize ?? defaultIconSize

        var effectiveStyle = baseStyle
        if isExpanded {
            let openBg = node.properties["openBackground"].flatMap { $0 == .null ? nil : $0 }
            let openBorder = node.properties["openBorderColor"].flatMap { $0 == .null ? nil : $0 }
            if openBg != nil || openBorder != nil {
                let nextBg = openBg.map { ScreenBackgroundSpec(color: $0, gradient: nil, image: nil) }
                let nextBorder = openBorder.map { ScreenBorderStyle(width: baseStyle.border?.width ?? 1, color: $0) }
                effectiveStyle = baseStyle.overriding(
                    background: nextBg,
                    replaceBackground: openBg != nil,
                    border: nextBorder,
                    replaceBorder: openBorder != nil
                )
            }
        }

        return ResolvedStyle(
            titleFont: titleFont,
            titleFontSize: titleFontSize,
            titleFontWeight: titleFontWeight,
            titleFontFamily: titleFontFamily,
            titleColor: titleColor,
            iconColor: iconColor,
            iconSize: iconSize,
            hasExplicitIconSize: explicitIconSize != nil,
            hasCustomTitleFont: titleFont != nil || titleFontSize != nil || titleFontWeight != nil || titleFontFamily != nil,
            surfaceStyle: effectiveStyle
        )
    }
}

struct ScreenAccordionView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isContentActive) private var parentIsContentActive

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
        let title = node.string("title") ?? ""
        let labels = ScreenLocalizedStrings.voiceOver(language: session.flow.language)
        let defaultExpanded = node.bool("defaultExpanded") ?? false
        let enabled = node.bool("enabled") ?? true
        let spacing = CGFloat(max(0, node.double("spacing") ?? 8))
        let accessibilityLabel = node.string("accessibilityLabel") ?? title
        let stateKey = session.containerStateKey(screenId: screenId, node: node, path: path)
        let isExpanded = session.isAccordionExpanded(key: stateKey, defaultExpanded: defaultExpanded)
        let resolved = ScreenAccordionStyleResolver.resolve(node: node, isExpanded: isExpanded)
        let customTitleColor = ScreenStyleParser.resolveColor(resolved.titleColor, colorScheme: colorScheme)
        let titleForeground: Color = {
            if let customTitleColor {
                return enabled ? customTitleColor : customTitleColor.opacity(0.5)
            }
            return enabled ? .primary : .secondary
        }()
        let customIconColor = ScreenStyleParser.resolveColor(resolved.iconColor, colorScheme: colorScheme)
        let iconForeground: Color = {
            let base = customIconColor ?? .secondary
            return enabled ? base : base.opacity(0.5)
        }()

        VStack(alignment: .leading, spacing: isExpanded ? spacing : 0) {
            Button {
                guard enabled else { return }
                if reduceMotion {
                    _ = session.toggleAccordion(key: stateKey, defaultExpanded: defaultExpanded, enabled: enabled)
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        _ = session.toggleAccordion(key: stateKey, defaultExpanded: defaultExpanded, enabled: enabled)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    accordionTitleView(title: title, resolved: resolved, color: titleForeground)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "chevron.forward")
                        .font(
                            resolved.hasExplicitIconSize
                                ? .system(size: resolved.iconSize, weight: .semibold)
                                : .footnote.weight(.semibold)
                        )
                        .foregroundColor(iconForeground)
                        .rotationEffect(.degrees(isExpanded ? (layoutDirection == .rightToLeft ? -90 : 90) : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(isExpanded ? labels.expanded : labels.collapsed)
            .accessibilityHint(isExpanded ? labels.collapseHint : labels.expandHint)
            .accessibilityAddTraits(.isButton)

            if isExpanded, let child = node.childNode {
                ScreenNodeRenderer(
                    node: child,
                    session: session,
                    screenId: screenId,
                    path: "\(path).child"
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.isContentActive, parentIsContentActive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .screenSurface(resolved.surfaceStyle)
    }

    @ViewBuilder
    private func accordionTitleView(
        title: String,
        resolved: ScreenAccordionStyleResolver.ResolvedStyle,
        color: Color
    ) -> some View {
        if resolved.hasCustomTitleFont {
            let textStyle = ScreenTypography.textStyle(from: resolved.titleFont ?? "headline")
            let weight = resolved.titleFontWeight.map(ScreenTypography.fontWeight(from:)) ?? .semibold
            let baseSize = resolved.titleFontSize
            DynamicTypeScaledTextWrapper(
                baseSize: baseSize ?? 17,
                hasExplicitSize: baseSize != nil,
                textStyle: textStyle,
                dynamicTypeSize: dynamicTypeSize
            ) { scaledSize in
                Text(title)
                    .font(
                        ScreenTypography.makeFont(
                            size: baseSize,
                            weight: weight,
                            family: resolved.titleFontFamily,
                            design: .default,
                            textStyle: textStyle,
                            scaledSize: baseSize != nil ? scaledSize : nil
                        )
                    )
                    .foregroundColor(color)
            }
        } else {
            Text(title)
                .font(.headline)
                .foregroundColor(color)
        }
    }
}

// MARK: - Small View Modifiers

struct OptionalTestTagModifier: ViewModifier {
    let tag: String?

    func body(content: Content) -> some View {
        if let tag, !tag.isEmpty {
            content.accessibilityIdentifier(tag)
        } else {
            content
        }
    }
}

struct OptionalProgressLabelModifier: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label, !label.isEmpty {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}
