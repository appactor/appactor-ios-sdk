import Foundation
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) import AppActorScreens

extension ScreenPresentationSession {
    // MARK: - Package Selection & Immutable Terms Baseline

    /// Selects a package by its full `(offeringKey, packageKey)` identity and refreshes dependent `<Match>` / `<Text>` views.
    func selectPackage(offeringKey: String? = nil, packageKey: String?) {
        guard !isDismissed, !isStoreActionInFlight else { return }
        let next = ScreenPackageScope.normalized(offeringKey: offeringKey, packageKey: packageKey)
        guard selectedPackage != next else { return }
        selectedPackage = next
        syncActiveChoiceGroupStateVars(for: activeScreen)
        stateRevision &+= 1
    }

    /// Builds the read-only `package` condition scope snapshot (`key`, `hasOffer`, `offerType`).
    /// Explicitly binds `key: null` when no package is selected so `package.key == null` evaluates to `true`.
    func packageConditionSnapshot() -> [String: JSONValue] {
        guard let selectedPackage,
              let summary = resolvePackageSummary(
                  offering: selectedPackage.offeringKey,
                  key: selectedPackage.packageKey
              ) else {
            return [
                "key": .null,
                "hasOffer": .bool(false),
                "offerType": .string("none")
            ]
        }
        return [
            "key": .string(summary.id),
            "hasOffer": .bool(summary.hasIntroOffer),
            "offerType": .string(summary.offerType)
        ]
    }

    /// Returns whether the candidate `(offeringKey, packageKey)` matches the currently selected package.
    func isPackageSelected(offeringKey: String?, packageKey: String) -> Bool {
        guard let selectedPackage,
              let candidate = ScreenPackageScope.normalized(offeringKey: offeringKey, packageKey: packageKey) else {
            return false
        }
        return selectedPackage == candidate
    }

    /// Captures the immutable pricing/terms snapshot first rendered on the current screen for `(offeringKey, packageKey)`.
    /// Subsequent re-renders do not overwrite the baseline so background cache mutations cannot bypass confirmation.
    func recordDisplayedPackageTerms(
        offeringKey: String? = nil,
        packageKey: String,
        terms: AppActorScreenPackageTerms?
    ) {
        guard let terms,
              let scope = ScreenPackageScope.normalized(offeringKey: offeringKey, packageKey: packageKey),
              displayedPackageTerms[scope] == nil else {
            return
        }
        displayedPackageTerms[scope] = terms
    }

    /// Returns the immutable displayed-terms snapshot captured on the current screen, if any.
    func displayedPackageTermsSnapshot(
        offeringKey: String? = nil,
        packageKey: String
    ) -> AppActorScreenPackageTerms? {
        guard let scope = ScreenPackageScope.normalized(offeringKey: offeringKey, packageKey: packageKey) else {
            return nil
        }
        return displayedPackageTerms[scope]
    }

    /// Reconciles `selectedPackage` against visible, eligible `<Package>` cards on the active screen/tab.
    /// Falls back to the first visible eligible card (or `nil` if all `<Package>` cards are hidden/ineligible).
    /// Preserves the declared selection while cold-start offerings are still loading.
    @discardableResult
    func reconcileSelectedPackage(for screen: ResolvedScreen? = nil) -> ScreenPackageScope? {
        if isOfferingsLoading && !hasAvailablePackageData {
            return selectedPackage
        }
        let targetScreen = screen ?? activeScreen
        guard let targetScreen else { return selectedPackage }
        let scan = packageEligibilityScan(in: targetScreen)
        guard scan.hasPackageNodes else { return selectedPackage }

        let reconciled: ScreenPackageScope?
        if let current = selectedPackage {
            if scan.visible.contains(current) {
                reconciled = current
            } else if current.offeringKey == nil {
                let keyMatches = scan.visible.filter { $0.packageKey == current.packageKey }
                reconciled = keyMatches.count == 1 ? keyMatches[0] : scan.visible.first
            } else {
                reconciled = scan.visible.first
            }
        } else {
            reconciled = scan.visible.first
        }

        if selectedPackage != reconciled {
            selectedPackage = reconciled
        }
        return reconciled
    }

    private func packageEligibilityScan(in screen: ResolvedScreen) -> (hasPackageNodes: Bool, visible: [ScreenPackageScope]) {
        let context = conditionContext(for: screen)
        var hasPackageNodes = false
        var visible: [ScreenPackageScope] = []
        var seen = Set<ScreenPackageScope>()

        func containsPackageNode(_ node: ScreenNode) -> Bool {
            if node.type == "Package" { return true }
            if node.type == "Match" {
                if let cases = node.array("cases") {
                    for item in cases {
                        if let child = item.objectValue?["child"]?.decodeScreenNode(), containsPackageNode(child) {
                            return true
                        }
                    }
                }
                if let defaultChild = node.properties["default"]?.decodeScreenNode(), containsPackageNode(defaultChild) {
                    return true
                }
            }
            if let child = node.childNode, containsPackageNode(child) { return true }
            if let children = node.children, children.contains(where: containsPackageNode) { return true }
            return false
        }

        func walk(_ node: ScreenNode, path: String) {
            if node.type == "Package" {
                hasPackageNodes = true
                let offeringKey = ScreenPackageScope.normalizedOffering(node.string("offering"))
                guard let packageKey = ScreenPackageScope.normalizedKey(node.string("key")),
                      let summary = resolvePackageSummary(offering: offeringKey, key: packageKey),
                      ScreenPackageView.matchesDrawnFor(drawnFor: node.string("drawnFor"), summary: summary) else {
                    return
                }
                let scope = ScreenPackageScope(offeringKey: offeringKey, packageKey: packageKey)
                if seen.insert(scope).inserted {
                    visible.append(scope)
                }
                return
            }

            if node.type == "Match" {
                if !hasPackageNodes { hasPackageNodes = containsPackageNode(node) }
                switch MatchBranchSelector.select(matchNode: node, context: context) {
                case .case(let index, _, let childVal):
                    if let branch = childVal?.decodeScreenNode() {
                        walk(branch, path: "\(path).case[\(index)]")
                    }
                case .default(let childVal):
                    if let branch = childVal?.decodeScreenNode() {
                        walk(branch, path: "\(path).default")
                    }
                case .none:
                    break
                }
                return
            }

            if node.type == "Tabs" {
                let tabs = node.children ?? []
                guard !tabs.isEmpty else { return }
                if !hasPackageNodes { hasPackageNodes = containsPackageNode(node) }
                let stateKey = containerStateKey(screenId: screen.id, node: node, path: path)
                let defaultIndex = ScreenTabsHelpers.initialTabIndex(in: tabs, explicitOpens: node.int("opens"))
                let tabIds = tabs.enumerated().map { ScreenTabsHelpers.stableTabId(for: $1, index: $0) }
                let holdsPackages = tabs.contains { !ScreenTabsHelpers.packageScopes(in: $0).isEmpty }
                let selectedId = activeTabId(
                    key: stateKey,
                    tabs: tabs,
                    defaultIndex: defaultIndex,
                    holdsPackages: holdsPackages
                )
                let activeIndex = tabIds.firstIndex(of: selectedId) ?? defaultIndex
                let tab = tabs[activeIndex]
                let tabChild = tab.type == "Tab" ? tab.childNode : tab
                let tabPath = "\(path).children[\(activeIndex)]"
                if let tabChild {
                    walk(tabChild, path: tab.type == "Tab" ? "\(tabPath).child" : tabPath)
                }
                return
            }

            if let child = node.childNode {
                walk(child, path: "\(path).child")
            }
            if let children = node.children {
                for (index, child) in children.enumerated() {
                    walk(child, path: "\(path).children[\(index)]")
                }
            }
        }

        if let leading = screen.header?.leading { walk(leading, path: "header.leading") }
        if let trailing = screen.header?.trailing { walk(trailing, path: "header.trailing") }
        if let bodyChild = screen.body?.child { walk(bodyChild, path: "body") }
        if let footerChild = screen.footer?.child { walk(footerChild, path: "footer") }
        return (hasPackageNodes, visible)
    }
}
