import Foundation
@_spi(AppActorScreens) import AppActorScreens

extension ScreenPresentationSession {
    // MARK: - Container State (Carousel · Tabs · Accordion · Countdown)

    /// Returns a screen-scoped stable key preferring `nodeId`, then `id`, then `path`.
    func containerStateKey(screenId: String, node: ScreenNode, path: String) -> String {
        let identity = node.stableIdentity(screenId: screenId, path: path)
        return identity.hasPrefix("\(screenId):") ? identity : "\(screenId):\(identity)"
    }

    /// Registers metadata for a rendered `Carousel` without clearing any restored page index.
    func registerCarousel(
        screenId: String,
        key: String,
        explicitId: String?,
        pageCount: Int,
        loop: Bool,
        stateVar: String?
    ) {
        carouselRegistry[key] = CarouselRegistryEntry(
            screenId: screenId,
            key: key,
            explicitId: explicitId,
            pageCount: pageCount,
            loop: loop,
            stateVar: stateVar
        )
    }

    /// Active page index for a `Carousel`, restoring saved session state or `stateVar` on return.
    func activeCarouselPage(
        key: String,
        pageCount: Int,
        loop: Bool = false,
        stateVar: String? = nil
    ) -> Int {
        guard pageCount > 0 else { return 0 }
        if let saved = carouselPageIndices[key] {
            return ScreenCarouselMath.normalizePage(saved, count: pageCount, loop: loop)
        }
        if let stateVar, !stateVar.isEmpty,
           let raw = stateStore.get(stateVar)?.numberValue,
           raw.isFinite {
            return ScreenCarouselMath.normalizePage(Int(raw.rounded(.towardZero)), count: pageCount, loop: loop)
        }
        return 0
    }

    /// Updates a `Carousel`'s active page index respecting `loop`, preserving it across redraws and Back navigation.
    @discardableResult
    func setCarouselPage(
        key: String,
        page: Int,
        pageCount: Int,
        loop: Bool = false,
        stateVar: String? = nil
    ) -> Int {
        let normalized = ScreenCarouselMath.normalizePage(page, count: pageCount, loop: loop)
        let previous = carouselPageIndices[key]
        carouselPageIndices[key] = normalized
        if let stateVar, !stateVar.isEmpty {
            try? stateStore.set(stateVar, value: .number(Double(normalized)))
        }
        if previous != normalized {
            notifyStateChanged()
        }
        return normalized
    }

    /// Steps a `Carousel` by `delta` (`+1` for `nextPage`, `-1` for `previousPage`).
    @discardableResult
    func navigateCarousel(target: String?, delta: Int) -> Bool {
        guard let entry = resolveCarouselEntry(target: target), entry.pageCount > 0 else {
            return false
        }
        let current = activeCarouselPage(
            key: entry.key,
            pageCount: entry.pageCount,
            loop: entry.loop,
            stateVar: entry.stateVar
        )
        let next = ScreenCarouselMath.steppedPage(
            from: current,
            delta: delta,
            count: entry.pageCount,
            loop: entry.loop
        )
        _ = setCarouselPage(
            key: entry.key,
            page: next,
            pageCount: entry.pageCount,
            loop: entry.loop,
            stateVar: entry.stateVar
        )
        return true
    }

    /// Handles `nextPage` / `previousPage` actions on the targeted or active/enclosing `Carousel`.
    @discardableResult
    func handleCarouselAction(type: String, carouselId: String?) -> Bool {
        switch type {
        case "nextPage":
            return navigateCarousel(target: carouselId, delta: 1)
        case "previousPage":
            return navigateCarousel(target: carouselId, delta: -1)
        default:
            return false
        }
    }

    private func resolveCarouselEntry(target: String?) -> CarouselRegistryEntry? {
        guard let screen = activeScreen else { return nil }
        let activeScreenId = screen.id
        let trimmed = target?.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = (trimmed?.isEmpty == false) ? trimmed : nil

        if let needle {
            if let direct = carouselRegistry[needle], direct.screenId == activeScreenId {
                return direct
            }
            if let scoped = carouselRegistry["\(activeScreenId):\(needle)"], scoped.screenId == activeScreenId {
                return scoped
            }
            if let byExplicitId = carouselRegistry.values
                .filter({ $0.screenId == activeScreenId && $0.explicitId == needle })
                .sorted(by: { $0.key < $1.key })
                .first {
                return byExplicitId
            }
        }

        // Inspect activeScreen node tree in deterministic document order.
        return findCarouselEntry(in: screen, target: needle)
    }

    private func findCarouselEntry(in screen: ResolvedScreen, target: String?) -> CarouselRegistryEntry? {
        let roots: [(ScreenNode, String)] = [
            screen.body?.child.map { ($0, "body") },
            screen.footer?.child.map { ($0, "footer") },
            screen.header?.leading.map { ($0, "header.leading") },
            screen.header?.trailing.map { ($0, "header.trailing") }
        ].compactMap { $0 }

        var firstCandidate: CarouselRegistryEntry?
        func walk(_ node: ScreenNode, path: String) -> CarouselRegistryEntry? {
            if node.type == "Carousel" {
                let config = node.carousel ?? ResolvedCarouselConfig(id: node.id)
                let key = containerStateKey(screenId: screen.id, node: node, path: path)
                let entry = CarouselRegistryEntry(
                    screenId: screen.id,
                    key: key,
                    explicitId: config.id,
                    pageCount: node.children?.count ?? 0,
                    loop: config.loop,
                    stateVar: config.stateVar
                )
                if firstCandidate == nil { firstCandidate = entry }
                if let target {
                    if key == target || config.id == target || node.nodeId == target || node.id == target {
                        return entry
                    }
                } else {
                    return entry
                }
            }
            if let child = node.childNode, let match = walk(child, path: "\(path).child") {
                return match
            }
            if let children = node.children {
                for (index, child) in children.enumerated() {
                    if let match = walk(child, path: "\(path).children[\(index)]") {
                        return match
                    }
                }
            }
            return nil
        }

        for (root, rootPath) in roots {
            if let matched = walk(root, path: rootPath) {
                return matched
            }
        }
        return target == nil ? firstCandidate : nil
    }

    /// Resolves the package key to activate when switching to a package-holding tab:
    /// prefers `defaultPackage` when available, otherwise the first available key in `tabPackages`.
    func preferredPackageKey(defaultPackage: String?, tabPackages: [String]) -> String? {
        preferredPackageScope(
            defaultPackage: defaultPackage,
            defaultOfferingKey: nil,
            tabPackages: tabPackages.map { ScreenPackageScope(offeringKey: nil, packageKey: $0) }
        )?.packageKey
    }

    /// Resolves the package scope `(offeringKey, packageKey)` to activate when switching to a package-holding tab:
    /// prefers `defaultPackage` (matching explicit offering scopes declared in the tab) when available,
    /// otherwise the first available scope in `tabPackages`.
    func preferredPackageScope(
        defaultPackage: String?,
        defaultOfferingKey: String? = nil,
        tabPackages: [ScreenPackageScope]
    ) -> ScreenPackageScope? {
        let explicitDefault = ScreenPackageScope.normalized(offeringKey: defaultOfferingKey, packageKey: defaultPackage)
        let defaultCandidate: ScreenPackageScope? = {
            guard let explicitDefault else { return nil }
            if explicitDefault.offeringKey != nil { return explicitDefault }
            let matching = tabPackages.filter { $0.packageKey == explicitDefault.packageKey }
            if matching.count == 1 { return matching[0] }
            if let availableMatch = matching.first(where: {
                resolvePackageSummary(offering: $0.offeringKey, key: $0.packageKey) != nil
            }) {
                return availableMatch
            }
            return matching.first ?? explicitDefault
        }()
        guard hasAvailablePackageData else { return defaultCandidate }
        if let defaultCandidate,
           resolvePackageSummary(offering: defaultCandidate.offeringKey, key: defaultCandidate.packageKey) != nil {
            return defaultCandidate
        }
        return tabPackages.first(where: {
            resolvePackageSummary(offering: $0.offeringKey, key: $0.packageKey) != nil
        })
    }

    /// Resolves the active stable tab ID for a `Tabs` container.
    func activeTabId(
        key: String,
        tabs: [ScreenNode],
        defaultIndex: Int = 0,
        holdsPackages: Bool = false
    ) -> String {
        guard !tabs.isEmpty else { return "" }
        let ids = tabs.enumerated().map { ScreenTabsHelpers.stableTabId(for: $1, index: $0) }
        let hasProvider = hasAvailablePackageData
        func isAvailable(_ tab: ScreenNode) -> Bool {
            guard holdsPackages, hasProvider else { return true }
            return ScreenTabsHelpers.packageScopes(in: tab).contains {
                resolvePackageSummary(offering: $0.offeringKey, key: $0.packageKey) != nil
            }
        }
        let selectedPackage = self.selectedPackage
        let isSelectedPackageAvailable: Bool = {
            guard let selectedPackage else { return false }
            return !hasProvider || resolvePackageSummary(offering: selectedPackage.offeringKey, key: selectedPackage.packageKey) != nil
        }()
        let exactMatch: (ScreenNode) -> Bool = { tab in
            guard let selectedPackage else { return false }
            return ScreenTabsHelpers.packageScopes(in: tab).contains(selectedPackage)
        }
        let keyOnlyMatch: (ScreenNode) -> Bool = { tab in
            guard let selectedPackage, selectedPackage.offeringKey == nil else { return false }
            return ScreenTabsHelpers.packageScopes(in: tab).contains { $0.packageKey == selectedPackage.packageKey }
        }
        let matchesSelected: (ScreenNode) -> Bool = { tab in
            guard let selectedPackage else { return false }
            if exactMatch(tab) {
                return true
            }
            if selectedPackage.offeringKey == nil {
                let hasExactAvailableTab = tabs.contains { isAvailable($0) && exactMatch($0) }
                if !hasExactAvailableTab {
                    return keyOnlyMatch(tab)
                }
            }
            return false
        }

        if let saved = selectedTabIds[key],
           let savedIndex = ids.firstIndex(of: saved),
           isAvailable(tabs[savedIndex]),
           (!holdsPackages || selectedPackage == nil || !isSelectedPackageAvailable || matchesSelected(tabs[savedIndex])) {
            return saved
        }
        if holdsPackages, selectedPackage != nil, isSelectedPackageAvailable {
            if let exactIndex = tabs.firstIndex(where: { isAvailable($0) && exactMatch($0) }) {
                return ids[exactIndex]
            }
            if let keyOnlyIndex = tabs.firstIndex(where: { isAvailable($0) && keyOnlyMatch($0) }) {
                return ids[keyOnlyIndex]
            }
        }
        let clamped = max(0, min(tabs.count - 1, defaultIndex))
        if isAvailable(tabs[clamped]) {
            return ids[clamped]
        }
        if let firstAvailableIndex = tabs.indices.first(where: { isAvailable(tabs[$0]) }) {
            return ids[firstAvailableIndex]
        }
        return ids[clamped]
    }

    /// Persists a `Tabs` selection by stable ID and optionally updates `selectedPackage`.
    func selectTab(
        key: String,
        tabId: String,
        defaultPackage: String? = nil,
        defaultPackageOffering: String? = nil
    ) {
        guard !isDismissed, !isStoreActionInFlight else { return }
        let nextScope = ScreenPackageScope.normalized(offeringKey: defaultPackageOffering, packageKey: defaultPackage)
        let changed = selectedTabIds[key] != tabId || (nextScope != nil && selectedPackage != nextScope)
        selectedTabIds[key] = tabId
        if let nextScope {
            selectedPackage = nextScope
        }
        let previousSelected = selectedPackage
        _ = reconcileSelectedPackage()
        if changed || selectedPackage != previousSelected {
            notifyStateChanged()
        }
    }

    /// Reads session-scoped `Accordion` expanded state backed by `FlowStateStore`.
    func isAccordionExpanded(key: String, defaultExpanded: Bool) -> Bool {
        stateStore.isAccordionExpanded(key) ?? defaultExpanded
    }

    /// Updates session-scoped `Accordion` expanded state when `enabled` is true.
    @discardableResult
    func setAccordionExpanded(key: String, expanded: Bool, enabled: Bool = true) -> Bool {
        guard enabled else { return false }
        let previous = stateStore.isAccordionExpanded(key)
        stateStore.setAccordionExpanded(key, expanded: expanded)
        if previous != expanded {
            notifyStateChanged()
        }
        return true
    }

    /// Toggles session-scoped `Accordion` expanded state when `enabled` is true.
    @discardableResult
    func toggleAccordion(key: String, defaultExpanded: Bool, enabled: Bool = true) -> Bool {
        guard enabled else { return false }
        let next = !isAccordionExpanded(key: key, defaultExpanded: defaultExpanded)
        return setAccordionExpanded(key: key, expanded: next, enabled: true)
    }

    /// Returns or initializes the session-scoped monotonic `ContinuousClock` anchor for a `Countdown`.
    /// Subsequent redraws and re-mounts reuse the original anchor so the timer never resets.
    @discardableResult
    func countdownAnchor(
        key: String,
        until: Double? = nil,
        durationSeconds: Double? = nil,
        format: String = "hms",
        at now: ContinuousClock.Instant = .now,
        nowEpoch: Double = Date().timeIntervalSince1970
    ) -> CountdownAnchor {
        if let existing = countdownAnchors[key] {
            return existing
        }
        let initialRemaining: Double
        if let durationSeconds, durationSeconds.isFinite {
            initialRemaining = max(0, durationSeconds)
        } else if let until, until.isFinite {
            initialRemaining = max(0, until - nowEpoch)
        } else {
            initialRemaining = 0
        }
        let width = ScreenCountdownFormatter.initialFirstFieldWidth(
            remainingSeconds: initialRemaining,
            format: format
        )
        let anchor = CountdownAnchor(
            startInstant: now,
            initialRemainingSeconds: initialRemaining,
            initialFormatWidth: width
        )
        countdownAnchors[key] = anchor
        return anchor
    }

    /// Consumes a `Countdown`'s completion strictly once after it reaches `0`.
    @discardableResult
    func consumeCountdownCompletionIfNeeded(
        key: String,
        screenId: String? = nil,
        until: Double? = nil,
        durationSeconds: Double? = nil,
        format: String = "hms",
        at now: ContinuousClock.Instant = .now,
        nowEpoch: Double = Date().timeIntervalSince1970
    ) -> Bool {
        guard !isDismissed, isVisible, !isBackgrounded, !isCovered else { return false }
        let expectedScreenId = screenId ?? key.split(separator: ":", maxSplits: 1).first.map(String.init).flatMap { flow.screen(withId: $0)?.id }
        if let expectedScreenId, activeScreen?.id != expectedScreenId {
            return false
        }
        let anchor = countdownAnchor(
            key: key,
            until: until,
            durationSeconds: durationSeconds,
            format: format,
            at: now,
            nowEpoch: nowEpoch
        )
        guard anchor.isEnded(at: now) else { return false }
        return firedCountdownCompletions.insert(key).inserted
    }

    /// Dispatches a `Countdown`'s completion action strictly once when reaching `0`.
    @discardableResult
    func handleCountdownCompletionIfNeeded(
        key: String,
        screenId: String? = nil,
        until: Double? = nil,
        durationSeconds: Double? = nil,
        format: String = "hms",
        action: JSONValue?,
        sourceNodeId: String? = nil,
        at now: ContinuousClock.Instant = .now,
        nowEpoch: Double = Date().timeIntervalSince1970
    ) async -> Bool {
        guard consumeCountdownCompletionIfNeeded(
            key: key,
            screenId: screenId,
            until: until,
            durationSeconds: durationSeconds,
            format: format,
            at: now,
            nowEpoch: nowEpoch
        ) else {
            return false
        }
        notifyStateChanged()
        if let action, action != .null {
            await dispatchAction(action, sourceNodeId: sourceNodeId ?? key)
        }
        return true
    }
}
