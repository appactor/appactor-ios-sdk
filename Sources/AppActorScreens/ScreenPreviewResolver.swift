import CryptoKit
import Foundation
@_spi(AppActorScreens) import AppActor

/// Resolves scoped QR preview tokens via `GET /v1/screens/preview` with nonce-bound Ed25519
/// signature verification, storing packs exclusively in the isolated `preview` namespace.
struct ScreenPreviewResolver: Sendable {
    static let previewPath = "/v1/screens/preview"
    static let maxPreviewBodyBytes = 256 * 1024

    let session: URLSession
    let downloader: ScreenPackDownloader
    let v1Key: Curve25519.Signing.PublicKey?
    let keyring: [String: Curve25519.Signing.PublicKey]
    let storageBaseDirectory: URL
    let nowProvider: @Sendable () -> TimeInterval

    init(
        session: URLSession,
        downloader: ScreenPackDownloader,
        v1Key: Curve25519.Signing.PublicKey?,
        keyring: [String: Curve25519.Signing.PublicKey],
        storageBaseDirectory: URL,
        nowProvider: @escaping @Sendable () -> TimeInterval = { AppActorClock.calibratedTimestamp() }
    ) {
        self.session = session
        self.downloader = downloader
        self.v1Key = v1Key
        self.keyring = keyring
        self.storageBaseDirectory = storageBaseDirectory
        self.nowProvider = nowProvider
    }

    func resolve(
        token: String,
        snapshot: AppActorScreensConfigurationSnapshot,
        timeoutInterval: TimeInterval = 30
    ) async throws -> ScreenPackResult {
        guard EndpointSigningPolicy.forPath(Self.previewPath) == .nonceRequired else {
            throw ScreenError.failed("Preview endpoint signing policy misconfigured.")
        }
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty, trimmedToken.count <= 4096 else {
            throw ScreenError.failed("Preview token is invalid.")
        }

        guard var components = URLComponents(
            url: snapshot.baseURL.appendingPathComponent(Self.previewPath),
            resolvingAgainstBaseURL: false
        ) else {
            throw ScreenError.failed("Invalid preview base URL.")
        }
        components.queryItems = [URLQueryItem(name: "token", value: trimmedToken)]
        guard let url = components.url else {
            throw ScreenError.failed("Failed to construct preview request URL.")
        }

        let nonce = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutInterval
        request.setValue(snapshot.apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(nonce, forHTTPHeaderField: "X-AppActor-Nonce")
        request.setValue("request", forHTTPHeaderField: "X-AppActor-Signature-Binding")
        request.setValue("include", forHTTPHeaderField: "X-AppActor-Signature-Status")
        request.setValue("include", forHTTPHeaderField: "X-AppActor-Signature-Api-Key")

        let (data, http) = try await BoundedHTTPDownloader.fetch(
            request: request,
            configuration: session.configuration,
            maxBytes: Self.maxPreviewBodyBytes,
            allowedStatusCodes: [200],
            resourceName: "preview resolution"
        )

        let requestTarget = Self.signatureRequestTarget(for: request, fallbackPath: Self.previewPath)
        let verifyResult = ResponseSignatureVerifier.verifyWithClockCalibration(
            response: http,
            body: data,
            sentNonce: nonce,
            apiKey: snapshot.apiKey,
            requestPath: requestTarget,
            method: "GET",
            requestBody: nil,
            v1Key: v1Key,
            rootKey: nil,
            keyring: keyring
        )
        guard verifyResult == .success else {
            throw ScreenError.failed("Preview signature verification failed: \(verifyResult).")
        }

        let decoded: APIResponseEnvelope<ScreenPreviewResolveResult>
        do {
            decoded = try JSONDecoder().decode(APIResponseEnvelope<ScreenPreviewResolveResult>.self, from: data)
        } catch {
            throw ScreenError.failed("Failed to decode preview response: \(error.localizedDescription)")
        }

        let result = decoded.data
        guard result.schemaVersion == 1,
              result.preview,
              result.telemetryDisabled,
              result.experimentAssignmentDisabled,
              result.environment.supportsCatalogManifest else {
            throw ScreenError.failed("Preview response violated preview isolation invariants.")
        }

        // Strict `<`: reject when calibrated timestamp is at or past `expiresAt`.
        guard let expiresAtDate = OfflinePackV2Verifier.parseISO8601(result.expiresAt) else {
            throw ScreenError.failed("Preview response has invalid expiresAt timestamp.")
        }
        guard nowProvider() < expiresAtDate.timeIntervalSince1970 else {
            throw ScreenError.failed("Preview token has expired.")
        }

        try downloader.validateEntryCompatibility(result.entry)

        guard let artifact = result.entry.artifacts[result.language] else {
            throw ScreenError.failed("Preview artifact missing for language \"\(result.language)\".")
        }
        guard let packBaseUrl = result.packBaseUrl else {
            throw ScreenError.failed("Preview response missing packBaseUrl.")
        }

        let previewNamespace = ScreenStorageNamespace(
            baseDirectory: storageBaseDirectory,
            apiKey: snapshot.apiKey,
            environment: .preview
        )
        let previewCache = ScreenPackDiskCache(directory: previewNamespace.casDirectoryURL)

        let jsonData: Data
        if let cached = await previewCache.load(jsonSha256: artifact.jsonSha256) {
            jsonData = cached
        } else {
            jsonData = try await downloader.fetchAndVerify(
                artifact: artifact,
                packBaseUrl: packBaseUrl,
                timeoutInterval: timeoutInterval
            )
            try await previewCache.store(jsonData: jsonData, jsonSha256: artifact.jsonSha256)
        }

        let direction = ScreenLocaleResolver.direction(of: result.language) ?? .ltr
        return ScreenPackResult(
            environment: .preview,
            source: .preview,
            screenRowId: result.entry.screenRowId,
            screenKey: result.screenKey,
            buildId: result.entry.buildId,
            revisionId: result.entry.revisionId,
            revisionNumber: result.entry.revisionNumber,
            language: result.language,
            direction: direction,
            jsonData: jsonData,
            jsonSha256: artifact.jsonSha256,
            manifestGeneration: nil,
            needsRefresh: false
        )
    }

    private static func signatureRequestTarget(for request: URLRequest, fallbackPath: String) -> String {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return fallbackPath
        }
        let path = components.percentEncodedPath.isEmpty ? fallbackPath : components.percentEncodedPath
        guard let query = components.percentEncodedQuery, !query.isEmpty else {
            return path
        }
        return "\(path)?\(query.replacingOccurrences(of: "'", with: "%27"))"
    }
}
