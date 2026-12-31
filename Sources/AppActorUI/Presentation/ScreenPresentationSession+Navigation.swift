import Foundation
@_spi(AppActorScreens) import AppActorScreens

extension ScreenPresentationSession {
    // MARK: - Navigation & Action Dispatch

    /// Routes interactive `bottomSheet` pull-down / backdrop dismissal through `NavigationStateMachine`.
    func handleInteractiveSheetDismiss() async {
        guard !isDismissed, !isStoreActionInFlight, navigationState.sheet != nil else { return }
        _ = await handleNavigationAction(["type": .string("dismissSheet")])
    }

    /// Dispatches an action JSON payload through the active `ScreenActionRouting` seam.
    func dispatchAction(
        _ action: JSONValue,
        sourceNodeId: String? = nil,
        expectedGeneration: UInt64? = nil,
        waits: Bool = true
    ) async {
        if let expectedGeneration, expectedGeneration != screenGeneration {
            suppressedStaleActionCount += 1
            return
        }
        let requiresGates = ScreenActionEvent.requiresGateValidation(action.objectValue, waits: waits)
        if requiresGates {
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
                gatesAlreadyValidated: requiresGates || !waits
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
        // AutoNavigate can fire while the first frame is still committing.
        if let impressionCommitTask {
            _ = await impressionCommitTask.value
        }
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
        if let previousScreen, previousScreenId != nextScreenId {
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
            cancelPendingCustomActions()
        }

        if result.dismissedFlow {
            validationErrors = [:]
            focusedFieldRequest = nil
            activeKeyboardDoneFieldId = nil
            navigationState = result.state
            await dismiss(reason: .userDismissed)
            return result
        }

        if actionType == "navigate", stackMode == "replace" || stackMode == "reset",
           navigationState.stack != result.state.stack {
            stackReplacementRevision &+= 1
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
                if let preparedPresentation {
                    let kind: ScreenStepTransition
                    switch actionType {
                    case "openSheet": kind = .openSheet
                    case "dismissSheet": kind = .dismissSheet
                    case "back": kind = isDismissingSheet ? .dismissSheet : .back
                    default: kind = .forward
                    }
                    await preparedPresentation.recordStepTransition(to: nextScreen.id, kind: kind)
                }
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
        } else if shouldPauseAutoNavigate {
            autoNavigateController.pause()
        } else if autoNavigateController.isActive && !isStoreActionInFlight {
            autoNavigateController.resume()
        }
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
