import Foundation
import os
import SwiftUI
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) import AppActorScreens

/// Single-owner presentation session governing navigation, in-memory state, exposure commit,
/// `AutoNavigate`, interactive sheet dismissal (max depth = 1), and cancellation/dismissal cleanup.
@MainActor
final class ScreenPresentationSession: ObservableObject, Identifiable {
    let id: String
    let placementKey: String?
    let flow: ResolvedFlow
    @Published private(set) var fonts: ScreenFontSet

    func loadFonts() async {
        guard !fonts.assets.isEmpty, fonts.faces.count < fonts.assets.count, !isDismissed else { return }
        let loaded = Set(fonts.faces.map(\.asset))
        let missing = fonts.assets.filter { !loaded.contains($0) }
        _ = await ScreenFontLoader.shared.load(missing) { [weak self] face in
            self?.installFont(face)
        }
    }

    func installFont(_ face: ScreenFontFace) {
        guard !Task.isCancelled, !isDismissed, fonts.assets.contains(face.asset),
              !fonts.faces.contains(where: { $0.asset == face.asset }) else { return }
        fonts.faces.append(face)
    }

    let answerCatalog: [String: ScreenAnswerCatalogEntry]
    let preparedPresentation: PreparedPresentation?
    let stateStore: FlowStateStore
    let monotonicStartInstant: ContinuousClock.Instant
    let autoNavigateController: AutoNavigateController
    let dismissOnPurchase: Bool

    @Published var navigationState: NavigationState
    // A reset from [A, B] to [A] looks identical to a pop if we only compare screen IDs.
    var stackReplacementRevision: UInt64 = 0
    @Published var selectedPackage: ScreenPackageScope?
    @Published var stateRevision: UInt64 = 0
    @Published var screenGeneration: UInt64 = 0

    /// Convenience accessor synchronized with `selectedPackage`.
    var selectedPackageKey: String? {
        get { selectedPackage?.packageKey }
        set { selectPackage(offeringKey: nil, packageKey: newValue) }
    }
    @Published private(set) var isVisible: Bool = false
    @Published private(set) var isBackgrounded: Bool = false
    @Published private(set) var isCovered: Bool = false
    // Identity of the currently attached SwiftUI host, independent of screen navigation.
    var visibilityObserverID: UUID?
    @Published private(set) var hasCommittedImpression: Bool = false
    @Published private(set) var isDismissed: Bool = false
    @Published var lastActionDescription: String?
    @Published var validationErrors: [String: String] = [:]
    @Published var focusedFieldRequest: ScreenFieldFocusRequest?
    @Published var activeKeyboardDoneFieldId: String?
    @Published var keyboardDismissToken: UInt64 = 0
    @Published var isStoreActionInFlight: Bool = false
    @Published var isOfferingsLoading: Bool = false
    @Published var activeBusyAction: [String: JSONValue]? = nil
    @Published var inFlightNodeIds: Set<String> = []
    @Published var lastPurchaseOutcome: ScreenPurchaseOutcome? = nil
    @Published var lastRestoreOutcome: ScreenRestoreOutcome? = nil
    @Published var lastCustomActionResult: ScreenCorrelatedActionResult? = nil
    @Published var suppressedStaleActionCount: Int = 0
    @Published var pendingPriceChangeConfirmation: ScreenPriceChangeConfirmation? = nil

    /// Action registry governing custom actions (15s cap) and external URL / OAuth handoffs.
    let actionRegistry: ScreenActionRegistry
    /// Checkout client wrapping fresh StoreKit 2 revalidation, purchase SPI, and `restorePurchases()`.
    var checkoutClient: ScreenCheckoutClient
    /// Optional override router; defaults to `DefaultScreenActionRouter` wired to this session.
    var actionRouter: (any ScreenActionRouting)?
    /// Optional live `AppActorOfferings` provider consulted strictly by `offeringKey` + `lookupKey`.
    var offeringsProvider: (@MainActor () -> AppActorOfferings?)?
    /// Optional async offerings loader invoked once when a live store-bound session opens with no cached offerings.
    var offeringsLoader: (@MainActor () async throws -> AppActorOfferings)?
    /// Optional read-only package context supplied from live offerings or preview providers.
    var packageProvider: (@MainActor () -> [ScreenPackageSummary])?
    /// Optional callback invoked when a custom action completes with a correlated, non-stale result.
    var onCustomActionResult: (@MainActor (ScreenCorrelatedActionResult) -> Void)?
    /// Optional callback invoked for each distinct purchase outcome.
    var onPurchaseOutcome: (@MainActor (ScreenPurchaseOutcome) -> Void)?
    /// Optional callback invoked for each distinct restore outcome.
    var onRestoreOutcome: (@MainActor (ScreenRestoreOutcome) -> Void)?
    /// Optional public event listener wired by `present` / `presentPreview` / `AppActorScreenView` / `presentScreenIfNeeded`.
    var onEvent: (@MainActor (ScreenEvent) -> Void)?
    /// Optional global event observer wired by `AppActorUI.shared.onEvent`.
    var globalEventHandler: (@MainActor (_ placementKey: String?, _ event: ScreenEvent) -> Void)?
    /// Optional cleanup hook invoked once on dismissal or cancellation.
    var onTerminalCleanup: (@MainActor () -> Void)?
    /// Optional callback invoked strictly once when the session reaches terminal dismissal/cancellation.
    var onDismissed: (@MainActor () -> Void)?
    /// Optional async hook awaiting UIKit presenter dismissal before emitting `.dismissed`.
    var dismissPresenter: (@MainActor () async -> Void)?

    struct PendingCustomAction {
        let presentationId: String
        let callId: String
        let screenId: String
        let actionName: String
        let sourceNodeId: String?
    }

    struct PendingCheckoutContext {
        let payload: ScreenFreshCheckoutPayload
        let screenContext: AppActorScreenContext?
        let packageKey: String
        let sourceNodeId: String?
        let screenGeneration: UInt64
        let isExplicitPackage: Bool
        let capturedSelectedPackage: ScreenPackageScope?
    }

    struct UnderlyingScreenPackageSnapshot {
        let screenId: String
        let selectedPackage: ScreenPackageScope?
        let displayedPackageTerms: [ScreenPackageScope: AppActorScreenPackageTerms]
    }

    var defaultRouter: DefaultScreenActionRouter?
    private(set) var impressionCommitTask: Task<Bool, Never>?
    // Store success survives later attempts and wrapper-driven dismissal.
    var storeDismissReason: ScreenDismissReason?
    private var didEmitPresented: Bool = false
    private var didEmitAnswers = false
    private var didInvokeOnDismissed: Bool = false
    private var activeDismissTask: Task<Void, Never>?
    private let didInitiateTerminalCleanup = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let didCommitImpression = OSAllocatedUnfairLock<Bool>(initialState: false)
    var focusRequestNonce: UInt64 = 0
    let entitlementKeysProvider: @Sendable () -> Set<String>
    let remoteConfigProvider: @Sendable () -> [String: JSONValue]?
    let userContextProvider: @Sendable () -> [String: JSONValue]?
    var pendingCustomActions: [String: PendingCustomAction] = [:]
    var pendingCustomActionCancellers: [String: @MainActor () -> Void] = [:]
    var offeringsLoadTask: Task<AppActorOfferings?, Never>?
    var introEligibilityRefreshTask: Task<Void, Never>?
    var pendingConfirmedCheckout: PendingCheckoutContext?
    var underlyingSheetPackageSnapshot: UnderlyingScreenPackageSnapshot?
    var displayedPackageTerms: [ScreenPackageScope: AppActorScreenPackageTerms] = [:]
    var carouselPageIndices: [String: Int] = [:]
    var carouselRegistry: [String: CarouselRegistryEntry] = [:]
    var selectedTabIds: [String: String] = [:]
    var countdownAnchors: [String: CountdownAnchor] = [:]
    var firedCountdownCompletions: Set<String> = []

    struct CountdownAnchor: Sendable, Equatable {
        let startInstant: ContinuousClock.Instant
        let initialRemainingSeconds: Double
        let initialFormatWidth: Int

        init(
            startInstant: ContinuousClock.Instant,
            initialRemainingSeconds: Double,
            initialFormatWidth: Int
        ) {
            self.startInstant = startInstant
            self.initialRemainingSeconds = max(0, initialRemainingSeconds)
            self.initialFormatWidth = max(2, initialFormatWidth)
        }

        func remainingSeconds(at now: ContinuousClock.Instant = .now) -> Double {
            let elapsed = ScreenCountdownFormatter.elapsedSeconds(from: startInstant, to: now)
            return max(0, initialRemainingSeconds - elapsed)
        }

        func isEnded(at now: ContinuousClock.Instant = .now) -> Bool {
            remainingSeconds(at: now) <= 0
        }
    }

    struct CarouselRegistryEntry {
        let screenId: String
        let key: String
        let explicitId: String?
        let pageCount: Int
        let loop: Bool
        let stateVar: String?
    }

    init(
        flow: ResolvedFlow,
        preparedPresentation: PreparedPresentation? = nil,
        initialScreenId: String? = nil,
        underlyingScreenId: String? = nil,
        actionRouter: (any ScreenActionRouting)? = nil,
        actionRegistry: ScreenActionRegistry? = nil,
        checkoutClient: ScreenCheckoutClient? = nil,
        offeringsProvider: (@MainActor () -> AppActorOfferings?)? = nil,
        offeringsLoader: (@MainActor () async throws -> AppActorOfferings)? = nil,
        fallbackActionHandler: (@MainActor (ScreenActionEvent) async -> Void)? = nil,
        autoNavigateController: AutoNavigateController? = nil,
        entitlementKeysProvider: (@Sendable () -> Set<String>)? = nil,
        remoteConfigProvider: (@Sendable () -> [String: JSONValue]?)? = nil,
        userContextProvider: (@Sendable () -> [String: JSONValue]?)? = nil,
        packageProvider: (@MainActor () -> [ScreenPackageSummary])? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil,
        placementKey: String? = nil,
        globalEventHandler: (@MainActor (_ placementKey: String?, _ event: ScreenEvent) -> Void)? = nil
    ) throws {
        let entryId = initialScreenId ?? flow.entry
        let entryScreen = flow.screen(withId: entryId)
        let navState = try NavigationStateMachine.createNavigationState(
            entryId,
            presentation: entryScreen?.presentation?.rawValue,
            underlyingScreenId: underlyingScreenId
        )
        let store = try FlowStateStore(declarations: flow.state)

        self.id = preparedPresentation?.presentationId ?? UUID().uuidString
        self.placementKey = placementKey
        self.flow = flow
        self.fonts = ScreenFontSet(assets: ScreenFontAsset.used(in: flow))
        self.answerCatalog = ScreenAnswerCatalog.build(from: flow.screens)
        self.preparedPresentation = preparedPresentation
        self.navigationState = navState
        self.stateStore = store
        self.selectedPackage = ScreenPackageScope.normalized(offeringKey: nil, packageKey: entryScreen?.defaultPackage)
        self.monotonicStartInstant = ContinuousClock.now
        self.autoNavigateController = autoNavigateController ?? .makeDefault()
        self.dismissOnPurchase = dismissOnPurchase
        self.entitlementKeysProvider = entitlementKeysProvider ?? {
            AppActor.shared.cachedScreensConfigurationSnapshot()?.activeEntitlementKeys ?? []
        }
        self.remoteConfigProvider = remoteConfigProvider ?? {
            ScreenRemoteConfigConverter.snapshot(from: AppActor.shared.cachedRemoteConfigs)
        }
        self.userContextProvider = userContextProvider ?? {
            Self.buildUserContext(
                snapshot: AppActor.shared.cachedScreensConfigurationSnapshot(),
                placementAttributes: [:],
                country: Locale.current.region?.identifier,
                appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            )
        }
        self.actionRegistry = actionRegistry ?? ScreenActionRegistry()
        self.checkoutClient = checkoutClient ?? .live
        self.offeringsProvider = offeringsProvider
        self.offeringsLoader = offeringsLoader
        self.actionRouter = actionRouter
        self.packageProvider = packageProvider
        self.onEvent = onEvent
        self.globalEventHandler = globalEventHandler
        self.defaultRouter = DefaultScreenActionRouter(session: self, fallbackHandler: fallbackActionHandler)
        let shouldAutoLoadOfferings = Self.shouldAutoLoadOfferings(
            flow: flow,
            offeringsProvider: offeringsProvider,
            packageProvider: packageProvider,
            offeringsLoader: offeringsLoader
        )
        if shouldAutoLoadOfferings && offeringsProvider?() == nil {
            self.isOfferingsLoading = true
        }
        syncActiveChoiceGroupStateVars(for: entryScreen)
        _ = reconcileSelectedPackage(for: entryScreen)
        syncActiveChoiceGroupStateVars(for: entryScreen)
        if shouldAutoLoadOfferings {
            Task { @MainActor [weak self] in
                await self?.loadOfferingsIfNeeded()
            }
        } else if offeringsProvider?() != nil {
            refreshIntroOfferEligibilityIfNeeded()
        }
    }

    deinit {
        let shouldFinalize = didInitiateTerminalCleanup.withLock { !$0 }
        guard shouldFinalize, let prepared = preparedPresentation else { return }
        let committed = didCommitImpression.withLock { $0 }
        let reason = storeDismissReason ?? .hostDismissed
        Task {
            if committed {
                await prepared.dismiss(reason: reason)
            } else {
                await prepared.cancel()
            }
        }
    }

    // MARK: - Derived Screen Helpers

    nonisolated static var currentPlatformName: String {
        #if os(iOS)
        return "ios"
        #elseif os(tvOS)
        return "tvos"
        #elseif os(watchOS)
        return "watchos"
        #elseif os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }

    nonisolated static func buildUserContext(
        snapshot: AppActorScreensConfigurationSnapshot?,
        placementAttributes: [String: JSONValue] = [:],
        country: String? = nil,
        appVersion: String? = nil,
        platform: String = currentPlatformName
    ) -> [String: JSONValue]? {
        let pending = snapshot?.pendingCustomerAttributes ?? [:]
        let filteredPending = pending.filter { !$0.key.hasPrefix("$") }
        var context = PresentationCoordinator.mergeAttributes(pending: filteredPending, caller: [:])

        if context["platform"] == nil {
            if case .string(let rawPlatform) = pending["$platform"],
               !rawPlatform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                context["platform"] = .string(rawPlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            } else {
                let trimmedPlatform = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmedPlatform.isEmpty {
                    context["platform"] = .string(trimmedPlatform)
                }
            }
        }

        if context["country"] == nil {
            let candidates: [String?] = [
                country,
                { if case .string(let value) = pending["$storefrontCountry"] { return value }; return nil }(),
                { if case .string(let value) = pending["$localeCountry"] { return value }; return nil }()
            ]
            if let resolved = candidates
                .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) {
                context["country"] = .string(resolved.uppercased())
            }
        }

        if context["appVersion"] == nil {
            let candidates: [String?] = [
                appVersion,
                { if case .string(let value) = pending["$appVersion"] { return value }; return nil }()
            ]
            if let resolved = candidates
                .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) {
                context["appVersion"] = .string(resolved)
            }
        }

        for (key, value) in placementAttributes {
            context[key] = value
        }

        return context.isEmpty ? nil : context
    }

    /// Top-most visible screen (`sheet` if open, otherwise top of `stack`).
    var activeScreen: ResolvedScreen? {
        guard let screenId = NavigationStateMachine.activeScreenOf(navigationState) else { return nil }
        return flow.screen(withId: screenId)
    }

    /// Underlying root stack screen behind an active `bottomSheet`, if any.
    var underlyingScreen: ResolvedScreen? {
        guard let screenId = navigationState.stack.last else { return nil }
        return flow.screen(withId: screenId)
    }

    /// Currently active `bottomSheet` screen (depth capped strictly at 1).
    var activeSheetScreen: ResolvedScreen? {
        guard let sheetId = navigationState.sheet else { return nil }
        return flow.screen(withId: sheetId)
    }

    /// True when a nested `bottomSheet` is presented over an underlying root screen.
    var hasNestedSheet: Bool {
        underlyingScreen != nil && activeSheetScreen != nil
    }

    /// Whether a `bottomSheet` can currently be opened (max depth = 1).
    var canPresentSheet: Bool {
        navigationState.sheet == nil
    }

    /// Presentation style of the flow's entry screen for host VC presentation.
    var entryPresentationStyle: ScreenPresentation {
        flow.screen(withId: flow.entry)?.presentation ?? .fullscreen
    }

    /// Layout direction derived from `ResolvedFlow.direction`.
    var layoutDirection: LayoutDirection {
        flow.direction == .rtl ? .rightToLeft : .leftToRight
    }

    var shouldPauseAutoNavigate: Bool {
        !isVisible || isBackgrounded || isCovered || isDismissed
    }

    // MARK: - Visibility & Impression Lifecycle

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        syncAutoNavigateLifecycle()
        handleBecameEligibleIfNeeded()
    }

    func setBackgrounded(_ backgrounded: Bool) {
        guard isBackgrounded != backgrounded else { return }
        isBackgrounded = backgrounded
        syncAutoNavigateLifecycle()
        handleBecameEligibleIfNeeded()
    }

    func setCovered(_ covered: Bool) {
        guard isCovered != covered else { return }
        isCovered = covered
        syncAutoNavigateLifecycle()
        handleBecameEligibleIfNeeded()
    }

    /// True when the session satisfies every visibility gate required to commit `screen_shown`.
    var canCommitVisibleImpression: Bool {
        isVisible && !isBackgrounded && !isCovered && !isDismissed && activeScreen != nil
    }

    /// Atomically applies host-verified visibility state (e.g. `viewDidAppear` after presentation completes)
    /// so intermediate flag updates never schedule a premature impression during hidden transitions.
    func markContentVisiblyPresented(
        isInWindow: Bool,
        isTransitioning: Bool = false,
        isBeingDismissed: Bool = false,
        hasPresentedModal: Bool = false,
        isBackgrounded: Bool
    ) {
        guard isInWindow,
              !isTransitioning,
              !isBeingDismissed,
              !hasPresentedModal,
              !isDismissed,
              activeScreen != nil else {
            return
        }
        self.isBackgrounded = isBackgrounded
        self.isCovered = false
        self.isVisible = true
        syncAutoNavigateLifecycle()
        handleBecameEligibleIfNeeded()
    }

    /// Commits the first visible frame strictly once when real content is visible and unobscured.
    @discardableResult
    func commitFirstVisibleFrame() async -> Bool {
        guard canCommitVisibleImpression,
              !hasCommittedImpression,
              impressionCommitTask == nil else {
            return false
        }

        if let preparedPresentation {
            let stepId = activeScreen?.id
            let commit = Task { await preparedPresentation.commitFirstVisibleFrame(stepId: stepId) }
            impressionCommitTask = commit
            let committed = await commit.value
            impressionCommitTask = nil
            guard committed else {
                await cancelIfUnexposed()
                return false
            }
            guard !isDismissed else { return true }
        }

        hasCommittedImpression = true
        didCommitImpression.withLock { $0 = true }
        emitPresentedOnce()
        return true
    }

    /// Dismisses the screen, or cancels it cleanly if it has not yet become visible.
    func dismissOrCancel() async {
        await dismiss()
    }

    /// Cancels without telemetry before exposure. An in-flight commit decides whether to dismiss.
    func cancelIfUnexposed() async {
        await dismiss()
    }

    /// Releases the presentation cleanly on terminal dismissal (guarded against duplicate calls).
    func dismiss(reason: ScreenDismissReason = .hostDismissed) async {
        if let activeDismissTask {
            await activeDismissTask.value
            return
        }
        guard !isDismissed else { return }
        let dismissal = storeDismissReason ?? reason
        let pendingCommit = impressionCommitTask
        isDismissed = true
        didInitiateTerminalCleanup.withLock { $0 = true }
        let terminalCleanup = onTerminalCleanup
        onTerminalCleanup = nil
        terminalCleanup?()
        advanceScreenGeneration()
        autoNavigateController.cancel()
        cancelPendingOfferingsLoad()
        cancelPendingCustomActions()
        cancelPendingPriceChange()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let committed = await pendingCommit?.value ?? self.hasCommittedImpression
            if committed {
                await self.preparedPresentation?.dismiss(reason: dismissal)
            } else {
                await self.preparedPresentation?.cancel()
            }
            await self.runDismissPresenterOnce()
            self.activeDismissTask = nil
            self.notifyDismissedOnce()
        }
        activeDismissTask = task
        await task.value
    }

    private func runDismissPresenterOnce() async {
        guard let dismissPresenter else { return }
        self.dismissPresenter = nil
        await dismissPresenter()
    }

    // MARK: - Event Emission & Private Helpers

    func emitEvent(_ event: ScreenEvent) {
        onEvent?(event)
        globalEventHandler?(placementKey, event)
    }

    private func emitPresentedOnce() {
        guard !didEmitPresented else { return }
        didEmitPresented = true
        emitEvent(.presented)
    }

    private func handleBecameEligibleIfNeeded() {
        guard canCommitVisibleImpression else { return }
        startAutoNavigateIfNeeded(for: activeScreen)
        Task { @MainActor [weak self] in
            _ = await self?.commitFirstVisibleFrame()
        }
    }

    func emitAnswersIfNeeded() {
        guard !didEmitAnswers else { return }
        let answers = collectedAnswers
        guard !answers.isEmpty else { return }
        didEmitAnswers = true
        emitEvent(.answersCollected(answers))
    }

    private func notifyDismissedOnce() {
        guard !didInvokeOnDismissed else { return }
        didInvokeOnDismissed = true
        let dismissedCallback = onDismissed
        onDismissed = nil
        dismissedCallback?()
        emitAnswersIfNeeded()
        emitEvent(.dismissed)
        onCustomActionResult = nil
        releaseCallbacksIfFinished()
    }

    // Dismissal and StoreKit completion can finish in either order.
    func releaseCallbacksIfFinished() {
        guard didInvokeOnDismissed, !isStoreActionInFlight else { return }
        onEvent = nil
        globalEventHandler = nil
        onPurchaseOutcome = nil
        onRestoreOutcome = nil
    }
}
