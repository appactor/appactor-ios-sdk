import CryptoKit
import Foundation
import os
import zlib
@_spi(AppActorScreens) import AppActor
@testable import AppActorScreens

enum ScreensTestCrypto {
    static func sha256(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
    }

    static func gzip(_ input: Data) -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        precondition(status == Z_OK)
        defer { deflateEnd(&stream) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        input.withUnsafeBytes { rawIn in
            if let base = rawIn.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
                stream.avail_in = uInt(rawIn.count)
            }
            var ret: Int32 = Z_OK
            repeat {
                ret = buffer.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = buffer.count - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: buffer.prefix(produced))
                }
            } while ret == Z_OK
            precondition(ret == Z_STREAM_END)
        }
        return output
    }

    static func signCatalog(
        privateKey: Curve25519.Signing.PrivateKey,
        apiKey: String,
        target: String,
        body: Data,
        statusCode: Int = 200,
        bodySha256Override: String? = nil,
        signedAt: Int64,
        expiresAt: Int64,
        keyIdOverride: String? = nil
    ) -> [String: String] {
        let sha = bodySha256Override ?? sha256(body)
        let etag = "W/\"\(sha)\""
        let keyId = keyIdOverride ?? ResponseSignatureVerifier.keyId(for: privateKey.publicKey)
        let payload = [
            "catalog-v1",
            sha256(Data(apiKey.utf8)),
            target,
            etag,
            String(signedAt),
            String(expiresAt),
            sha
        ].joined(separator: "\n")
        let signature = try! privateKey.signature(for: Data(payload.utf8)).base64EncodedString()
        _ = statusCode
        return [
            "Content-Type": "application/json",
            "ETag": etag,
            "X-AppActor-Body-SHA256": sha,
            "X-AppActor-Signature-Mode": "catalog-v1",
            "X-AppActor-Key-Id": keyId,
            "X-AppActor-Signature-Timestamp": String(signedAt),
            "X-AppActor-Signature-Expires": String(expiresAt),
            "X-AppActor-Signature": signature
        ]
    }

    static func signNonceResponse(
        privateKey: Curve25519.Signing.PrivateKey,
        request: URLRequest,
        apiKey: String,
        statusCode: Int,
        body: Data,
        timestamp: Int64
    ) -> [String: String] {
        let nonce = request.value(forHTTPHeaderField: "X-AppActor-Nonce")!
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let target = components.percentEncodedQuery.map { "\(components.percentEncodedPath)?\($0.replacingOccurrences(of: "'", with: "%27"))" } ?? components.percentEncodedPath
        let reqBodyHash = sha256(request.httpBody ?? Data())
        let header = "\(nonce)\n\(timestamp)\n\(statusCode)\n\(apiKey)\n\(request.httpMethod ?? "GET")\n\(target)\n\(reqBodyHash)\n"
        let payload = Data(header.utf8) + body
        let sig = try! privateKey.signature(for: payload).base64EncodedString()
        return [
            "Content-Type": "application/json",
            "Cache-Control": "private, no-store",
            "X-AppActor-Request-Nonce": nonce,
            "X-AppActor-Signature-Timestamp": String(timestamp),
            "X-AppActor-Signature": sig
        ]
    }

    static func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorScreensTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func makeArtifact(
        language: String,
        cdnNamespace: String = String(repeating: "a", count: 32),
        json: Data
    ) -> (artifact: ScreenBuildArtifact, gzipData: Data) {
        let gz = gzip(json)
        let gzSha = sha256(gz)
        let jsonSha = sha256(json)
        let artifact = ScreenBuildArtifact(
            language: language,
            r2Key: "packs/v1/\(cdnNamespace)/\(gzSha).json.gz",
            jsonSha256: jsonSha,
            gzipSha256: gzSha,
            jsonBytes: json.count,
            gzipBytes: gz.count,
            verifiedAt: "2026-12-27T12:00:00.000Z"
        )
        return (artifact, gz)
    }

    static func makeEntry(
        screenRowId: String = "00000000-0000-7000-8000-000000000010",
        buildId: String = "00000000-0000-7000-8000-000000000020",
        revisionId: String = "00000000-0000-7000-8000-000000000030",
        minSdkVersion: String = "0.0.1",
        capabilities: [String] = ["motion@1"],
        artifacts: [String: ScreenBuildArtifact]
    ) -> ScreenCatalogEntry {
        ScreenCatalogEntry(
            screenRowId: screenRowId,
            buildId: buildId,
            revisionId: revisionId,
            revisionNumber: 1,
            schemaVersion: "1",
            compilerVersion: "1.3.1",
            compilerDigest: String(repeating: "c", count: 64),
            minSdkVersion: minSdkVersion,
            capabilities: capabilities,
            sourceLanguage: "en-US",
            languages: Array(artifacts.keys).sorted(),
            cdnNamespace: String(repeating: "a", count: 32),
            artifacts: artifacts,
            assetIds: [],
            screenRefs: [],
            publishContentHash: String(repeating: "d", count: 64)
        )
    }

    static func makeConfigSnapshot(
        baseURL: URL = URL(string: "https://api.appactor.test")!,
        apiKey: String = "pk_test_screens_01",
        sessionGeneration: UInt64 = 1
    ) -> AppActorScreensConfigurationSnapshot {
        AppActorScreensConfigurationSnapshot(
            baseURL: baseURL,
            apiKey: apiKey,
            headerMode: .apiKey,
            appUserId: "user-1",
            installId: "install-1",
            sessionGeneration: sessionGeneration,
            activeEntitlementKeys: [],
            entitlements: [:],
            pendingCustomerAttributes: [:]
        )
    }
}

final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (statusCode: Int, headers: [String: String], chunks: [Data], delayMs: Int)

    private static let handlerLock = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])
    static let sessionHeader = "X-Mock-Session-ID"

    static func makeSession() -> (session: URLSession, sessionID: String) {
        let sessionID = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [sessionHeader: sessionID]
        config.urlCache = nil
        return (URLSession(configuration: config), sessionID)
    }

    static func register(sessionID: String, handler: @escaping Handler) {
        handlerLock.withLock { $0[sessionID] = handler }
    }

    static func unregister(sessionID: String) {
        _ = handlerLock.withLock { $0.removeValue(forKey: sessionID) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let sessionID = request.value(forHTTPHeaderField: Self.sessionHeader),
              let handler = Self.handlerLock.withLock({ $0[sessionID] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let capturedRequest = request
        let client = self.client
        DispatchQueue.global().async {
            do {
                let result = try handler(capturedRequest)
                if result.delayMs > 0 {
                    Thread.sleep(forTimeInterval: Double(result.delayMs) / 1000.0)
                }
                guard !self.isCancelled else { return }
                let response = HTTPURLResponse(
                    url: capturedRequest.url!,
                    statusCode: result.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: result.headers
                )!
                if [301, 302, 303, 307, 308].contains(result.statusCode),
                   let location = result.headers["Location"] ?? result.headers["location"],
                   let targetURL = URL(string: location, relativeTo: capturedRequest.url)?.absoluteURL {
                    var redirectedRequest = capturedRequest
                    redirectedRequest.url = targetURL
                    client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
                    return
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for chunk in result.chunks {
                    guard !self.isCancelled else { return }
                    client?.urlProtocol(self, didLoad: chunk)
                }
                guard !self.isCancelled else { return }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.isCancelled else { return }
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    private let cancelledLock = OSAllocatedUnfairLock(initialState: false)
    private var isCancelled: Bool { cancelledLock.withLock { $0 } }

    override func stopLoading() {
        cancelledLock.withLock { $0 = true }
    }
}

final class AtomicCounter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    func increment() -> Int { lock.withLock { $0 += 1; return $0 } }
    var value: Int { lock.withLock { $0 } }
}

final class MutableBox<T>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<T>
    init(_ initial: T) { self.lock = OSAllocatedUnfairLock(initialState: initial) }
    var value: T {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}
