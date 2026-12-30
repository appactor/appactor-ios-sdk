import Foundation

/// Thread-safe, project-scoped store for the core device `installId`.
///
/// Persists a lowercase UUIDv4 at
/// `<baseDirectory>/projects/<apiKeyHash>/install_id` with
/// `URLResourceValues.isExcludedFromBackup = true` on both the project
/// directory and file. Deliberately independent from `appUserId` and
/// `integrationInstallId` so it survives `logIn()`, `logOut()`, anonymous
/// resets, and `reset()`.
@_spi(AppActorScreens)
public final class AppActorInstallIdStore: @unchecked Sendable {

    private let directoryURL: URL
    private let fileURL: URL
    private let lock = NSLock()
    private var cachedInstallId: String?

    public init(
        apiKey: String,
        baseDirectory: URL? = nil
    ) {
        let root = baseDirectory ?? AppActorAtomicJSONQueueStore.defaultDirectory
        let scope = AppActorCacheResource.apiKeyHash(apiKey)
        self.directoryURL = root
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(scope, isDirectory: true)
        self.fileURL = self.directoryURL.appendingPathComponent("install_id", isDirectory: false)
    }

    /// Returns the persisted lowercase UUIDv4 `installId`, creating and persisting
    /// one with backup exclusion if missing or invalid.
    public var installId: String {
        lock.lock()
        defer { lock.unlock() }

        if let cachedInstallId {
            return cachedInstallId
        }

        if let existing = readExistingInstallId() {
            excludeFromBackup(directoryURL)
            excludeFromBackup(fileURL)
            cachedInstallId = existing
            return existing
        }

        let generated = UUID().uuidString.lowercased()
        persist(generated)
        cachedInstallId = generated
        return generated
    }

    private func readExistingInstallId() -> String? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let raw = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              let uuid = UUID(uuidString: raw) else {
            return nil
        }
        return uuid.uuidString.lowercased()
    }

    private func persist(_ id: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directoryURL.path
        )
        let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let writeOptions: Data.WritingOptions = .atomic
        #endif
        excludeFromBackup(directoryURL)
        do {
            try Data(id.utf8).write(to: fileURL, options: writeOptions)
            excludeFromBackup(fileURL)
        } catch {
            Log.storage.error("Core installId disk write failed: \(error.localizedDescription)")
        }
    }

    private func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            Log.storage.warn("Could not exclude core installId path from backup")
        }
    }
}
