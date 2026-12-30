import Foundation

/// Content-addressed disk LRU cache (`screens-cas/<jsonSha256>.json`) with atomic writes,
/// SHA-256 verification on read, and bounded byte/count eviction.
public actor ScreenPackDiskCache {
    public static let defaultMaxBytes = 16 * 1024 * 1024
    public static let defaultMaxPacks = 64
    private static let indexFilename = "index.json"

    private struct IndexEntry: Codable, Sendable {
        let sizeBytes: Int
        var lastAccessSeq: UInt64
        var lastAccessUnixMs: Int64
    }

    private struct IndexFile: Codable, Sendable {
        var nextSeq: UInt64
        var entries: [String: IndexEntry]
    }

    private let directory: URL
    private let maxBytes: Int
    private let maxPacks: Int
    private let nowProvider: @Sendable () -> TimeInterval
    private var index: IndexFile?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        directory: URL,
        maxBytes: Int = ScreenPackDiskCache.defaultMaxBytes,
        maxPacks: Int = ScreenPackDiskCache.defaultMaxPacks,
        nowProvider: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.directory = directory
        self.maxBytes = max(1, maxBytes)
        self.maxPacks = max(1, maxPacks)
        self.nowProvider = nowProvider
    }

    /// Loads and SHA-256 verifies a cached JSON pack. Corrupt or tampered entries are evicted cleanly.
    public func load(jsonSha256: String) -> Data? {
        guard ScreenHex.isLowercaseHex(jsonSha256, count: 64) else {
            return nil
        }
        var currentIndex = loadIndexIfNeeded()
        let url = fileURL(for: jsonSha256)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if currentIndex.entries.removeValue(forKey: jsonSha256) != nil {
                persistIndex(currentIndex)
            }
            return nil
        }
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        guard ScreenHex.sha256Hex(data) == jsonSha256 else {
            try? FileManager.default.removeItem(at: url)
            currentIndex.entries.removeValue(forKey: jsonSha256)
            persistIndex(currentIndex)
            return nil
        }

        currentIndex.nextSeq += 1
        currentIndex.entries[jsonSha256] = IndexEntry(
            sizeBytes: data.count,
            lastAccessSeq: currentIndex.nextSeq,
            lastAccessUnixMs: currentUnixMs()
        )
        persistIndex(currentIndex)
        return data
    }

    /// Atomically persists a verified JSON pack and enforces bounded LRU eviction.
    /// Entries in `protectedHashes` are never evicted; throws if capacity cannot be met without evicting them.
    public func store(jsonData: Data, jsonSha256: String, protectedHashes: Set<String> = []) throws {
        guard ScreenHex.isLowercaseHex(jsonSha256, count: 64) else {
            throw ScreenError.failed("Invalid pack SHA-256 digest.")
        }
        guard ScreenHex.sha256Hex(jsonData) == jsonSha256 else {
            throw ScreenError.failed("Pack JSON SHA-256 mismatch before cache write.")
        }

        try ScreenStorageNamespace.ensureNoBackupDirectory(directory)
        var currentIndex = loadIndexIfNeeded()
        let nextSeq = currentIndex.nextSeq + 1
        var projectedEntries = currentIndex.entries
        projectedEntries[jsonSha256] = IndexEntry(
            sizeBytes: jsonData.count,
            lastAccessSeq: nextSeq,
            lastAccessUnixMs: currentUnixMs()
        )

        var totalBytes = projectedEntries.values.reduce(0) { $0 + $1.sizeBytes }
        var toEvict: [String] = []
        if projectedEntries.count > maxPacks || totalBytes > maxBytes {
            let protected = protectedHashes.union([jsonSha256])
            let sortedCandidates = projectedEntries
                .filter { !protected.contains($0.key) }
                .sorted { $0.value.lastAccessSeq < $1.value.lastAccessSeq }

            for (hash, entry) in sortedCandidates {
                guard projectedEntries.count - toEvict.count > maxPacks || totalBytes > maxBytes else {
                    break
                }
                toEvict.append(hash)
                totalBytes -= entry.sizeBytes
            }

            let hasProtectedInCache = projectedEntries.keys.contains { $0 != jsonSha256 && protectedHashes.contains($0) }
            if hasProtectedInCache && (projectedEntries.count - toEvict.count > maxPacks || totalBytes > maxBytes) {
                throw ScreenError.failed("Pack cache capacity cannot be satisfied without evicting protected packs.")
            }
        }

        let destination = fileURL(for: jsonSha256)
        try writeAtomically(jsonData, to: destination)

        for hash in toEvict {
            try? FileManager.default.removeItem(at: fileURL(for: hash))
            projectedEntries.removeValue(forKey: hash)
        }
        currentIndex.nextSeq = nextSeq
        currentIndex.entries = projectedEntries
        persistIndex(currentIndex)
    }

    public func contains(jsonSha256: String) -> Bool {
        guard ScreenHex.isLowercaseHex(jsonSha256, count: 64) else { return false }
        return FileManager.default.fileExists(atPath: fileURL(for: jsonSha256).path)
    }

    public func remove(jsonSha256: String) {
        guard ScreenHex.isLowercaseHex(jsonSha256, count: 64) else { return }
        var currentIndex = loadIndexIfNeeded()
        try? FileManager.default.removeItem(at: fileURL(for: jsonSha256))
        currentIndex.entries.removeValue(forKey: jsonSha256)
        persistIndex(currentIndex)
    }

    public func currentEntryCount() -> Int {
        loadIndexIfNeeded().entries.count
    }

    public func currentTotalBytes() -> Int {
        loadIndexIfNeeded().entries.values.reduce(0) { $0 + $1.sizeBytes }
    }

    public func clearAll() {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
        index = IndexFile(nextSeq: 0, entries: [:])
    }

    // MARK: - Internal

    private func fileURL(for jsonSha256: String) -> URL {
        directory.appendingPathComponent("\(jsonSha256).json", isDirectory: false)
    }

    private var indexURL: URL {
        directory.appendingPathComponent(Self.indexFilename, isDirectory: false)
    }

    private func currentUnixMs() -> Int64 {
        Int64(max(0, nowProvider() * 1000))
    }

    private func loadIndexIfNeeded() -> IndexFile {
        if let index { return index }
        if let raw = try? Data(contentsOf: indexURL),
           let decoded = try? decoder.decode(IndexFile.self, from: raw) {
            let validEntries = decoded.entries.filter { ScreenHex.isLowercaseHex($0.key, count: 64) }
            let clean = IndexFile(nextSeq: decoded.nextSeq, entries: validEntries)
            index = clean
            return clean
        }
        let rebuilt = rebuildIndexFromDisk()
        index = rebuilt
        return rebuilt
    }

    private func rebuildIndexFromDisk() -> IndexFile {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            return IndexFile(nextSeq: 0, entries: [:])
        }

        var items: [(hash: String, size: Int, mtimeMs: Int64)] = []
        for file in files where file.pathExtension == "json" && file.lastPathComponent != Self.indexFilename {
            let hash = file.deletingPathExtension().lastPathComponent
            guard ScreenHex.isLowercaseHex(hash, count: 64) else { continue }
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let mtimeMs = Int64(max(0, (values?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000))
            items.append((hash, size, mtimeMs))
        }
        items.sort { $0.mtimeMs < $1.mtimeMs }

        var seq: UInt64 = 0
        var entries: [String: IndexEntry] = [:]
        for item in items {
            seq += 1
            entries[item.hash] = IndexEntry(sizeBytes: item.size, lastAccessSeq: seq, lastAccessUnixMs: item.mtimeMs)
        }
        return IndexFile(nextSeq: seq, entries: entries)
    }

    private func persistIndex(_ updated: IndexFile) {
        index = updated
        guard let encoded = try? encoder.encode(updated) else { return }
        do {
            try ScreenStorageNamespace.ensureNoBackupDirectory(directory)
            try writeAtomically(encoded, to: indexURL)
        } catch {
            // Best-effort index write; disk packs remain recoverable via rebuildIndexFromDisk().
        }
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        let tempURL = directory.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: false)
        do {
            try data.write(to: tempURL, options: ScreenStorageNamespace.protectedWriteOptions)
            if Darwin.rename(tempURL.path, destination.path) != 0 {
                let errnoCode = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw POSIXError(POSIXErrorCode(rawValue: errnoCode) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
