import Foundation
@_spi(AppActorScreens) import AppActorScreens

extension ScreenPresentationSession {
    // MARK: - Navigation & Action Dispatch

    /// Routes interactive `bottomSheet` pull-down / backdrop dismissal through `NavigationStateMachine`.
    func handleInteractiveSheetDismiss() async {
        guard !isDismissed, navigationState.sheet != nil else { return }
        _ = await handleNavigationAction(["type": .string("dismissSheet")])
    }

    /// Dispatches an action JSON payload through the active `ScreenActionRouting` seam.
    func dispatchAction(
        _ action: JSONValue,
        sourceNodeId: String? = nil,
        expectedGeneration: UInt64? = nil
    ) async {
        if let expectedGeneration, expectedGeneration != screenGeneration {
            suppressedStaleActionCount += 1
            return
        }
        let actionType = action.objectValue?["type"]?.stringValue
        if actionType == "navigate" {
            guard !isDismissed else { return }
            let validation = validateCurrentScreenGates(publishErrors: true, announceFailure: true)
            if !validation.isValid {
                return
            }
        }
        if let actionRouter {
            await actionRouter.dispatch(action, sourceNodeId: sourceNodeId)
        } else {
            await defaultRouter?.dispatch(
                action,
                sourceNodeId: sourceNodeId,
                gatesAlreadyValidated: actionType == "navigate"
            )
        }
    }

    /// Evaluates optional `<Route>` branches and applies a navigation step via `NavigationStateMachine`.
    @discardableResult
    func handleNavigationAction(_ actionDict: [String: JSONValue]) async -> NavigationStepResult {
        await performNavigationAction(actionDict, gatesAlreadyValidated: false)
    }

    @discardableResult
    func performNavigationAction(
        _ actionDict: [String: JSONValue],
        gatesAlreadyValidated: Bool
    ) async -> NavigationStepResult {
        guard !isDismissed else {
            return NavigationStepResult(ok: false, state: navigationState, reason: .unsupportedAction)
        }

        let actionType = actionDict["type"]?.stringValue
        var targetScreen = actionDict["screen"]?.stringValue
        var targetFlow = actionDict["flow"]?.stringValue
        let stackMode = actionDict["stack"]?.stringValue
        let previousScreen = activeScreen

        // Enforce active screen validation gates strictly before forward navigation.
        // `close`, `back`, `dismissSheet`, and `openSheet` are never blocked so users can always leave or view info sheets.
        if actionType == "navigate", !gatesAlreadyValidated {
            let validation = validateCurrentScreenGates(publishErrors: true, announceFailure: true)
            if !validation.isValid {
                return NavigationStepResult(ok: false, state: navigationState, reason: .invalidAction)
            }
        }

        if actionType == "navigate", let routesValue = actionDict["routes"]?.arrayValue, !routesValue.isEmpty {
            let resolved = resolveRouteTarget(
                routesJSON: routesValue,
                fallbackScreen: targetScreen,
                fallbackFlow: targetFlow
            )
            switch resolved {
            case .screen(let screenId):
                targetScreen = screenId
                targetFlow = nil
            case .flow(let flowId):
                targetScreen = nil
                targetFlow = flowId
            case nil:
                break
            }
        }

        // Map unknown screen push attempting to target a bottomSheet cleanly via NavigationStateMachine.
        if actionType == "openSheet", navigationState.sheet != nil {
            return NavigationStepResult(ok: false, state: navigationState, reason: .sheetAlreadyOpen)
        }

        let navAction = NavigationAction(
            type: actionType,
            screen: targetScreen,
            flow: targetFlow,
            stack: stackMode
        )
        let previousScreenId = NavigationStateMachine.activeScreenOf(navigationState)
        let result = NavigationStateMachine.stepNavigation(navigationState, action: navAction, flow: flow)
        guard result.ok else {
            if result.reason == .externalFlow, let targetFlow, !targetFlow.isEmpty {
                emitEvent(.flowRequested(flowId: targetFlow))
            }
            return result
        }

        let nextScreenId = NavigationStateMachine.activeScreenOf(result.state)
        if (actionType == "navigate" || actionType == "openSheet"),
           let previousScreen,
           previousScreenId != nextScreenId || result.dismissedFlow {
            persistActiveScreenDefaults(for: previousScreen)
        }

        let isOpeningSheet = (navigationState.sheet == nil && result.state.sheet != nil)
        let isDismissingSheet = (navigationState.sheet != nil && result.state.sheet == nil && !result.dismissedFlow)
        let restoredSheetSnapshot: UnderlyingScreenPackageSnapshot?
        if isOpeningSheet, let rootScreenId = previousScreenId ?? navigationState.stack.last {
            underlyingSheetPackageSnapshot = UnderlyingScreenPackageSnapshot(
                screenId: rootScreenId,
                selectedPackage: selectedPackage,
                displayedPackageTerms: displayedPackageTerms
            )
            restoredSheetSnapshot = nil
        } else if isDismissingSheet {
            restoredSheetSnapshot = underlyingSheetPackageSnapshot
            underlyingSheetPackageSnapshot = nil
        } else {
            if result.dismissedFlow || previousScreenId != nextScreenId {
                underlyingSheetPackageSnapshot = nil
            }
            restoredSheetSnapshot = nil
        }

        if previousScreenId != nextScreenId || result.dismissedFlow {
            advanceScreenGeneration()
            autoNavigateController.cancel()
            cancelOnAppearTask()
            cancelPendingCustomActions()
        }

        if result.dismissedFlow {
            validationErrors = [:]
            focusedFieldRequest = nil
            activeKeyboardDoneFieldId = nil
            navigationState = result.state
            await dismiss()
            return result
        }

        navigationState = result.state
        if let nextScreen = activeScreen {
            if previousScreenId != nextScreen.id {
                validationErrors = [:]
                focusedFieldRequest = nil
                activeKeyboardDoneFieldId = nil
                if let restoredSheetSnapshot, restoredSheetSnapshot.screenId == nextScreen.id {
                    selectedPackage = restoredSheetSnapshot.selectedPackage
                    displayedPackageTerms = restoredSheetSnapshot.displayedPackageTerms
                } else {
                    selectedPackage = ScreenPackageScope.normalized(offeringKey: nil, packageKey: nextScreen.defaultPackage)
                }
                syncActiveChoiceGroupStateVars(for: nextScreen)
                _ = reconcileSelectedPackage(for: nextScreen)
                syncActiveChoiceGroupStateVars(for: nextScreen)
                startAutoNavigateIfNeeded(for: nextScreen)
                startOnAppearIfNeeded(for: nextScreen)
            }
        }
        return result
    }

    // MARK: - AutoNavigate & Routing Helpers

    func startAutoNavigateIfNeeded(for screen: ResolvedScreen?) {
        guard let screen, screen.autoNavigate != nil, !isDismissed else { return }
        if autoNavigateController.screenId == screen.id && (autoNavigateController.isActive || autoNavigateController.hasFired) {
            syncAutoNavigateLifecycle()
            return
        }
        autoNavigateController.start(
            for: screen,
            pausedInitially: shouldPauseAutoNavigate,
            shouldDeferFire: { [weak self] in
                self?.isStoreActionInFlight ?? false
            }
        ) { [weak self] actionDict in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.dispatchAction(.object(actionDict), sourceNodeId: "autoNavigate:\(screen.id)")
            }
        }
    }

    func syncAutoNavigateLifecycle() {
        if isDismissed {
            autoNavigateController.cancel()
            cancelOnAppearTask()
        } else if shouldPauseAutoNavigate {
            autoNavigateController.pause()
            cancelOnAppearTask()
        } else if autoNavigateController.isActive && !isStoreActionInFlight {
            autoNavigateController.resume()
        }
    }

    func startOnAppearIfNeeded(for screen: ResolvedScreen?) {
        guard let screen,
              let onAppear = screen.onAppear,
              canCommitVisibleImpression,
              !firedOnAppearScreenIds.contains(screen.id) else {
            return
        }
        if onAppearTaskScreenId == screen.id && onAppearTask != nil {
            return
        }
        cancelOnAppearTask()
        let originatingGeneration = screenGeneration
        let screenId = screen.id
        let delayMs = onAppear.delayMs
        let action = onAppear.action
        let sleepFn = onAppearSleepMs
        onAppearTaskScreenId = screenId
        onAppearTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                let roundedMs = UInt64(min(delayMs.rounded(.up), Double(UInt64.max / 1_000_000)))
                do {
                    try await sleepFn(roundedMs)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  let self,
                  !self.isDismissed,
                  self.canCommitVisibleImpression,
                  self.screenGeneration == originatingGeneration,
                  self.activeScreen?.id == screenId,
                  !self.firedOnAppearScreenIds.contains(screenId) else {
                return
            }
            self.onAppearTask = nil
            self.onAppearTaskScreenId = nil
            self.markOnAppearFired(for: screenId)
            await self.dispatchAction(.object(action), sourceNodeId: "onAppear:\(screenId)")
        }
    }

    func cancelOnAppearTask() {
        onAppearTask?.cancel()
        onAppearTask = nil
        onAppearTaskScreenId = nil
    }

    private func resolveRouteTarget(
        routesJSON: [JSONValue],
        fallbackScreen: String?,
        fallbackFlow: String?
    ) -> RouteTarget? {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var resolvedRoutes: [ResolvedRoute] = []
        resolvedRoutes.reserveCapacity(routesJSON.count)

        for item in routesJSON {
            guard let obj = item.objectValue else { continue }
            var conditions: [RouteCondition] = []
            if let whenItems = obj["when"]?.arrayValue {
                for rawCondition in whenItems {
                    guard let cObj = rawCondition.objectValue else { continue }
                    if let exprVal = cObj["expr"], exprVal != .null,
                       let data = try? encoder.encode(exprVal),
                       let ast = try? decoder.decode(ConditionAST.self, from: data) {
                        let whenText = cObj["when"]?.stringValue ?? ""
                        conditions.append(.expr(when: whenText, ast: ast))
                    } else if let data = try? encoder.encode(rawCondition),
                              let q = try? decoder.decode(RouteQuestionCondition.self, from: data) {
                        conditions.append(.question(q))
                    }
                }
            }
            resolvedRoutes.append(
                ResolvedRoute(
                    when: conditions,
                    screen: obj["screen"]?.stringValue,
                    flow: obj["flow"]?.stringValue
                )
            )
        }

        let displayedDefaults = activeScreen.map(displayedDefaultRouteAnswers(for:)) ?? [:]
        return RouteEvaluator.routeTarget(
            routes: resolvedRoutes,
            fallbackScreen: fallbackScreen,
            fallbackFlow: fallbackFlow,
            answerOf: { [stateStore] q in
                if let displayed = displayedDefaults[q.question] {
                    return displayed
                }
                return stateStore.routeAnswer(for: q)
            },
            context: conditionContext()
        )
    }
}
