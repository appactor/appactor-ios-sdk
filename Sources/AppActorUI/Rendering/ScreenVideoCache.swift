import CryptoKit
import Foundation

// MARK: - Video Disk Cache

actor ScreenVideoCache {
    static let shared = ScreenVideoCache()

    static let defaultMaxCacheBytes: Int64 = 75 * 1024 * 1024
    static let defaultMaxSingleFileBytes: Int64 = 15 * 1024 * 1024
    static let defaultMaxConcurrentDownloads = ScreenMediaPreloader.maxVideoConcurrency

    enum Priority: Sendable {
        case high
        case background
    }

    static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("appactor-ui-video-cache", isDirectory: true)
    }

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var isHighPriority: Bool
        var waiters: [UUID: CheckedContinuation<URL?, Never>] = [:]
        var pendingWaiters: Set<UUID> = []
        var cancelledWaiters: Set<UUID> = []
    }

    private struct SlotWaiter {
        let id: UUID
        let entryID: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let directory: URL
    private let session: URLSession
    private let maxCacheBytes: Int64
    private let maxSingleFileBytes: Int64
    private let maxConcurrentDownloads: Int
    private let allowInsecureLocalhost: Bool
    private let fileManager = FileManager.default

    private var backgroundHeadroomBytes: Int64 {
        (maxCacheBytes / 4) * 3 + ((maxCacheBytes % 4) * 3) / 4
    }

    private var pinCounts: [String: Int] = [:]
    private var activeTempFileNames: Set<String> = []
    private var inFlight: [String: InFlightEntry] = [:]
    private var activeDownloads = 0
    private var highWaitQueue: [SlotWaiter] = []
    private var backgroundWaitQueue: [SlotWaiter] = []

    init(
        directory: URL = ScreenVideoCache.defaultDirectory,
        urlSession: URLSession? = nil,
        maxCacheBytes: Int64 = ScreenVideoCache.defaultMaxCacheBytes,
        maxSingleFileBytes: Int64 = ScreenVideoCache.defaultMaxSingleFileBytes,
        maxConcurrentDownloads: Int = ScreenVideoCache.defaultMaxConcurrentDownloads,
        allowInsecureLocalhost: Bool = false
    ) {
        self.directory = directory
        self.maxCacheBytes = max(0, maxCacheBytes)
        self.maxSingleFileBytes = max(0, maxSingleFileBytes)
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.allowInsecureLocalhost = allowInsecureLocalhost
        if let urlSession {
            self.session = urlSession
        } else {
            let config = URLSessionConfiguration.default
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: config)
        }
    }

    /// Returns whether `url` is an allowed video URL.
    static func isAllowedVideoURL(_ url: URL, allowInsecureLocalhost: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return false
        }
        guard ScreenImageValidation.isAllowedImageURL(url, allowInsecureLocalhost: allowInsecureLocalhost) else {
            return false
        }
        return !ScreenImageValidation.isRejectedGIF(url: url)
    }

    static func cacheKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Returns the cached local file URL if present.
    func cachedFileURL(for remoteURL: URL) -> URL? {
        guard Self.isAllowedVideoURL(remoteURL, allowInsecureLocalhost: allowInsecureLocalhost) else {
            return nil
        }
        let key = Self.cacheKey(for: remoteURL)
        let targetURL = fileURL(forKey: key)
        guard let values = try? targetURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) > 0 else {
            return nil
        }
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: targetURL.path)
        return targetURL
    }

    /// Reserve the file before joining a download so another completion cannot evict it
    /// between the cache lookup and the player taking ownership.
    func acquirePlaybackFile(for url: URL) async -> URL? {
        guard !Task.isCancelled, Self.isAllowedVideoURL(url, allowInsecureLocalhost: allowInsecureLocalhost) else {
            return nil
        }
        pin(url)
        guard let file = await prefetch(url: url, priority: .high), !Task.isCancelled else {
            unpin(url)
            return nil
        }
        return file
    }

    /// Pins a video to prevent eviction while playing.
    func pin(_ remoteURL: URL) {
        let key = Self.cacheKey(for: remoteURL)
        pinCounts[key, default: 0] += 1
    }

    /// Releases a playback pin for `remoteURL`.
    func unpin(_ remoteURL: URL) {
        let key = Self.cacheKey(for: remoteURL)
        guard let count = pinCounts[key] else { return }
        if count <= 1 {
            pinCounts.removeValue(forKey: key)
        } else {
            pinCounts[key] = count - 1
        }
    }

    /// Downloads and caches a video URL.
    func prefetch(url: URL, priority: Priority = .high) async -> URL? {
        guard !Task.isCancelled,
              Self.isAllowedVideoURL(url, allowInsecureLocalhost: allowInsecureLocalhost) else {
            return nil
        }
        if let cached = cachedFileURL(for: url) {
            return cached
        }
        let key = Self.cacheKey(for: url)
        if var existing = inFlight[key] {
            if priority == .high && !existing.isHighPriority {
                existing.isHighPriority = true
                promoteWaiterIfQueued(entryID: existing.id)
            }
            let waiterID = UUID()
            existing.pendingWaiters.insert(waiterID)
            inFlight[key] = existing
            return await awaitEntry(key: key, entryID: existing.id, waiterID: waiterID, url: url)
        }
        if priority == .background && currentCachedVideoBytes() >= backgroundHeadroomBytes {
            return nil
        }

        let entryID = UUID()
        let waiterID = UUID()
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            guard let self else { return }
            let result = await self.runPooledDownload(url: url, key: key, entryID: entryID)
            await self.completeEntry(key: key, entryID: entryID, result: result)
        }
        inFlight[key] = InFlightEntry(
            id: entryID,
            task: task,
            isHighPriority: priority == .high,
            waiters: [:],
            pendingWaiters: [waiterID],
            cancelledWaiters: []
        )
        return await awaitEntry(key: key, entryID: entryID, waiterID: waiterID, url: url)
    }

    /// Removes a cached video entry.
    func remove(for remoteURL: URL) {
        let key = Self.cacheKey(for: remoteURL)
        let targetURL = fileURL(forKey: key)
        if fileManager.fileExists(atPath: targetURL.path) {
            try? fileManager.removeItem(at: targetURL)
        }
    }

    /// Clears all cached videos.
    func clear() {
        pinCounts.removeAll()
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasSuffix(".mp4") || (name.hasSuffix(".tmp") && !activeTempFileNames.contains(name)) {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    // MARK: - Downloads

    private func isEntryHighPriority(key: String, entryID: UUID) -> Bool {
        guard let entry = inFlight[key], entry.id == entryID else {
            return false
        }
        return entry.isHighPriority
    }

    private func promoteWaiterIfQueued(entryID: UUID) {
        guard let index = backgroundWaitQueue.firstIndex(where: { $0.entryID == entryID }) else {
            return
        }
        let waiter = backgroundWaitQueue.remove(at: index)
        highWaitQueue.append(waiter)
    }

    private func runPooledDownload(url: URL, key: String, entryID: UUID) async -> URL? {
        if !isEntryHighPriority(key: key, entryID: entryID)
            && currentCachedVideoBytes() >= backgroundHeadroomBytes {
            return nil
        }

        guard await acquireDownloadSlot(key: key, entryID: entryID) else { return nil }
        defer { releaseDownloadSlot() }

        if Task.isCancelled { return nil }
        if let cached = cachedFileURL(for: url) {
            return cached
        }
        if !isEntryHighPriority(key: key, entryID: entryID)
            && currentCachedVideoBytes() >= backgroundHeadroomBytes {
            return nil
        }
        guard ensureDirectoryExists() else { return nil }

        let tempName = "\(key).\(UUID().uuidString.lowercased()).tmp"
        let tempURL = directory.appendingPathComponent(tempName, isDirectory: false)
        activeTempFileNames.insert(tempName)
        defer {
            activeTempFileNames.remove(tempName)
            if fileManager.fileExists(atPath: tempURL.path) {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        let downloader = BoundedVideoDownloader(
            destinationURL: tempURL,
            maxBytes: maxSingleFileBytes,
            allowInsecureLocalhost: allowInsecureLocalhost
        )
        let succeeded = await downloader.fetch(url: url, session: session)
        guard succeeded, !Task.isCancelled else {
            return nil
        }

        let finalURL = fileURL(forKey: key)
        let tempSize = regularFileSize(at: tempURL)
        guard tempSize > 0, tempSize <= maxSingleFileBytes else {
            return nil
        }
        let isHigh = isEntryHighPriority(key: key, entryID: entryID)
        if !isHigh {
            let existingSize = regularFileSize(at: finalURL)
            let projectedBytes = currentCachedVideoBytes() - existingSize + tempSize
            if projectedBytes > maxCacheBytes {
                return nil
            }
        }
        guard commitTempFile(tempURL, to: finalURL) else {
            return nil
        }
        if isHigh {
            evictIfNeeded(excludingKeys: [key])
        }
        return finalURL
    }

    private func acquireDownloadSlot(key: String, entryID: UUID) async -> Bool {
        if Task.isCancelled { return false }
        if activeDownloads < maxConcurrentDownloads {
            activeDownloads += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if activeDownloads < maxConcurrentDownloads {
                    activeDownloads += 1
                    continuation.resume(returning: true)
                    return
                }
                let waiter = SlotWaiter(id: waiterID, entryID: entryID, continuation: continuation)
                if isEntryHighPriority(key: key, entryID: entryID) {
                    highWaitQueue.append(waiter)
                } else {
                    backgroundWaitQueue.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(id: waiterID) }
        }
    }

    private func cancelSlotWaiter(id: UUID) {
        if let index = highWaitQueue.firstIndex(where: { $0.id == id }) {
            let waiter = highWaitQueue.remove(at: index)
            waiter.continuation.resume(returning: false)
            return
        }
        if let index = backgroundWaitQueue.firstIndex(where: { $0.id == id }) {
            let waiter = backgroundWaitQueue.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }

    private func releaseDownloadSlot() {
        // Transfer slot directly to the next waiter.
        if !highWaitQueue.isEmpty {
            let next = highWaitQueue.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        if !backgroundWaitQueue.isEmpty {
            let next = backgroundWaitQueue.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        activeDownloads = max(0, activeDownloads - 1)
    }

    private func awaitEntry(key: String, entryID: UUID, waiterID: UUID, url: URL) async -> URL? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
                registerWaiter(for: key, entryID: entryID, waiterID: waiterID, url: url, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(for: key, entryID: entryID, waiterID: waiterID) }
        }
    }

    private func registerWaiter(
        for key: String,
        entryID: UUID,
        waiterID: UUID,
        url: URL,
        continuation: CheckedContinuation<URL?, Never>
    ) {
        guard var entry = inFlight[key], entry.id == entryID else {
            if Task.isCancelled {
                continuation.resume(returning: nil)
            } else {
                continuation.resume(returning: cachedFileURL(for: url))
            }
            return
        }
        entry.pendingWaiters.remove(waiterID)
        let wasCancelled = entry.cancelledWaiters.remove(waiterID) != nil || Task.isCancelled
        if wasCancelled {
            if entry.waiters.isEmpty && entry.pendingWaiters.isEmpty {
                inFlight.removeValue(forKey: key)
                entry.task.cancel()
            } else {
                inFlight[key] = entry
            }
            continuation.resume(returning: nil)
            return
        }
        entry.waiters[waiterID] = continuation
        inFlight[key] = entry
    }

    private func cancelWaiter(for key: String, entryID: UUID, waiterID: UUID) {
        guard var entry = inFlight[key], entry.id == entryID else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            if entry.waiters.isEmpty && entry.pendingWaiters.isEmpty {
                inFlight.removeValue(forKey: key)
                entry.task.cancel()
            } else {
                inFlight[key] = entry
            }
            continuation.resume(returning: nil)
            return
        }
        if entry.pendingWaiters.remove(waiterID) != nil {
            entry.cancelledWaiters.insert(waiterID)
            if entry.waiters.isEmpty && entry.pendingWaiters.isEmpty {
                inFlight.removeValue(forKey: key)
                entry.task.cancel()
            } else {
                inFlight[key] = entry
            }
        }
    }

    private func completeEntry(key: String, entryID: UUID, result: URL?) {
        guard inFlight[key]?.id == entryID,
              let entry = inFlight.removeValue(forKey: key) else {
            return
        }
        for continuation in entry.waiters.values {
            continuation.resume(returning: result)
        }
    }

    // MARK: - Disk Storage

    private func fileURL(forKey key: String) -> URL {
        directory.appendingPathComponent("\(key).mp4", isDirectory: false)
    }

    private func regularFileSize(at url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return 0
        }
        return Int64(values.fileSize ?? 0)
    }

    private func currentCachedVideoBytes() -> Int64 {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for entry in entries where entry.lastPathComponent.hasSuffix(".mp4") {
            total += regularFileSize(at: entry)
        }
        return total
    }

    private func ensureDirectoryExists() -> Bool {
        if fileManager.fileExists(atPath: directory.path) {
            return true
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    private func commitTempFile(_ tempURL: URL, to finalURL: URL) -> Bool {
        guard let values = try? tempURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size > 0,
              Int64(size) <= maxSingleFileBytes else {
            return false
        }
        do {
            if fileManager.fileExists(atPath: finalURL.path) {
                _ = try fileManager.replaceItemAt(finalURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: finalURL)
            }
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
            return true
        } catch {
            return false
        }
    }

    private func evictIfNeeded(excludingKeys: Set<String>) {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct Candidate {
            let url: URL
            let key: String
            let size: Int64
            let modificationDate: Date
        }

        var totalBytes: Int64 = 0
        var candidates: [Candidate] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasSuffix(".tmp") {
                if !activeTempFileNames.contains(name) {
                    try? fileManager.removeItem(at: entry)
                }
                continue
            }
            guard name.hasSuffix(".mp4"),
                  let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else {
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            totalBytes += size
            let key = String(name.dropLast(4))
            candidates.append(
                Candidate(
                    url: entry,
                    key: key,
                    size: size,
                    modificationDate: values.contentModificationDate ?? .distantPast
                )
            )
        }

        guard totalBytes > maxCacheBytes else { return }
        candidates.sort {
            if $0.modificationDate != $1.modificationDate {
                return $0.modificationDate < $1.modificationDate
            }
            return $0.key < $1.key
        }

        for candidate in candidates {
            if totalBytes <= maxCacheBytes { break }
            if excludingKeys.contains(candidate.key) || (pinCounts[candidate.key] ?? 0) > 0 {
                continue
            }
            if (try? fileManager.removeItem(at: candidate.url)) != nil {
                totalBytes -= candidate.size
            }
        }
    }
}

// MARK: - Video Downloader

private final class BoundedVideoDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let ftypMagic = Data("ftyp".utf8)
    private static let allowedMIMETypes: Set<String> = ["video/mp4", "application/octet-stream"]

    private let destinationURL: URL
    private let maxBytes: Int64
    private let allowInsecureLocalhost: Bool
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var headerBytes = Data()
    private var bytesWritten: Int64 = 0
    private var rejected = false
    private var finished = false
    private var continuation: CheckedContinuation<Bool, Never>?
    private var task: URLSessionDataTask?

    init(destinationURL: URL, maxBytes: Int64, allowInsecureLocalhost: Bool) {
        self.destinationURL = destinationURL
        self.maxBytes = maxBytes
        self.allowInsecureLocalhost = allowInsecureLocalhost
    }

    func fetch(url: URL, session: URLSession) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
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
                    removeTempFile()
                    continuation.resume(returning: false)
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
        let handle = fileHandle
        fileHandle = nil
        let activeTask = task
        lock.unlock()
        try? handle?.close()
        removeTempFile()
        activeTask?.cancel()
    }

    private func rejectAndCancel(_ task: URLSessionTask) {
        lock.lock()
        rejected = true
        let handle = fileHandle
        fileHandle = nil
        lock.unlock()
        try? handle?.close()
        removeTempFile()
        task.cancel()
    }

    private func removeTempFile() {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
    }

    private func finish(success: Bool) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let handle = fileHandle
        fileHandle = nil
        let cont = continuation
        continuation = nil
        task = nil
        lock.unlock()

        try? handle?.close()
        if !success {
            removeTempFile()
        }
        cont?.resume(returning: success)
    }

    private static func hasValidMP4Header(_ bytes: Data) -> Bool {
        bytes.count >= 8 && bytes.dropFirst(4).prefix(4).elementsEqual(ftypMagic)
    }

    private static func isAllowedContentType(_ headerValue: String?) -> Bool {
        guard let headerValue else { return true }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let base = trimmed.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return allowedMIMETypes.contains(base)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let redirectURL = request.url,
              ScreenVideoCache.isAllowedVideoURL(redirectURL, allowInsecureLocalhost: allowInsecureLocalhost) else {
            rejectAndCancel(task)
            completionHandler(nil)
            return
        }
        if response.url?.scheme?.lowercased() == "https", redirectURL.scheme?.lowercased() == "http" {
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
           !ScreenVideoCache.isAllowedVideoURL(finalURL, allowInsecureLocalhost: allowInsecureLocalhost) {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }
        let headerContentType = http.value(forHTTPHeaderField: "Content-Type")
        if !Self.isAllowedContentType(headerContentType)
            || ScreenImageValidation.isRejectedGIF(url: response.url, mimeType: headerContentType)
            || ScreenImageValidation.isRejectedGIF(url: response.url, mimeType: http.mimeType) {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > maxBytes {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }

        let created = FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        guard created, let handle = try? FileHandle(forWritingTo: destinationURL) else {
            rejectAndCancel(dataTask)
            completionHandler(.cancel)
            return
        }

        lock.lock()
        if rejected {
            lock.unlock()
            try? handle.close()
            removeTempFile()
            completionHandler(.cancel)
            return
        }
        fileHandle = handle
        headerBytes.removeAll(keepingCapacity: true)
        bytesWritten = 0
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var shouldCancel = false
        var handleToClose: FileHandle?

        lock.lock()
        if rejected {
            lock.unlock()
            return
        }
        guard let handle = fileHandle else {
            rejected = true
            shouldCancel = true
            lock.unlock()
            removeTempFile()
            dataTask.cancel()
            return
        }
        if Int64(data.count) > maxBytes - bytesWritten {
            rejected = true
            handleToClose = handle
            fileHandle = nil
            shouldCancel = true
        } else {
            if headerBytes.count < 8 {
                let needed = 8 - headerBytes.count
                headerBytes.append(contentsOf: data.prefix(needed))
                if headerBytes.count == 8 && !Self.hasValidMP4Header(headerBytes) {
                    rejected = true
                    handleToClose = handle
                    fileHandle = nil
                    shouldCancel = true
                }
            }
            if !shouldCancel {
                do {
                    try handle.write(contentsOf: data)
                    bytesWritten += Int64(data.count)
                } catch {
                    rejected = true
                    handleToClose = handle
                    fileHandle = nil
                    shouldCancel = true
                }
            }
        }
        lock.unlock()

        if shouldCancel {
            try? handleToClose?.close()
            removeTempFile()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let ok = !rejected && error == nil && bytesWritten > 0 && Self.hasValidMP4Header(headerBytes)
        lock.unlock()
        finish(success: ok)
    }
}
