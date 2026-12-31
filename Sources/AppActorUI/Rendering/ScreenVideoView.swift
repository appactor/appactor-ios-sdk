import SwiftUI
import AppActorScreens
#if os(iOS) && canImport(UIKit)
import AVFoundation
import Combine
import UIKit
#endif

// MARK: - Pure Testable Video Playback Policy

enum ScreenVideoPolicy {
    /// Resolves effective Reduce Motion setting giving explicit override precedence over the system preference.
    static func effectiveReduceMotion(override: Bool?, system: Bool) -> Bool {
        override ?? system
    }

    /// Returns true only when a player should exist (valid HTTPS URL or allowed loopback HTTP, Reduce Motion off, mounted, not failed).
    /// Intentionally ignores transient background/covered/off-viewport states so playback pauses without teardown.
    static func shouldCreatePlayer(
        source: String?,
        reduceMotion: Bool,
        isMounted: Bool,
        isContentActive: Bool = true,
        isActiveScreen: Bool = true,
        hasFailed: Bool,
        allowInsecureLocalhost: Bool = false
    ) -> Bool {
        guard !reduceMotion, !hasFailed, isMounted, isContentActive, isActiveScreen else {
            return false
        }
        guard let source, let url = URL(string: source),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return false
        }
        guard !ScreenImageValidation.isRejectedGIF(url: url) else {
            return false
        }
        return ScreenImageValidation.isAllowedImageURL(url, allowInsecureLocalhost: allowInsecureLocalhost)
    }

    /// Returns true only when the video should actively play.
    /// Gates playback on Reduce Motion, visibility, active top screen, backgrounding, cover, viewport, and error state.
    static func shouldPlay(
        source: String?,
        reduceMotion: Bool,
        isVisible: Bool,
        isActiveScreen: Bool = true,
        isBackgrounded: Bool,
        isCovered: Bool,
        isInViewport: Bool,
        hasFailed: Bool,
        allowInsecureLocalhost: Bool = false
    ) -> Bool {
        guard shouldCreatePlayer(
            source: source,
            reduceMotion: reduceMotion,
            isMounted: isVisible,
            isActiveScreen: isActiveScreen,
            hasFailed: hasFailed,
            allowInsecureLocalhost: allowInsecureLocalhost
        ) else {
            return false
        }
        return !isBackgrounded && !isCovered && isInViewport
    }

    /// Preserves the final frame for non-looping clips that already played to completion.
    static func shouldResumePlayback(loop: Bool, didComplete: Bool) -> Bool {
        loop || !didComplete
    }

    static func videoGravityName(for contentMode: String) -> String {
        switch contentMode {
        case "contain": return "resizeAspect"
        case "stretch": return "resize"
        default: return "resizeAspectFill"
        }
    }

    struct AudioSessionConfiguration: Sendable, Equatable {
        let categoryRawValue: String
        let optionsRawValue: UInt
    }

    #if os(iOS) && canImport(UIKit)
    static let soloAmbientCategoryRawValue = AVAudioSession.Category.soloAmbient.rawValue
    static let ambientCategoryRawValue = AVAudioSession.Category.ambient.rawValue
    #else
    static let soloAmbientCategoryRawValue = "AVAudioSessionCategorySoloAmbient"
    static let ambientCategoryRawValue = "AVAudioSessionCategoryAmbient"
    #endif

    /// Upgrades only default `.soloAmbient` sessions to `.ambient` with zero options so host sessions are preserved
    /// and background audio keeps playing without hitting `OSStatus -50` from `.mixWithOthers` + `.ambient`.
    static func mutedVideoAudioSessionConfiguration(
        currentCategoryRawValue: String
    ) -> AudioSessionConfiguration? {
        guard currentCategoryRawValue == soloAmbientCategoryRawValue else {
            return nil
        }
        return AudioSessionConfiguration(
            categoryRawValue: ambientCategoryRawValue,
            optionsRawValue: 0
        )
    }
}

/// A shared session can outlive an individual player. Only undo our own successful change.
final class ScreenVideoAudioSession: @unchecked Sendable {
    #if os(iOS) && canImport(UIKit)
    static let shared = ScreenVideoAudioSession(
        category: { AVAudioSession.sharedInstance().category.rawValue },
        setCategory: { try AVAudioSession.sharedInstance().setCategory(.init(rawValue: $0)) }
    )
    #endif

    private let lock = NSLock()
    private var playerCount = 0
    private var changedCategory = false
    private let category: () -> String
    private let setCategory: (String) throws -> Void

    init(category: @escaping () -> String, setCategory: @escaping (String) throws -> Void) {
        self.category = category
        self.setCategory = setCategory
    }

    func acquire() {
        lock.withLock {
            playerCount += 1
            guard playerCount == 1,
                  let config = ScreenVideoPolicy.mutedVideoAudioSessionConfiguration(currentCategoryRawValue: category())
            else { return }
            changedCategory = (try? setCategory(config.categoryRawValue)) != nil
        }
    }

    func release() {
        lock.withLock {
            guard playerCount > 0 else { return }
            playerCount -= 1
            guard playerCount == 0, changedCategory else { return }
            changedCategory = false
            if category() == ScreenVideoPolicy.ambientCategoryRawValue {
                try? setCategory(ScreenVideoPolicy.soloAmbientCategoryRawValue)
            }
        }
    }
}

// MARK: - ScreenVideoView

struct ScreenVideoView: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String?
    let allowInsecureLocalhost: Bool
    let videoCache: ScreenVideoCache

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.screenReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.isContentActive) private var isContentActive
    @Environment(\.isAdjacentCarouselPage) private var isAdjacentCarouselPage
    @Environment(\.screenViewportScopes) private var viewportScopes
    @State private var isReadyForDisplay = false
    @State private var hasFailed = false
    @State private var isViewOnScreen = false
    @State private var isInViewport = true
    @State private var measuredSize: CGSize = .zero
    @State private var resolvedPlaybackURL: URL?
    @State private var playingFromCache = false
    @State private var didFallbackFromCache = false
    @State private var pinnedRemoteURL: URL?
    @State private var retryNonce = 0

    init(
        node: ScreenNode,
        session: ScreenPresentationSession,
        screenId: String? = nil,
        allowInsecureLocalhost: Bool = false,
        videoCache: ScreenVideoCache = .shared
    ) {
        self.node = node
        self.session = session
        self.screenId = screenId
        self.allowInsecureLocalhost = allowInsecureLocalhost
        self.videoCache = videoCache
    }

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let source = node.string("source")
        let poster = node.string("poster")
        let loop = node.bool("loop") ?? true
        let contentMode = node.string("contentMode") ?? "cover"
        let label = node.string("accessibilityLabel")
        let isActiveScreen = screenId == nil || session.activeScreen?.id == screenId
        let effectiveReduceMotion = ScreenVideoPolicy.effectiveReduceMotion(
            override: reduceMotionOverride,
            system: systemReduceMotion
        )

        let shouldCreate = ScreenVideoPolicy.shouldCreatePlayer(
            source: source,
            reduceMotion: effectiveReduceMotion,
            isMounted: isViewOnScreen,
            isContentActive: isContentActive || isAdjacentCarouselPage,
            isActiveScreen: isActiveScreen,
            hasFailed: hasFailed,
            allowInsecureLocalhost: allowInsecureLocalhost
        )

        let canPlay = shouldCreate && ScreenVideoPolicy.shouldPlay(
            source: source,
            reduceMotion: effectiveReduceMotion,
            isVisible: session.isVisible && isViewOnScreen && isContentActive,
            isActiveScreen: isActiveScreen,
            isBackgrounded: session.isBackgrounded,
            isCovered: session.isCovered,
            isInViewport: isInViewport,
            hasFailed: hasFailed,
            allowInsecureLocalhost: allowInsecureLocalhost
        )

        let hintSize = CGSize(
            width: style.width ?? measuredSize.width,
            height: style.height ?? measuredSize.height
        )

        ZStack {
            #if os(iOS) && canImport(UIKit)
            if shouldCreate, let playbackURL = resolvedPlaybackURL {
                ScreenAVPlayerLayerView(
                    url: playbackURL,
                    loop: loop,
                    contentMode: contentMode,
                    isPlaying: canPlay,
                    onReadyForDisplay: { readyURL in
                        guard readyURL == resolvedPlaybackURL else { return }
                        isReadyForDisplay = true
                    },
                    onFailed: { failedURL in
                        guard failedURL == resolvedPlaybackURL else { return }
                        if playingFromCache && !didFallbackFromCache, let remoteURL = source.flatMap(URL.init(string:)) {
                            let cache = videoCache
                            let wasPinned = pinnedRemoteURL == remoteURL
                            if wasPinned {
                                pinnedRemoteURL = nil
                            }
                            didFallbackFromCache = true
                            playingFromCache = false
                            resolvedPlaybackURL = remoteURL
                            isReadyForDisplay = false
                            Task {
                                if wasPinned {
                                    await cache.unpin(remoteURL)
                                }
                                await cache.remove(for: remoteURL)
                            }
                        } else {
                            hasFailed = true
                            isReadyForDisplay = false
                        }
                    }
                )
            }
            #endif

            // Poster stays visible until the first drawable frame arrives, on error, and under Reduce Motion.
            if !isReadyForDisplay || !shouldCreate {
                ScreenAsyncStaticImage(
                    urlString: poster,
                    contentMode: contentMode,
                    targetPointSize: hintSize
                ) {
                    ScreenImagePlaceholderView()
                }
            }
        }
        .task(id: "\(source ?? "")|\(shouldCreate)|\(retryNonce)") {
            guard shouldCreate, let source, let url = URL(string: source) else {
                isReadyForDisplay = false
                resolvedPlaybackURL = nil
                playingFromCache = false
                await releasePinnedURL()
                return
            }
            if pinnedRemoteURL != nil && pinnedRemoteURL != url {
                await releasePinnedURL()
            }
            if didFallbackFromCache {
                playingFromCache = false
                resolvedPlaybackURL = url
                return
            }
            if let cachedURL = await videoCache.cachedFileURL(for: url) {
                guard !Task.isCancelled else { return }
                await videoCache.pin(url)
                if Task.isCancelled {
                    await videoCache.unpin(url)
                    return
                }
                pinnedRemoteURL = url
                playingFromCache = true
                resolvedPlaybackURL = cachedURL
            } else {
                guard !Task.isCancelled else { return }
                await releasePinnedURL()
                guard !Task.isCancelled else { return }
                playingFromCache = false
                resolvedPlaybackURL = url
                if !effectiveReduceMotion {
                    let cache = videoCache
                    Task { await cache.prefetchInBackground(url: url) }
                }
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        measuredSize = proxy.size
                        updateViewportVisibility(proxy: proxy)
                    }
                    .onChange(of: proxy.size) { newSize in
                        measuredSize = newSize
                        updateViewportVisibility(proxy: proxy)
                    }
                    .onChange(of: proxy.frame(in: .global)) { _ in
                        updateViewportVisibility(proxy: proxy)
                    }
                    .onChange(of: viewportScopes) { _ in
                        updateViewportVisibility(proxy: proxy)
                    }
            }
        }
        .onAppear {
            isViewOnScreen = true
            hasFailed = false
            didFallbackFromCache = false
            retryNonce &+= 1
        }
        .onDisappear {
            isViewOnScreen = false
            isReadyForDisplay = false
            resolvedPlaybackURL = nil
            playingFromCache = false
            if let activePin = pinnedRemoteURL {
                pinnedRemoteURL = nil
                let cache = videoCache
                Task { await cache.unpin(activePin) }
            }
        }
        .onChange(of: source) { _ in
            isReadyForDisplay = false
            hasFailed = false
            didFallbackFromCache = false
            playingFromCache = false
            resolvedPlaybackURL = nil
            retryNonce &+= 1
            if let activePin = pinnedRemoteURL {
                pinnedRemoteURL = nil
                let cache = videoCache
                Task { await cache.unpin(activePin) }
            }
        }
        .onChange(of: loop) { _ in
            isReadyForDisplay = false
        }
        .screenSurface(style, sizeBeforePadding: true)
        .modifier(VideoAccessibilityModifier(label: label))
    }

    private func releasePinnedURL() async {
        guard let activePin = pinnedRemoteURL else { return }
        pinnedRemoteURL = nil
        await videoCache.unpin(activePin)
    }

    private func updateViewportVisibility(proxy: GeometryProxy) {
        #if os(iOS) && canImport(UIKit)
        let frame = proxy.frame(in: .global)
        guard frame.width > 0, frame.height > 0 else {
            isInViewport = true
            return
        }
        let screenBounds = UIScreen.main.bounds
        var visible = ScreenMotionPolicy.isFrameVisible(frame, in: screenBounds.insetBy(dx: 0, dy: -32))
        if visible && !viewportScopes.isEmpty {
            visible = viewportScopes.allSatisfy { scope in
                let localFrame = proxy.frame(in: .named(scope.id))
                return ScreenMotionPolicy.isFrameVisible(localFrame, in: CGRect(origin: .zero, size: scope.size))
            }
        }
        if isInViewport != visible {
            isInViewport = visible
        }
        #else
        isInViewport = true
        #endif
    }
}

private struct VideoAccessibilityModifier: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label, !label.isEmpty {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isImage)
        } else {
            content.accessibilityHidden(true)
        }
    }
}

// MARK: - iOS AVQueuePlayer + AVPlayerLooper + AVPlayerLayer Bridge

#if os(iOS) && canImport(UIKit)
private struct ScreenAVPlayerLayerView: UIViewRepresentable {
    let url: URL
    let loop: Bool
    let contentMode: String
    let isPlaying: Bool
    let onReadyForDisplay: (URL) -> Void
    let onFailed: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onReadyForDisplay: onReadyForDisplay, onFailed: onFailed)
    }

    func makeUIView(context: Context) -> PlayerContainerUIView {
        let view = PlayerContainerUIView()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = mapGravity(contentMode)
        context.coordinator.attach(url: url, loop: loop, isPlaying: isPlaying, to: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        uiView.playerLayer.videoGravity = mapGravity(contentMode)
        context.coordinator.update(url: url, loop: loop, isPlaying: isPlaying, layer: uiView.playerLayer)
    }

    static func dismantleUIView(_ uiView: PlayerContainerUIView, coordinator: Coordinator) {
        coordinator.teardown(layer: uiView.playerLayer)
    }

    private func mapGravity(_ mode: String) -> AVLayerVideoGravity {
        switch mode {
        case "contain": return .resizeAspect
        case "stretch": return .resize
        default: return .resizeAspectFill
        }
    }

    final class PlayerContainerUIView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator {
        private let onReadyForDisplay: (URL) -> Void
        private let onFailed: (URL) -> Void

        private var queuePlayer: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var primaryItem: AVPlayerItem?
        private var loadedURL: URL?
        private var loadedLoop: Bool = true
        private var didCompletePlayback = false
        private var cancellables = Set<AnyCancellable>()
        private var currentItemCancellable: AnyCancellable?
        private var failObserver: NSObjectProtocol?
        private var endObserver: NSObjectProtocol?

        init(onReadyForDisplay: @escaping (URL) -> Void, onFailed: @escaping (URL) -> Void) {
            self.onReadyForDisplay = onReadyForDisplay
            self.onFailed = onFailed
        }

        func attach(url: URL, loop: Bool, isPlaying: Bool, to layer: AVPlayerLayer) {
            ScreenVideoAudioSession.shared.acquire()
            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer()
            player.isMuted = true
            player.allowsExternalPlayback = false
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.actionAtItemEnd = loop ? .none : .pause

            let createdLooper: AVPlayerLooper?
            if loop {
                createdLooper = AVPlayerLooper(player: player, templateItem: item)
            } else {
                createdLooper = nil
                player.insert(item, after: nil)
            }

            layer.player = player
            queuePlayer = player
            looper = createdLooper
            primaryItem = item
            loadedURL = url
            loadedLoop = loop
            didCompletePlayback = false
            observe(url: url, layer: layer, player: player, item: item, looper: createdLooper)

            if isPlaying {
                player.play()
            }
        }

        func update(url: URL, loop: Bool, isPlaying: Bool, layer: AVPlayerLayer) {
            if loadedURL != url || loadedLoop != loop {
                teardown(layer: layer)
                attach(url: url, loop: loop, isPlaying: isPlaying, to: layer)
                return
            }
            if isPlaying {
                if ScreenVideoPolicy.shouldResumePlayback(loop: loadedLoop, didComplete: didCompletePlayback) {
                    queuePlayer?.play()
                }
            } else {
                queuePlayer?.pause()
            }
        }

        func teardown(layer: AVPlayerLayer?) {
            guard queuePlayer != nil else { return }
            cancellables.removeAll()
            currentItemCancellable = nil
            if let failObserver {
                NotificationCenter.default.removeObserver(failObserver)
                self.failObserver = nil
            }
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
                self.endObserver = nil
            }
            looper?.disableLooping()
            looper = nil
            primaryItem = nil
            queuePlayer?.pause()
            queuePlayer?.removeAllItems()
            queuePlayer = nil
            layer?.player = nil
            ScreenVideoAudioSession.shared.release()
            loadedURL = nil
            didCompletePlayback = false
        }

        private func observe(url: URL, layer: AVPlayerLayer, player: AVQueuePlayer, item: AVPlayerItem, looper: AVPlayerLooper?) {
            layer.publisher(for: \.isReadyForDisplay, options: [.initial, .new])
                .receive(on: DispatchQueue.main)
                .sink { [weak self] ready in
                    guard let self, self.loadedURL == url, ready else { return }
                    self.onReadyForDisplay(url)
                }
                .store(in: &cancellables)

            item.publisher(for: \.status, options: [.initial, .new])
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status in
                    guard let self, self.loadedURL == url, status == .failed else { return }
                    self.onFailed(url)
                }
                .store(in: &cancellables)

            if let looper {
                looper.publisher(for: \.status, options: [.initial, .new])
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] status in
                        guard let self, self.loadedURL == url, status == .failed else { return }
                        self.onFailed(url)
                    }
                    .store(in: &cancellables)
            }

            player.publisher(for: \.currentItem, options: [.initial, .new])
                .receive(on: DispatchQueue.main)
                .sink { [weak self] currentItem in
                    guard let self else { return }
                    self.currentItemCancellable = currentItem?
                        .publisher(for: \.status, options: [.initial, .new])
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] status in
                            guard let self, self.loadedURL == url, status == .failed else { return }
                            self.onFailed(url)
                        }
                }
                .store(in: &cancellables)

            failObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, self.loadedURL == url, let failedItem = notification.object as? AVPlayerItem else { return }
                let matchesOwnedItem = failedItem === self.primaryItem
                    || (self.queuePlayer?.items().contains(failedItem) ?? false)
                    || (self.looper?.loopingPlayerItems.contains(failedItem) ?? false)
                if matchesOwnedItem {
                    self.onFailed(url)
                }
            }

            if looper == nil {
                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    guard let self, self.loadedURL == url else { return }
                    self.didCompletePlayback = true
                }
            }
        }

        deinit {
            teardown(layer: nil)
        }
    }
}
#endif
