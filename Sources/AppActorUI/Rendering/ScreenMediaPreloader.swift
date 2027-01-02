@_spi(AppActorScreens) import AppActor
import Foundation
import AppActorScreens

// MARK: - Media Preloader

enum ScreenMediaPreloader {
    struct EntryMediaURLs: Equatable, Sendable {
        let imageURLs: [URL]
        let videoURLs: [URL]
    }

    struct FlowMediaPlan: Equatable, Sendable {
        /// Entry screen backgrounds, shared images and the page selected by the initial flow state.
        let firstPaintImageURLs: [URL]
        /// Remaining Screen 0 Carousel pages (`1+`), deduplicated against `firstPaintImageURLs`.
        let entrySecondaryImageURLs: [URL]
        /// Screens `1..N` images in strict flow order, deduplicated against Screen 0.
        let trailingImageURLs: [URL]
        /// All flow videos in strict screen order (`Screen 0 -> Screen 1 -> ... -> Screen N`).
        let videoURLs: [URL]
        /// Prefix lengths after collecting the first two logical pages, including shared backgrounds.
        let priorityImageCount: Int
        let priorityVideoCount: Int
        var fonts: [ScreenFontAsset] = []
        var priorityFontCount = 0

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
            videoURLs: [],
            priorityImageCount: 0,
            priorityVideoCount: 0
        )
    }

    static let defaultWarmupDeadline: TimeInterval = 15.0
    static let maxImageConcurrency = 6
    static let maxVideoConcurrency = 3
    private static let preloadImageMaxPixelSize = 2048

    /// Extracts media URLs from the flow's entry screen.
    static func extractEntryScreenMedia(
        from flow: ResolvedFlow,
        allowInsecureLocalhost: Bool = false
    ) -> EntryMediaURLs {
        guard let entryScreen = flow.screens.first(where: { $0.id == flow.entry }) ?? flow.screens.first else {
            return EntryMediaURLs(imageURLs: [], videoURLs: [])
        }
        var collector = MediaCollector(allowInsecureLocalhost: allowInsecureLocalhost, initialState: flow.state)
        collectScreenMedia(from: entryScreen, into: &collector)
        collector.drainDeferredCarouselPages()
        return EntryMediaURLs(imageURLs: collector.imageURLs, videoURLs: collector.videoURLs)
    }

    /// Collects each URL once, starting with the entry screen and its selected page.
    static func extractFlowMedia(
        from flow: ResolvedFlow,
        allowInsecureLocalhost: Bool = false
    ) -> FlowMediaPlan {
        guard let entryScreen = flow.screens.first(where: { $0.id == flow.entry }) ?? flow.screens.first else {
            return .empty
        }
        var collector = MediaCollector(allowInsecureLocalhost: allowInsecureLocalhost, initialState: flow.state)
        collectScreenMedia(from: entryScreen, into: &collector)
        let firstPaintImageCount = collector.imageURLs.count

        // A carousel step and a standalone screen each consume one page of the budget.
        let secondInEntry = collector.collectNextPage()
        var priorityImageCount = collector.imageURLs.count
        var priorityVideoCount = collector.videoURLs.count
        var priorityRequests = collector.fontRequests
        collector.drainDeferredCarouselPages()
        let entryImageCount = collector.imageURLs.count

        var needsSecond = !secondInEntry
        for screen in flow.screens where screen.id != entryScreen.id {
            collectScreenMedia(from: screen, into: &collector)
            if needsSecond {
                priorityImageCount = collector.imageURLs.count
                priorityVideoCount = collector.videoURLs.count
                priorityRequests = collector.fontRequests
                needsSecond = false
            }
            collector.drainDeferredCarouselPages()
        }

        let requests = collector.fontRequests
        let assets = ScreenFontAsset.referenced(in: flow, families: Set(requests.map(\.family)))
        var priority = Set<ScreenFontAsset>()
        var used = Set<ScreenFontAsset>()
        for request in requests {
            guard let face = request.best(in: assets) else { continue }
            used.insert(face)
            if priorityRequests.contains(request) { priority.insert(face) }
        }
        // Keep manifest order within each group. A variable face may serve several pages.
        let priorityFonts = assets.filter { priority.contains($0) }
        let laterFonts = assets.filter { used.contains($0) && !priority.contains($0) }
        return FlowMediaPlan(
            firstPaintImageURLs: Array(collector.imageURLs[0..<firstPaintImageCount]),
            entrySecondaryImageURLs: Array(collector.imageURLs[firstPaintImageCount..<entryImageCount]),
            trailingImageURLs: Array(collector.imageURLs[entryImageCount...]),
            videoURLs: collector.videoURLs,
            priorityImageCount: priorityImageCount,
            priorityVideoCount: priorityVideoCount,
            fonts: priorityFonts + laterFonts,
            priorityFontCount: priorityFonts.count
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
        fontLoader: ScreenFontLoader = .shared,
        onFont: (@MainActor @Sendable (ScreenFontFace) -> Void)? = nil,
        onContinuationStarted: (@MainActor (Task<Void, Never>) -> Void)? = nil
    ) async -> Task<Void, Never>? {
        let start = AppActorClock.monotonicSeconds()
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
            deadline: remainingBudget(deadline, since: start),
            fontLoader: fontLoader,
            onFont: onFont,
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
        fontLoader: ScreenFontLoader = .shared,
        onFont: (@MainActor @Sendable (ScreenFontFace) -> Void)? = nil,
        onContinuationStarted: (@MainActor (Task<Void, Never>) -> Void)? = nil
    ) async -> Task<Void, Never>? {
        guard !Task.isCancelled else { return nil }
        let start = AppActorClock.monotonicSeconds()
        let plan = extractFlowMedia(from: flow, allowInsecureLocalhost: allowInsecureLocalhost)
        let work = Work(plan, reduceMotion: reduceMotion)
        guard !work.images.isEmpty || !work.videos.isEmpty || !plan.fonts.isEmpty else { return nil }
        // A presentation joining an earlier preload may have no time left in the
        // shared budget. Install memory hits before racing the deadline.
        if let onFont, !plan.fonts.isEmpty {
            for face in await fontLoader.cachedFaces(plan.fonts) { await onFont(face) }
            guard !Task.isCancelled else { return nil }
        }
        let gate = CountdownGate(remaining: work.required + (plan.priorityFontCount > 0 ? 1 : 0))
        let continuationTask = Task<Void, Never>(priority: .userInitiated) {
            // Wait for first-page fonts within the same deadline as images/videos.
            // Later faces must never delay the initial screen.
            async let media: Void = work.run(imageLoader: imageLoader, videoCache: videoCache, priority: .high, gate: gate)
            if plan.priorityFontCount > 0 {
                _ = await fontLoader.load(Array(plan.fonts.prefix(plan.priorityFontCount)), onFace: onFont)
                await gate.signalOne()
            }
            if !Task.isCancelled && plan.fonts.count > plan.priorityFontCount {
                _ = await fontLoader.load(Array(plan.fonts.dropFirst(plan.priorityFontCount)), onFace: onFont)
            }
            await media
            await gate.finishAll()
        }
        await onContinuationStarted?(continuationTask)

        let budget = remainingBudget(deadline, since: start)
        // Only race the waiter against the clock. A timeout must leave downloads alive.
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await gate.wait() }
                group.addTask { try? await Task.sleep(for: .seconds(budget), clock: .continuous) }
                _ = await group.next()
                group.cancelAll()
            }
        } onCancel: {
            continuationTask.cancel()
        }
        return continuationTask
    }

    static func remainingBudget(
        _ deadline: TimeInterval?,
        since start: TimeInterval,
        mediaStart: TimeInterval? = nil
    ) -> TimeInterval {
        let now = AppActorClock.monotonicSeconds()
        let ownBudget = (deadline ?? defaultWarmupDeadline) - max(0, now - start)
        let sharedBudget = defaultWarmupDeadline - max(0, now - (mediaStart ?? start))
        return max(0, min(ownBudget, sharedBudget))
    }

    static func warmFlowAllMedia(
        flow: ResolvedFlow,
        imageLoader: ScreenImageLoader,
        videoCache: ScreenVideoCache,
        reduceMotion: Bool,
        allowInsecureLocalhost: Bool,
        priority: ScreenVideoCache.Priority
    ) async {
        let plan = extractFlowMedia(from: flow, allowInsecureLocalhost: allowInsecureLocalhost)
        async let fonts = ScreenFontLoader.shared.load(plan.fonts)
        await Work(plan, reduceMotion: reduceMotion).run(
            imageLoader: imageLoader, videoCache: videoCache, priority: priority
        )
        _ = await fonts
    }

    private struct Work: Sendable {
        let images: [URL]
        let videos: [URL]
        let requiredImages: Int
        let requiredVideos: Int
        var required: Int { requiredImages + requiredVideos }

        init(_ plan: FlowMediaPlan, reduceMotion: Bool) {
            images = plan.entryImageURLs + plan.trailingImageURLs
            videos = reduceMotion ? [] : plan.videoURLs
            requiredImages = plan.priorityImageCount
            requiredVideos = reduceMotion ? 0 : plan.priorityVideoCount
        }

        func run(
            imageLoader: ScreenImageLoader,
            videoCache: ScreenVideoCache,
            priority: ScreenVideoCache.Priority,
            gate: CountdownGate? = nil
        ) async {
            // Reserve independent slots for the first two pages and one later video.
            // Refill released slots immediately. Later assets never count toward the gate.
            let imageSlots = min(maxImageConcurrency, requiredImages)
            let videoSlots = min(maxVideoConcurrency, requiredVideos + 1, videos.count)
            let width = required == 0 ? maxVideoConcurrency : imageSlots + videoSlots
            await withTaskGroup(of: (video: Bool, required: Bool).self) { group in
                var activeImages = 0
                var activeVideos = 0
                var imageIndex = 0
                var videoIndex = 0
                while !Task.isCancelled {
                    while activeImages + activeVideos < width {
                        let canStartVideo = activeVideos < maxVideoConcurrency && videoIndex < videos.count
                        let canStartImage = activeImages < maxImageConcurrency && imageIndex < images.count
                        if canStartVideo && (videoIndex < videoSlots || !canStartImage) {
                            let url = videos[videoIndex]
                            let critical = videoIndex < requiredVideos
                            group.addTask(priority: critical && priority == .high ? .userInitiated : .utility) {
                                _ = await videoCache.prefetch(url: url, priority: priority)
                                return (true, critical)
                            }
                            activeVideos += 1
                            videoIndex += 1
                        } else if canStartImage {
                            let url = images[imageIndex]
                            let critical = imageIndex < requiredImages
                            group.addTask(priority: critical && priority == .high ? .userInitiated : .utility) {
                                _ = await imageLoader.loadImage(from: url, maxPixelSize: preloadImageMaxPixelSize)
                                return (false, critical)
                            }
                            activeImages += 1
                            imageIndex += 1
                        } else {
                            break
                        }
                    }
                    guard let finished = await group.next() else { break }
                    if finished.video { activeVideos -= 1 } else { activeImages -= 1 }
                    if finished.required { await gate?.signalOne() }
                }
            }
        }
    }

    private static func collectScreenMedia(from screen: ResolvedScreen, into collector: inout MediaCollector) {
        if let header = screen.header {
            if let title = header.title?.objectValue { collector.collectNestedObjects(from: title) }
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
        private let initialNumbers: [String: Double]
        private var deferredItems: ArraySlice<DeferredItem> = []
        var imageURLs: [URL] = []
        var videoURLs: [URL] = []
        var fontRequests = Set<ScreenFontRequest>()
        private var seenImages: Set<URL> = []
        private var seenVideos: Set<URL> = []

        init(allowInsecureLocalhost: Bool, initialState: [StateVarDeclaration]) {
            initialNumbers = initialState.reduce(into: [:]) { numbers, declaration in
                numbers[declaration.name] = declaration.defaultValue.numberValue
            }
            self.allowInsecureLocalhost = allowInsecureLocalhost
        }

        mutating func collectNextPage() -> Bool {
            guard let item = deferredItems.popFirst() else { return false }
            switch item {
            case .node(let node): collect(from: node)
            case .json(let value): collect(from: value)
            }
            return true
        }

        mutating func drainDeferredCarouselPages() {
            while collectNextPage() {}
        }

        mutating func collect(from node: ScreenNode) {
            if node.type == "Image" {
                appendImageURL(node.properties["source"]?.stringValue)
            } else if node.type == "Video" {
                appendVideoURL(node.properties["source"]?.stringValue)
            }
            collectBackgroundMedia(from: node.properties)

            if let child = node.childNode {
                collect(from: child)
            }
            if let children = node.children, !children.isEmpty {
                if node.type == "Carousel" {
                    let first = scheduleCarousel(node.properties, pages: children, wrap: DeferredItem.node)
                    collect(from: first)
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

        mutating func collectNestedObjects(
            from dict: [String: JSONValue], skipping: Set<String> = [], defaultWeight: Int = 400
        ) {
            if let family = dict["fontFamily"]?.stringValue {
                let weight = dict["fontWeight"]?.intValue ?? defaultWeight
                let italic = dict["italic"]?.boolValue ?? false
                // RichText uses the base face for metrics and inherits missing span attributes.
                fontRequests.insert(ScreenFontRequest(family: family, weight: weight, italic: italic))
                for span in dict["spans"]?.arrayValue ?? [] {
                    guard let attributes = span.objectValue else { continue }
                    fontRequests.insert(ScreenFontRequest(
                        family: family,
                        weight: attributes["fontWeight"]?.intValue ?? weight,
                        italic: attributes["italic"]?.boolValue ?? italic
                    ))
                }
            }
            if let family = dict["titleFontFamily"]?.stringValue {
                let weight = dict["titleFontWeight"]?.intValue ?? 600
                fontRequests.insert(ScreenFontRequest(family: family, weight: weight, italic: false))
            }
            for key in orderedKeys(of: dict) where !skipping.contains(key) {
                if let value = dict[key] {
                    // Tabs bar.title defaults to semibold.
                    collect(from: value, defaultWeight: key == "title" ? 600 : 400)
                }
            }
        }

        private mutating func collect(from value: JSONValue, defaultWeight: Int = 400) {
            switch value {
            case .object(let dict):
                let type = dict["type"]?.stringValue
                if type == "Image" {
                    appendImageURL(dict["source"]?.stringValue)
                } else if type == "Video" {
                    appendVideoURL(dict["source"]?.stringValue)
                }
                collectBackgroundMedia(from: dict)
                var skipping: Set<String> = type == "Image"
                    ? ["source", "background", "backgroundImage"]
                    : (type == "Video" ? ["source", "poster", "background", "backgroundImage"] : ["background", "backgroundImage"])
                if type == "Carousel",
                   let items = dict["children"]?.arrayValue,
                   !items.isEmpty {
                    let first = scheduleCarousel(dict, pages: items, wrap: DeferredItem.json)
                    collect(from: first)
                    skipping.insert("children")
                }
                collectNestedObjects(from: dict, skipping: skipping, defaultWeight: defaultWeight)
            case .array(let items):
                for item in items {
                    collect(from: item)
                }
            default:
                break
            }
        }

        private mutating func scheduleCarousel<Page>(
            _ properties: [String: JSONValue], pages: [Page], wrap: (Page) -> DeferredItem
        ) -> Page {
            let value = properties["stateVar"]?.stringValue.flatMap { initialNumbers[$0] }
            let loop = properties["loop"]?.boolValue ?? false
            let start = ScreenCarouselMath.initialPage(value, count: pages.count, loop: loop)
            for index in (start + 1)..<pages.count {
                deferredItems.append(wrap(pages[index]))
            }
            // At the end of a non-looping carousel the nearest reachable page is behind us.
            for offset in 0..<start {
                let index = loop ? offset : start - offset - 1
                deferredItems.append(wrap(pages[index]))
            }
            return pages[start]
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
