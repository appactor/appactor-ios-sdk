import Foundation
import AppActorScreens

// MARK: - Media Preloader

enum ScreenMediaPreloader {
    struct EntryMediaURLs: Equatable, Sendable {
        let imageURLs: [URL]
        let videoURLs: [URL]
    }

    struct FlowMediaPlan: Equatable, Sendable {
        /// Screen 0 backgrounds, non-Carousel images, and initial Carousel page (`defaultPage` clamped, default `0`).
        let firstPaintImageURLs: [URL]
        /// Remaining Screen 0 Carousel pages (`1+`), deduplicated against `firstPaintImageURLs`.
        let entrySecondaryImageURLs: [URL]
        /// Screens `1..N` images in strict flow order, deduplicated against Screen 0.
        let trailingImageURLs: [URL]
        /// All flow videos in strict screen order (`Screen 0 -> Screen 1 -> ... -> Screen N`).
        let videoURLs: [URL]

        var entryImageURLs: [URL] {
            firstPaintImageURLs + entrySecondaryImageURLs
        }

        var orderedRemainingImageURLs: [URL] {
            entrySecondaryImageURLs + trailingImageURLs
        }

        static let empty = FlowMediaPlan(
            firstPaintImageURLs: [],
            entrySecondaryImageURLs: [],
            trailingImageURLs: [],
            videoURLs: []
        )
    }

    static let defaultWarmupDeadline: TimeInterval = 10.0
    private static let maxWarmupDeadline: TimeInterval = 60.0
    static let maxImageConcurrency = 6
    static let maxVideoConcurrency = 2
    static let initialAwaitVideoCount = 2
    private static let preloadImageMaxPixelSize = 2048

    /// Extracts media URLs from the flow's entry screen.
    static func extractEntryScreenMedia(
        from flow: ResolvedFlow,
        allowInsecureLocalhost: Bool = false
    ) -> EntryMediaURLs {
        guard let entryScreen = flow.screens.first(where: { $0.id == flow.entry }) ?? flow.screens.first else {
            return EntryMediaURLs(imageURLs: [], videoURLs: [])
        }
        var collector = MediaCollector(allowInsecureLocalhost: allowInsecureLocalhost)
        collectScreenMedia(from: entryScreen, into: &collector)
        return EntryMediaURLs(imageURLs: collector.imageURLs, videoURLs: collector.videoURLs)
    }

    /// Extracts screen-ordered media URLs across the flow, separating Screen 0's initial Carousel page from pages 1+.
    static func extractFlowMedia(
        from flow: ResolvedFlow,
        allowInsecureLocalhost: Bool = false
    ) -> FlowMediaPlan {
        guard let entryScreen = flow.screens.first(where: { $0.id == flow.entry }) ?? flow.screens.first else {
            return .empty
        }
        var collector = MediaCollector(
            allowInsecureLocalhost: allowInsecureLocalhost,
            deferSecondaryCarouselPages: true
        )
        collectScreenMedia(from: entryScreen, into: &collector)
        let firstPaintImageCount = collector.imageURLs.count

        collector.drainDeferredCarouselPages()
        let entryImageCount = collector.imageURLs.count

        for screen in flow.screens where screen.id != entryScreen.id {
            collectScreenMedia(from: screen, into: &collector)
        }

        return FlowMediaPlan(
            firstPaintImageURLs: Array(collector.imageURLs[0..<firstPaintImageCount]),
            entrySecondaryImageURLs: Array(collector.imageURLs[firstPaintImageCount..<entryImageCount]),
            trailingImageURLs: Array(collector.imageURLs[entryImageCount...]),
            videoURLs: collector.videoURLs
        )
    }

    /// Preloads priority flow media and returns a task for remaining assets.
    static func warmPriorityFlow(
        from packData: Data,
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool,
        deadline: TimeInterval?,
        onContinuationStarted: (@MainActor (Task<Void, Never>) -> Void)? = nil
    ) async -> Task<Void, Never>? {
        if let deadline, !deadline.isFinite || deadline <= 0 {
            return nil
        }
        guard let flow = try? JSONDecoder().decode(ResolvedFlow.self, from: packData) else {
            return nil
        }
        return await warmPriorityFlow(
            flow: flow,
            imageLoader: imageLoader,
            videoCache: videoCache,
            reduceMotion: reduceMotion,
            allowInsecureLocalhost: allowInsecureLocalhost,
            deadline: deadline,
            onContinuationStarted: onContinuationStarted
        )
    }

    /// Preloads priority flow media and returns a task for remaining assets.
    static func warmPriorityFlow(
        flow: ResolvedFlow,
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool,
        deadline: TimeInterval?,
        onContinuationStarted: (@MainActor (Task<Void, Never>) -> Void)? = nil
    ) async -> Task<Void, Never>? {
        if Task.isCancelled {
            return nil
        }
        let budget: TimeInterval
        if let deadline {
            guard deadline.isFinite, deadline > 0 else { return nil }
            budget = min(deadline, maxWarmupDeadline)
        } else {
            budget = defaultWarmupDeadline
        }

        let plan = extractFlowMedia(from: flow, allowInsecureLocalhost: allowInsecureLocalhost)
        let videos = reduceMotion ? [] : plan.videoURLs
        let hasEntryImages = !plan.entryImageURLs.isEmpty
        let hasTrailingImages = !plan.trailingImageURLs.isEmpty
        let hasVideos = !videos.isEmpty
        guard hasEntryImages || hasTrailingImages || hasVideos else {
            return nil
        }

        let criticalCount = min(initialAwaitVideoCount, videos.count)
        let entryImagesGate = CountdownGate(remaining: hasEntryImages ? 1 : 0)
        let firstVideosGate = CountdownGate(remaining: criticalCount)

        let continuationTask = Task<Void, Never>(priority: .utility) {
            await runTwoPhasePriorityLanes(
                plan: plan,
                videos: videos,
                imageLoader: imageLoader,
                videoCache: videoCache,
                videoPriority: .high,
                entryImagesGate: entryImagesGate,
                firstVideosGate: firstVideosGate,
                criticalCount: criticalCount
            )
        }

        if let onContinuationStarted {
            await MainActor.run {
                onContinuationStarted(continuationTask)
            }
        }

        await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await withTaskGroup(of: Void.self) { workGroup in
                        if hasEntryImages {
                            workGroup.addTask {
                                await entryImagesGate.wait()
                            }
                        }
                        if criticalCount > 0 {
                            workGroup.addTask {
                                await firstVideosGate.wait()
                            }
                        }
                    }
                    return true
                }
                group.addTask {
                    let nanos = UInt64(max(0, budget) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanos)
                    return false
                }
                _ = await group.next()
                group.cancelAll()
            }
        } onCancel: {
            continuationTask.cancel()
        }
        return continuationTask
    }

    /// Preloads all images and videos in a flow using the 2-phase priority-lane strategy.
    static func warmFlowAllMedia(
        flow: ResolvedFlow,
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool,
        priority: ScreenVideoCache.Priority
    ) async {
        let plan = extractFlowMedia(from: flow, allowInsecureLocalhost: allowInsecureLocalhost)
        let videos = reduceMotion ? [] : plan.videoURLs
        guard !plan.entryImageURLs.isEmpty || !plan.trailingImageURLs.isEmpty || !videos.isEmpty else {
            return
        }
        await runTwoPhasePriorityLanes(
            plan: plan,
            videos: videos,
            imageLoader: imageLoader,
            videoCache: videoCache,
            videoPriority: priority
        )
    }

    /// Phase 1: Prefetch Screen 0 first-paint images exclusively (zero video or off-page contention).
    /// Phase 2: Once Phase 1 completes, run ordered Image and Video lanes concurrently in strict flow order.
    private static func runTwoPhasePriorityLanes(
        plan: FlowMediaPlan,
        videos: [URL],
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        videoPriority: ScreenVideoCache.Priority,
        entryImagesGate: CountdownGate? = nil,
        firstVideosGate: CountdownGate? = nil,
        criticalCount: Int = 0
    ) async {
        if !plan.firstPaintImageURLs.isEmpty && !Task.isCancelled {
            await imageLoader.prefetch(
                urls: plan.firstPaintImageURLs,
                maxConcurrency: maxImageConcurrency,
                maxPixelSize: preloadImageMaxPixelSize
            )
        }
        if plan.entrySecondaryImageURLs.isEmpty {
            await entryImagesGate?.finishAll()
        }

        if !Task.isCancelled {
            await withTaskGroup(of: Void.self) { group in
                if !plan.entrySecondaryImageURLs.isEmpty || !plan.trailingImageURLs.isEmpty {
                    group.addTask {
                        if !plan.entrySecondaryImageURLs.isEmpty && !Task.isCancelled {
                            await imageLoader.prefetch(
                                urls: plan.entrySecondaryImageURLs,
                                maxConcurrency: maxImageConcurrency,
                                maxPixelSize: preloadImageMaxPixelSize
                            )
                        }
                        await entryImagesGate?.finishAll()
                        if !plan.trailingImageURLs.isEmpty && !Task.isCancelled {
                            await imageLoader.prefetch(
                                urls: plan.trailingImageURLs,
                                maxConcurrency: maxImageConcurrency,
                                maxPixelSize: preloadImageMaxPixelSize
                            )
                        }
                    }
                }
                if !videos.isEmpty {
                    group.addTask {
                        await prefetchVideosSlidingWindow(
                            urls: videos,
                            videoCache: videoCache,
                            priority: videoPriority,
                            firstVideosGate: firstVideosGate,
                            criticalCount: criticalCount
                        )
                    }
                }
            }
        }
        await entryImagesGate?.finishAll()
        await firstVideosGate?.finishAll()
    }

    /// Preloads entry screen images and videos.
    static func warmEntryScreenMedia(
        from packData: Data,
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool,
        deadline: TimeInterval?
    ) async {
        guard let flow = try? JSONDecoder().decode(ResolvedFlow.self, from: packData) else {
            return
        }
        let media = extractEntryScreenMedia(from: flow, allowInsecureLocalhost: allowInsecureLocalhost)
        let shouldWarmVideos = !reduceMotion && !media.videoURLs.isEmpty
        guard !media.imageURLs.isEmpty || shouldWarmVideos else {
            return
        }

        let budget: TimeInterval
        if let deadline {
            guard deadline.isFinite, deadline > 0 else { return }
            budget = min(deadline, maxWarmupDeadline)
        } else {
            budget = defaultWarmupDeadline
        }

        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withTaskGroup(of: Void.self) { workGroup in
                    if !media.imageURLs.isEmpty {
                        workGroup.addTask {
                            await imageLoader.prefetch(
                                urls: media.imageURLs,
                                maxConcurrency: maxImageConcurrency,
                                maxPixelSize: preloadImageMaxPixelSize
                            )
                        }
                    }
                    if shouldWarmVideos {
                        workGroup.addTask {
                            await prefetchVideosSlidingWindow(
                                urls: media.videoURLs,
                                videoCache: videoCache,
                                priority: .high
                            )
                        }
                    }
                }
                return true
            }
            group.addTask {
                let nanos = UInt64(max(0, budget) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                return false
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private static func collectScreenMedia(from screen: ResolvedScreen, into collector: inout MediaCollector) {
        if let header = screen.header {
            collector.collectBackgroundMedia(from: header.properties)
            if let leading = header.leading {
                collector.collect(from: leading)
            }
            if let trailing = header.trailing {
                collector.collect(from: trailing)
            }
            collector.collectNestedObjects(from: header.properties, skipping: ["background", "backgroundImage"])
        }
        if let body = screen.body {
            collector.collectBackgroundMedia(from: body.properties)
            if let child = body.child {
                collector.collect(from: child)
            }
            collector.collectNestedObjects(from: body.properties, skipping: ["background", "backgroundImage"])
        }
        if let footer = screen.footer {
            collector.collectBackgroundMedia(from: footer.properties)
            if let child = footer.child {
                collector.collect(from: child)
            }
            collector.collectNestedObjects(from: footer.properties, skipping: ["background", "backgroundImage"])
        }
    }

    private static func prefetchVideosSlidingWindow(
        urls: [URL],
        videoCache: ScreenVideoCache,
        priority: ScreenVideoCache.Priority,
        firstVideosGate: CountdownGate? = nil,
        criticalCount: Int = 0
    ) async {
        guard !urls.isEmpty else {
            await firstVideosGate?.finishAll()
            return
        }
        let cursor = OrderedIndexCursor(count: urls.count)
        let workerCount = min(maxVideoConcurrency, urls.count)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    while !Task.isCancelled {
                        guard let idx = await cursor.next() else { break }
                        let isCritical = idx < criticalCount
                        _ = await videoCache.prefetch(url: urls[idx], priority: priority)
                        if isCritical {
                            await firstVideosGate?.signalOne()
                        }
                    }
                }
            }
            await group.waitForAll()
        }
        await firstVideosGate?.finishAll()
    }

    private actor OrderedIndexCursor {
        private var nextIndex = 0
        private let count: Int

        init(count: Int) {
            self.count = count
        }

        func next() -> Int? {
            guard nextIndex < count else { return nil }
            let current = nextIndex
            nextIndex += 1
            return current
        }
    }

    private actor CountdownGate {
        private var remaining: Int
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var cancelledWaiters: Set<UUID> = []

        init(remaining: Int) {
            self.remaining = max(0, remaining)
        }

        func signalOne() {
            guard remaining > 0 else { return }
            remaining -= 1
            if remaining == 0 {
                resumeAll()
            }
        }

        func finishAll() {
            remaining = 0
            resumeAll()
        }

        func wait() async {
            if remaining == 0 || Task.isCancelled {
                return
            }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if remaining == 0 || cancelledWaiters.remove(id) != nil || Task.isCancelled {
                        continuation.resume()
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: id) }
            }
        }

        private func cancelWaiter(id: UUID) {
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume()
            } else if remaining > 0 {
                cancelledWaiters.insert(id)
            }
        }

        private func resumeAll() {
            cancelledWaiters.removeAll()
            guard !waiters.isEmpty else { return }
            let toResume = Array(waiters.values)
            waiters.removeAll()
            for waiter in toResume {
                waiter.resume()
            }
        }
    }

    private struct MediaCollector {
        private enum DeferredItem {
            case node(ScreenNode)
            case json(JSONValue)
        }

        let allowInsecureLocalhost: Bool
        private var deferSecondaryCarouselPages: Bool
        private var deferredItems: [DeferredItem] = []
        var imageURLs: [URL] = []
        var videoURLs: [URL] = []
        private var seenImages: Set<URL> = []
        private var seenVideos: Set<URL> = []

        init(allowInsecureLocalhost: Bool, deferSecondaryCarouselPages: Bool = false) {
            self.allowInsecureLocalhost = allowInsecureLocalhost
            self.deferSecondaryCarouselPages = deferSecondaryCarouselPages
        }

        mutating func drainDeferredCarouselPages() {
            deferSecondaryCarouselPages = false
            guard !deferredItems.isEmpty else { return }
            let pending = deferredItems
            deferredItems.removeAll(keepingCapacity: false)
            for item in pending {
                switch item {
                case .node(let node):
                    collect(from: node)
                case .json(let value):
                    collect(from: value)
                }
            }
        }

        mutating func collect(from node: ScreenNode) {
            if node.type == "Image" {
                appendImageURL(node.properties["source"]?.stringValue)
            } else if node.type == "Video" {
                appendImageURL(node.properties["poster"]?.stringValue)
                appendVideoURL(node.properties["source"]?.stringValue)
            }
            collectBackgroundMedia(from: node.properties)

            if let child = node.childNode {
                collect(from: child)
            }
            if let children = node.children, !children.isEmpty {
                if deferSecondaryCarouselPages, node.type == "Carousel" {
                    let initialIndex = Self.initialCarouselPageIndex(in: node.properties, pageCount: children.count)
                    collect(from: children[initialIndex])
                    for (idx, page) in children.enumerated() where idx != initialIndex {
                        deferredItems.append(.node(page))
                    }
                } else {
                    for child in children {
                        collect(from: child)
                    }
                }
            }
            if let sequence = node.sequence {
                for child in sequence.children {
                    collect(from: child)
                }
            }
            collectNestedObjects(
                from: node.properties,
                skipping: node.type == "Image"
                    ? ["source", "background", "backgroundImage"]
                    : (node.type == "Video" ? ["source", "poster", "background", "backgroundImage"] : ["background", "backgroundImage"])
            )
        }

        mutating func collectBackgroundMedia(from dict: [String: JSONValue]) {
            if let bgImageSource = dict["background"]?.objectValue?["image"]?.objectValue?["source"]?.stringValue {
                appendImageURL(bgImageSource)
            }
            if let bgImage = dict["backgroundImage"]?.stringValue {
                appendImageURL(bgImage)
            }
        }

        mutating func collectNestedObjects(from dict: [String: JSONValue], skipping: Set<String> = []) {
            for key in orderedKeys(of: dict) where !skipping.contains(key) {
                if let value = dict[key] {
                    collect(from: value)
                }
            }
        }

        private mutating func collect(from value: JSONValue) {
            switch value {
            case .object(let dict):
                let type = dict["type"]?.stringValue
                if type == "Image" {
                    appendImageURL(dict["source"]?.stringValue)
                } else if type == "Video" {
                    appendImageURL(dict["poster"]?.stringValue)
                    appendVideoURL(dict["source"]?.stringValue)
                }
                collectBackgroundMedia(from: dict)
                var skipping: Set<String> = type == "Image"
                    ? ["source", "background", "backgroundImage"]
                    : (type == "Video" ? ["source", "poster", "background", "backgroundImage"] : ["background", "backgroundImage"])
                if deferSecondaryCarouselPages,
                   type == "Carousel",
                   let items = dict["children"]?.arrayValue,
                   !items.isEmpty {
                    let initialIndex = Self.initialCarouselPageIndex(in: dict, pageCount: items.count)
                    collect(from: items[initialIndex])
                    for (idx, page) in items.enumerated() where idx != initialIndex {
                        deferredItems.append(.json(page))
                    }
                    skipping.insert("children")
                }
                collectNestedObjects(from: dict, skipping: skipping)
            case .array(let items):
                for item in items {
                    collect(from: item)
                }
            default:
                break
            }
        }

        private static func initialCarouselPageIndex(in dict: [String: JSONValue], pageCount: Int) -> Int {
            guard pageCount > 0 else { return 0 }
            let raw = dict["defaultPage"]?.intValue ?? 0
            return max(0, min(pageCount - 1, raw))
        }

        private func orderedKeys(of dict: [String: JSONValue]) -> [String] {
            var keys: [String] = []
            keys.reserveCapacity(dict.count)
            if dict["cases"] != nil { keys.append("cases") }
            if dict["default"] != nil { keys.append("default") }
            for key in dict.keys.sorted() where key != "cases" && key != "default" {
                keys.append(key)
            }
            return keys
        }

        private mutating func appendImageURL(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  url.scheme?.lowercased() != "data",
                  ScreenImageValidation.isAllowedImageURL(url, allowInsecureLocalhost: allowInsecureLocalhost),
                  !ScreenImageValidation.isRejectedGIF(url: url),
                  seenImages.insert(url).inserted else {
                return
            }
            imageURLs.append(url)
        }

        private mutating func appendVideoURL(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  ScreenVideoCache.isAllowedVideoURL(url, allowInsecureLocalhost: allowInsecureLocalhost),
                  seenVideos.insert(url).inserted else {
                return
            }
            videoURLs.append(url)
        }
    }
}
