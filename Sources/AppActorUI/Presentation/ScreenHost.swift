import Combine
import os
import SwiftUI
import AppActor
import AppActorScreens
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

private struct ScreenUIKitHostedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var screenIsUIKitHosted: Bool {
        get { self[ScreenUIKitHostedKey.self] }
        set { self[ScreenUIKitHostedKey.self] = newValue }
    }
}

/// SwiftUI view that automatically loads and renders an AppActor placement.
/// Visibility and placement exposure are committed only after the view appears in an active window.
public struct AppActorScreenView: View {
    private enum Mode {
        case prepared(ScreenPresentationSession)
        case placement(PlacementRequest)
    }

    private struct PlacementRequest {
        let placementKey: String
        let attributes: [String: AppActorAttributeValue]
        let deadline: TimeInterval?
        let dismissOnPurchase: Bool
        let onEvent: (@MainActor (ScreenEvent) -> Void)?
        let onError: (@MainActor (ScreenError) -> Void)?
    }

    private let mode: Mode

    /// Creates a screen view that prepares and displays the given placement automatically.
    /// Shows a centered `ProgressView` while loading and calls `onError` on failure.
    public init(
        placementKey: String,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil,
        onError: (@MainActor (ScreenError) -> Void)? = nil
    ) {
        self.mode = .placement(
            PlacementRequest(
                placementKey: placementKey,
                attributes: attributes,
                deadline: deadline,
                dismissOnPurchase: dismissOnPurchase,
                onEvent: onEvent,
                onError: onError
            )
        )
    }

    internal init(internalSession: ScreenPresentationSession) {
        self.mode = .prepared(internalSession)
    }

    /// The view hierarchy for the active screen flow.
    public var body: some View {
        switch mode {
        case .prepared(let session):
            ScreenSessionView(session: session)
        case .placement(let request):
            ScreenPlacementLoaderView(
                placementKey: request.placementKey,
                attributes: request.attributes,
                deadline: request.deadline,
                dismissOnPurchase: request.dismissOnPurchase,
                onEvent: request.onEvent,
                onError: request.onError
            )
        }
    }
}

private struct ScreenSessionView: View {
    @ObservedObject var session: ScreenPresentationSession
    var onStatusBarStyleChange: (@MainActor (String?) -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.screenIsUIKitHosted) private var isUIKitHosted

    @ViewBuilder
    private var flow: some View {
        let content = ScreenFlowView(session: session)
        if isUIKitHosted {
            // Even interactiveDismissDisabled(false) can override the controller's isModalInPresentation.
            content
        } else {
            content.interactiveDismissDisabled(session.isStoreActionInFlight)
        }
    }

    var body: some View {
        // Keep lifecycle observation outside the replaceable root screen's .id.
        ZStack { flow }
            .environment(\.layoutDirection, session.layoutDirection)
            .modifier(ScreenPriceChangeAlertModifier(session: session, isActive: !session.hasNestedSheet))
            #if os(iOS) && canImport(UIKit)
            .background {
                if !isUIKitHosted {
                    ScreenPresentationVisibilityObserver(
                        session: session,
                        scenePhase: scenePhase
                    )
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            #endif
            .onAppear {
                onStatusBarStyleChange?(session.activeScreen?.statusBarStyle)
                session.setBackgrounded(scenePhase != .active)
                #if !(os(iOS) && canImport(UIKit))
                if !isUIKitHosted && session.activeScreen != nil {
                    session.markContentVisiblyPresented(
                        isInWindow: true,
                        isBackgrounded: scenePhase != .active
                    )
                }
                #endif
            }
            .onDisappear {
                session.setVisible(false)
            }
            .onChange(of: session.activeScreen?.statusBarStyle) { newStyle in
                onStatusBarStyleChange?(newStyle)
            }
            .onChange(of: scenePhase) { newPhase in
                session.setBackgrounded(newPhase != .active)
            }
    }
}

struct ScreenPlacementLoaderView: View {
    let placementKey: String
    let attributes: [String: AppActorAttributeValue]
    let deadline: TimeInterval?
    let dismissOnPurchase: Bool
    let onEvent: (@MainActor (ScreenEvent) -> Void)?
    let onError: (@MainActor (ScreenError) -> Void)?
    var onStatusBarStyleChange: (@MainActor (String?) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var session: ScreenPresentationSession?
    @State private var loadedPlacementKey: String?
    @State private var didFail = false
    @State private var didDismiss = false
    @State private var loadGeneration: UInt64 = 0

    var body: some View {
        Group {
            if let session {
                ScreenSessionView(
                    session: session,
                    onStatusBarStyleChange: onStatusBarStyleChange
                )
            } else if didFail || didDismiss {
                EmptyView()
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .modifier(ScreenDismissObserverModifier(active: session) { active in
            handleSessionDismissed(active)
        })
        .task(id: placementKey) {
            guard Self.shouldReloadPlacement(
                loadedPlacementKey: loadedPlacementKey,
                requestedPlacementKey: placementKey,
                session: session
            ) else {
                return
            }
            loadGeneration &+= 1
            let generation = loadGeneration
            if let previous = session {
                session = nil
                loadedPlacementKey = nil
                await previous.cancelIfUnexposed()
            }
            guard !Task.isCancelled, loadGeneration == generation else { return }
            didFail = false
            didDismiss = false
            let result = await AppActorUI.shared.preparePlacementSession(
                placementKey,
                attributes: attributes.jsonDictionary,
                deadline: deadline,
                dismissOnPurchase: dismissOnPurchase,
                onEvent: onEvent
            )
            guard !Task.isCancelled, loadGeneration == generation else {
                if case .success(let stale) = result {
                    await stale.cancelIfUnexposed()
                }
                return
            }
            switch result {
            case .success(let prepared):
                loadedPlacementKey = placementKey
                session = prepared
            case .failure(let error):
                loadedPlacementKey = nil
                didFail = true
                onError?(error.uiError)
            }
        }
        .onDisappear {
            loadGeneration &+= 1
            guard let active = session else { return }
            Self.cleanupOnDisappear(active: active) {
                session = nil
                loadedPlacementKey = nil
            }
        }
    }

    @MainActor
    private func handleSessionDismissed(_ active: ScreenPresentationSession) {
        guard session?.id == active.id else { return }
        session = nil
        didDismiss = true
        dismiss()
    }

    @MainActor
    static func shouldReloadPlacement(
        loadedPlacementKey: String?,
        requestedPlacementKey: String,
        session: ScreenPresentationSession?
    ) -> Bool {
        if loadedPlacementKey == requestedPlacementKey, let existing = session, !existing.isDismissed {
            return false
        }
        return true
    }

    @MainActor
    static func cleanupOnDisappear(
        active: ScreenPresentationSession,
        clearState: () -> Void
    ) {
        #if os(iOS) && canImport(UIKit)
        guard !active.hasCommittedImpression else { return }
        #endif
        clearState()
        Task { @MainActor in
            await performDisappearCleanup(for: active)
        }
    }

    @MainActor
    static func performDisappearCleanup(for session: ScreenPresentationSession) async {
        #if os(iOS) && canImport(UIKit)
        guard !session.hasCommittedImpression else { return }
        await session.cancelIfUnexposed()
        #else
        await session.dismiss(reason: .userDismissed)
        #endif
    }
}

#if os(iOS) && canImport(UIKit)
/// Defers SwiftUI visibility commit (`.appActorScreen`, `.sheet`, sheet-only entry) until UIKit confirms
/// `viewDidAppear` in a window after any presentation transition completes.
private struct ScreenPresentationVisibilityObserver: UIViewControllerRepresentable {
    let session: ScreenPresentationSession
    let scenePhase: ScenePhase

    func makeUIViewController(context: Context) -> ObserverViewController {
        ObserverViewController(session: session, scenePhase: scenePhase)
    }

    func updateUIViewController(_ uiViewController: ObserverViewController, context: Context) {
        if uiViewController.session !== session {
            uiViewController.session = session
            uiViewController.claimVisibility()
        }
        uiViewController.scenePhase = scenePhase
        if uiViewController.needsVerifiedCommitAfterTransition && uiViewController.didAppearInWindow {
            uiViewController.scheduleVisibilityCheck()
        }
    }

    final class ObserverViewController: UIViewController {
        var session: ScreenPresentationSession
        var scenePhase: ScenePhase
        private let observerID = UUID()

        func claimVisibility() {
            session.visibilityObserverID = observerID
        }

        func scheduleVisibilityCheck() {
            Task { @MainActor [weak self] in
                guard let self, self.didAppearInWindow, self.needsVerifiedCommitAfterTransition,
                      self.session.visibilityObserverID == self.observerID, !self.session.isDismissed else { return }
                self.verifyAndMarkVisibleIfEligible()
            }
        }

        var didAppearInWindow = false
        var needsVerifiedCommitAfterTransition = false

        init(session: ScreenPresentationSession, scenePhase: ScenePhase) {
            self.session = session
            self.scenePhase = scenePhase
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            claimVisibility()
            didAppearInWindow = true
            needsVerifiedCommitAfterTransition = true
            if let coordinator = transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { [weak self] context in
                    guard !context.isCancelled else { return }
                    self?.scheduleVisibilityCheck()
                }
            } else {
                scheduleVisibilityCheck()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            didAppearInWindow = false
            needsVerifiedCommitAfterTransition = false
            if !isBeingDismissed && !isMovingFromParent && !session.hasNestedSheet {
                // UIKit can call this from inside SwiftUI's update transaction.
                Task { @MainActor [weak self, session, observerID] in
                    guard let self, !self.didAppearInWindow, session.visibilityObserverID == observerID,
                          !session.isDismissed, !session.hasNestedSheet else { return }
                    session.setCovered(true)
                }
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            didAppearInWindow = false
            needsVerifiedCommitAfterTransition = false
            if isBeingDismissed || isMovingFromParent {
                let shouldDismiss = presentedViewController == nil
                Task { @MainActor [weak self, session, observerID] in
                    guard session.visibilityObserverID == observerID, self?.didAppearInWindow != true,
                          !session.isDismissed else { return }
                    session.visibilityObserverID = nil
                    session.setVisible(false)
                    if shouldDismiss { await session.dismiss(reason: .userDismissed) }
                }
            }
        }

        func verifyAndMarkVisibleIfEligible() {
            guard viewIfLoaded?.window != nil,
                  transitionCoordinator == nil,
                  !isBeingDismissed,
                  !isMovingFromParent,
                  !(presentedViewController != nil && !session.hasNestedSheet),
                  session.activeScreen != nil else {
                return
            }
            needsVerifiedCommitAfterTransition = false
            let isBackgrounded: Bool
            if let activationState = viewIfLoaded?.window?.windowScene?.activationState {
                isBackgrounded = activationState != .foregroundActive
            } else {
                isBackgrounded = scenePhase != .active
            }
            session.markContentVisiblyPresented(
                isInWindow: true,
                isTransitioning: false,
                isBeingDismissed: false,
                hasPresentedModal: false,
                isBackgrounded: isBackgrounded
            )
        }
    }
}
#endif

internal extension View {
    /// Presents a prepared `ScreenPresentationSession` using SwiftUI while matching the screen's entry presentation style.
    /// Clears `session` and calls `onDismiss` after dismissal completes.
    func appActorScreen(
        session: Binding<ScreenPresentationSession?>,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        modifier(AppActorScreenPresenterModifier(session: session, onDismiss: onDismiss))
    }
}

private struct AppActorScreenPresenterModifier: ViewModifier {
    @Binding var session: ScreenPresentationSession?
    let onDismiss: (() -> Void)?
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride

    func body(content: Content) -> some View {
        let style = session?.entryPresentationStyle ?? .fullscreen
        content
            .modifier(ScreenDismissObserverModifier(active: session) { active in
                clearSessionIfMatching(active)
            })
            #if os(iOS)
            .fullScreenCover(
                isPresented: Binding(
                    get: { session.map { !$0.isDismissed && style == .fullscreen } ?? false },
                    set: { if !$0 { handleDismiss() } }
                ),
                onDismiss: { onDismiss?() }
            ) {
                if let active = session {
                    AppActorScreenView(internalSession: active)
                        .environment(\.screenReduceMotionOverride, reduceMotionOverride)
                        .onDisappear { cleanup(active) }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { session.map { !$0.isDismissed && style != .fullscreen } ?? false },
                    set: { if !$0 { handleDismiss() } }
                ),
                onDismiss: { onDismiss?() }
            ) {
                if let active = session {
                    sheetContent(for: active, style: style)
                        .environment(\.screenReduceMotionOverride, reduceMotionOverride)
                        .onDisappear { cleanup(active) }
                }
            }
            #else
            .sheet(
                isPresented: Binding(
                    get: { session.map { !$0.isDismissed } ?? false },
                    set: { if !$0 { handleDismiss() } }
                ),
                onDismiss: { onDismiss?() }
            ) {
                if let active = session {
                    AppActorScreenView(internalSession: active)
                        .environment(\.screenReduceMotionOverride, reduceMotionOverride)
                        .onDisappear { cleanup(active) }
                }
            }
            #endif
    }

    @ViewBuilder
    private func sheetContent(for active: ScreenPresentationSession, style: ScreenPresentation) -> some View {
        if style == .bottomSheet {
            AppActorScreenView(internalSession: active)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            AppActorScreenView(internalSession: active)
        }
    }

    private func clearSessionIfMatching(_ active: ScreenPresentationSession) {
        if session?.id == active.id {
            session = nil
        }
    }

    private func handleDismiss() {
        guard let active = session else { return }
        session = nil
        guard !active.isDismissed else { return }
        Task { @MainActor in
            await active.dismiss(reason: .userDismissed)
        }
    }

    private func cleanup(_ active: ScreenPresentationSession) {
        clearSessionIfMatching(active)
        guard !active.isDismissed else { return }
        Task { @MainActor in
            await active.dismiss(reason: .userDismissed)
        }
    }
}

private struct ScreenDismissObserverModifier: ViewModifier {
    let active: ScreenPresentationSession?
    let onDismissed: (ScreenPresentationSession) -> Void

    func body(content: Content) -> some View {
        content.background {
            if let active {
                Color.clear
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .id(active.id)
                    .onReceive(active.$isDismissed) { isDismissed in
                        if isDismissed {
                            onDismissed(active)
                        }
                    }
            }
        }
    }
}

#if os(iOS) && canImport(UIKit)

/// UIKit view controller that loads and embeds an AppActor placement screen.
/// Preserves caller-configured `view.backgroundColor` and updates `preferredStatusBarStyle` from the active screen.
@MainActor
public final class AppActorScreenViewController: UIViewController {
    private let placementKey: String
    private let attributes: [String: AppActorAttributeValue]
    private let deadline: TimeInterval?
    private let dismissOnPurchase: Bool
    private let onEvent: (@MainActor (ScreenEvent) -> Void)?
    private let onError: (@MainActor (ScreenError) -> Void)?

    private var hostingController: UIHostingController<ScreenPlacementLoaderView>?
    private var currentStatusBarStyle: UIStatusBarStyle = .default

    /// Creates a view controller that loads and renders the given placement automatically.
    public init(
        placementKey: String,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil,
        onError: (@MainActor (ScreenError) -> Void)? = nil
    ) {
        self.placementKey = placementKey
        self.attributes = attributes
        self.deadline = deadline
        self.dismissOnPurchase = dismissOnPurchase
        self.onEvent = onEvent
        self.onError = onError
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        currentStatusBarStyle
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        if view.backgroundColor == nil {
            view.backgroundColor = .systemBackground
        }
        guard hostingController == nil else { return }
        let loader = ScreenPlacementLoaderView(
            placementKey: placementKey,
            attributes: attributes,
            deadline: deadline,
            dismissOnPurchase: dismissOnPurchase,
            onEvent: onEvent,
            onError: onError,
            onStatusBarStyleChange: { [weak self] rawStyle in
                self?.applyStatusBarStyle(rawStyle)
            }
        )
        let host = UIHostingController(rootView: loader)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        hostingController = host
    }

    func applyStatusBarStyle(_ rawStyle: String?) {
        let next: UIStatusBarStyle
        switch rawStyle?.lowercased() {
        case "light":
            next = .lightContent
        case "dark":
            next = .darkContent
        default:
            next = .default
        }
        guard currentStatusBarStyle != next else { return }
        currentStatusBarStyle = next
        setNeedsStatusBarAppearanceUpdate()
    }
}

/// UIKit hosting controller enforcing screen-declared `statusBarStyle` and forwarding lifecycle transitions.
final class ScreenHostingController: UIHostingController<AnyView>, UIAdaptivePresentationControllerDelegate {
    let session: ScreenPresentationSession
    private let onDismissComplete: @MainActor () -> Void
    private var didFinish = false
    private var observedStatusBarStyle: String?
    private var statusBarCancellable: AnyCancellable?
    private var storeActionCancellable: AnyCancellable?

    init(
        session: ScreenPresentationSession,
        onDismissComplete: @escaping @MainActor () -> Void
    ) {
        self.session = session
        self.onDismissComplete = onDismissComplete
        self.observedStatusBarStyle = session.activeScreen?.statusBarStyle
        session.setCovered(true)
        super.init(rootView: AnyView(
            AppActorScreenView(internalSession: session)
                .environment(\.screenIsUIKitHosted, true)
        ))
        storeActionCancellable = session.$isStoreActionInFlight
            .sink { [weak self] in self?.isModalInPresentation = $0 }
        statusBarCancellable = session.$navigationState
            .map { [weak session] navState -> String? in
                guard let session,
                      let screenId = NavigationStateMachine.activeScreenOf(navState) else {
                    return nil
                }
                return session.flow.screen(withId: screenId)?.statusBarStyle
            }
            .removeDuplicates()
            .sink { [weak self] newStyle in
                guard let self, self.observedStatusBarStyle != newStyle else { return }
                self.observedStatusBarStyle = newStyle
                self.setNeedsStatusBarAppearanceUpdate()
            }
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        switch observedStatusBarStyle?.lowercased() {
        case "light":
            return .lightContent
        case "dark":
            return .darkContent
        default:
            return .default
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsStatusBarAppearanceUpdate()
        if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard !context.isCancelled else { return }
                self?.markHostVisibleIfEligible(transitionCompleted: true)
            }
        } else {
            markHostVisibleIfEligible()
        }
    }

    private func markHostVisibleIfEligible(transitionCompleted: Bool = false) {
        let isBackgrounded: Bool
        if let activationState = viewIfLoaded?.window?.windowScene?.activationState {
            isBackgrounded = activationState != .foregroundActive
        } else {
            isBackgrounded = session.isBackgrounded
        }
        session.markContentVisiblyPresented(
            isInWindow: viewIfLoaded?.window != nil,
            isTransitioning: !transitionCompleted && transitionCoordinator != nil,
            isBeingDismissed: isBeingDismissed || isMovingFromParent,
            hasPresentedModal: presentedViewController != nil && !session.hasNestedSheet,
            isBackgrounded: isBackgrounded
        )
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if !isBeingDismissed && !isMovingFromParent && !session.hasNestedSheet {
            session.setCovered(true)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            finishSession(interactiveSheet: false)
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishSession(interactiveSheet: session.navigationState.sheet != nil)
    }

    private func finishSession(interactiveSheet: Bool) {
        guard !didFinish else { return }
        didFinish = true
        Task { @MainActor [session, onDismissComplete] in
            if interactiveSheet {
                await session.handleInteractiveSheetDismiss()
                if !session.isDismissed {
                    await session.dismiss(reason: .userDismissed)
                }
            } else {
                await session.dismiss(reason: .userDismissed)
            }
            onDismissComplete()
        }
    }
}

/// Imperative UIKit presenter enforcing single active presentation lock, safe top-presenter discovery,
/// and release-on-failure semantics for `fullscreen`, `modal`, and `bottomSheet`.
@MainActor
final class ScreenHostPresenter {
    private(set) var isPresenting: Bool = false
    private weak var activeController: ScreenHostingController?

    init() {}

    func canPresent(from explicitPresenter: UIViewController? = nil) -> Bool {
        guard !isPresenting, let presenter = resolvePresenter(explicitPresenter) else {
            return false
        }
        return presenter.viewIfLoaded?.window != nil
            && presenter.presentedViewController == nil
            && !presenter.isBeingPresented
            && !presenter.isBeingDismissed
            && presenter.transitionCoordinator == nil
    }

    /// Presents `session` modally from `explicitPresenter` or the active foreground key window's top VC.
    func present(
        _ session: ScreenPresentationSession,
        from explicitPresenter: UIViewController? = nil,
        animated: Bool = true
    ) async -> Result<Void, AppActorScreens.ScreenError> {
        guard !isPresenting else {
            return .failure(.alreadyPresented)
        }
        guard let presenter = resolvePresenter(explicitPresenter),
              presenter.viewIfLoaded?.window != nil else {
            return .failure(.noPresenter)
        }
        guard presenter.presentedViewController == nil,
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed,
              presenter.transitionCoordinator == nil else {
            return .failure(.alreadyPresented)
        }

        isPresenting = true

        let controller = ScreenHostingController(session: session) { [weak self] in
            self?.releasePresenter()
        }
        activeController = controller

        let style = session.entryPresentationStyle
        switch style {
        case .fullscreen:
            controller.modalPresentationStyle = .fullScreen
        case .modal:
            controller.modalPresentationStyle = .pageSheet
            controller.presentationController?.delegate = controller
        case .bottomSheet:
            controller.modalPresentationStyle = .pageSheet
            controller.presentationController?.delegate = controller
            if let sheet = controller.sheetPresentationController {
                sheet.detents = [.medium(), .large()]
                sheet.prefersGrabberVisible = true
                sheet.prefersScrollingExpandsWhenScrolledToEdge = true
            }
        case .other:
            controller.modalPresentationStyle = .fullScreen
        }

        session.dismissPresenter = { [weak self, weak controller] in
            guard let controller else {
                self?.releasePresenter()
                return
            }
            if let coordinator = controller.presentingViewController?.transitionCoordinator
                ?? controller.transitionCoordinator {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
                    let resumeOnce: () -> Void = {
                        if resumed.withLock({ flag in
                            guard !flag else { return false }
                            flag = true
                            return true
                        }) {
                            continuation.resume()
                        }
                    }
                    let scheduled = coordinator.animate(alongsideTransition: nil) { _ in
                        resumeOnce()
                    }
                    if !scheduled {
                        resumeOnce()
                    }
                }
            }
            if let presenting = controller.presentingViewController, !controller.isBeingDismissed {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    presenting.dismiss(animated: true) {
                        continuation.resume()
                    }
                }
            }
            self?.releasePresenter()
        }

        guard presenter.viewIfLoaded?.window != nil else {
            releasePresenter()
            return .failure(.noPresenter)
        }
        guard presenter.presentedViewController == nil,
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed,
              presenter.transitionCoordinator == nil else {
            releasePresenter()
            return .failure(.alreadyPresented)
        }

        await withCheckedContinuation { continuation in
            presenter.present(controller, animated: animated) {
                continuation.resume()
            }
        }

        // Verify the controller actually attached; release lock immediately on failed presentation.
        if controller.presentingViewController == nil && controller.view.window == nil {
            releasePresenter()
            return .failure(.noPresenter)
        }

        return .success(())
    }

    func releasePresenter() {
        activeController?.session.dismissPresenter = nil
        activeController = nil
        isPresenting = false
    }

    func resolvePresenter(_ explicit: UIViewController? = nil) -> UIViewController? {
        if let explicit {
            return topMostViewController(from: explicit)
        }
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
        let root = activeScene?.windows.first(where: \.isKeyWindow)?.rootViewController
            ?? activeScene?.windows.first?.rootViewController
        return root.map(topMostViewController(from:))
    }

    private func topMostViewController(from root: UIViewController) -> UIViewController {
        var current = root
        while true {
            if let presented = current.presentedViewController, !presented.isBeingDismissed {
                current = presented
            } else if let nav = current as? UINavigationController, let visible = nav.visibleViewController {
                current = visible
            } else if let tab = current as? UITabBarController, let selected = tab.selectedViewController {
                current = selected
            } else {
                return current
            }
        }
    }
}

#endif
