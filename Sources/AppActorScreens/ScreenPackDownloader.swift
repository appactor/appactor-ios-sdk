import Foundation
import os

/// Shared compatibility and artifact validation rules used by both CDN pack downloads and offline v2 packs.
enum ScreenCompatibilityValidator {
    static let maxPackJSONBytes = 512 * 1024
    static let maxPackGzipBytes = 256 * 1024
    static let defaultSupportedCapabilities: Set<String> = ["motion@1"]

    private static let r2KeyRegex = try! NSRegularExpression(
        pattern: #"^packs/v1/[0-9a-f]{32}/[0-9a-f]{64}\.json\.gz$"#
    )

    /// Validates that `r2Key` matches the exact opaque content-addressed pack key format (no path traversal).
    static func isValidR2Key(_ key: String) -> Bool {
        let range = NSRange(key.startIndex..<key.endIndex, in: key)
        return r2KeyRegex.firstMatch(in: key, options: [], range: range) != nil
    }

    /// Validates `packBaseUrl`: HTTPS only (or `http://127.0.0.1` / `http://localhost` when explicitly allowed),
    /// rejecting userinfo, `?query`, and `#fragment`.
    static func validatePackBaseURL(_ raw: String, allowInsecureLocalhost: Bool) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil else {
            return nil
        }

        if scheme == "https" {
            return components.url
        }
        if allowInsecureLocalhost, scheme == "http", (host == "127.0.0.1" || host == "localhost") {
            return components.url
        }
        return nil
    }

    /// Constructs the validated pack URL by appending each validated path segment of `r2Key`.
    static func buildPackURL(baseURL: String, r2Key: String, allowInsecureLocalhost: Bool) -> URL? {
        guard let validatedBase = validatePackBaseURL(baseURL, allowInsecureLocalhost: allowInsecureLocalhost),
              isValidR2Key(r2Key) else {
            return nil
        }
        guard var components = URLComponents(url: validatedBase, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let existingPath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = existingPath + "/" + r2Key
        return components.url
    }

    /// Strict 3-part numeric semver comparison (`major.minor.patch`).
    static func isMinSdkVersionSatisfied(minSdkVersion: String, currentSdkVersion: String) -> Bool {
        guard let minParts = parseSemver3(minSdkVersion),
              let currentParts = parseSemver3(currentSdkVersion) else {
            return false
        }
        if minParts.major != currentParts.major { return minParts.major < currentParts.major }
        if minParts.minor != currentParts.minor { return minParts.minor < currentParts.minor }
        return minParts.patch <= currentParts.patch
    }

    static func areCapabilitiesSupported(_ capabilities: [String], supported: Set<String>) -> Bool {
        capabilities.allSatisfy { supported.contains($0) }
    }

    static func verifyArtifactMetadata(_ artifact: ScreenBuildArtifact) -> Bool {
        isValidR2Key(artifact.r2Key)
            && ScreenHex.isLowercaseHex(artifact.jsonSha256, count: 64)
            && ScreenHex.isLowercaseHex(artifact.gzipSha256, count: 64)
            && artifact.gzipBytes > 0
            && artifact.gzipBytes <= maxPackGzipBytes
            && artifact.jsonBytes > 0
            && artifact.jsonBytes <= maxPackJSONBytes
    }

    static func verifyGzippedPackBytes(
        _ gzipBytes: Data,
        expectedGzipBytes: Int,
        expectedGzipSha256: String,
        expectedJSONBytes: Int,
        expectedJSONSha256: String,
        maxGzipLimit: Int = maxPackGzipBytes
    ) throws -> Data {
        guard gzipBytes.count <= maxGzipLimit else {
            throw ScreenError.failed("Pack gzip payload exceeds size limit.")
        }
        guard gzipBytes.count == expectedGzipBytes else {
            throw ScreenError.failed("Pack gzip byte length mismatch.")
        }
        guard ScreenHex.sha256Hex(gzipBytes) == expectedGzipSha256 else {
            throw ScreenError.failed("Pack gzip SHA-256 mismatch.")
        }
        let decompressed: Data
        do {
            decompressed = try ScreenGzip.decompress(gzipBytes, maxOutputBytes: maxPackJSONBytes)
        } catch let error as ScreenGzipError {
            throw ScreenError.failed("Pack gzip decompression failed: \(error).")
        }
        guard decompressed.count == expectedJSONBytes else {
            throw ScreenError.failed("Pack JSON byte length mismatch.")
        }
        guard ScreenHex.sha256Hex(decompressed) == expectedJSONSha256 else {
            throw ScreenError.failed("Pack JSON SHA-256 mismatch.")
        }
        return decompressed
    }

    private static func parseSemver3(_ raw: String) -> (major: Int, minor: Int, patch: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(part) else {
                return nil
            }
            nums.append(value)
        }
        return (nums[0], nums[1], nums[2])
    }
}

/// Streaming HTTP downloader with redirect blocking and a hard wire-byte cap that cancels immediately on overflow.
final class BoundedHTTPDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct HTTPStatusError: LocalizedError {
        let statusCode: Int
        let resourceName: String
        var errorDescription: String? { "Request for \(resourceName) failed with HTTP \(statusCode)." }
    }

    private let maxBytes: Int
    private let allowedStatusCodes: Set<Int>
    private let resourceName: String
    private let lock = OSAllocatedUnfairLock(initialState: TransferState())

    private struct TransferState {
        var buffer = Data()
        var response: HTTPURLResponse?
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var didFinish = false
        var overflowed = false
    }

    private init(maxBytes: Int, allowedStatusCodes: Set<Int>, resourceName: String) {
        self.maxBytes = maxBytes
        self.allowedStatusCodes = allowedStatusCodes
        self.resourceName = resourceName
    }

    static func fetch(
        url: URL,
        configuration: URLSessionConfiguration,
        maxBytes: Int,
        timeoutInterval: TimeInterval = 30
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutInterval
        return try await fetch(
            request: request,
            configuration: configuration,
            maxBytes: maxBytes,
            allowedStatusCodes: [200],
            resourceName: "screen pack"
        )
    }

    static func fetch(
        request: URLRequest,
        configuration: URLSessionConfiguration,
        maxBytes: Int,
        allowedStatusCodes: Set<Int> = [200],
        resourceName: String = "HTTP response"
    ) async throws -> (Data, HTTPURLResponse) {
        let downloader = BoundedHTTPDownloader(
            maxBytes: maxBytes,
            allowedStatusCodes: allowedStatusCodes,
            resourceName: resourceName
        )
        let sessionConfig = (configuration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        sessionConfig.urlCache = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData

        let session = URLSession(configuration: sessionConfig, delegate: downloader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var hardenedRequest = request
        hardenedRequest.cachePolicy = .reloadIgnoringLocalCacheData
        hardenedRequest.httpShouldHandleCookies = false

        let task = session.dataTask(with: hardenedRequest)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldResumeCancelled = downloader.lock.withLock { state -> Bool in
                    state.continuation = continuation
                    return Task.isCancelled
                }
                if shouldResumeCancelled {
                    downloader.finish(with: .failure(CancellationError()))
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(with result: Result<(Data, HTTPURLResponse), Error>) {
        let continuation = lock.withLock { state -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            let cont = state.continuation
            state.continuation = nil
            return cont
        }
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Never follow redirects or forward X-API-Key / X-AppActor-Nonce to another target.
        completionHandler(nil)
        task.cancel()
        finish(with: .failure(ScreenError.failed("HTTP redirect (\(response.statusCode)) blocked for \(resourceName).")))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(ScreenError.failed("Invalid HTTP response for \(resourceName).")))
            return
        }
        guard allowedStatusCodes.contains(http.statusCode) else {
            completionHandler(.cancel)
            finish(with: .failure(HTTPStatusError(statusCode: http.statusCode, resourceName: resourceName)))
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            completionHandler(.cancel)
            finish(with: .failure(ScreenError.failed("Wire size for \(resourceName) exceeds \(maxBytes) bytes.")))
            return
        }
        lock.withLock { state in
            state.response = http
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let didOverflow = lock.withLock { state -> Bool in
            guard !state.didFinish else { return false }
            if state.buffer.count + data.count > maxBytes {
                state.overflowed = true
                return true
            }
            state.buffer.append(data)
            return false
        }
        if didOverflow {
            dataTask.cancel()
            finish(with: .failure(ScreenError.failed("Wire size for \(resourceName) exceeds \(maxBytes) bytes.")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let snapshot = lock.withLock { state -> (didFinish: Bool, overflowed: Bool, data: Data, response: HTTPURLResponse?) in
            (state.didFinish, state.overflowed, state.buffer, state.response)
        }
        guard !snapshot.didFinish else { return }
        if snapshot.overflowed {
            finish(with: .failure(ScreenError.failed("Wire size for \(resourceName) exceeds \(maxBytes) bytes.")))
            return
        }
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let response = snapshot.response else {
            finish(with: .failure(ScreenError.failed("Missing HTTP response for \(resourceName).")))
            return
        }
        finish(with: .success((snapshot.data, response)))
    }
}

/// Downloads, cryptographically verifies, and stores compiled screen packs into `screens-cas`.
struct ScreenPackDownloader: Sendable {
    let sessionConfiguration: URLSessionConfiguration
    let allowInsecureLocalhost: Bool
    let currentSdkVersion: String
    let supportedCapabilities: Set<String>

    func validateEntryCompatibility(_ entry: ScreenCatalogEntry) throws {
        guard ScreenCompatibilityValidator.isMinSdkVersionSatisfied(
            minSdkVersion: entry.minSdkVersion,
            currentSdkVersion: currentSdkVersion
        ) else {
            throw ScreenError.failed("Screen requires SDK >= \(entry.minSdkVersion) (current: \(currentSdkVersion)).")
        }
        guard ScreenCompatibilityValidator.areCapabilitiesSupported(entry.capabilities, supported: supportedCapabilities) else {
            throw ScreenError.failed("Screen requires unsupported capabilities: \(entry.capabilities.joined(separator: ", ")).")
        }
    }

    func fetchAndVerify(
        artifact: ScreenBuildArtifact,
        packBaseUrl: String,
        timeoutInterval: TimeInterval = 30
    ) async throws -> Data {
        guard ScreenCompatibilityValidator.verifyArtifactMetadata(artifact) else {
            throw ScreenError.failed("Invalid pack artifact metadata.")
        }
        guard let url = ScreenCompatibilityValidator.buildPackURL(
            baseURL: packBaseUrl,
            r2Key: artifact.r2Key,
            allowInsecureLocalhost: allowInsecureLocalhost
        ) else {
            throw ScreenError.failed("Invalid packBaseUrl or r2Key.")
        }

        let (wireData, _) = try await BoundedHTTPDownloader.fetch(
            url: url,
            configuration: sessionConfiguration,
            maxBytes: ScreenCompatibilityValidator.maxPackJSONBytes,
            timeoutInterval: timeoutInterval
        )

        return try verifyDownloadedWireBytes(wireData, artifact: artifact)
    }

    func verifyDownloadedWireBytes(_ wireData: Data, artifact: ScreenBuildArtifact) throws -> Data {
        guard wireData.count <= ScreenCompatibilityValidator.maxPackJSONBytes else {
            throw ScreenError.failed("Downloaded pack exceeds 512 KiB wire limit.")
        }
        if ScreenGzip.isGzip(wireData) {
            return try ScreenCompatibilityValidator.verifyGzippedPackBytes(
                wireData,
                expectedGzipBytes: artifact.gzipBytes,
                expectedGzipSha256: artifact.gzipSha256,
                expectedJSONBytes: artifact.jsonBytes,
                expectedJSONSha256: artifact.jsonSha256,
                maxGzipLimit: ScreenCompatibilityValidator.maxPackGzipBytes
            )
        } else {
            // URLSession transparently decompressed a Content-Encoding: gzip response.
            guard wireData.count == artifact.jsonBytes else {
                throw ScreenError.failed("Decompressed pack JSON byte length mismatch.")
            }
            guard ScreenHex.sha256Hex(wireData) == artifact.jsonSha256 else {
                throw ScreenError.failed("Decompressed pack JSON SHA-256 mismatch.")
            }
            return wireData
        }
    }
}
