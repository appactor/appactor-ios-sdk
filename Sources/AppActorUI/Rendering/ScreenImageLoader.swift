import SwiftUI
import CoreGraphics
import ImageIO
import Foundation
import AppActorScreens

// MARK: - Static Image Validation & Off-Main-Thread ImageIO Downsampling (ZERO GIF)

enum ScreenImageValidation {
    static let maxImageBytes = 12 * 1024 * 1024
    static let maxDataURIBase64Length = ((maxImageBytes + 2) / 3) * 4

    private static let gif87a: [UInt8] = [0x47, 0x49, 0x46, 0x38, 0x37, 0x61] // "GIF87a"
    private static let gif89a: [UInt8] = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61] // "GIF89a"
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]
    private static let riffSignature: [UInt8] = [0x52, 0x49, 0x46, 0x46] // "RIFF"
    private static let webpSignature: [UInt8] = [0x57, 0x45, 0x42, 0x50] // "WEBP"

    /// Strictly rejects GIF images by URL extension, HTTP `Content-Type`, `data:` MIME header, or magic bytes.
    static func isRejectedGIF(url: URL? = nil, mimeType: String? = nil, data: Data? = nil) -> Bool {
        if let url {
            let lower = url.absoluteString.lowercased()
            if lower.hasPrefix("data:image/gif") {
                return true
            }
            if url.pathExtension.lowercased() == "gif" {
                return true
            }
        }
        if let mimeType {
            let base = mimeType.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
            if base == "image/gif" {
                return true
            }
        }
        if let data, data.count >= 6 {
            let header = Array(data.prefix(6))
            if header == gif87a || header == gif89a {
                return true
            }
        }
        return false
    }

    /// Returns true only for static PNG, JPEG, or WebP magic bytes.
    static func isSupportedStaticFormat(data: Data) -> Bool {
        if isRejectedGIF(data: data) {
            return false
        }
        if data.count >= 8 && Array(data.prefix(8)) == pngSignature {
            return true
        }
        if data.count >= 3 && Array(data.prefix(3)) == jpegSignature {
            return true
        }
        if data.count >= 12 {
            let bytes = Array(data.prefix(12))
            if Array(bytes[0..<4]) == riffSignature && Array(bytes[8..<12]) == webpSignature {
                return true
            }
        }
        return false
    }

    /// Computes bounded target thumbnail max pixel size from logical points and display scale.
    static func targetMaxPixelSize(pointSize: CGSize, scale: CGFloat) -> Int {
        let safeScale = (scale.isFinite && scale > 0) ? scale : 2.0
        let w = pointSize.width.isFinite ? max(0, pointSize.width) : 0
        let h = pointSize.height.isFinite ? max(0, pointSize.height) : 0
        let largestPoint = max(w, h)
        if largestPoint <= 0 {
            return 1024
        }
        let pixels = Int(ceil(largestPoint * safeScale))
        return max(1, min(4096, pixels))
    }

    /// Decodes and downsamples static PNG/JPEG/WebP data via `ImageIO` without allocating full bitmap frames.
    static func downsampleImage(data: Data, maxPixelSize: Int) -> CGImage? {
        guard isSupportedStaticFormat(data: data) else {
            return nil
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Allows `data:` URIs, `https:` URLs with a host, and loopback `http:` only when `allowInsecureLocalhost` is true.
    static func isAllowedImageURL(_ url: URL, allowInsecureLocalhost: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "data" {
            return true
        }
        if scheme == "https" {
            return url.host != nil
        }
        if allowInsecureLocalhost, scheme == "http", let host = url.host?.lowercased() {
            return host == "127.0.0.1" || host == "localhost" || host == "::1"
        }
        return false
    }

    /// Parses static `data:image/(png|jpeg|webp);base64,...` URIs while rejecting `image/gif`, oversized payloads, and unknown types.
    static func decodeStaticDataURI(_ url: URL) -> Data? {
        let raw = url.absoluteString
        guard raw.prefix(5).lowercased() == "data:",
              let comma = raw.firstIndex(of: ",") else {
            return nil
        }
        let meta = raw[raw.index(raw.startIndex, offsetBy: 5)..<comma].lowercased()
        let mime = meta.split(separator: ";").first.map(String.init) ?? ""
        guard mime == "image/png" || mime == "image/jpeg" || mime == "image/webp",
              meta.contains(";base64") else {
            return nil
        }
        let payload = raw[raw.index(after: comma)...]
        guard payload.utf8.count <= maxDataURIBase64Length,
              let data = Data(base64Encoded: String(payload), options: .ignoreUnknownCharacters),
              data.count <= maxImageBytes,
              isSupportedStaticFormat(data: data) else {
            return nil
        }
        return data
    }
}

// MARK: - Bounded Image Downloader (Hard 12 MB Cap + Redirect & MIME Validation)

private final class BoundedImageDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let allowInsecureLocalhost: Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var rejected = false
    private var finished = false
    private var continuation: CheckedContinuation<Data?, Never>?
    private var task: URLSessionDataTask?
    private var finalResponse: URLResponse?

    init(maxBytes: Int, allowInsecureLocalhost: Bool) {
        self.maxBytes = maxBytes
        self.allowInsecureLocalhost = allowInsecureLocalhost
    }

    func fetch(url: URL, session: URLSession) async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let dataTask = session.dataTask(with: url)
                lock.lock()
                self.continuation = continuation
                self.task = dataTask
                let alreadyCancelled = self.rejected || Task.isCancelled
                if alreadyCancelled {
                    self.rejected = true
                    self.finished = true
                    self.continuation = nil
                    self.task = nil
                } else {
                    dataTask.delegate = self
                }
                lock.unlock()

                if alreadyCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                dataTask.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        rejected = true
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
    }

    private func rejectAndCancel(_ task: URLSessionTask) {
        lock.lock()
        rejected = true
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        task.cancel()
    }

    private func finish(with data: Data?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        self.task = nil
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()

        cont?.resume(returning: data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let redirectURL = request.url,
              redirectURL.scheme?.lowercased() != "data",
              ScreenImageValidation.isAllowedImageURL(redirectURL, allowInsecureLocalhost: allowInsecureLocalhost),
              !ScreenImageValidation.isRejectedGIF(url: redirectURL) else {
            rejectAndCancel(task)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let finalURL = response.url,
           (finalURL.scheme?.lowercased() == "data"
            || !ScreenImageValidation.isAllowedImageURL(finalURL, allowInsecureLocalhost: allowInsecureLocalhost)
            || ScreenImageValidation.isRejectedGIF(url: finalURL)) {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse {
            guard (200..<300).contains(http.statusCode) else {
                rejectAndCancel(dataTask)
                completionHandler(.cancel)
                return
            }
            let headerMime = http.value(forHTTPHeaderField: "Content-Type")
            if ScreenImageValidation.isRejectedGIF(url: response.url, mimeType: headerMime)
                || ScreenImageValidation.isRejectedGIF(url: response.url, mimeType: http.mimeType) {
                rejectAndCancel(dataTask)
                completionHandler(.cancel)
                return
            }
        } else if ScreenImageValidation.isRejectedGIF(url: response.url, mimeType: response.mimeType) {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }

        if response.expectedContentLength > Int64(maxBytes) {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }

        lock.lock()
        finalResponse = response
        if response.expectedContentLength > 0 && response.expectedContentLength <= Int64(maxBytes) {
            buffer.reserveCapacity(Int(response.expectedContentLength))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if rejected {
            lock.unlock()
            return
        }
        if data.count > maxBytes - buffer.count {
            rejected = true
            buffer.removeAll(keepingCapacity: false)
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let isRejected = rejected
        let response = finalResponse
        let resultData = (!isRejected && error == nil) ? buffer : nil
        lock.unlock()

        guard let resultData, !resultData.isEmpty else {
            finish(with: nil)
            return
        }
        if ScreenImageValidation.isRejectedGIF(url: response?.url, mimeType: response?.mimeType, data: resultData) {
            finish(with: nil)
            return
        }
        finish(with: resultData)
    }
}

// MARK: - Dedicated Disk + Memory Cached Image Loader (Separate from ScreenRepository)

private final class CGImageBox: @unchecked Sendable {
    let image: CGImage
    let bucketedSize: Int
    let cost: Int

    init(_ image: CGImage, bucketedSize: Int) {
        self.image = image
        self.bucketedSize = bucketedSize
        self.cost = max(1, image.bytesPerRow * image.height)
    }
}

actor ScreenImageLoader {
    static let shared = ScreenImageLoader()

    struct SyncCacheHit: Sendable {
        let image: CGImage
        let exactOrLarger: Bool

        /// The URL can stay unchanged while layout requests a larger bitmap.
        func preferredImage(over current: CGImage?) -> CGImage {
            guard let current else { return image }
            return max(image.width, image.height) > max(current.width, current.height) ? image : current
        }
    }

    private struct InFlightEntry {
        let id: UUID
        var bucketedSize: Int
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
        var pendingWaiters: Set<UUID> = []
        var cancelledWaiters: Set<UUID> = []
    }

    private let session: URLSession
    private let allowInsecureLocalhost: Bool
    // Foundation's `NSCache` is explicitly thread-safe, enabling synchronous Frame-0 lookups from SwiftUI views.
    nonisolated(unsafe) private let memoryCache = NSCache<NSString, CGImageBox>()
    nonisolated(unsafe) private let latestByURLCache = NSCache<NSString, CGImageBox>()
    private var inFlight: [String: InFlightEntry] = [:]

    init(
        urlSession: URLSession? = nil,
        memoryCostLimit: Int = 64 * 1024 * 1024,
        diskCacheCapacity: Int = 100 * 1024 * 1024,
        allowInsecureLocalhost: Bool = false
    ) {
        self.allowInsecureLocalhost = allowInsecureLocalhost
        if let urlSession {
            self.session = urlSession
        } else {
            let config = URLSessionConfiguration.default
            config.requestCachePolicy = .useProtocolCachePolicy
            config.urlCache = URLCache(
                memoryCapacity: 20 * 1024 * 1024,
                diskCapacity: diskCacheCapacity,
                diskPath: "appactor-ui-image-cache"
            )
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: config)
        }
        self.memoryCache.totalCostLimit = memoryCostLimit
        self.latestByURLCache.totalCostLimit = memoryCostLimit
    }

    /// Synchronous, thread-safe RAM cache lookup for zero-flash Frame-0 rendering of preloaded images.
    /// Reuses an existing decoded image when its cached bucket is already >= requested size or when the
    /// source image was decoded at its full native resolution (smaller than its preload cap).
    nonisolated func cachedImageSync(for url: URL, maxPixelSize: Int) -> SyncCacheHit? {
        guard !ScreenImageValidation.isRejectedGIF(url: url) else { return nil }
        let bucketedSize = Self.bucketPixelSize(maxPixelSize)
        let cacheKey = "\(url.absoluteString)|\(bucketedSize)"
        if let exact = memoryCache.object(forKey: cacheKey as NSString) {
            return SyncCacheHit(image: exact.image, exactOrLarger: true)
        }
        if let latest = latestByURLCache.object(forKey: url.absoluteString as NSString) {
            let decodedMaxDim = max(latest.image.width, latest.image.height)
            let isSufficient = latest.bucketedSize >= bucketedSize || decodedMaxDim < latest.bucketedSize
            return SyncCacheHit(image: latest.image, exactOrLarger: isSufficient)
        }
        return nil
    }

    /// Loads a static PNG/JPEG/WebP image with memory cache, URLCache disk cache, deduplication, and ImageIO downsampling.
    /// Rejects GIFs by extension, redirect/final URL, HTTP MIME type, and magic bytes, enforcing a 12 MB cap.
    func loadImage(from url: URL, maxPixelSize: Int) async -> CGImage? {
        if Task.isCancelled || ScreenImageValidation.isRejectedGIF(url: url) {
            return nil
        }
        let urlKey = url.absoluteString
        let bucketedSize = Self.bucketPixelSize(maxPixelSize)
        // One transfer per URL. A larger waiter upgrades the decode target in place.
        let cacheKey = urlKey

        if let hit = cachedImageSync(for: url, maxPixelSize: maxPixelSize), hit.exactOrLarger {
            return hit.image
        }

        if var existing = inFlight[cacheKey] {
            existing.bucketedSize = max(existing.bucketedSize, bucketedSize)
            let waiterID = UUID()
            existing.pendingWaiters.insert(waiterID)
            inFlight[cacheKey] = existing
            return await awaitEntry(cacheKey: cacheKey, entryID: existing.id, waiterID: waiterID)
        }

        let session = self.session
        let allowInsecureLocalhost = self.allowInsecureLocalhost
        let entryID = UUID()
        let waiterID = UUID()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let bytes: Data?
            if Task.isCancelled {
                bytes = nil
            } else if url.scheme?.lowercased() == "data" {
                bytes = ScreenImageValidation.decodeStaticDataURI(url)
            } else if ScreenImageValidation.isAllowedImageURL(url, allowInsecureLocalhost: allowInsecureLocalhost) {
                let downloader = BoundedImageDownloader(
                    maxBytes: ScreenImageValidation.maxImageBytes,
                    allowInsecureLocalhost: allowInsecureLocalhost
                )
                bytes = await downloader.fetch(url: url, session: session)
            } else {
                bytes = nil
            }

            while !Task.isCancelled, let size = await self?.decodeSize(for: urlKey, id: entryID) {
                let image = bytes.flatMap { ScreenImageValidation.downsampleImage(data: $0, maxPixelSize: size) }
                // If the size changed during decoding, reuse these bytes before releasing waiters.
                if await self?.completeEntry(urlKey: urlKey, bucketedSize: size, entryID: entryID, image: image) != false {
                    break
                }
            }
        }

        inFlight[cacheKey] = InFlightEntry(
            id: entryID,
            bucketedSize: bucketedSize,
            task: task,
            waiters: [:],
            pendingWaiters: [waiterID],
            cancelledWaiters: []
        )
        return await awaitEntry(cacheKey: cacheKey, entryID: entryID, waiterID: waiterID)
    }

    private func decodeSize(for urlKey: String, id: UUID) -> Int? {
        guard let entry = inFlight[urlKey], entry.id == id else { return nil }
        return entry.bucketedSize
    }

    func prefetch(urls: [URL], maxConcurrency: Int = 4, maxPixelSize: Int = 1024) async {
        guard !urls.isEmpty, maxConcurrency > 0 else { return }
        var seen = Set<URL>()
        let uniqueURLs = urls.filter { seen.insert($0).inserted }
        guard !uniqueURLs.isEmpty else { return }

        let limit = min(max(1, maxConcurrency), uniqueURLs.count)
        var nextIndex = 0
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<limit {
                if Task.isCancelled { break }
                let url = uniqueURLs[nextIndex]
                nextIndex += 1
                group.addTask {
                    _ = await self.loadImage(from: url, maxPixelSize: maxPixelSize)
                }
            }
            while await group.next() != nil {
                if Task.isCancelled {
                    group.cancelAll()
                    continue
                }
                guard nextIndex < uniqueURLs.count else { continue }
                let url = uniqueURLs[nextIndex]
                nextIndex += 1
                group.addTask {
                    _ = await self.loadImage(from: url, maxPixelSize: maxPixelSize)
                }
            }
        }
    }

    func clearMemoryCache() {
        memoryCache.removeAllObjects()
        latestByURLCache.removeAllObjects()
    }

    private func awaitEntry(cacheKey: String, entryID: UUID, waiterID: UUID) async -> CGImage? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                registerWaiter(for: cacheKey, entryID: entryID, waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(for: cacheKey, entryID: entryID, waiterID: waiterID) }
        }
    }

    private func registerWaiter(
        for cacheKey: String,
        entryID: UUID,
        waiterID: UUID,
        continuation: CheckedContinuation<CGImage?, Never>
    ) {
        guard var entry = inFlight[cacheKey], entry.id == entryID else {
            if Task.isCancelled {
                continuation.resume(returning: nil)
            } else {
                continuation.resume(returning: latestByURLCache.object(forKey: cacheKey as NSString)?.image)
            }
            return
        }
        entry.pendingWaiters.remove(waiterID)
        let wasCancelled = entry.cancelledWaiters.remove(waiterID) != nil || Task.isCancelled
        if wasCancelled {
            if entry.waiters.isEmpty && entry.pendingWaiters.isEmpty {
                inFlight.removeValue(forKey: cacheKey)
                entry.task.cancel()
            } else {
                inFlight[cacheKey] = entry
            }
            continuation.resume(returning: nil)
            return
        }
        entry.waiters[waiterID] = continuation
        inFlight[cacheKey] = entry
    }

    private func cancelWaiter(for cacheKey: String, entryID: UUID, waiterID: UUID) {
        guard var entry = inFlight[cacheKey], entry.id == entryID else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            if entry.waiters.isEmpty && entry.pendingWaiters.isEmpty {
                inFlight.removeValue(forKey: cacheKey)
                entry.task.cancel()
            } else {
                inFlight[cacheKey] = entry
            }
            continuation.resume(returning: nil)
            return
        }
        if entry.pendingWaiters.remove(waiterID) != nil {
            entry.cancelledWaiters.insert(waiterID)
            if entry.waiters.isEmpty && entry.pendingWaiters.isEmpty {
                inFlight.removeValue(forKey: cacheKey)
                entry.task.cancel()
            } else {
                inFlight[cacheKey] = entry
            }
        }
    }

    private func completeEntry(urlKey: String, bucketedSize: Int, entryID: UUID, image: CGImage?) -> Bool {
        guard let entry = inFlight[urlKey], entry.id == entryID else { return true }
        guard entry.bucketedSize == bucketedSize else { return false }
        inFlight.removeValue(forKey: urlKey)
        let cacheKey = "\(urlKey)|\(bucketedSize)"
        if let image {
            let box = CGImageBox(image, bucketedSize: bucketedSize)
            if memoryCache.object(forKey: cacheKey as NSString) == nil {
                memoryCache.setObject(box, forKey: cacheKey as NSString, cost: box.cost)
            }
            let existingLatest = latestByURLCache.object(forKey: urlKey as NSString)
            if existingLatest == nil || bucketedSize >= (existingLatest?.bucketedSize ?? 0) {
                latestByURLCache.setObject(box, forKey: urlKey as NSString, cost: box.cost)
            }
        }
        for continuation in entry.waiters.values {
            continuation.resume(returning: image)
        }
        return true
    }

    private static func bucketPixelSize(_ raw: Int) -> Int {
        let clamped = max(64, min(4096, raw))
        return ((clamped + 63) / 64) * 64
    }
}

// MARK: - Physical Focal Point Crop Math (CSS `object-position: x*100% y*100%`)

enum ScreenImagePositionMath {
    struct Placement: Sendable, Equatable {
        let size: CGSize
        let origin: CGPoint
        let center: CGPoint
    }

    /// Computes exact physical (non-RTL-flipped) frame placement for CSS `object-position: x*100% y*100%`.
    static func placement(
        imageSize: CGSize,
        boxSize: CGSize,
        focalX: Double,
        focalY: Double,
        contentMode: String = "cover"
    ) -> Placement? {
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              boxSize.width.isFinite, boxSize.height.isFinite,
              boxSize.width > 0, boxSize.height > 0,
              focalX.isFinite, focalY.isFinite else {
            return nil
        }
        let x = CGFloat(min(1.0, max(0.0, focalX)))
        let y = CGFloat(min(1.0, max(0.0, focalY)))
        let scaleX = boxSize.width / imageSize.width
        let scaleY = boxSize.height / imageSize.height
        let scale = contentMode == "contain" ? min(scaleX, scaleY) : max(scaleX, scaleY)
        let scaledW = imageSize.width * scale
        let scaledH = imageSize.height * scale
        let originX = x * (boxSize.width - scaledW)
        let originY = y * (boxSize.height - scaledH)
        return Placement(
            size: CGSize(width: scaledW, height: scaledH),
            origin: CGPoint(x: originX, y: originY),
            center: CGPoint(x: originX + scaledW / 2.0, y: originY + scaledH / 2.0)
        )
    }
}

// MARK: - SwiftUI Image & Background Image Views

struct ScreenAsyncStaticImage<Placeholder: View>: View {
    let urlString: String?
    let contentMode: String
    let position: ScreenImagePosition
    let targetPointSize: CGSize
    let loader: ScreenImageLoader
    let accessibilityLabel: String?
    let preserveIntrinsicSizeWhenCover: Bool
    private let placeholder: () -> Placeholder

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: CGImage?
    @State private var loadedURLString: String?
    @State private var didFail = false

    init(
        urlString: String?,
        contentMode: String = "cover",
        position: ScreenImagePosition = .center,
        targetPointSize: CGSize = .zero,
        loader: ScreenImageLoader = .shared,
        accessibilityLabel: String? = nil,
        preserveIntrinsicSizeWhenCover: Bool = false,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.urlString = urlString
        self.contentMode = contentMode
        self.position = position
        self.targetPointSize = targetPointSize
        self.loader = loader
        self.accessibilityLabel = accessibilityLabel
        self.preserveIntrinsicSizeWhenCover = preserveIntrinsicSizeWhenCover
        self.placeholder = placeholder
    }

    var body: some View {
        let maxPx = ScreenImageValidation.targetMaxPixelSize(pointSize: targetPointSize, scale: displayScale)
        let parsedURL = urlString.flatMap(URL.init(string:))
        let syncHit = parsedURL.flatMap { loader.cachedImageSync(for: $0, maxPixelSize: maxPx) }
        let current = loadedURLString == urlString ? loadedImage : nil
        let displayedImage = syncHit?.preferredImage(over: current) ?? current
        let requestKey = "\(urlString ?? "")|\(maxPx)"

        Group {
            if let cgImage = displayedImage {
                let swiftUIImage: Image = {
                    if let accessibilityLabel, !accessibilityLabel.isEmpty {
                        return Image(cgImage, scale: max(1, displayScale), label: Text(accessibilityLabel))
                    }
                    return Image(decorative: cgImage, scale: max(1, displayScale))
                }()
                applyFit(swiftUIImage.resizable(), cgImage: cgImage)
            } else {
                placeholder()
            }
        }
        .task(id: requestKey) {
            didFail = false
            guard let urlString, let url = URL(string: urlString) else {
                loadedImage = nil
                loadedURLString = nil
                didFail = true
                return
            }
            if ScreenImageValidation.isRejectedGIF(url: url) {
                loadedImage = nil
                loadedURLString = nil
                didFail = true
                return
            }
            if let hit = loader.cachedImageSync(for: url, maxPixelSize: maxPx) {
                let preferred = hit.preferredImage(over: loadedURLString == urlString ? loadedImage : nil)
                if loadedImage !== preferred || loadedURLString != urlString {
                    loadedImage = preferred
                    loadedURLString = urlString
                }
                if hit.exactOrLarger {
                    didFail = false
                    return
                }
            }
            let result = await loader.loadImage(from: url, maxPixelSize: maxPx)
            if !Task.isCancelled {
                if let result {
                    loadedImage = result
                    loadedURLString = urlString
                    didFail = false
                } else {
                    if loadedURLString != urlString && loader.cachedImageSync(for: url, maxPixelSize: maxPx) == nil {
                        loadedImage = nil
                        loadedURLString = nil
                    }
                    didFail = true
                }
            }
        }
        .modifier(ImageAccessibilityModifier(label: accessibilityLabel))
    }

    @ViewBuilder
    private func applyFit(_ image: Image, cgImage: CGImage) -> some View {
        switch contentMode {
        case "contain":
            if preserveIntrinsicSizeWhenCover {
                image
                    .aspectRatio(contentMode: .fit)
            } else {
                switch position {
                case .preset(let name):
                    image
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: Self.alignment(for: name))
                case .focalPoint(let x, let y):
                    GeometryReader { proxy in
                        if let placement = ScreenImagePositionMath.placement(
                            imageSize: CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)),
                            boxSize: proxy.size,
                            focalX: x,
                            focalY: y,
                            contentMode: "contain"
                        ) {
                            image
                                .frame(width: placement.size.width, height: placement.size.height)
                                .position(x: placement.center.x, y: placement.center.y)
                        } else {
                            image
                                .aspectRatio(contentMode: .fit)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                    }
                    .environment(\.layoutDirection, .leftToRight)
                    .clipped()
                }
            }
        case "stretch":
            image
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        default: // "cover"
            if preserveIntrinsicSizeWhenCover {
                image
                    .aspectRatio(contentMode: .fit)
                    .clipped()
            } else {
                switch position {
                case .preset(let name):
                    Color.clear
                        .overlay(alignment: Self.alignment(for: name)) {
                            image.aspectRatio(contentMode: .fill)
                        }
                        .clipped()
                case .focalPoint(let x, let y):
                    GeometryReader { proxy in
                        if let placement = ScreenImagePositionMath.placement(
                            imageSize: CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)),
                            boxSize: proxy.size,
                            focalX: x,
                            focalY: y,
                            contentMode: "cover"
                        ) {
                            image
                                .frame(width: placement.size.width, height: placement.size.height)
                                .position(x: placement.center.x, y: placement.center.y)
                        } else {
                            image
                                .aspectRatio(contentMode: .fill)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                    }
                    .environment(\.layoutDirection, .leftToRight)
                    .clipped()
                }
            }
        }
    }

    static func alignment(for position: String) -> Alignment {
        switch position {
        case "top": return .top
        case "bottom": return .bottom
        case "leading": return .leading
        case "trailing": return .trailing
        default: return .center
        }
    }
}

struct ScreenImageView: View {
    let node: ScreenNode
    @State private var measuredSize: CGSize = .zero
    @Environment(\.screenStretchedHorizontally) private var stretchedHorizontally
    @Environment(\.screenStretchedVertically) private var stretchedVertically

    init(node: ScreenNode) {
        self.node = node
    }

    static func shouldPreserveIntrinsicSize(
        style: ScreenSurfaceStyle,
        stretchedVertically: Bool,
        stretchedHorizontally: Bool = false
    ) -> Bool {
        guard style.aspectRatio == nil else { return false }
        let hasWidth = style.width != nil || style.fillsWidth || stretchedHorizontally
        let hasHeight = style.height != nil || style.fillsHeight || stretchedVertically
        return !(hasWidth && hasHeight)
    }

    var body: some View {
        let style = ScreenSurfaceStyle.parse(from: node)
        let source = node.string("source")
        let contentMode = node.string("contentMode") ?? "cover"
        let position = ScreenImagePosition.parse(from: node.properties["position"])
        let label = node.string("accessibilityLabel")
        let hintSize = CGSize(
            width: style.width ?? measuredSize.width,
            height: style.height ?? measuredSize.height
        )

        ScreenAsyncStaticImage(
            urlString: source,
            contentMode: contentMode,
            position: position,
            targetPointSize: hintSize,
            accessibilityLabel: label,
            preserveIntrinsicSizeWhenCover: Self.shouldPreserveIntrinsicSize(
                style: style,
                stretchedVertically: stretchedVertically,
                stretchedHorizontally: stretchedHorizontally
            )
        ) {
            ScreenImagePlaceholderView()
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { measuredSize = proxy.size }
                    .onChange(of: proxy.size) { newSize in measuredSize = newSize }
            }
        }
        .screenSurface(style, sizeBeforePadding: true)
    }
}

struct ScreenImagePlaceholderView: View {
    var body: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            Image(systemName: "photo")
                .font(.title3)
                .foregroundColor(.secondary.opacity(0.6))
        }
        .accessibilityHidden(true)
    }
}

private struct ImageAccessibilityModifier: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label, !label.isEmpty {
            content
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isImage)
        } else {
            content.accessibilityHidden(true)
        }
    }
}
