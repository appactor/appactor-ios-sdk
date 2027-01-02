import Foundation

private final class ScreenFontTransport: NSObject, URLSessionTaskDelegate {
    static let shared = ScreenFontTransport()
    private let session: URLSession

    override init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.httpMaximumConnectionsPerHost = 3
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config)
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func fetch(_ asset: ScreenFontAsset) async throws -> Data {
        var request = URLRequest(url: asset.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (stream, response) = try await session.bytes(for: request, delegate: self)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == asset.url,
              http.mimeType == "font/" + asset.format || http.mimeType == "application/octet-stream",
              http.expectedContentLength == -1 || http.expectedContentLength == asset.bytes,
              http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity" == "identity"
        else { throw URLError(.badServerResponse) }
        var data = Data(capacity: asset.bytes)
        for try await byte in stream {
            guard data.count < asset.bytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}

/// Only verified bytes are shared by digest. Family lookup stays local to a presentation.
actor ScreenFontLoader {
    static let shared = ScreenFontLoader()
    private let directory: URL?
    private let fetch: @Sendable (ScreenFontAsset) async throws -> Data
    private struct Download {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<ScreenFontFace?, Never>]
    }

    private var pending: [ScreenFontAsset: Download] = [:]
    private var recent: [ScreenFontFace] = []
    private let memoryLimit = 20 * 1024 * 1024
    // Session-local recency avoids reading filesystem timestamps.
    private var diskOrder: [String] = []
    private let diskLimit = 40 * 1024 * 1024

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("com.appactor.screen-fonts", isDirectory: true),
         fetch: @escaping @Sendable (ScreenFontAsset) async throws -> Data = {
             try await ScreenFontTransport.shared.fetch($0)
         }) {
        self.directory = directory
        self.fetch = fetch
    }

    func cachedFaces(_ assets: [ScreenFontAsset]) -> [ScreenFontFace] {
        let wanted = Set(assets)
        return recent.filter { wanted.contains($0.asset) }
    }

    func load(
        _ assets: [ScreenFontAsset],
        onFace: (@MainActor @Sendable (ScreenFontFace) -> Void)? = nil
    ) async -> ScreenFontSet {
        var faces: [ScreenFontFace] = []
        let cached = Set(recent.map(\.asset))
        let ordered = assets.filter { cached.contains($0) } + assets.filter { !cached.contains($0) }
        await withTaskGroup(of: ScreenFontFace?.self) { group in
            var iterator = ordered.makeIterator()
            for _ in 0..<3 {
                if let asset = iterator.next() { group.addTask { await self.face(asset) } }
            }
            for await face in group {
                if let face {
                    faces.append(face)
                    if !Task.isCancelled { await onFace?(face) }
                }
                if !Task.isCancelled, let asset = iterator.next() {
                    group.addTask { await self.face(asset) }
                }
            }
        }
        return ScreenFontSet(assets: assets, faces: faces)
    }

    private func face(_ asset: ScreenFontAsset) async -> ScreenFontFace? {
        guard !Task.isCancelled else { return nil }
        if let index = recent.firstIndex(where: { $0.asset == asset }) {
            let cached = recent.remove(at: index)
            recent.append(cached)
            markRecent(asset.sha256)
            return cached
        }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if pending[asset] != nil {
                    pending[asset]?.waiters[waiter] = continuation
                } else {
                    let id = UUID()
                    let task = Task {
                        let result = await resolve(asset)
                        finish(asset, id: id, result: result)
                    }
                    pending[asset] = Download(id: id, task: task, waiters: [waiter: continuation])
                }
            }
        } onCancel: {
            Task { await self.cancel(asset, waiter: waiter) }
        }
    }

    private func cancel(_ asset: ScreenFontAsset, waiter: UUID) {
        guard let continuation = pending[asset]?.waiters.removeValue(forKey: waiter) else { return }
        if pending[asset]?.waiters.isEmpty == true {
            pending.removeValue(forKey: asset)?.task.cancel()
        }
        continuation.resume(returning: nil)
    }

    private func finish(_ asset: ScreenFontAsset, id: UUID, result: ScreenFontFace?) {
        // A cancelled transfer can finish after a new request for the same face.
        guard let download = pending[asset], download.id == id else { return }
        pending[asset] = nil
        if let result {
            recent.append(result)
            while recent.count > 32 || recent.reduce(0, { $0 + $1.asset.bytes }) > memoryLimit {
                recent.removeFirst()
            }
        }
        for waiter in download.waiters.values { waiter.resume(returning: result) }
    }

    private func resolve(_ asset: ScreenFontAsset) async -> ScreenFontFace? {
        let path = directory?.appendingPathComponent(asset.sha256)
        let fm = FileManager.default
        if let path, let info = try? path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           info.isRegularFile == true, info.fileSize == asset.bytes,
           let data = try? Data(contentsOf: path), let face = ScreenFontFace(asset, data: data) {
            markRecent(asset.sha256)
            return face
        }
        if let path, (try? path.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            try? fm.removeItem(at: path)
        }
        guard !Task.isCancelled, let data = try? await fetch(asset), !Task.isCancelled,
              let face = ScreenFontFace(asset, data: data) else { return nil }
        if let directory, let path {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: path, options: .atomic)
                markRecent(asset.sha256)
                trim(directory)
            } catch {
                // Persistence is optional, the verified in-memory face is still usable.
            }
        }
        return face
    }

    private func markRecent(_ name: String) {
        diskOrder.removeAll { $0 == name }
        diskOrder.append(name)
        if diskOrder.count > 128 { diskOrder.removeFirst() }
    }

    private func trim(_ directory: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var total = 0
        var items: [(url: URL, rank: Int, bytes: Int)] = []
        for file in files where file.lastPathComponent.count == 64 {
            guard let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true,
                  let size = info.fileSize else { continue }
            total += size
            items.append((file, diskOrder.firstIndex(of: file.lastPathComponent) ?? -1, size))
        }
        var count = items.count
        for item in items.sorted(by: { $0.rank < $1.rank }) {
            guard total > diskLimit || count > 128 else { break }
            if (try? fm.removeItem(at: item.url)) != nil {
                total -= item.bytes
                count -= 1
            }
        }
    }
}
