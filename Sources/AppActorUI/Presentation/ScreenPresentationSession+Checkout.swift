import Foundation
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) import AppActorScreens

extension ScreenPresentationSession {
    // MARK: - Actions & Fresh-Price Checkout

    static func shouldAutoDismiss(for outcome: ScreenPurchaseOutcome) -> Bool {
        switch outcome.status {
        case .success, .queued: return true
        case .pending, .cancelled, .failed: return false
        }
    }

    static func shouldAutoDismiss(for outcome: ScreenRestoreOutcome) -> Bool {
        outcome.status == .success && outcome.activeEntitlementKeys?.isEmpty == false
    }

    /// Returns whether a store-action button matches the currently active purchase/restore operation.
    func isMatchingStoreBusy(action: [String: JSONValue]?) -> Bool {
        guard isStoreActionInFlight,
              let active = activeBusyAction,
              let activeType = active["type"]?.stringValue,
              let actionType = action?["type"]?.stringValue,
              activeType == actionType else {
            return false
        }
        if activeType == "restore" {
            return true
        }
        let activePackage = active["package"]?.stringValue ?? selectedPackage?.packageKey
        let activeOffering = ScreenPackageScope.normalizedOffering(active["offering"]?.stringValue)
        let explicitTargetKey = ScreenPackageScope.normalizedKey(
            action?["package"]?.stringValue ?? action?["packageKey"]?.stringValue
        )
        let targetPackage = explicitTargetKey ?? selectedPackage?.packageKey
        let targetOffering = explicitTargetKey != nil
            ? ScreenPackageScope.normalizedOffering(action?["offering"]?.stringValue)
            : selectedPackage?.offeringKey
        return activePackage == targetPackage && activeOffering == targetOffering
    }

    /// Returns `true` when the flow declares store packages, purchase/selectPackage actions, or store variables.
    static func isStoreBound(flow: ResolvedFlow) -> Bool {
        func containsStoreVariable(in value: JSONValue) -> Bool {
            switch value {
            case .object(let dict):
                if let type = dict["type"]?.stringValue,
                   (type == "variable" || type == "store"),
                   let name = dict["name"]?.stringValue,
                   !name.isEmpty {
                    return true
                }
                return dict.values.contains(where: containsStoreVariable)
            case .array(let items):
                return items.contains(where: containsStoreVariable)
            default:
                return false
            }
        }

        func containsPackageCondition(in value: JSONValue?) -> Bool {
            guard let value else { return false }
            switch value {
            case .object(let dict):
                if dict["type"]?.stringValue == "selector", dict["scope"]?.stringValue == "package" {
                    return true
                }
                if let when = dict["when"]?.stringValue, when.contains("package.") {
                    return true
                }
                return dict.values.contains(where: { containsPackageCondition(in: $0) })
            case .array(let items):
                return items.contains(where: { containsPackageCondition(in: $0) })
            default:
                return false
            }
        }

        func isStoreAction(_ value: JSONValue?) -> Bool {
            guard let type = value?.objectValue?["type"]?.stringValue else { return false }
            if type == "purchase" || type == "selectPackage" {
                return true
            }
            if type == "navigate", containsPackageCondition(in: value?.objectValue?["routes"]) {
                return true
            }
            return false
        }

        func nodeIsStoreBound(_ node: ScreenNode) -> Bool {
            if node.type == "Package" || node.string("drawnFor") != nil {
                return true
            }
            if isStoreAction(node.properties["onTap"])
                || isStoreAction(node.properties["advance"])
                || isStoreAction(node.properties["onComplete"])
                || isStoreAction(node.properties["onEnd"])
                || isStoreAction(node.properties["action"]) {
                return true
            }
            for key in ["text", "value", "spans", "title", "label"] {
                if let candidate = node.properties[key], containsStoreVariable(in: candidate) {
                    return true
                }
            }
            if node.type == "Match" {
                if let cases = node.array("cases") {
                    for item in cases {
                        if containsPackageCondition(in: item.objectValue?["expr"])
                            || (item.objectValue?["when"]?.stringValue?.contains("package.") == true) {
                            return true
                        }
                        if let child = item.objectValue?["child"]?.decodeScreenNode(), nodeIsStoreBound(child) {
                            return true
                        }
                    }
                }
                if let defaultChild = node.properties["default"]?.decodeScreenNode(), nodeIsStoreBound(defaultChild) {
                    return true
                }
            }
            if let child = node.childNode, nodeIsStoreBound(child) { return true }
            if let children = node.children, children.contains(where: nodeIsStoreBound) { return true }
            return false
        }

        for screen in flow.screens {
            if ScreenPackageScope.normalizedKey(screen.defaultPackage) != nil {
                return true
            }
            if let autoAction = screen.autoNavigate?.action, isStoreAction(.object(autoAction)) {
                return true
            }
            if let leading = screen.header?.leading, nodeIsStoreBound(leading) { return true }
            if let trailing = screen.header?.trailing, nodeIsStoreBound(trailing) { return true }
            if let bodyChild = screen.body?.child, nodeIsStoreBound(bodyChild) { return true }
            if let footerChild = screen.footer?.child, nodeIsStoreBound(footerChild) { return true }
        }
        return false
    }

    var hasAvailablePackageData: Bool {
        offeringsProvider?() != nil || !(packageProvider?().isEmpty ?? true)
    }

    static func shouldAutoLoadOfferings(
        flow: ResolvedFlow,
        offeringsProvider: (@MainActor () -> AppActorOfferings?)?,
        packageProvider: (@MainActor () -> [ScreenPackageSummary])?,
        offeringsLoader: (@MainActor () async throws -> AppActorOfferings)?
    ) -> Bool {
        let cached = offeringsProvider?()
        return offeringsLoader != nil
            && packageProvider == nil
            && (cached == nil || cached?.needsIntroOfferEligibilityRefresh == true)
            && isStoreBound(flow: flow)
    }

    /// Loads live offerings (coalescing concurrent calls) when a live store-bound session opens cold
    /// or cached offerings have invalidated intro-offer eligibility.
    /// Leaves custom package providers untouched, attaches loaded offerings if the live provider is empty
    /// or cleared, reconciles `selectedPackage`, and bumps `stateRevision` so `<Package>` cards redraw cleanly.
    @discardableResult
    func loadOfferingsIfNeeded() async -> AppActorOfferings? {
        guard !isDismissed else { return nil }
        if let existing = offeringsProvider?(), !existing.needsIntroOfferEligibilityRefresh {
            isOfferingsLoading = false
            return existing
        }
        if let inFlight = offeringsLoadTask {
            return await inFlight.value
        }
        guard let offeringsLoader, packageProvider == nil else {
            return nil
        }
        let hadClearedOfferings = offeringsProvider?()?.needsIntroOfferEligibilityRefresh == true
        if !hadClearedOfferings {
            isOfferingsLoading = true
        }
        let task = Task<AppActorOfferings?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let loaded: AppActorOfferings
            do {
                loaded = try await offeringsLoader()
            } catch {
                if !self.isDismissed {
                    self.isOfferingsLoading = false
                    self.offeringsLoadTask = nil
                }
                return nil
            }
            guard !Task.isCancelled && !self.isDismissed else {
                self.isOfferingsLoading = false
                self.offeringsLoadTask = nil
                return nil
            }
            if let current = self.offeringsProvider?() {
                if current.needsIntroOfferEligibilityRefresh && !loaded.needsIntroOfferEligibilityRefresh {
                    let previousProvider = self.offeringsProvider
                    self.offeringsProvider = {
                        if let live = previousProvider?(), !live.needsIntroOfferEligibilityRefresh {
                            return live
                        }
                        return loaded
                    }
                }
            } else {
                let previousProvider = self.offeringsProvider
                self.offeringsProvider = { previousProvider?() ?? loaded }
            }
            self.isOfferingsLoading = false
            self.offeringsLoadTask = nil
            if hadClearedOfferings && !loaded.needsIntroOfferEligibilityRefresh {
                self.applyIntroEligibilityRefresh()
            } else {
                _ = self.reconcileSelectedPackage(for: self.activeScreen)
                self.syncActiveChoiceGroupStateVars(for: self.activeScreen)
                self.stateRevision &+= 1
            }
            if !loaded.needsIntroOfferEligibilityRefresh {
                self.refreshIntroOfferEligibilityIfNeeded()
            }
            return loaded
        }
        offeringsLoadTask = task
        return await task.value
    }

    /// Refreshes the displayed screen once pending StoreKit intro-offer eligibility checks resolve.
    func refreshIntroOfferEligibilityIfNeeded() {
        guard !isDismissed,
              introEligibilityRefreshTask == nil,
              Self.isStoreBound(flow: flow),
              let offerings = offeringsProvider?() else {
            return
        }
        if offerings.needsIntroOfferEligibilityRefresh && offeringsLoader != nil && packageProvider == nil {
            guard offeringsLoadTask == nil else { return }
            Task { @MainActor [weak self] in
                _ = await self?.loadOfferingsIfNeeded()
            }
            return
        }
        var currentPackages: [(AppActorPackage, Bool)] = []
        var otherPackages: [(AppActorPackage, Bool)] = []
        var seenIds = Set<String>()
        if let current = offerings.current {
            for package in current.packages where package.introductoryOffer != nil {
                if seenIds.insert(package.id).inserted {
                    currentPackages.append((package, package.isEligibleForIntroOffer))
                }
            }
        }
        for offering in offerings.all.values {
            for package in offering.packages where package.introductoryOffer != nil {
                if seenIds.insert(package.id).inserted {
                    otherPackages.append((package, package.isEligibleForIntroOffer))
                }
            }
        }
        guard !currentPackages.isEmpty || !otherPackages.isEmpty else { return }

        introEligibilityRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var currentChanged = false
            for (package, initial) in currentPackages {
                guard !Task.isCancelled && !self.isDismissed else { break }
                if await package.checkIntroOfferEligibility() != initial {
                    currentChanged = true
                }
            }
            if currentChanged, !Task.isCancelled, !self.isDismissed {
                self.applyIntroEligibilityRefresh()
            }

            var otherChanged = false
            for (package, initial) in otherPackages {
                guard !Task.isCancelled && !self.isDismissed else { break }
                if await package.checkIntroOfferEligibility() != initial {
                    otherChanged = true
                }
            }
            self.introEligibilityRefreshTask = nil
            if otherChanged, !Task.isCancelled, !self.isDismissed {
                self.applyIntroEligibilityRefresh()
            }
        }
    }

    private func applyIntroEligibilityRefresh() {
        if !isStoreActionInFlight && pendingConfirmedCheckout == nil {
            displayedPackageTerms.removeAll()
        }
        _ = reconcileSelectedPackage(for: activeScreen)
        syncActiveChoiceGroupStateVars(for: activeScreen)
        stateRevision &+= 1
    }

    func cancelPendingOfferingsLoad() {
        offeringsLoadTask?.cancel()
        offeringsLoadTask = nil
        introEligibilityRefreshTask?.cancel()
        introEligibilityRefreshTask = nil
        isOfferingsLoading = false
    }

    /// Executes a `purchase` action with single-flight protection, fresh StoreKit 2 term revalidation,
    /// mandatory confirmation alert when price/currency/offers changed, preserved attribution across retries,
    /// and strictly distinct `ScreenPurchaseOutcome` reporting.
    func performPurchase(actionDict: [String: JSONValue], sourceNodeId: String? = nil) async {
        guard !isDismissed, !isStoreActionInFlight else { return }

        let explicitKey = ScreenPackageScope.normalizedKey(
            actionDict["package"]?.stringValue ?? actionDict["packageKey"]?.stringValue
        )
        let initialOffering = explicitKey != nil ? actionDict["offering"]?.stringValue : selectedPackage?.offeringKey
        let initialPackage = explicitKey ?? selectedPackage?.packageKey
        var initialBusyPayload: [String: JSONValue] = ["type": .string("purchase")]
        if let initialOffering { initialBusyPayload["offering"] = .string(initialOffering) }
        if let initialPackage { initialBusyPayload["package"] = .string(initialPackage) }

        isStoreActionInFlight = true
        activeBusyAction = initialBusyPayload
        if let sourceNodeId { inFlightNodeIds.insert(sourceNodeId) }

        let previousSelected = selectedPackage
        let generationAtEntry = screenGeneration
        let currentScreenId = activeScreen?.id
        if (!hasAvailablePackageData || offeringsProvider?()?.needsIntroOfferEligibilityRefresh == true) && offeringsLoader != nil {
            _ = await loadOfferingsIfNeeded()
            guard !isDismissed, screenGeneration == generationAtEntry else {
                suppressedStaleActionCount += 1
                releaseStoreAction(sourceNodeId: sourceNodeId)
                return
            }
        }

        let target: ScreenPackageScope?
        let didSelectionChangeBeforePurchase: Bool
        if let explicitKey {
            target = ScreenPackageScope(
                offeringKey: actionDict["offering"]?.stringValue,
                packageKey: explicitKey
            )
            didSelectionChangeBeforePurchase = false
        } else {
            target = reconcileSelectedPackage()
            didSelectionChangeBeforePurchase = (target != previousSelected)
        }
        let offeringKey = target?.offeringKey
        let packageKey = target?.packageKey

        var busyPayload: [String: JSONValue] = ["type": .string("purchase")]
        if let offeringKey { busyPayload["offering"] = .string(offeringKey) }
        if let packageKey { busyPayload["package"] = .string(packageKey) }
        activeBusyAction = busyPayload

        let displayedTerms = packageKey.flatMap {
            displayedPackageTermsSnapshot(offeringKey: offeringKey, packageKey: $0)
        }
        guard let packageKey, !packageKey.isEmpty,
              let package = checkoutClient.resolvePackage(offeringKey, packageKey) else {
            recordPurchaseOutcome(.init(
                status: .failed, packageKey: packageKey, productId: displayedTerms?.storeProductId,
                message: "Package '\(packageKey ?? "none")' not found in offering"
            ))
            releaseStoreAction(sourceNodeId: sourceNodeId)
            return
        }

        let screenContext = preparedPresentation?.screenContext(packageKey: packageKey, stepId: currentScreenId)
        let capturedGeneration = screenGeneration
        let capturedSelectedPackage = selectedPackage

        let freshPayload: ScreenFreshCheckoutPayload
        do {
            freshPayload = try await checkoutClient.fetchFreshTerms(package)
        } catch {
            recordPurchaseOutcome(ScreenCheckoutClient.mapPurchaseError(
                error, packageKey: packageKey, productId: package.storeProductId ?? package.productId
            ))
            releaseStoreAction(sourceNodeId: sourceNodeId)
            return
        }

        let selectionDrifted = (explicitKey == nil && selectedPackage != capturedSelectedPackage)
        guard !isDismissed, screenGeneration == capturedGeneration, !selectionDrifted else {
            suppressedStaleActionCount += 1
            releaseStoreAction(sourceNodeId: sourceNodeId)
            return
        }

        let requiresConfirmation = didSelectionChangeBeforePurchase
            || !ScreenCheckoutClient.termsMatch(displayed: displayedTerms, live: freshPayload.terms)
        guard !requiresConfirmation else {
            let previousTerms = didSelectionChangeBeforePurchase
                ? previousSelected.flatMap { displayedPackageTermsSnapshot(offeringKey: $0.offeringKey, packageKey: $0.packageKey) }
                : displayedTerms
            pendingConfirmedCheckout = PendingCheckoutContext(
                payload: freshPayload,
                screenContext: screenContext,
                packageKey: packageKey,
                sourceNodeId: sourceNodeId,
                screenGeneration: capturedGeneration,
                isExplicitPackage: explicitKey != nil,
                capturedSelectedPackage: capturedSelectedPackage
            )
            pendingPriceChangeConfirmation = ScreenPriceChangeConfirmation(
                packageKey: packageKey,
                offeringKey: offeringKey,
                packageName: package.displayName ?? package.productName ?? packageKey,
                previousTerms: previousTerms,
                liveTerms: freshPayload.terms,
                language: flow.language
            )
            recordLastAction("purchase awaiting price confirmation (\(packageKey))")
            return
        }

        await executeConfirmedPurchase(
            payload: freshPayload,
            screenContext: screenContext,
            packageKey: packageKey,
            sourceNodeId: sourceNodeId
        )
    }

    /// Confirms a pending price/terms change alert and completes purchase using the freshly verified product.
    func confirmPendingPriceChange() async {
        guard let pending = pendingConfirmedCheckout else { return }
        pendingConfirmedCheckout = nil
        pendingPriceChangeConfirmation = nil
        let selectionDrifted = !pending.isExplicitPackage && selectedPackage != pending.capturedSelectedPackage
        guard !isDismissed, screenGeneration == pending.screenGeneration, !selectionDrifted else {
            suppressedStaleActionCount += 1
            releaseStoreAction(sourceNodeId: pending.sourceNodeId)
            return
        }
        await executeConfirmedPurchase(
            payload: pending.payload,
            screenContext: pending.screenContext,
            packageKey: pending.packageKey,
            sourceNodeId: pending.sourceNodeId
        )
    }

    /// Cancels a pending price/terms change alert without starting a transaction.
    func cancelPendingPriceChange() {
        guard let pending = pendingConfirmedCheckout else {
            pendingPriceChangeConfirmation = nil
            return
        }
        pendingConfirmedCheckout = nil
        pendingPriceChangeConfirmation = nil
        recordPurchaseOutcome(.init(
            status: .cancelled, packageKey: pending.packageKey, productId: pending.payload.productId
        ))
        releaseStoreAction(sourceNodeId: pending.sourceNodeId)
    }

    /// Executes `restorePurchases()` with single-flight protection and distinct outcome feedback.
    func performRestore(sourceNodeId: String? = nil) async {
        guard !isDismissed, !isStoreActionInFlight else { return }
        isStoreActionInFlight = true
        activeBusyAction = ["type": .string("restore")]
        if let sourceNodeId { inFlightNodeIds.insert(sourceNodeId) }

        let outcome: ScreenRestoreOutcome
        do {
            let info = try await checkoutClient.restorePurchases()
            outcome = .init(status: .success, activeEntitlementKeys: info.activeEntitlementKeys)
        } catch {
            outcome = ScreenCheckoutClient.mapRestoreError(error)
        }
        let willAutoDismiss = dismissOnPurchase && !isDismissed && Self.shouldAutoDismiss(for: outcome)
        recordRestoreOutcome(outcome)
        releaseStoreAction(sourceNodeId: sourceNodeId, resumeAutoNavigate: !willAutoDismiss)
        if willAutoDismiss {
            emitAnswersIfNeeded()
            await dismiss()
        } else if !isDismissed,
                  offeringsProvider?()?.needsIntroOfferEligibilityRefresh == true,
                  offeringsLoader != nil,
                  packageProvider == nil {
            await loadOfferingsIfNeeded()
        }
    }

    enum CustomActionOutcome {
        case unregistered
        case suppressed
        case handled(ActionResultStatus)
    }

    /// Runs a registered ordinary custom action under the strict 15s timeout and `(presentationId, callId)` correlation.
    func performCustomAction(
        name: String,
        params: [String: JSONValue],
        sourceNodeId: String? = nil
    ) async -> CustomActionOutcome {
        guard !isDismissed else { return .suppressed }
        if let sourceNodeId, inFlightNodeIds.contains(sourceNodeId) {
            return .suppressed
        }
        guard let handler = actionRegistry.customActionHandler(named: name) else { return .unregistered }
        let callId = UUID().uuidString
        let screenId = activeScreen?.id ?? flow.entry
        let correlationContext = ScreenCustomActionContext(
            presentationId: id,
            callId: callId,
            actionName: name,
            screenId: screenId,
            params: params
        )
        let publicContext = ScreenActionContext(
            name: name,
            screenId: screenId,
            params: params.attributeDictionary,
            answers: collectedAnswers
        )
        pendingCustomActions[callId] = PendingCustomAction(
            presentationId: id,
            callId: callId,
            screenId: screenId,
            actionName: name,
            sourceNodeId: sourceNodeId
        )
        if let sourceNodeId { inFlightNodeIds.insert(sourceNodeId) }

        let timeout = actionRegistry.actionTimeout
        let sleepHandler = actionRegistry.sleepHandler

        enum RaceOutcome: Sendable {
            case completed(ScreenCorrelatedActionResult)
            case timedOut
            case cancelled
        }

        let outcome: RaceOutcome = await withCheckedContinuation { continuation in
            var resolved = false
            var handlerTask: Task<Void, Never>?
            var timerTask: Task<Void, Never>?

            @MainActor func finish(_ value: RaceOutcome) {
                guard !resolved else { return }
                resolved = true
                timerTask?.cancel()
                if case .timedOut = value {
                    handlerTask?.cancel()
                }
                pendingCustomActionCancellers.removeValue(forKey: callId)
                continuation.resume(returning: value)
            }

            handlerTask = Task { @MainActor [weak self] in
                let handlerResult = await handler(publicContext)
                if resolved || Task.isCancelled {
                    self?.suppressedStaleActionCount += 1
                    finish(.cancelled)
                    return
                }
                let correlated = ScreenCorrelatedActionResult(
                    context: correlationContext,
                    status: handlerResult.actionStatus,
                    value: handlerResult.jsonValue,
                    errorDescription: handlerResult.errorMessage
                )
                finish(.completed(correlated))
            }
            timerTask = Task { @MainActor in
                do {
                    try await sleepHandler(timeout)
                    guard !Task.isCancelled else {
                        finish(.cancelled)
                        return
                    }
                    finish(.timedOut)
                } catch {
                    finish(.cancelled)
                }
            }
            pendingCustomActionCancellers[callId] = {
                timerTask?.cancel()
                handlerTask?.cancel()
                finish(.cancelled)
            }
        }

        switch outcome {
        case .completed(let result):
            if completeCustomAction(result) {
                return .handled(result.status)
            }
            if let removed = pendingCustomActions.removeValue(forKey: callId),
               let nodeId = removed.sourceNodeId {
                inFlightNodeIds.remove(nodeId)
            }
            return .suppressed
        case .timedOut:
            if let removed = pendingCustomActions.removeValue(forKey: callId),
               let nodeId = removed.sourceNodeId {
                inFlightNodeIds.remove(nodeId)
            }
            let timeoutResult = ScreenCorrelatedActionResult(
                context: correlationContext,
                status: .failed,
                errorDescription: "Custom action '\(name)' timed out after \(timeout)"
            )
            lastCustomActionResult = timeoutResult
            recordLastAction("customAction timeout (\(name))")
            onCustomActionResult?(timeoutResult)
            emitEvent(.customActionFailed(name: name, message: timeoutResult.errorDescription))
            return .handled(.failed)
        case .cancelled:
            if let removed = pendingCustomActions.removeValue(forKey: callId),
               let nodeId = removed.sourceNodeId {
                inFlightNodeIds.remove(nodeId)
            }
            return .suppressed
        }
    }

    /// Validates and commits a custom action result strictly by `(presentationId, callId)`, active pending state,
    /// non-dismissed session, and matching screen. Late or mismatched results are suppressed cleanly.
    @discardableResult
    func completeCustomAction(_ result: ScreenCorrelatedActionResult) -> Bool {
        guard let pending = pendingCustomActions[result.callId],
              result.presentationId == id,
              result.presentationId == pending.presentationId,
              result.actionName == pending.actionName,
              !isDismissed,
              activeScreen?.id == pending.screenId else {
            suppressedStaleActionCount += 1
            return false
        }
        pendingCustomActions.removeValue(forKey: result.callId)
        if let nodeId = pending.sourceNodeId {
            inFlightNodeIds.remove(nodeId)
        }
        lastCustomActionResult = result
        recordLastAction("customAction \(result.actionName): \(result.status.rawValue)")
        onCustomActionResult?(result)
        switch result.status {
        case .completed:
            emitEvent(.customActionCompleted(name: result.actionName, value: result.value?.stringValue))
        case .failed:
            emitEvent(.customActionFailed(name: result.actionName, message: result.errorDescription))
        case .cancelled, .denied, .restricted, .unavailable, .ignored:
            break
        }
        return true
    }

    /// Opens an HTTPS-only `openUrl` or validated `deepLink` outside the 15s ordinary custom action timer.
    @discardableResult
    func performExternalURL(
        urlString: String?,
        isDeepLink: Bool,
        sourceNodeId: String? = nil
    ) async -> Bool {
        let isValid = isDeepLink
            ? ActionURLValidator.isDeepLinkUrl(urlString)
            : ActionURLValidator.isHttpsUrl(urlString)
        guard isValid, let urlString, let url = URL(string: urlString) else {
            recordLastAction("\(isDeepLink ? "deepLink" : "openUrl") blocked (unsafe URL)")
            return false
        }
        if let sourceNodeId, inFlightNodeIds.contains(sourceNodeId) {
            return false
        }
        let originatingGeneration = screenGeneration
        if let sourceNodeId { inFlightNodeIds.insert(sourceNodeId) }
        defer { if let sourceNodeId { inFlightNodeIds.remove(sourceNodeId) } }

        let opened = await actionRegistry.openExternalURL(url, isDeepLink: isDeepLink)
        guard !isDismissed, screenGeneration == originatingGeneration else {
            suppressedStaleActionCount += 1
            return false
        }
        recordLastAction("\(isDeepLink ? "deepLink" : "openUrl"): \(opened ? "opened" : "failed")")
        return opened
    }

    private func executeConfirmedPurchase(
        payload: ScreenFreshCheckoutPayload,
        screenContext: AppActorScreenContext?,
        packageKey: String,
        sourceNodeId: String?
    ) async {
        let outcome: ScreenPurchaseOutcome
        do {
            let result = try await checkoutClient.executePurchase(payload, screenContext)
            outcome = ScreenCheckoutClient.mapPurchaseResult(result, packageKey: packageKey, productId: payload.productId)
        } catch {
            outcome = ScreenCheckoutClient.mapPurchaseError(error, packageKey: packageKey, productId: payload.productId)
        }
        let willAutoDismiss = dismissOnPurchase && !isDismissed && Self.shouldAutoDismiss(for: outcome)
        recordPurchaseOutcome(outcome)
        releaseStoreAction(sourceNodeId: sourceNodeId, resumeAutoNavigate: !willAutoDismiss)
        if willAutoDismiss {
            emitAnswersIfNeeded()
            await dismiss()
        }
    }

    private func releaseStoreAction(sourceNodeId: String?, resumeAutoNavigate: Bool = true) {
        isStoreActionInFlight = false
        releaseCallbacksIfFinished()
        activeBusyAction = nil
        if let sourceNodeId {
            inFlightNodeIds.remove(sourceNodeId)
        }
        if resumeAutoNavigate && !isDismissed {
            syncAutoNavigateLifecycle()
        }
    }

    private func recordPurchaseOutcome(_ outcome: ScreenPurchaseOutcome) {
        if !isDismissed, Self.shouldAutoDismiss(for: outcome) {
            storeDismissReason = .purchased
        }
        lastPurchaseOutcome = outcome
        let suffix = outcome.packageKey.map { " (\($0))" } ?? ""
        recordLastAction("purchase \(outcome.status.rawValue)\(suffix)")
        onPurchaseOutcome?(outcome)
        emitEvent(.purchase(outcome))
    }

    private func recordRestoreOutcome(_ outcome: ScreenRestoreOutcome) {
        if !isDismissed, Self.shouldAutoDismiss(for: outcome), storeDismissReason == nil {
            storeDismissReason = .restored
        }
        lastRestoreOutcome = outcome
        switch outcome.status {
        case .success:
            recordLastAction("restore success (\(outcome.activeEntitlementCount ?? 0))")
        case .cancelled:
            recordLastAction("restore cancelled")
        case .failed:
            recordLastAction("restore failed: \(outcome.message ?? "unknown")")
        }
        onRestoreOutcome?(outcome)
        emitEvent(.restore(outcome))
    }

    func advanceScreenGeneration() {
        screenGeneration &+= 1
        displayedPackageTerms.removeAll()
    }

    func cancelPendingCustomActions() {
        let cancellers = Array(pendingCustomActionCancellers.values)
        pendingCustomActionCancellers.removeAll()
        for pending in pendingCustomActions.values {
            if let nodeId = pending.sourceNodeId {
                inFlightNodeIds.remove(nodeId)
            }
        }
        pendingCustomActions.removeAll()
        for cancel in cancellers {
            cancel()
        }
    }

    // MARK: - Reactive State & Condition Evaluation

    /// Signals that `stateStore` changed so `<Match>` branches re-evaluate reactively
    /// and reconciles `selectedPackage` before dependent text or checkout reads it.
    func notifyStateChanged() {
        syncActiveChoiceGroupStateVars(for: activeScreen)
        _ = reconcileSelectedPackage(for: activeScreen)
        stateRevision &+= 1
    }

    /// Sets a declared `<State><Var>` and triggers reactive re-rendering.
    func setStateVar(_ name: String, value: StateVarValue) throws {
        try stateStore.set(name, value: value)
        notifyStateChanged()
    }

    /// Builds a `ConditionContext` from in-memory `FlowStateStore`, live active entitlements,
    /// selected `package` snapshot, and `answer` snapshot (including drawn defaults on the active screen).
    func conditionContext(
        for screen: ResolvedScreen? = nil,
        seedActiveControls: Bool = true
    ) -> ConditionContext {
        let activeKeys = entitlementKeysProvider()
        let entitlements: [String: JSONValue] = Dictionary(
            uniqueKeysWithValues: activeKeys.map { ($0, .bool(true)) }
        )
        let targetScreen = screen ?? activeScreen
        let includesKeys = targetScreen.map(ScreenAnswerCatalog.includesAnswerKeys(in:)) ?? []
        let packageSnapshot = packageConditionSnapshot()
        var state = stateStore.stateSnapshot()
        var answer = storedAnswerSnapshot(includesKeys: includesKeys)

        let remoteConfig = remoteConfigProvider()
        let user = userContextProvider()
        var current = ConditionContext(
            remoteConfig: remoteConfig,
            entitlement: entitlements,
            state: state,
            user: user,
            package: packageSnapshot,
            answer: answer
        )

        guard seedActiveControls, let targetScreen else {
            return current
        }

        // Up to 2 passes so controls inside a `<Match when="answer.*">` or `<Match when="state.*">` seed accurately.
        for _ in 0..<2 {
            let previousState = state
            let previousAnswer = answer
            let controls = ScreenGateValidator.activeControls(in: targetScreen, context: current)

            for (name, group) in controls.choices {
                let selectMode = group.string("select") ?? "one"
                let maxSelected = selectMode == "many" ? group.int("maxSelected") : 1
                let stateVar = selectMode == "one" ? group.string("stateVar") : nil
                let resolved = choiceSelection(
                    for: name,
                    options: ScreenChoiceGroupView.optionValues(from: group),
                    defaults: ScreenChoiceGroupView.defaultValues(from: group),
                    maxSelected: maxSelected,
                    stateVar: stateVar
                )
                if selectMode == "many" || includesKeys.contains(name) {
                    answer[name] = .array(resolved.map(JSONValue.string))
                } else if let first = resolved.first {
                    answer[name] = .string(first)
                    if let stateVar, !stateVar.isEmpty {
                        state[stateVar] = .string(first)
                    }
                } else {
                    answer.removeValue(forKey: name)
                }
            }

            for (name, picker) in controls.pickers {
                let optionIds = ScreenPickerOption.parse(from: picker).map(\.value)
                if let selected = pickerSelection(
                    name: name,
                    stateVar: picker.string("stateVar"),
                    defaultValue: picker.string("defaultValue"),
                    optionIds: optionIds
                ) {
                    answer[name] = .string(selected)
                }
            }

            for (name, sw) in controls.switches {
                let val = switchValue(
                    for: name,
                    stateVar: sw.string("stateVar"),
                    defaultValue: sw.bool("defaultValue") ?? false
                )
                answer[name] = .bool(val)
            }

            for (name, slider) in controls.sliders {
                let minVal = slider.double("min") ?? 0
                let maxVal = slider.double("max") ?? 100
                let step = slider.double("step") ?? 1
                let defaultVal = slider.double("defaultValue") ?? minVal
                let snapped = sliderValue(
                    for: name,
                    stateVar: slider.string("stateVar"),
                    min: minVal,
                    max: maxVal,
                    step: step,
                    defaultValue: defaultVal
                )
                answer[name] = StateVarValue.number(snapped).jsonValue
            }

            current = ConditionContext(
                remoteConfig: remoteConfig,
                entitlement: entitlements,
                state: state,
                user: user,
                package: packageSnapshot,
                answer: answer
            )
            if state == previousState && answer == previousAnswer {
                break
            }
        }

        return current
    }

    var collectedAnswers: [String: AppActorAttributeValue] {
        let defaults = activeScreen.map(displayedDefaultRouteAnswers(for:)) ?? [:]
        return storedAnswerSnapshot(includesKeys: [], defaults: defaults).compactMapValues { value in
            switch value {
            case .string(let text) where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                return nil
            case .array(let values) where values.isEmpty:
                return nil
            default:
                return value.attributeValue
            }
        }
    }

    private func storedAnswerSnapshot(
        includesKeys: Set<String>,
        defaults: [String: RouteAnswer] = [:]
    ) -> [String: JSONValue] {
        var snapshots = stateStore.answerSnapshots()
        for (name, value) in defaults {
            switch value {
            case .choice(let values): snapshots.choices[name] = values
            case .boolean(let flag): snapshots.switches[name] = flag
            case .number(let number): snapshots.sliders[name] = number
            case .field(let text): snapshots.textFields[name] = text
            }
        }
        var answer: [String: JSONValue] = [:]

        for (name, val) in snapshots.switches {
            answer[name] = .bool(val)
        }
        for (name, val) in snapshots.sliders where val.isFinite {
            answer[name] = StateVarValue.number(val).jsonValue
        }
        for (name, val) in snapshots.textFields {
            answer[name] = .string(val)
        }
        for (name, values) in snapshots.choices {
            let meta = answerCatalog[name]
            if (meta?.kind == .choice && meta?.select == "many") || includesKeys.contains(name) {
                answer[name] = .array(values.map(JSONValue.string))
            } else if meta?.kind == .choice || meta?.kind == .picker {
                if let first = values.first {
                    answer[name] = .string(first)
                } else {
                    answer.removeValue(forKey: name)
                }
            } else if values.count == 1 {
                answer[name] = .string(values[0])
            } else {
                answer[name] = .array(values.map(JSONValue.string))
            }
        }
        for (name, val) in snapshots.pickers {
            answer[name] = .string(val)
        }
        return answer
    }

    /// Resolves a `ScreenPackageSummary` strictly by `offering` (or current offering) and `lookupKey`
    /// when live `AppActorOfferings` are available, falling back to `packageProvider` for previews.
    func resolvePackageSummary(offering: String?, key: String?) -> ScreenPackageSummary? {
        let targetOffering = key == nil ? (offering ?? selectedPackage?.offeringKey) : offering
        let targetKey = (key ?? selectedPackage?.packageKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let targetKey, !targetKey.isEmpty else { return nil }
        if let offerings = offeringsProvider?(),
           let package = ScreenCheckoutClient.lookupPackage(in: offerings, offeringKey: targetOffering, packageKey: targetKey) {
            return ScreenPackageSummary.from(package: package, offeringKey: targetOffering ?? offerings.current?.offeringKey)
        }
        guard let packages = packageProvider?(), !packages.isEmpty else { return nil }
        let trimmedOffering = ScreenPackageScope.normalizedOffering(targetOffering)
        if let trimmedOffering {
            return packages.first { $0.id == targetKey && ($0.offeringKey == nil || $0.offeringKey == trimmedOffering) }
        }
        return packages.first { $0.id == targetKey }
    }

    /// Returns the read-only `ScreenPackageSummary` for `key` (or `selectedPackage` when `key` is `nil`).
    func packageSummary(for key: String?) -> ScreenPackageSummary? {
        resolvePackageSummary(offering: nil, key: key)
    }

    /// Resolves a single store/package template variable using `flow.storeWords` and sibling package pricing.
    func packageVariableValue(
        _ name: String,
        packageKey: String?,
        offeringKey: String? = nil,
        today: DateComponents? = nil
    ) -> String? {
        let effectiveOffering = packageKey == nil ? (offeringKey ?? selectedPackage?.offeringKey) : offeringKey
        let targetKey = (packageKey ?? selectedPackage?.packageKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let targetKey, !targetKey.isEmpty else { return nil }

        let siblings: [ScreenPackageSummary]
        let summary: ScreenPackageSummary?
        let trimmedOffering = ScreenPackageScope.normalizedOffering(effectiveOffering)
        if let offerings = offeringsProvider?() {
            let resolvedOffering = trimmedOffering.flatMap { offerings.offering($0) } ?? offerings.current
            siblings = resolvedOffering?.packages.compactMap {
                ScreenPackageSummary.from(package: $0, offeringKey: resolvedOffering?.offeringKey)
            } ?? []
            summary = siblings.first { $0.id == targetKey }
        } else if let packages = packageProvider?(), !packages.isEmpty {
            siblings = packages
            if let trimmedOffering {
                summary = packages.first { $0.id == targetKey && ($0.offeringKey == nil || $0.offeringKey == trimmedOffering) }
            } else {
                summary = packages.first { $0.id == targetKey }
            }
        } else {
            return nil
        }

        guard let summary else { return nil }
        let dearest = ScreenPackageSummary.dearestPerMonth(in: siblings)[summary.currencyCode]
        let vars = summary.resolvedVariables(
            storeWords: flow.storeWords,
            language: flow.language,
            dearestPerMonth: dearest,
            today: today
        )
        guard let resolved = vars[name] else { return nil }
        if Self.displayedTermsTriggerVariables.contains(name) {
            recordDisplayedPackageTerms(
                offeringKey: effectiveOffering,
                packageKey: targetKey,
                terms: summary.terms
            )
        }
        return resolved
    }

    private static let displayedTermsTriggerVariables: Set<String> = [
        "price",
        "pricePerPeriod",
        "pricePerDay",
        "pricePerWeek",
        "pricePerMonth",
        "pricePerYear",
        "offerPrice",
        "offerPeriod",
        "offerDays",
        "offerEndDate",
        "secondOfferPrice",
        "secondOfferPeriod",
        "comparePrice"
    ]

    func recordLastAction(_ description: String) {
        lastActionDescription = description
    }
}

enum ScreenRemoteConfigConverter {
    static func snapshot(from configs: AppActorRemoteConfigs?) -> [String: JSONValue]? {
        guard let configs else { return nil }
        return Dictionary(
            configs.items.map { ($0.key, jsonValue(from: $0.value)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    static func jsonValue(from value: AppActorConfigValue) -> JSONValue {
        switch value {
        case .bool(let flag): return .bool(flag)
        case .int(let integer): return .int(Int64(integer))
        case .double(let number): return .double(number)
        case .string(let text): return .string(text)
        case .array(let items): return .array(items.map(jsonValue(from:)))
        case .dictionary(let dict): return .object(dict.mapValues(jsonValue(from:)))
        case .null: return .null
        }
    }
}
