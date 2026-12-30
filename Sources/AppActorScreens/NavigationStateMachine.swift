import Foundation

/// Immutable navigation state for a Flow presentation (`stack` + optional active `bottomSheet`).
public struct NavigationState: Codable, Sendable, Equatable {
    public let stack: [String]
    public let sheet: String?

    public init(stack: [String], sheet: String? = nil) {
        self.stack = stack
        self.sheet = sheet
    }
}

/// Action descriptor fed into `NavigationStateMachine.stepNavigation`.
public struct NavigationAction: Codable, Sendable, Equatable {
    public let type: String?
    public let screen: String?
    public let flow: String?
    public let stack: String?

    public init(
        type: String?,
        screen: String? = nil,
        flow: String? = nil,
        stack: String? = nil
    ) {
        self.type = type
        self.screen = screen
        self.flow = flow
        self.stack = stack
    }
}

/// Rejection reasons returned by `NavigationStateMachine`.
public enum NavigationErrorReason: String, Codable, Sendable, Equatable, CaseIterable {
    case invalidAction = "invalid_action"
    case missingTarget = "missing_target"
    case externalFlow = "external_flow"
    case invalidStack = "invalid_stack"
    case sheetAlreadyOpen = "sheet_already_open"
    case noOpenSheet = "no_open_sheet"
    case notBottomSheet = "not_bottom_sheet"
    case targetIsSheet = "target_is_sheet"
    case unknownScreen = "unknown_screen"
    case unsupportedAction = "unsupported_action"
}

public enum NavigationStateError: Error, Sendable, Equatable {
    case invalidEntryScreenId
}

/// Result returned by a single `NavigationStateMachine` transition.
public struct NavigationStepResult: Sendable, Equatable {
    public let ok: Bool
    public let state: NavigationState
    public let dismissedFlow: Bool
    public let reason: NavigationErrorReason?

    public init(
        ok: Bool,
        state: NavigationState,
        dismissedFlow: Bool = false,
        reason: NavigationErrorReason? = nil
    ) {
        self.ok = ok
        self.state = state
        self.dismissedFlow = dismissedFlow
        self.reason = reason
    }
}

/// Pure navigation state machine for flow screens and sheets.
public enum NavigationStateMachine {
    /// Create the initial navigation state for a Flow presentation.
    public static func createNavigationState(
        _ entryScreenId: String,
        presentation: String? = nil,
        underlyingScreenId: String? = nil
    ) throws -> NavigationState {
        guard !entryScreenId.isEmpty else {
            throw NavigationStateError.invalidEntryScreenId
        }
        if presentation == "bottomSheet" {
            let under: [String]
            if let underlyingScreenId, !underlyingScreenId.isEmpty, underlyingScreenId != entryScreenId {
                under = [underlyingScreenId]
            } else {
                under = []
            }
            return NavigationState(stack: under, sheet: entryScreenId)
        }
        return NavigationState(stack: [entryScreenId], sheet: nil)
    }

    /// Screen id currently visible on top: the active `bottomSheet` if open, otherwise the top of `stack`.
    public static func activeScreenOf(_ state: NavigationState) -> String? {
        state.sheet ?? state.stack.last
    }

    /// Apply one navigation/sheet action using optional screen-presentation metadata map.
    public static func stepNavigation(
        _ state: NavigationState,
        action: NavigationAction?,
        screens: [String: String]? = nil
    ) -> NavigationStepResult {
        guard let action, let actionType = action.type else {
            return NavigationStepResult(ok: false, state: state, reason: .invalidAction)
        }

        switch actionType {
        case "navigate":
            if action.screen == nil, action.flow != nil {
                return NavigationStepResult(ok: false, state: state, reason: .externalFlow)
            }
            guard let targetScreen = action.screen, !targetScreen.isEmpty else {
                return NavigationStepResult(ok: false, state: state, reason: .missingTarget)
            }
            if let screens {
                guard let presentation = screens[targetScreen] else {
                    return NavigationStepResult(ok: false, state: state, reason: .unknownScreen)
                }
                if presentation == "bottomSheet" {
                    return NavigationStepResult(ok: false, state: state, reason: .targetIsSheet)
                }
            }

            let mode = action.stack ?? "push"
            switch mode {
            case "push":
                if state.sheet != nil {
                    return NavigationStepResult(ok: false, state: state, reason: .sheetAlreadyOpen)
                }
                return NavigationStepResult(
                    ok: true,
                    state: NavigationState(stack: state.stack + [targetScreen], sheet: nil)
                )
            case "replace":
                let base = state.stack.isEmpty ? [] : Array(state.stack.dropLast())
                return NavigationStepResult(
                    ok: true,
                    state: NavigationState(stack: base + [targetScreen], sheet: nil)
                )
            case "reset":
                return NavigationStepResult(
                    ok: true,
                    state: NavigationState(stack: [targetScreen], sheet: nil)
                )
            default:
                return NavigationStepResult(ok: false, state: state, reason: .invalidStack)
            }

        case "openSheet":
            if state.sheet != nil {
                return NavigationStepResult(ok: false, state: state, reason: .sheetAlreadyOpen)
            }
            guard let targetScreen = action.screen, !targetScreen.isEmpty else {
                return NavigationStepResult(ok: false, state: state, reason: .missingTarget)
            }
            if let screens {
                guard let presentation = screens[targetScreen] else {
                    return NavigationStepResult(ok: false, state: state, reason: .unknownScreen)
                }
                if presentation != "bottomSheet" {
                    return NavigationStepResult(ok: false, state: state, reason: .notBottomSheet)
                }
            }
            return NavigationStepResult(
                ok: true,
                state: NavigationState(stack: state.stack, sheet: targetScreen)
            )

        case "dismissSheet":
            if state.sheet == nil {
                return NavigationStepResult(ok: false, state: state, reason: .noOpenSheet)
            }
            return NavigationStepResult(
                ok: true,
                state: NavigationState(stack: state.stack, sheet: nil),
                dismissedFlow: state.stack.isEmpty
            )

        case "back":
            if state.sheet != nil {
                return NavigationStepResult(
                    ok: true,
                    state: NavigationState(stack: state.stack, sheet: nil),
                    dismissedFlow: state.stack.isEmpty
                )
            }
            if state.stack.count > 1 {
                return NavigationStepResult(
                    ok: true,
                    state: NavigationState(stack: Array(state.stack.dropLast()), sheet: nil)
                )
            }
            return NavigationStepResult(ok: true, state: state, dismissedFlow: true)

        case "close":
            return NavigationStepResult(
                ok: true,
                state: NavigationState(stack: state.stack, sheet: nil),
                dismissedFlow: true
            )

        default:
            return NavigationStepResult(ok: false, state: state, reason: .unsupportedAction)
        }
    }

    /// Convenience overload deriving screen presentation metadata from a `ResolvedFlow`.
    public static func stepNavigation(
        _ state: NavigationState,
        action: NavigationAction?,
        flow: ResolvedFlow
    ) -> NavigationStepResult {
        var map: [String: String] = [:]
        map.reserveCapacity(flow.screens.count)
        for screen in flow.screens {
            map[screen.id] = screen.presentation?.rawValue ?? "fullscreen"
        }
        return stepNavigation(state, action: action, screens: map)
    }
}
