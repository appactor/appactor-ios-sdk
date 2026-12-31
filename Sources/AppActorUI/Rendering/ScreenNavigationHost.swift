#if os(iOS)
import AppActorScreens
import SwiftUI
import UIKit

/// Mirrors the session's stack inside the SDK view. The enclosing app's window and
/// navigation controller never participate in a flow transition.
struct ScreenNavigationHost: UIViewControllerRepresentable {
    @ObservedObject var session: ScreenPresentationSession
    @Environment(\.screenReduceMotionOverride) private var motionOverride
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    func makeUIViewController(context: Context) -> UINavigationController {
        let navigation = UINavigationController()
        navigation.setNavigationBarHidden(true, animated: false)
        navigation.loadViewIfNeeded()
        // Back actions must go through the session for validation, analytics and cleanup.
        navigation.interactivePopGestureRecognizer?.isEnabled = false
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            navigation.interactiveContentPopGestureRecognizer?.isEnabled = false
        }
        #endif
        return navigation
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIViewController(_ navigation: UINavigationController, context: Context) {
        context.coordinator.updateMotionOverride(motionOverride, in: navigation)
        context.coordinator.render(session, in: navigation, reduceMotion: motionOverride ?? systemReduceMotion)
    }

    @MainActor
    final class Coordinator {
        private var stack: [String] = []
        private var replacementRevision: UInt64 = 0
        private var motionOverride: Bool?
        private var animating = false
        private var pendingUpdate: (() -> Void)?

        // Custom SwiftUI environment keys don't cross the UIHostingController boundary.
        func updateMotionOverride(_ value: Bool?, in navigation: UINavigationController) {
            guard motionOverride != value else { return }
            motionOverride = value
            for case let host as UIHostingController<ScreenStackPage> in navigation.viewControllers {
                host.rootView.motionOverride = value
            }
        }

        func render(_ session: ScreenPresentationSession, in navigation: UINavigationController, reduceMotion: Bool) {
            // A short AutoNavigate can fire during a native push. Only apply the latest state.
            if animating {
                pendingUpdate = { [weak self, weak navigation, weak session] in
                    guard let navigation, let session, !session.isDismissed else { return }
                    self?.render(session, in: navigation, reduceMotion: reduceMotion)
                }
                return
            }
            let state = session.navigationState
            // A flow whose entry is a standalone sheet has no underlying stack.
            let target = state.stack.isEmpty ? [state.sheet].compactMap { $0 } : state.stack
            guard !target.isEmpty else { return }
            let replaced = replacementRevision != session.stackReplacementRevision
            replacementRevision = session.stackReplacementRevision
            guard target != stack else { return }

            let previous = stack
            let common = zip(previous, target).prefix { $0 == $1 }.count
            let added = target.dropFirst(common).compactMap { session.flow.screen(withId: $0) }
            guard common + added.count == target.count else { return }
            var controllers = Array(navigation.viewControllers.prefix(common))
            for screen in added {
                let page = ScreenStackPage(screen: screen, depth: controllers.count, session: session, motionOverride: motionOverride)
                let host = UIHostingController(rootView: page)
                host.view.backgroundColor = .clear
                controllers.append(host)
            }
            stack = target
            let rtl = session.layoutDirection == .rightToLeft
            navigation.view.semanticContentAttribute = rtl ? .forceRightToLeft : .forceLeftToRight
            guard !previous.isEmpty, navigation.view.window != nil, !reduceMotion else {
                navigation.setViewControllers(controllers, animated: false)
                return
            }

            animating = true
            if !replaced, common == previous.count, target.count == previous.count + 1,
               let next = controllers.last {
                navigation.pushViewController(next, animated: true)
            } else if !replaced, common == target.count, target.count == previous.count - 1 {
                navigation.popViewController(animated: true)
            } else {
                UIView.transition(with: navigation.view, duration: 0.5, options: .transitionCrossDissolve) {
                    UIView.performWithoutAnimation {
                        navigation.setViewControllers(controllers, animated: false)
                        navigation.view.layoutIfNeeded()
                    }
                } completion: { [weak self] _ in self?.finishTransition() }
                return
            }
            if navigation.transitionCoordinator?.animate(alongsideTransition: nil, completion: { [weak self] _ in
                self?.finishTransition()
            }) != true {
                finishTransition()
            }
        }

        private func finishTransition() {
            animating = false
            let update = pendingUpdate
            pendingUpdate = nil
            update?()
        }
    }
}

private struct ScreenStackPage: View {
    let screen: ResolvedScreen
    let depth: Int
    @ObservedObject var session: ScreenPresentationSession
    var motionOverride: Bool?

    var body: some View {
        let active = session.activeScreen?.id == screen.id && depth == max(0, session.navigationState.stack.count - 1)
        ScreenSectionScaffoldView(screen: screen, session: session)
            .environment(\.layoutDirection, session.layoutDirection)
            .environment(\.screenReduceMotionOverride, motionOverride)
            .environment(\.isContentActive, active)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
    }
}
#endif
