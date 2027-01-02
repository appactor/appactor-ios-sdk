import CryptoKit
import Foundation
import os
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) import AppActorScreens
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

/// Internal runtime configuration for `AppActorUI`.
struct ScreenRuntimeConfiguration: Sendable {
    let environment: AppActorScreens.ScreenEnvironment
    let appId: String?
    let fallbackScreens: [String: Data]
    let storageBaseDirectory: URL
    let allowInsecureLocalhost: Bool
    let coldStartDeadline: TimeInterval
    let staleAfterSeconds: TimeInterval
    let autoWarmIdlePlacements: Bool
    let preferredLocalesProvider: @Sendable () -> [String]
    let countryProvider: @Sendable () -> String?
    let appVersionProvider: @Sendable () -> String?

    init(
        environment: AppActorScreens.ScreenEnvironment = .production,
        appId: String? = nil,
        fallbackScreens: [String: Data] = [:],
        storageBaseDirectory: URL = ScreenStorageNamespace.defaultBaseDirectory,
        allowInsecureLocalhost: Bool = false,
        coldStartDeadline: TimeInterval = ScreenRepository.defaultColdStartDeadline,
        staleAfterSeconds: TimeInterval = ScreenRepository.defaultStaleAfterSeconds,
        autoWarmIdlePlacements: Bool = true,
        preferredLocalesProvider: @escaping @Sendable () -> [String] = { Locale.preferredLanguages },
        countryProvider: @escaping @Sendable () -> String? = { Locale.current.region?.identifier },
        appVersionProvider: @escaping @Sendable () -> String? = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        }
    ) {
        self.environment = environment
        self.appId = appId
        self.fallbackScreens = fallbackScreens
        self.storageBaseDirectory = storageBaseDirectory
        self.allowInsecureLocalhost = allowInsecureLocalhost
        self.coldStartDeadline = coldStartDeadline
        self.staleAfterSeconds = staleAfterSeconds
        self.autoWarmIdlePlacements = autoWarmIdlePlacements
        self.preferredLocalesProvider = preferredLocalesProvider
        self.countryProvider = countryProvider
        self.appVersionProvider = appVersionProvider
    }
}

private final class UIResetRegistration: Sendable {
    private let token = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    init() {}

    func register(_ handler: @escaping @Sendable (String?) async -> Void) {
        let id = AppActor.registerScreensResetHandler(handler)
        let previous = token.withLock { current -> UUID? in
            let old = current
            current = id
            return old
        }
        if let previous {
            AppActor.unregisterScreensResetHandler(previous)
        }
    }

    deinit {
        if let current = token.withLock({ $0 }) {
            AppActor.unregisterScreensResetHandler(current)
        }
    }
}

private struct WeakPresentationSession {
    weak var value: ScreenPresentationSession?
}

/// Shared entry point for preloading, preparing, and presenting server-driven AppActor screens.
/// Must be accessed on the main actor.
@MainActor
public final class AppActorUI {
    /// Shared singleton instance.
    public static let shared = AppActorUI()

    nonisolated static func decodeFlow(_ data: Data) async throws -> ResolvedFlow {
        try JSONDecoder().decode(ResolvedFlow.self, from: data)
    }

    private struct ActiveRuntimeKey: Equatable {
        let baseURL: URL
        let apiKey: String
        let environment: AppActorScreens.ScreenEnvironment
    }

    internal private(set) var configuration: ScreenRuntimeConfiguration = .init()
    internal private(set) var repository: ScreenRepository?
    internal private(set) var telemetryQueue: ScreenTelemetryQueue?
    internal private(set) var telemetryFlushController: ScreenTelemetryFlushController?
    internal private(set) var coordinator: PresentationCoordinator?

    /// Optional global main-actor observer receiving lifecycle, purchase, restore, and action events
    /// for all screen presentations. Receives `placementKey` for placements and `nil` for previews.
    /// Not cleared by `reset()` so hosts can register it once in `AppDelegate`.
    public var onEvent: (@MainActor (_ placementKey: String?, _ event: ScreenEvent) -> Void)?

    /// Optional internal handler invoked for unhandled custom actions.
    internal var actionHandler: (@MainActor (ScreenActionEvent) async -> Void)?

    /// Internal registry holding named custom actions (15s cap) and external URL / OAuth adapter.
    internal let actionRegistry = ScreenActionRegistry()

    /// Internal checkout adapter wrapping fresh StoreKit 2 revalidation, purchase SPI, and `restorePurchases()`.
    internal var checkoutClient: ScreenCheckoutClient = .live

    /// Coalesced loader used when a live store-bound session opens before offerings are cached in memory.
    internal var offeringsLoader: (@MainActor () async throws -> AppActorOfferings)? = {
        try await AppActor.shared.offerings()
    }

    internal var imageLoader: ScreenImageLoader = .shared
    internal var videoCache: ScreenVideoCache = .shared
    internal let preloadScheduler = ScreenPreloadScheduler()
    internal var reduceMotionProvider: @MainActor () -> Bool = {
        #if os(iOS) && canImport(UIKit)
        UIAccessibility.isReduceMotionEnabled
        #else
        false
        #endif
    }

    private var activeRuntimeKey: ActiveRuntimeKey?
    private var activeSessions: [WeakPresentationSession] = []
    private var runtimeGeneration: UInt64 = 0
    private(set) var startupWarmupTask: Task<Void, Never>?
    private var fallbackSyncTask: (generation: UInt64, task: Task<Void, Never>)?
    private let resetRegistration = UIResetRegistration()
    private let configurationProvider: @Sendable () -> AppActorScreensConfigurationSnapshot?

    #if os(iOS) && canImport(UIKit)
    internal let hostPresenter = ScreenHostPresenter()
    #endif

    internal convenience init() {
        self.init(configurationProvider: {
            AppActor.shared.cachedScreensConfigurationSnapshot()
        })
    }

    internal init(
        configurationProvider: @escaping @Sendable () -> AppActorScreensConfigurationSnapshot?
    ) {
        self.configurationProvider = configurationProvider
        resetRegistration.register { [weak self] apiKeySha256 in
            await self?.handleAppActorReset(apiKeySha256: apiKeySha256)
        }
    }

    deinit {
        startupWarmupTask?.cancel()
        telemetryFlushController?.stop()
    }

    /// Overrides the screen environment, app identifier, or embedded offline fallback packs.
    /// When omitted, `AppActor.configure(apiKey:)` configures production screen delivery automatically.
    ///
    /// Verifying registered offline `fallbackScreens` requires a non-empty `appId`; without one,
    /// registered fallbacks cannot activate.
    public func configure(
        environment: ScreenEnvironment = .production,
        appId: String? = nil,
        fallbackScreens: [String: Data] = [:]
    ) {
        configure(
            ScreenRuntimeConfiguration(
                environment: environment.screensEnvironment,
                appId: appId,
                fallbackScreens: fallbackScreens,
                autoWarmIdlePlacements: true
            )
        )
    }

    internal func configure(_ configuration: ScreenRuntimeConfiguration) {
        self.configuration = configuration
        rebuildRuntime()
    }

    /// Clears cached runtime instances (e.g., on explicit teardown or tests).
    internal func reset() {
        startupWarmupTask?.cancel()
        startupWarmupTask = nil
        preloadScheduler.cancelAll()
        telemetryFlushController?.stop()
        telemetryFlushController = nil
        repository = nil
        telemetryQueue = nil
        coordinator = nil
        activeRuntimeKey = nil
        fallbackSyncTask = nil
    }

    /// Registers a named custom action handler invoked under a 15-second timeout.
    /// Registering the same name replaces the existing handler.
    public func registerScreenAction(name: String, handler: @escaping ScreenCustomActionHandler) {
        actionRegistry.registerScreenAction(name: name, handler: handler)
    }

    /// Removes the registered custom action handler for `name`, if present.
    public func unregisterScreenAction(name: String) {
        actionRegistry.unregisterScreenAction(name: name)
    }

    /// Registers a custom external URL or OAuth handler, or clears it when `nil`.
    public func registerExternalURLHandler(_ handler: ScreenExternalURLHandler?) {
        actionRegistry.registerExternalURLHandler(handler)
    }

    /// Preloads a placement manifest and resolved screen pack without acquiring the presentation lock or recording exposure.
    /// Fonts used by the first two logical pages share the media deadline. Remaining faces warm
    /// in the background. A missing or slow font never prevents system-font fallback.
    /// - Parameters:
    ///   - placementKey: Placement identifier to evaluate.
    ///   - attributes: Targeting attributes evaluated locally against placement rules.
    ///   - deadline: Total timeout for resolution and the first two pages, capped at 15 seconds.
    /// - Returns: `.success` when ready, or `.failure` with a `ScreenError` (such as `.notConfigured`, `.timeout`, or `.skipped`).
    public func preloadPlacement(
        _ placementKey: String,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil
    ) async -> Result<Void, ScreenError> {
        let startedAt = AppActorClock.monotonicSeconds()
        let preferredLocales = configuration.preferredLocalesProvider()
        let preToken = preloadScheduler.beginHighPriorityOperation()
        await ensureRuntimeReady()
        let opToken = preToken.generation == preloadScheduler.generation
            ? preToken
            : preloadScheduler.beginHighPriorityOperation()
        guard let coordinator else {
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: false
            )
            return .failure(.notConfigured)
        }
        let canResumeBackground = configuration.autoWarmIdlePlacements && configuration.environment.supportsCatalogManifest
        let bgProvider = canResumeBackground
            ? makeIdleBackgroundProvider(coordinator: coordinator, preferredLocales: preferredLocales)
            : nil
        let result = await coordinator.preloadPlacement(
            placementKey: placementKey,
            preferredLocales: preferredLocales,
            attributes: attributes.jsonDictionary,
            deadline: ScreenMediaPreloader.remainingBudget(deadline, since: startedAt)
        )
        switch result {
        case .failure(let error):
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: canResumeBackground,
                backgroundContextProvider: bgProvider
            )
            return .failure(error.uiError)
        case .success(let pack):
            let mediaStart = preloadScheduler.mediaStart(for: pack.jsonSha256, token: opToken, startedAt: startedAt)
            let remainingBudget = ScreenMediaPreloader.remainingBudget(deadline, since: startedAt, mediaStart: mediaStart)
            let continuationTask = await ScreenMediaPreloader.warmPriorityFlow(
                from: pack.jsonData,
                imageLoader: imageLoader,
                videoCache: videoCache,
                reduceMotion: reduceMotionProvider(),
                allowInsecureLocalhost: configuration.allowInsecureLocalhost,
                deadline: remainingBudget,
                onContinuationStarted: { [weak self] task in
                    guard let self else {
                        task.cancel()
                        return
                    }
                    self.preloadScheduler.trackHighPriorityTask(token: opToken, task: task)
                }
            )
            let manifestGen: Int?
            if let packGen = pack.manifestGeneration {
                manifestGen = packGen
            } else {
                manifestGen = await coordinator.cachedManifestPlacementKeys()?.generation
            }
            let shouldRecordWarmed = !Task.isCancelled && remainingBudget > 0
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: continuationTask,
                warmedPlacementKey: shouldRecordWarmed ? placementKey : nil,
                manifestGeneration: manifestGen,
                scheduleBackgroundWhenIdle: canResumeBackground,
                backgroundContextProvider: bgProvider
            )
            return .success(())
        }
    }

    /// `true` while any AppActor screen presentation (UIKit or SwiftUI) is active.
    public var isPresenting: Bool {
        #if os(iOS) && canImport(UIKit)
        if hostPresenter.isPresenting {
            return true
        }
        #endif
        return activeSessions.contains {
            guard let session = $0.value else { return false }
            return !session.isDismissed
        }
    }

    /// Dismisses any currently active AppActor screen presentation (UIKit or SwiftUI).
    /// Safe no-op when no screen is presented.
    public func dismiss() async {
        let sessions = activeSessions.compactMap(\.value).filter { !$0.isDismissed }
        activeSessions.removeAll { $0.value == nil || $0.value?.isDismissed == true }
        for session in sessions {
            await session.dismissOrCancel()
        }
    }

    #if os(iOS) && canImport(UIKit)
    /// Evaluates a placement and presents it imperatively from `presenter` or the top visible view controller on the main actor.
    /// Enforces a single active presentation lock; returns `.alreadyPresented` or `.noPresenter` when unavailable.
    /// - Parameters:
    ///   - placementKey: Placement identifier to evaluate.
    ///   - presenter: Optional UIKit view controller to present from. Uses the active key window's top controller when `nil`.
    ///   - attributes: Targeting attributes evaluated locally against placement rules.
    ///   - deadline: Total timeout for resolution and the first two pages, capped at 15 seconds.
    ///   - animated: Whether to animate the modal presentation.
    ///   - dismissOnPurchase: When `true` (default), auto-dismisses after a successful or queued purchase, or a successful restore with active entitlements.
    ///   - onEvent: Optional main-actor callback receiving lifecycle, purchase, restore, and action events.
    /// - Returns: `.success` when presented, or `.failure` with a `ScreenError`.
    @discardableResult
    public func present(
        placementKey: String,
        from presenter: UIViewController? = nil,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil,
        animated: Bool = true,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil
    ) async -> Result<Void, ScreenError> {
        let result = await presentForPlugin(
            placementKey: placementKey,
            from: presenter,
            attributes: attributes,
            deadline: deadline,
            animated: animated,
            dismissOnPurchase: dismissOnPurchase,
            onEvent: onEvent
        )
        return result.map { _ in () }
    }

    /// Resolves a preview token or URL and presents it imperatively on the main actor.
    /// Telemetry, frequency caps, and split assignments stay disabled. Preview purchases still invoke real store checkout without placement attribution.
    /// - Parameters:
    ///   - tokenOrURL: Raw preview token, `appactor://` deep link, or HTTPS preview URL.
    ///   - presenter: Optional UIKit view controller to present from. Uses the active key window's top controller when `nil`.
    ///   - deadline: Optional timeout in seconds for resolving the preview.
    ///   - animated: Whether to animate the modal presentation.
    ///   - dismissOnPurchase: When `true` (default), auto-dismisses after a successful or queued purchase, or a successful restore with active entitlements.
    ///   - onEvent: Optional main-actor callback receiving lifecycle, purchase, restore, and action events.
    /// - Returns: `.success` when presented, or `.failure` with a `ScreenError`.
    @discardableResult
    public func presentPreview(
        tokenOrURL: String,
        from presenter: UIViewController? = nil,
        deadline: TimeInterval? = nil,
        animated: Bool = true,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil
    ) async -> Result<Void, ScreenError> {
        let result = await presentPreviewForPlugin(
            tokenOrURL: tokenOrURL,
            from: presenter,
            deadline: deadline,
            animated: animated,
            dismissOnPurchase: dismissOnPurchase,
            onEvent: onEvent
        )
        return result.map { _ in () }
    }

    @_spi(AppActorScreens)
    public func presentForPlugin(
        placementKey: String,
        from presenter: UIViewController? = nil,
        attributes: [String: AppActorAttributeValue] = [:],
        deadline: TimeInterval? = nil,
        animated: Bool = true,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil
    ) async -> Result<ScreenPluginPresentationHandle, ScreenError> {
        guard hostPresenter.canPresent(from: presenter) else {
            return .failure(hostPresenter.isPresenting ? .alreadyPresented : .noPresenter)
        }
        let preparedResult = await preparePlacementSession(
            placementKey,
            attributes: attributes.jsonDictionary,
            deadline: deadline,
            actionRouter: nil,
            dismissOnPurchase: dismissOnPurchase,
            onEvent: onEvent
        )
        switch preparedResult {
        case .failure(let error):
            return .failure(error.uiError)
        case .success(let session):
            let launchResult = await hostPresenter.present(session, from: presenter, animated: animated)
            switch launchResult {
            case .success:
                return .success(ScreenPluginPresentationHandle(session: session))
            case .failure(let error):
                await session.cancelIfUnexposed()
                return .failure(error.uiError)
            }
        }
    }

    @_spi(AppActorScreens)
    public func presentPreviewForPlugin(
        tokenOrURL: String,
        from presenter: UIViewController? = nil,
        deadline: TimeInterval? = nil,
        animated: Bool = true,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil
    ) async -> Result<ScreenPluginPresentationHandle, ScreenError> {
        guard hostPresenter.canPresent(from: presenter) else {
            return .failure(hostPresenter.isPresenting ? .alreadyPresented : .noPresenter)
        }
        let preparedResult = await preparePreviewSession(
            tokenOrURL: tokenOrURL,
            deadline: deadline,
            actionRouter: nil,
            dismissOnPurchase: dismissOnPurchase,
            onEvent: onEvent
        )
        switch preparedResult {
        case .failure(let error):
            return .failure(error.uiError)
        case .success(let session):
            let launchResult = await hostPresenter.present(session, from: presenter, animated: animated)
            switch launchResult {
            case .success:
                return .success(ScreenPluginPresentationHandle(session: session))
            case .failure(let error):
                await session.cancelIfUnexposed()
                return .failure(error.uiError)
            }
        }
    }
    #endif

    // MARK: - Internal Session Factories

    internal func preparePlacementSession(
        _ placementKey: String,
        attributes: [String: JSONValue] = [:],
        deadline: TimeInterval? = nil,
        actionRouter: (any ScreenActionRouting)? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil
    ) async -> Result<ScreenPresentationSession, AppActorScreens.ScreenError> {
        let startedAt = AppActorClock.monotonicSeconds()
        let preferredLocales = configuration.preferredLocalesProvider()
        let preToken = preloadScheduler.beginHighPriorityOperation()
        await ensureRuntimeReady()
        let opToken = preToken.generation == preloadScheduler.generation
            ? preToken
            : preloadScheduler.beginHighPriorityOperation()
        guard let coordinator else {
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: false
            )
            return .failure(.notConfigured)
        }
        let canResumeBackground = configuration.autoWarmIdlePlacements && configuration.environment.supportsCatalogManifest
        let bgProvider = canResumeBackground
            ? makeIdleBackgroundProvider(coordinator: coordinator, preferredLocales: preferredLocales)
            : nil
        let result = await coordinator.presentPlacement(
            placementKey: placementKey,
            preferredLocales: preferredLocales,
            attributes: attributes,
            deadline: ScreenMediaPreloader.remainingBudget(deadline, since: startedAt)
        )
        switch result {
        case .failure(let error):
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: canResumeBackground,
                backgroundContextProvider: bgProvider
            )
            return .failure(error)
        case .success(let prepared):
            do {
                let flow = try await Self.decodeFlow(prepared.pack.jsonData)
                let fallback = actionHandler
                let configProvider = self.configurationProvider
                let countryProvider = self.configuration.countryProvider
                let appVersionProvider = self.configuration.appVersionProvider
                let session = try ScreenPresentationSession(
                    flow: flow,
                    preparedPresentation: prepared,
                    actionRouter: actionRouter,
                    actionRegistry: actionRegistry,
                    checkoutClient: checkoutClient,
                    offeringsProvider: { AppActor.shared.cachedOfferings },
                    offeringsLoader: offeringsLoader,
                    fallbackActionHandler: fallback,
                    userContextProvider: {
                        ScreenPresentationSession.buildUserContext(
                            snapshot: configProvider(),
                            placementAttributes: attributes,
                            country: countryProvider(),
                            appVersion: appVersionProvider()
                        )
                    },
                    dismissOnPurchase: dismissOnPurchase,
                    onEvent: onEvent,
                    placementKey: placementKey,
                    globalEventHandler: { [weak self] key, event in
                        self?.onEvent?(key, event)
                    }
                )
                let manifestGen: Int?
                if let packGen = prepared.pack.manifestGeneration {
                    manifestGen = packGen
                } else {
                    manifestGen = await coordinator.cachedManifestPlacementKeys()?.generation
                }
                let scheduler = self.preloadScheduler
                let mediaStart = scheduler.mediaStart(for: prepared.pack.jsonSha256, token: opToken, startedAt: startedAt)
                let warmupTask = await ScreenMediaPreloader.warmPriorityFlow(
                    flow: flow,
                    imageLoader: imageLoader,
                    videoCache: videoCache,
                    reduceMotion: reduceMotionProvider(),
                    allowInsecureLocalhost: configuration.allowInsecureLocalhost,
                    deadline: ScreenMediaPreloader.remainingBudget(deadline, since: startedAt, mediaStart: mediaStart),
                    onFont: { [weak session] face in session?.installFont(face) },
                    onContinuationStarted: { task in
                        scheduler.trackHighPriorityTask(token: opToken, task: task)
                    }
                )
                guard !Task.isCancelled, scheduler.isCurrent(opToken) else {
                    warmupTask?.cancel()
                    scheduler.cancelHighPriorityOperation(
                        token: opToken,
                        scheduleBackgroundWhenIdle: canResumeBackground,
                        backgroundContextProvider: bgProvider
                    )
                    await prepared.cancel()
                    return .failure(.skipped(reason: "Presentation cancelled"))
                }
                session.onTerminalCleanup = { [weak scheduler] in
                    scheduler?.cancelHighPriorityOperation(
                        token: opToken,
                        scheduleBackgroundWhenIdle: canResumeBackground,
                        backgroundContextProvider: bgProvider
                    )
                }
                preloadScheduler.finishHighPriorityOperation(
                    token: opToken,
                    continuationTask: warmupTask,
                    warmedPlacementKey: placementKey,
                    manifestGeneration: manifestGen,
                    scheduleBackgroundWhenIdle: canResumeBackground,
                    backgroundContextProvider: bgProvider
                )
                trackActiveSession(session)
                return .success(session)
            } catch {
                await prepared.cancel()
                preloadScheduler.finishHighPriorityOperation(
                    token: opToken,
                    continuationTask: nil,
                    warmedPlacementKey: nil,
                    manifestGeneration: nil,
                    scheduleBackgroundWhenIdle: canResumeBackground,
                    backgroundContextProvider: bgProvider
                )
                return .failure(.failed("Failed to decode resolved flow: \(error.localizedDescription)"))
            }
        }
    }

    /// Reset and reconfiguration invalidate pending previews, including during JSON decoding.
    internal func canContinuePreview(_ token: ScreenPreloadScheduler.OperationToken) -> Bool {
        guard !Task.isCancelled, preloadScheduler.isCurrent(token) else {
            preloadScheduler.cancelHighPriorityOperation(token: token)
            return false
        }
        return true
    }

    internal func preparePreviewSession(
        tokenOrURL: String,
        deadline: TimeInterval? = nil,
        actionRouter: (any ScreenActionRouting)? = nil,
        dismissOnPurchase: Bool = true,
        onEvent: (@MainActor (ScreenEvent) -> Void)? = nil
    ) async -> Result<ScreenPresentationSession, AppActorScreens.ScreenError> {
        let preToken = preloadScheduler.beginHighPriorityOperation()
        ensureRuntime()
        let opToken = preToken.generation == preloadScheduler.generation
            ? preToken
            : preloadScheduler.beginHighPriorityOperation()
        guard let repository else {
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: false
            )
            return .failure(.notConfigured)
        }
        guard let token = Self.extractPreviewToken(from: tokenOrURL) else {
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: false
            )
            return .failure(.failed("Invalid preview token or URL."))
        }
        let result = await repository.resolvePreview(token: token, deadline: deadline)
        guard canContinuePreview(opToken) else { return .failure(.skipped(reason: "cancelled")) }
        switch result {
        case .failure(let error):
            preloadScheduler.finishHighPriorityOperation(
                token: opToken,
                continuationTask: nil,
                warmedPlacementKey: nil,
                manifestGeneration: nil,
                scheduleBackgroundWhenIdle: false
            )
            return .failure(error)
        case .success(let packResult):
            do {
                let flow = try await Self.decodeFlow(packResult.jsonData)
                guard canContinuePreview(opToken) else { return .failure(.skipped(reason: "cancelled")) }
                let fallback = actionHandler
                let configProvider = self.configurationProvider
                let countryProvider = self.configuration.countryProvider
                let appVersionProvider = self.configuration.appVersionProvider
                let session = try ScreenPresentationSession(
                    flow: flow,
                    preparedPresentation: nil,
                    actionRouter: actionRouter,
                    actionRegistry: actionRegistry,
                    checkoutClient: checkoutClient,
                    offeringsProvider: { AppActor.shared.cachedOfferings },
                    offeringsLoader: offeringsLoader,
                    fallbackActionHandler: fallback,
                    userContextProvider: {
                        ScreenPresentationSession.buildUserContext(
                            snapshot: configProvider(),
                            placementAttributes: [:],
                            country: countryProvider(),
                            appVersion: appVersionProvider()
                        )
                    },
                    dismissOnPurchase: dismissOnPurchase,
                    onEvent: onEvent,
                    placementKey: nil,
                    globalEventHandler: { [weak self] key, event in
                        self?.onEvent?(key, event)
                    }
                )
                if !session.fonts.assets.isEmpty {
                    let cached = await ScreenFontLoader.shared.cachedFaces(session.fonts.assets)
                    guard canContinuePreview(opToken) else { return .failure(.skipped(reason: "cancelled")) }
                    for face in cached { session.installFont(face) }
                }
                let imageLoader = self.imageLoader
                let videoCache = self.videoCache
                let reduceMotion = self.reduceMotionProvider()
                let allowInsecureLocalhost = self.configuration.allowInsecureLocalhost
                let warmupTask = Task<Void, Never>(priority: .utility) {
                    await ScreenMediaPreloader.warmFlowAllMedia(
                        flow: flow,
                        imageLoader: imageLoader,
                        videoCache: videoCache,
                        reduceMotion: reduceMotion,
                        allowInsecureLocalhost: allowInsecureLocalhost,
                        priority: .high
                    )
                }
                let scheduler = self.preloadScheduler
                session.onTerminalCleanup = { [weak scheduler] in
                    scheduler?.cancelHighPriorityOperation(
                        token: opToken,
                        scheduleBackgroundWhenIdle: false
                    )
                }
                preloadScheduler.finishHighPriorityOperation(
                    token: opToken,
                    continuationTask: warmupTask,
                    warmedPlacementKey: nil,
                    manifestGeneration: nil,
                    scheduleBackgroundWhenIdle: false
                )
                trackActiveSession(session)
                return .success(session)
            } catch {
                guard canContinuePreview(opToken) else { return .failure(.skipped(reason: "cancelled")) }
                preloadScheduler.finishHighPriorityOperation(
                    token: opToken,
                    continuationTask: nil,
                    warmedPlacementKey: nil,
                    manifestGeneration: nil,
                    scheduleBackgroundWhenIdle: false
                )
                return .failure(.failed("Failed to decode preview flow: \(error.localizedDescription)"))
            }
        }
    }

    /// Extracts a non-empty preview token from a raw token string, `appactor://` deep link, or HTTPS preview URL.
    nonisolated internal static func extractPreviewToken(from tokenOrURL: String) -> String? {
        let trimmed = tokenOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.contains("://") else { return trimmed }
        guard let components = URLComponents(string: trimmed) else { return nil }
        if let token = firstNonEmptyToken(in: components.queryItems) {
            return token
        }
        if let encodedFragment = components.percentEncodedFragment, !encodedFragment.isEmpty {
            var fragmentComponents = URLComponents()
            fragmentComponents.percentEncodedQuery = encodedFragment
            return firstNonEmptyToken(in: fragmentComponents.queryItems)
        }
        return nil
    }

    nonisolated private static func firstNonEmptyToken(in items: [URLQueryItem]?) -> String? {
        guard let items else { return nil }
        for item in items where item.name == "token" {
            if let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    // MARK: - Internal Factory

    private func ensureRuntime() {
        guard let snapshot = configurationProvider() else {
            if repository == nil {
                rebuildRuntime()
            }
            return
        }
        let nextKey = ActiveRuntimeKey(
            baseURL: snapshot.baseURL,
            apiKey: snapshot.apiKey,
            environment: configuration.environment
        )
        if activeRuntimeKey != nextKey || coordinator == nil {
            rebuildRuntime(using: snapshot)
        }
    }

    private func ensureRuntimeReady() async {
        ensureRuntime()
        while let pending = fallbackSyncTask {
            await pending.task.value
            if fallbackSyncTask?.generation == pending.generation {
                fallbackSyncTask = nil
                break
            }
        }
    }

    private func rebuildRuntime(using preloadedSnapshot: AppActorScreensConfigurationSnapshot? = nil) {
        startupWarmupTask?.cancel()
        startupWarmupTask = nil
        preloadScheduler.cancelAll()
        telemetryFlushController?.stop()
        telemetryFlushController = nil
        runtimeGeneration &+= 1
        let generation = runtimeGeneration
        let snapshot = preloadedSnapshot ?? configurationProvider()
        let repo = ScreenRepository(
            configurationProvider: configurationProvider,
            storageBaseDirectory: configuration.storageBaseDirectory,
            allowInsecureLocalhost: configuration.allowInsecureLocalhost,
            coldStartDeadline: configuration.coldStartDeadline,
            staleAfterSeconds: configuration.staleAfterSeconds
        )
        let queue: ScreenTelemetryQueue?
        if let snapshot {
            activeRuntimeKey = ActiveRuntimeKey(
                baseURL: snapshot.baseURL,
                apiKey: snapshot.apiKey,
                environment: configuration.environment
            )
            if configuration.environment == .production {
                queue = ScreenTelemetryQueue(
                    baseURL: snapshot.baseURL,
                    apiKey: snapshot.apiKey,
                    environment: configuration.environment,
                    storageBaseDirectory: configuration.storageBaseDirectory
                )
            } else {
                queue = nil
            }
        } else {
            queue = nil
            activeRuntimeKey = nil
        }

        let coord = PresentationCoordinator(
            repository: repo,
            configurationProvider: configurationProvider,
            storageBaseDirectory: configuration.storageBaseDirectory,
            environment: configuration.environment,
            appId: configuration.appId,
            countryProvider: configuration.countryProvider,
            appVersionProvider: configuration.appVersionProvider,
            telemetryQueue: queue
        )

        self.repository = repo
        self.telemetryQueue = queue
        self.coordinator = coord
        if let queue {
            let flushController = ScreenTelemetryFlushController(queue: queue)
            flushController.start()
            self.telemetryFlushController = flushController
        }

        let fallbacks = configuration.fallbackScreens
        if !fallbacks.isEmpty {
            let task = Task {
                for (placementKey, data) in fallbacks {
                    await repo.registerFallbackScreen(placementKey: placementKey, data: data)
                }
            }
            fallbackSyncTask = (generation, task)
        } else {
            fallbackSyncTask = nil
        }

        if snapshot != nil, configuration.autoWarmIdlePlacements, configuration.environment.supportsCatalogManifest {
            startupWarmupTask = Task(priority: .utility) { [configuration] in
                guard !Task.isCancelled else { return }
                await coord.preloadFirstPlacement(preferredLocales: configuration.preferredLocalesProvider())
            }
        }
    }

    private func makeIdleBackgroundProvider(
        coordinator: PresentationCoordinator,
        preferredLocales: [String]
    ) -> () -> ScreenPreloadScheduler.BackgroundWarmupContext? {
        { [weak self] in
            guard let self,
                  self.configuration.autoWarmIdlePlacements,
                  self.configuration.environment.supportsCatalogManifest,
                  self.coordinator === coordinator else {
                return nil
            }
            return ScreenPreloadScheduler.makeBackgroundContext(
                coordinator: coordinator,
                preferredLocales: preferredLocales,
                imageLoader: self.imageLoader,
                videoCache: self.videoCache,
                reduceMotion: self.reduceMotionProvider(),
                allowInsecureLocalhost: self.configuration.allowInsecureLocalhost
            )
        }
    }

    internal func trackActiveSession(_ session: ScreenPresentationSession) {
        activeSessions.removeAll { $0.value == nil || $0.value?.isDismissed == true }
        activeSessions.append(WeakPresentationSession(value: session))
    }

    private func handleAppActorReset(apiKeySha256: String?) async {
        let shouldReset: Bool
        if let apiKeySha256 {
            shouldReset = activeRuntimeKey.map {
                let digest = SHA256.hash(data: Data($0.apiKey.utf8))
                return digest.map { String(format: "%02x", $0) }.joined() == apiKeySha256
            } ?? false
        } else {
            shouldReset = true
        }
        guard shouldReset else { return }

        let sessionsToClose = activeSessions.compactMap(\.value)
        activeSessions.removeAll()
        reset()

        for session in sessionsToClose where !session.isDismissed {
            await session.dismissOrCancel()
        }
    }
}

/// Bridge handle used by `AppActorPlugin` without exposing a public handle type in `AppActorUI`.
@_spi(AppActorScreens)
@MainActor
public final class ScreenPluginPresentationHandle: Identifiable {
    public let id: String
    internal let session: ScreenPresentationSession

    public var isDismissed: Bool {
        session.isDismissed
    }

    internal init(session: ScreenPresentationSession) {
        self.id = session.id
        self.session = session
    }

    public func dismiss() async {
        await session.dismissOrCancel()
    }
}
