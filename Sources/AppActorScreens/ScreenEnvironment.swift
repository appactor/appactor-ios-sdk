import Foundation
import os
@_spi(AppActorScreens) import AppActor

/// RAII handle that unregisters a live `AppActorScreens` reset handler when its owning actor deallocates.
final class ScreensResetRegistration: Sendable {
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

/// Isolated screen delivery environment.
public enum ScreenEnvironment: String, Codable, Sendable, CaseIterable {
    case production
    case sandbox
    case preview

    /// Whether this environment maps to a server catalog manifest (`production` / `sandbox`).
    public var supportsCatalogManifest: Bool {
        self == .production || self == .sandbox
    }
}

/// Shared error contract for screen manifest loading, pack fetching, preview resolution, and presentation.
public enum ScreenError: Error, Sendable, Equatable {
    case notConfigured
    case timeout
    case skipped(reason: String)
    case alreadyPresented
    case noPresenter
    case failed(String)
}

/// Origin of a verified screen pack payload.
public enum ScreenDeliverySource: String, Codable, Sendable, Equatable {
    case cache
    case network
    case offlineFallback
    case preview
}

/// Verified, integrity-checked compiled screen JSON pack ready for rendering.
public struct ScreenPackResult: Sendable, Equatable {
    public let environment: ScreenEnvironment
    public let source: ScreenDeliverySource
    public let screenRowId: String
    public let screenKey: String?
    public let buildId: String
    public let revisionId: String
    public let revisionNumber: Int
    public let language: String
    public let direction: TextDirection
    public let jsonData: Data
    public let jsonSha256: String
    public let manifestGeneration: Int?
    public let needsRefresh: Bool

    public init(
        environment: ScreenEnvironment,
        source: ScreenDeliverySource,
        screenRowId: String,
        screenKey: String?,
        buildId: String,
        revisionId: String,
        revisionNumber: Int,
        language: String,
        direction: TextDirection,
        jsonData: Data,
        jsonSha256: String,
        manifestGeneration: Int? = nil,
        needsRefresh: Bool = false
    ) {
        self.environment = environment
        self.source = source
        self.screenRowId = screenRowId
        self.screenKey = screenKey
        self.buildId = buildId
        self.revisionId = revisionId
        self.revisionNumber = revisionNumber
        self.language = language
        self.direction = direction
        self.jsonData = jsonData
        self.jsonSha256 = jsonSha256
        self.manifestGeneration = manifestGeneration
        self.needsRefresh = needsRefresh
    }
}

/// Namespaced, backup-excluded disk storage paths scoped to `(sha256(apiKey), environment)`.
public struct ScreenStorageNamespace: Sendable, Equatable {
    public let apiKeySha256: String
    public let environment: ScreenEnvironment
    public let rootDirectory: URL

    public var manifestFileURL: URL {
        rootDirectory.appendingPathComponent("manifest.json", isDirectory: false)
    }

    public var blockedRevisionsFileURL: URL {
        rootDirectory.appendingPathComponent("blocked-revisions.json", isDirectory: false)
    }

    public var casDirectoryURL: URL {
        rootDirectory.appendingPathComponent("screens-cas", isDirectory: true)
    }

    public var assignmentsFileURL: URL {
        rootDirectory.appendingPathComponent("assignments.json", isDirectory: false)
    }

    public var frequencyFileURL: URL {
        rootDirectory.appendingPathComponent("frequency.json", isDirectory: false)
    }

    public var telemetryQueueFileURL: URL {
        rootDirectory.appendingPathComponent("telemetry-queue.json", isDirectory: false)
    }

    public init(baseDirectory: URL, apiKey: String, environment: ScreenEnvironment) {
        self.apiKeySha256 = ScreenHex.sha256Hex(Data(apiKey.utf8))
        self.environment = environment
        self.rootDirectory = baseDirectory
            .appendingPathComponent(self.apiKeySha256, isDirectory: true)
            .appendingPathComponent(environment.rawValue, isDirectory: true)
    }

    public init(baseDirectory: URL, apiKeySha256: String, environment: ScreenEnvironment) {
        self.apiKeySha256 = apiKeySha256
        self.environment = environment
        self.rootDirectory = baseDirectory
            .appendingPathComponent(apiKeySha256, isDirectory: true)
            .appendingPathComponent(environment.rawValue, isDirectory: true)
    }

    public static var defaultBaseDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("appactor/screens", isDirectory: true)
    }

    /// Creates a directory (with intermediates) and excludes it from device backups.
    static func ensureNoBackupDirectory(_ directory: URL) throws {
        var url = directory
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    static var protectedWriteOptions: Data.WritingOptions {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    /// Writes `data` atomically into `destination` within a backup-excluded `rootDirectory`.
    static func writeAtomically(_ data: Data, to destination: URL, in rootDirectory: URL, tempPrefix: String) throws {
        try ensureNoBackupDirectory(rootDirectory)
        let tempURL = rootDirectory.appendingPathComponent("\(tempPrefix)\(UUID().uuidString)", isDirectory: false)
        do {
            try data.write(to: tempURL, options: protectedWriteOptions)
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
