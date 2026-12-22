import CryptoKit
import Foundation
import XCTest
@testable import AppActor

private final class PaymentClientURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var requests: [URLRequest] = []
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()

        do {
            guard let handler else {
                throw URLError(.badServerResponse)
            }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func reset() {
        lock.lock()
        requests = []
        handler = nil
        lock.unlock()
    }
}

final class PaymentClientSignatureTests: XCTestCase {

    override func tearDown() {
        PaymentClientURLProtocol.reset()
        super.tearDown()
    }

    func testUnsigned304RetriesOfferingsWithoutETag() async throws {
        let body = Data("""
        {"data":{"currentOffering":null,"offerings":[],"productEntitlements":{}},"requestId":"req_fresh"}
        """.utf8)
        var responses: [(Int, [String: String], Data)] = [
            (304, ["ETag": "W/\"old\""], Data()),
            (200, ["Content-Type": "application/json", "ETag": "W/\"fresh\""], body)
        ]
        PaymentClientURLProtocol.handler = { request in
            let next = responses.removeFirst()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: next.0,
                httpVersion: "HTTP/1.1",
                headerFields: next.1
            )!
            return (response, next.2)
        }

        // Signatures off: this test covers the retry mechanics, not the signature check.
        let (result, _) = try await makeClient(requireSignatures: false).fetchOfferings(
            eTag: "W/\"old\"", cachedBodySha256: PublicCatalog.hash(body)
        )

        guard case .fresh(_, let eTag, let requestId, let signatureVerified) = result else {
            XCTFail("Expected unsigned 304 to retry into a fresh response")
            return
        }
        XCTAssertEqual(eTag, "W/\"fresh\"")
        XCTAssertEqual(requestId, "req_fresh")
        XCTAssertFalse(signatureVerified)

        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "If-None-Match"), "W/\"old\"")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "If-None-Match"))
    }

    func testUnsignedSaltRoute200IsRejectedWhenSignaturesAreRequired() async throws {
        PaymentClientURLProtocol.handler = { request in
            let body = request.url?.path == "/v1/remote-config"
                ? #"{"data":[],"requestId":"req_unsigned"}"#
                : #"{"data":{"currentOffering":null,"offerings":[],"productEntitlements":{}},"requestId":"req_unsigned"}"#
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        let client = makeClient()

        do {
            _ = try await client.getOfferings(eTag: nil)
            XCTFail("An unsigned offerings 200 must be rejected")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .signatureMissing)
        }
        do {
            _ = try await client.getRemoteConfigs(appUserId: "user_123", appVersion: nil, country: nil, eTag: nil)
            XCTFail("An unsigned remote-config 200 must be rejected")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .signatureMissing)
        }
    }

    func testUnsigned304RetryStillRequiresASignedResponse() async throws {
        var responses: [(Int, [String: String], Data)] = [
            (304, ["ETag": "W/\"old\""], Data()),
            (200, ["Content-Type": "application/json"], Data(#"{"data":{"currentOffering":null,"offerings":[],"productEntitlements":{}}}"#.utf8))
        ]
        PaymentClientURLProtocol.handler = { request in
            let next = responses.removeFirst()
            let response = HTTPURLResponse(url: request.url!, statusCode: next.0, httpVersion: "HTTP/1.1", headerFields: next.1)!
            return (response, next.2)
        }

        do {
            _ = try await makeClient().fetchOfferings(eTag: "W/\"old\"", cachedBodySha256: PublicCatalog.hash(Data("old".utf8)))
            XCTFail("The fresh retry after an unsigned 304 must be signed too")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .signatureMissing)
        }
        // The 304 was retried; it is the unsigned retry that was rejected.
        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 2)
    }

    func testInvalid304SignatureDoesNotRetry() async throws {
        let timestamp = String(Int(Date().timeIntervalSince1970))
        PaymentClientURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "ETag": "W/\"old\"",
                    "X-AppActor-Signature-Salt": "invalid-salt",
                    "X-AppActor-Signature": "not-base64",
                    "X-AppActor-Signature-Timestamp": timestamp
                ]
            )!
            return (response, Data())
        }

        do {
            _ = try await makeClient().fetchOfferings(eTag: "W/\"old\"", cachedBodySha256: PublicCatalog.hash(Data("old".utf8)))
            XCTFail("Expected invalid 304 signature to fail")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .signatureVerificationFailed)
        }

        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 1)
    }

    func testRemoteConfigRequestsOptIntoPathQuerySignatureTarget() async throws {
        let body = Data("""
        {"data":[],"requestId":"req_remote_config"}
        """.utf8)
        PaymentClientURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "X-AppActor-Remote-Config-Requires-User-Context": "false",
                ]
            )!
            return (response, body)
        }

        let result = try await makeClient(requireSignatures: false).getRemoteConfigs(
            appUserId: "user_123",
            appVersion: "1.2.3",
            country: "TR",
            eTag: nil
        )

        guard case .fresh(let items, _, let requestId, _, let requiresUserContext) = result else {
            XCTFail("Expected fresh remote config response")
            return
        }
        XCTAssertTrue(items.isEmpty)
        XCTAssertEqual(requestId, "req_remote_config")
        XCTAssertEqual(requiresUserContext, false)

        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-AppActor-Signature-Target"), "path-query")
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "X-AppActor-Nonce"))
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "X-AppActor-Signature-Binding"))
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "X-AppActor-Signature-Status"))
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "X-AppActor-Signature-Api-Key"))
        let components = URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.path, "/v1/remote-config")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "app_user_id" })?.value, "user_123")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "app_version" })?.value, "1.2.3")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "country" })?.value, "TR")
    }

    func testAttributeMutationPathsPreserveEncodedSegments() async throws {
        PaymentClientURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 204,
                httpVersion: "HTTP/1.1",
                headerFields: [:]
            )!
            return (response, Data())
        }

        _ = try await makeClient(requireSignatures: false).deleteAttribute(
            appUserId: "user/with/slash",
            key: "$email"
        )

        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 1)
        let components = URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)
        XCTAssertEqual(
            components?.percentEncodedPath,
            "/v1/payment/users/user%2Fwith%2Fslash/attributes/$email"
        )
        XCTAssertEqual(requests[0].httpMethod, "DELETE")
    }

    func testCustomerPathEncodesTheAppUserIdOnce() async throws {
        PaymentClientURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
        }

        _ = try? await makeClient().getCustomer(appUserId: "auth0|64f1 ç%", eTag: nil)

        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(
            URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)?.percentEncodedPath,
            "/v1/customers/auth0%7C64f1%20%C3%A7%25"
        )
    }

    func testEvaluateExperimentsPathAndQuery() async throws {
        PaymentClientURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
        }

        _ = try? await makeClient().evaluateExperiments(appUserId: "user_1", appVersion: "1.2.3", country: "TR")

        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.count, 1)
        let components = URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.percentEncodedPath, "/v1/experiments/evaluate")
        XCTAssertEqual(components?.percentEncodedQuery, "app_user_id=user_1&app_version=1.2.3&country=TR")
    }

    func testRestoreReportsOnlyRecordedTransactions() async throws {
        let body = Data("""
        {"data":{"customer":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"restoredCount":1,"transferred":false,"hasFailures":true,"items":[
          {"transactionId":"1001","status":"restored","replayedCount":0,"didMutate":true,"userId":"u1"},
          {"transactionId":"1002","status":"noop","replayedCount":0,"didMutate":false,"userId":"u1"},
          {"transactionId":"1003","status":"conflict","replayedCount":0,"didMutate":false,"userId":"u1","errorCode":"OWNERSHIP_CONFLICT"},
          {"transactionId":"1004","status":"skipped_invalid","replayedCount":0,"didMutate":false,"userId":null,"errorCode":"VALIDATION_FAILED"}
        ]},"requestId":"req_restore"}
        """.utf8)
        PaymentClientURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }

        let result = try await makeClient(requireSignatures: false).postRestore(
            AppActorRestoreRequest(
                appUserId: "user_restore",
                sourceIntent: "restore",
                transactions: ["1001", "1002", "1003", "1004"].map {
                    AppActorRestoreTransactionItem(transactionId: $0, jwsRepresentation: "jws_\($0)")
                },
                signedAppTransactionInfo: nil
            )
        )

        XCTAssertEqual(result.recordedTransactionIds, ["1001", "1002"])
        XCTAssertEqual(result.restoredCount, 1)
        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertNotNil(requests.first?.value(forHTTPHeaderField: "X-AppActor-Nonce"))
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-AppActor-Signature-Binding"), "request")
    }

    func testRestoreBuildsTheCustomerFromTheFullCustomerView() async throws {
        // Both views as the server sends them: `user` has no isActive on subscriptions and no
        // unsubscribeDetectedAt, periodType or isSandbox on entitlements.
        let body = Data("""
        {"data":{
          "user":{"entitlements":{"pro":{"isActive":true,"productId":"pro_monthly"}},"subscriptions":{"pro_monthly":{"productId":"pro_monthly","expiresAt":"2099-01-01T00:00:00.000Z"}},"nonSubscriptions":{}},
          "customer":{"entitlements":{"pro":{"isActive":true,"productId":"pro_monthly","periodType":"trial","isSandbox":true,"unsubscribeDetectedAt":"2026-09-20T00:00:00.000Z"}},"subscriptions":{"pro_monthly":{"productId":"pro_monthly","isActive":true,"expiresAt":"2099-01-01T00:00:00.000Z","periodType":"trial","isSandbox":true,"unsubscribeDetectedAt":"2026-09-20T00:00:00.000Z"}},"nonSubscriptions":{},"firstSeen":"2026-01-01T00:00:00.000Z","lastSeen":"2026-09-26T00:00:00.000Z"},
          "restoredCount":1,"transferred":false,"hasFailures":false,
          "items":[{"transactionId":"1001","status":"restored","replayedCount":0,"didMutate":true,"userId":"u1"}]
        },"requestDate":"2026-09-26T00:00:00Z","requestId":"req_restore_views"}
        """.utf8)
        PaymentClientURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, body)
        }

        let result = try await makeClient(requireSignatures: false).postRestore(
            AppActorRestoreRequest(
                appUserId: "user_restore",
                sourceIntent: "restore",
                transactions: [AppActorRestoreTransactionItem(transactionId: "1001", jwsRepresentation: "jws_1001")],
                signedAppTransactionInfo: nil
            )
        )

        let info = result.customerInfo
        XCTAssertEqual(info.requestDate, AppActorCustomerDateParser.date(from: "2026-09-26T00:00:00Z"))
        XCTAssertEqual(info.subscriptions["pro_monthly"]?.isActive, true)
        XCTAssertEqual(info.subscriptions["pro_monthly"]?.periodType, .trial)
        XCTAssertEqual(info.subscriptions["pro_monthly"]?.isSandbox, true)
        XCTAssertEqual(info.entitlements["pro"]?.isActive, true)
        XCTAssertEqual(info.entitlements["pro"]?.willRenew, false, "auto-renew was turned off")
        XCTAssertEqual(info.entitlements["pro"]?.periodType, .trial)
        XCTAssertEqual(info.entitlements["pro"]?.isSandbox, true)
        XCTAssertEqual(info.firstSeen, AppActorCustomerDateParser.date(from: "2026-01-01T00:00:00.000Z"))
        XCTAssertEqual(info.lastSeen, AppActorCustomerDateParser.date(from: "2026-09-26T00:00:00.000Z"))
    }

    // MARK: - '+' in query values (I-S2-4)

    /// What the server reads for `name`: Hono splits on '&' and '=', turns '+' into a space,
    /// then percent-decodes.
    private func serverDecodedQueryValue(_ name: String, in request: URLRequest) -> String? {
        for pair in (sentQuery(request) ?? "").split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.first == name else { continue }
            return (parts.count > 1 ? parts[1] : "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding
        }
        return nil
    }

    /// Ends with "ana+ios@x.com": the remote-config test checks the exact bytes of the last request.
    private static let queryEdgeCaseAppUserIds = ["+905551234567", "a&b=c", "100%", "two words", "a+b&c=d%e f", "ana+ios@x.com"]

    private func sentQuery(_ request: URLRequest) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedQuery
    }

    func testRemoteConfigQuerySendsPlusSoTheServerReadsTheSameAppUserId() async throws {
        for appUserId in Self.queryEdgeCaseAppUserIds {
            PaymentClientURLProtocol.reset()
            PaymentClientURLProtocol.handler = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (response, Data(#"{"data":[],"requestId":"req_rc"}"#.utf8))
            }
            _ = try await makeClient(requireSignatures: false).getRemoteConfigs(
                appUserId: appUserId, appVersion: "1.0+42", country: "TR", eTag: nil
            )
            let request = try XCTUnwrap(PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests.first })
            let query = try XCTUnwrap(sentQuery(request))
            XCTAssertFalse(query.contains("+"), "\(appUserId): a raw '+' reads as a space on the server")
            XCTAssertEqual(serverDecodedQueryValue("app_user_id", in: request), appUserId)
            XCTAssertEqual(serverDecodedQueryValue("app_version", in: request), "1.0+42")
        }
        // The last round sent "ana+ios@x.com".
        let request = try XCTUnwrap(PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests.first })
        XCTAssertEqual(sentQuery(request), "app_user_id=ana%2Bios@x.com&app_version=1.0%2B42&country=TR")
    }

    func testExperimentQuerySendsPlusSoTheServerReadsTheSameAppUserId() async throws {
        for appUserId in Self.queryEdgeCaseAppUserIds {
            PaymentClientURLProtocol.reset()
            PaymentClientURLProtocol.handler = { request in
                (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
            }
            _ = try? await makeClient().evaluateExperiments(
                appUserId: appUserId, appVersion: nil, country: nil
            )
            let request = try XCTUnwrap(PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests.first })
            XCTAssertFalse(sentQuery(request)?.contains("+") ?? true, appUserId)
            XCTAssertEqual(serverDecodedQueryValue("app_user_id", in: request), appUserId)
        }
    }

    /// The nonce binding (#599) signs the request target as it arrived. The SDK checks against
    /// the target it reads back from the URL it sent, so the two must be the same bytes.
    func testSignatureBindingCoversTheEncodedPlusAsSent() async throws {
        PaymentClientURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
        }
        _ = try? await makeClient().evaluateExperiments(
            appUserId: "ana+ios@x.com", appVersion: nil, country: nil
        )
        let request = try XCTUnwrap(PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests.first })
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-AppActor-Signature-Binding"), "request")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-AppActor-Signature-Status"), "include")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-AppActor-Signature-Api-Key"), "include")
        let nonce = try XCTUnwrap(request.value(forHTTPHeaderField: "X-AppActor-Nonce"))

        // What the server reads back from the request line: path + '?' + raw query.
        let absolute = try XCTUnwrap(request.url?.absoluteString)
        let pathStart = try XCTUnwrap(absolute.range(of: "/v1/")).lowerBound
        let serverTarget = String(absolute[pathStart...])
        XCTAssertEqual(serverTarget, "/v1/experiments/evaluate?app_user_id=ana%2Bios@x.com")
        let sdkTarget = AppActorPaymentClient.signatureRequestTarget(for: request, fallbackPath: "/")
        XCTAssertEqual(sdkTarget, serverTarget)

        let key = Curve25519.Signing.PrivateKey()
        let body = Data(#"{"data":{"assignments":{}}}"#.utf8)
        let timestamp = String(Int(Date().timeIntervalSince1970))
        func response(signedFor target: String) throws -> HTTPURLResponse {
            let binding = ResponseSignatureVerifier.requestBinding(method: "POST", target: target, body: nil)
            let payload = "\(nonce)\n\(timestamp)\n200\npk_test_signature\n\(binding)\n\(String(decoding: body, as: UTF8.self))"
            let signature = try key.signature(for: Data(payload.utf8)).base64EncodedString()
            return HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "X-AppActor-Request-Nonce": nonce,
                    "X-AppActor-Signature": signature,
                    "X-AppActor-Signature-Timestamp": timestamp,
                ]
            )!
        }
        func verify(_ response: HTTPURLResponse) -> ResponseSignatureVerifier.VerificationResult {
            ResponseSignatureVerifier.verify(
                response: response, body: body, sentNonce: nonce, apiKey: "pk_test_signature", requestPath: sdkTarget,
                method: "POST", requestBody: nil,
                v1Key: key.publicKey, rootKey: Curve25519.Signing.PrivateKey().publicKey,
                now: Date().timeIntervalSince1970
            )
        }
        XCTAssertEqual(verify(try response(signedFor: serverTarget)), .success)
        XCTAssertEqual(
            verify(try response(signedFor: "/v1/experiments/evaluate?app_user_id=ana+ios@x.com")),
            .signatureInvalid,
            "the target with a raw '+' is another request"
        )
    }

    func testSignatureTargetEncodesApostrophesInTheQueryLikeTheServer() {
        // The server's WHATWG URL parser turns ' into %27 in an https query, and only there.
        let request = URLRequest(url: URL(string: "https://api.appactor.test/v1/experiments/k/assignments?app_user_id=o'brien@x.com")!)
        XCTAssertEqual(
            AppActorPaymentClient.signatureRequestTarget(for: request, fallbackPath: "/"),
            "/v1/experiments/k/assignments?app_user_id=o%27brien@x.com"
        )
        let pathRequest = URLRequest(url: URL(string: "https://api.appactor.test/v1/customers/o'brien")!)
        XCTAssertEqual(AppActorPaymentClient.signatureRequestTarget(for: pathRequest, fallbackPath: "/"), "/v1/customers/o'brien")
    }

    private func makeClient(requireSignatures: Bool = true) -> AppActorPaymentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaymentClientURLProtocol.self]
        return AppActorPaymentClient(
            baseURL: URL(string: "https://api.appactor.test")!,
            apiKey: "pk_test_signature",
            session: URLSession(configuration: config),
            maxRetries: 2,
            requireSignatures: requireSignatures
        )
    }

    // MARK: - I-E9b: Login merge conflict is retried

    func testLoginMergeConflictIsRetried() async throws {
        PaymentClientURLProtocol.handler = { request in
            let body = #"{"error":{"code":"CONFLICT","message":"Concurrent identity merge in progress, please retry"},"requestId":"req_1"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: [:])!, Data(body.utf8))
        }

        do {
            _ = try await makeClient(requireSignatures: false).login(
                AppActorLoginRequest(currentAppUserId: "appactor-anon-1", newAppUserId: "user_1")
            )
            XCTFail("Every attempt met the conflict")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 409)
        }
        XCTAssertEqual(PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests.count }, 2)
    }

    // MARK: - I-E12b: Logged paths mask the app user ID

    func testLoggedPathMasksTheAppUserId() {
        XCTAssertEqual(AppActorPaymentClient.loggedPath("/v1/customers/jane.doe%40example.com"), "/v1/customers/{appUserId}")
        XCTAssertEqual(
            AppActorPaymentClient.loggedPath("/v1/payment/users/jane/attributes/%24email"),
            "/v1/payment/users/{appUserId}/attributes/%24email"
        )
        XCTAssertEqual(AppActorPaymentClient.loggedPath("/v1/payment/offerings"), "/v1/payment/offerings")
    }

    // MARK: - I-S2-5: The API key is trimmed like the server trims it

    func testConfigurationTrimsTheApiKeyLikeTheServer() {
        let config = AppActorPaymentConfiguration(apiKey: " \u{FEFF}pk_live_key\t\n")
        XCTAssertEqual(config.apiKey, "pk_live_key")
    }

    // MARK: - F-03 / F-04: Unsigned 404 & 4xx on getCustomer / performMutation / postASA

    func testUnsigned404GetCustomerIsTransientInsteadOfCustomerNotFound() async throws {
        PaymentClientURLProtocol.handler = { request in
            let body = #"{"error":{"code":"NOT_FOUND","message":"Captive portal 404"},"requestId":"req_cp"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, Data(body.utf8))
        }

        do {
            _ = try await makeClient(requireSignatures: true).getCustomer(appUserId: "user_1", eTag: nil)
            XCTFail("Expected unsigned 404 to throw")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .server)
            XCTAssertEqual(error.httpStatus, 404)
            XCTAssertFalse(error.isSignatureVerified)
            XCTAssertTrue(error.isTransient, "Unsigned 404 must be transient so offline cache & StoreKit fallback remain usable")
        }
    }

    func testUnsigned400OnPerformMutationAndPostASAPreservesSignatureVerifiedFalse() async throws {
        PaymentClientURLProtocol.handler = { request in
            let body = #"{"error":{"code":"BAD_REQUEST","message":"Proxy error"},"requestId":"req_proxy"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: "HTTP/1.1", headerFields: [:])!, Data(body.utf8))
        }
        let client = makeClient(requireSignatures: true)

        do {
            _ = try await client.patchAttributes(
                appUserId: "user_1",
                request: AppActorSetAttributesRequest(attributes: ["k": .string("v")])
            )
            XCTFail("Expected unsigned 400 mutation error")
        } catch let error as AppActorError {
            XCTAssertFalse(error.isSignatureVerified)
            XCTAssertTrue(error.isTransient)
            XCTAssertFalse(error.isPermanentClientError)
        }

        do {
            _ = try await client.postASAAttribution(
                AppActorASAAttributionRequest(
                    userId: "user_1",
                    attributionToken: "tok",
                    osVersion: "18.0",
                    appVersion: "1.0",
                    libVersion: "1.0.0",
                    firstInstallOnDevice: true,
                    firstInstallOnAccount: true,
                    installDate: "2026-12-01"
                )
            )
            XCTFail("Expected unsigned 400 ASA error")
        } catch let error as AppActorError {
            XCTAssertFalse(error.isSignatureVerified)
            XCTAssertTrue(error.isTransient)
            XCTAssertFalse(error.isPermanentClientError)
        }
    }

    func testPostASAAttributionPreservesRetryAfterOn503HeaderAndBody() async throws {
        PaymentClientURLProtocol.handler = { request in
            let body = #"{"error":{"code":"ASA_OVERLOADED","message":"Try again later"},"requestId":"req_503_hdr"}"#
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: ["Retry-After": "42", "Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        let client = makeClient(requireSignatures: false)
        let req = AppActorASAAttributionRequest(
            userId: "user_1",
            attributionToken: "tok",
            osVersion: "18.0",
            appVersion: "1.0",
            libVersion: "1.0.0",
            firstInstallOnDevice: true,
            firstInstallOnAccount: true,
            installDate: "2026-12-01"
        )

        do {
            _ = try await client.postASAAttribution(req)
            XCTFail("Expected 503 error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .server)
            XCTAssertEqual(error.httpStatus, 503)
            XCTAssertEqual(error.code, "ASA_OVERLOADED")
            XCTAssertEqual(error.retryAfterSeconds, 42)
        }

        PaymentClientURLProtocol.handler = { request in
            let body = #"{"error":{"code":"ASA_OVERLOADED","message":"Body retry","retryAfterSeconds":17.5},"requestId":"req_503_body"}"#
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }

        do {
            _ = try await client.postASAAttribution(req)
            XCTFail("Expected 503 body fallback error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 503)
            XCTAssertEqual(error.retryAfterSeconds, 17.5)
        }
    }

    func testPerformRetryableRequestHonorsRetryAfterOn503() async throws {
        var attempt = 0
        PaymentClientURLProtocol.handler = { request in
            attempt += 1
            if attempt == 1 {
                let body = #"{"error":{"code":"SERVICE_UNAVAILABLE","message":"Busy"},"requestId":"req_503_retry"}"#
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 503,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "2", "Content-Type": "application/json"]
                )!
                return (response, Data(body.utf8))
            }
            let body = #"{"data":{"currentOffering":null,"offerings":[],"productEntitlements":{}},"requestId":"req_200_ok"}"#
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }

        let start = Date()
        let result = try await makeClient(requireSignatures: false).getOfferings(eTag: nil)
        let elapsed = Date().timeIntervalSince(start)

        guard case .fresh(_, _, let requestId, _) = result else {
            return XCTFail("Expected .fresh response after 503 retry")
        }
        XCTAssertEqual(requestId, "req_200_ok")
        XCTAssertEqual(attempt, 2)
        // First retry ownDelay = 1.0 + jitter (< 2.0), so elapsed >= 1.9 confirms Retry-After: 2 was honored.
        XCTAssertGreaterThanOrEqual(elapsed, 1.9, "503 Retry-After header must override shorter exponential backoff")
    }
}

extension PaymentClientSignatureTests {
    func testCatalogWireAndSessionFallbackWithLegacyETagsButNoDigests() async throws {
        let key = "pk_test_signature"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        PaymentClientURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let cdn = url.path.hasPrefix("/v1/public/")
            let body = url.path.hasSuffix("/offerings") ? #"{"data":{"offerings":[]}}"# : #"{"data":[]}"#
            return (HTTPURLResponse(url: url, statusCode: cdn ? 404 : 200, httpVersion: nil, headerFields: nil)!,
                    Data(body.utf8))
        }
        let client = makeClient(requireSignatures: false)
        for _ in 0..<2 {
            _ = try await client.getOfferings(eTag: "\"abc\"")
            _ = try await client.getRemoteConfigs(appUserId: nil, appVersion: " V2.0 b+~*-_é ", country: "tr", eTag: "\"rc\"")
        }
        let requests = PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests }
        XCTAssertEqual(requests.map { $0.url!.path }, [
            "/v1/public/catalog/\(hash)/offerings", "/v1/payment/offerings",
            "/v1/public/catalog/\(hash)/remote-config", "/v1/remote-config",
            "/v1/payment/offerings", "/v1/remote-config"
        ])
        guard requests.count == 6 else { return }
        XCTAssertNil(requests[0].url?.query)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") },
                       [nil, "\"abc\"", nil, "\"rc\"", "\"abc\"", "\"rc\""])
        XCTAssertEqual(requests[2].url?.query, "app_version=V2.0+b%2B%7E*-_%C3%A9&country=TR")
        for request in [requests[0], requests[2]] {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), key)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            let allowed: Set<String> = ["x-api-key", "accept", "if-none-match"]
            XCTAssertTrue(Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() }).isSubset(of: allowed))
        }
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
    }

    func testCatalogHeadersAndRawBodyMetadata() async throws {
        let body = Data(#"{"data":{"offerings":[],"experiments":{"hasActive":false,"revision":42,"negativeTtlSeconds":62}}}"#.utf8)
        PaymentClientURLProtocol.handler = { request in
            let conditional = request.value(forHTTPHeaderField: "If-None-Match") != nil
            let url = request.url!
            let headers = conditional
                ? ["ETag": "\"old\"", "X-AppActor-Has-Active-Experiments": "true", "X-AppActor-Experiments-Revision": "43"]
                : ["ETag": "\"old\""]
            return (HTTPURLResponse(url: url, statusCode: conditional ? 304 : 200, httpVersion: nil, headerFields: headers)!,
                    conditional ? Data() : body)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaymentClientURLProtocol.self]
        let client = AppActorPaymentClient(baseURL: URL(string: "https://catalog.invalid")!, apiKey: "pk",
                                          session: URLSession(configuration: config), verifySignatures: false, requireSignatures: false)
        let (_, meta) = try await client.fetchOfferings(eTag: "\"legacy\"", cachedBodySha256: nil)
        XCTAssertEqual(meta.bodySha256, PublicCatalog.hash(body))
        XCTAssertEqual(meta.experiments?.revision, "42")
        XCTAssertEqual(meta.experiments?.hasActive, false)
        XCTAssertEqual(meta.experiments?.negativeTtlSeconds, 62)
        let (_, hints) = try await client.fetchOfferings(eTag: "\"old\"", cachedBodySha256: meta.bodySha256)
        XCTAssertEqual(hints.experiments?.revision, "43")
        XCTAssertEqual(hints.experiments?.hasActive, true)
        let (_, remote) = try await client.fetchRemoteConfigs(appUserId: nil, appVersion: "dev", country: "419",
                                                              eTag: "\"old\"", cachedBodySha256: meta.bodySha256)
        XCTAssertEqual(remote.experiments?.revision, "43")
        XCTAssertNil(PaymentClientURLProtocol.lock.withLock { PaymentClientURLProtocol.requests.last?.url?.query })
    }

    func testCatalogExposureAcceptanceAndEvaluateTTL() async throws {
        let client = makeClient(requireSignatures: false)
        for status in [200, 202] {
            for json in [#"{"accepted":false}"#, #"{"data":{"accepted":false},"accepted":true}"#,
                         #"{"data":{"accepted":true}}"#, #"{"accepted":true}"#] {
                PaymentClientURLProtocol.handler = { request in
                    XCTAssertNotNil(request.value(forHTTPHeaderField: "X-AppActor-Nonce"))
                    return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
                }
                let accepted = try await client.postExperimentExposure(appUserId: "u", request: .init(experimentId: "e", variantId: "v"))
                XCTAssertEqual(accepted, !json.contains("false"))
            }
        }
        PaymentClientURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                             headerFields: ["X-AppActor-Experiments-Negative-Ttl": "71",
                                            "X-AppActor-Has-Active-Experiments": "TRUE"])!,
             Data(#"{"data":{"assignments":{},"negativeTtlSeconds":90,"hasActiveExperiments":false}}"#.utf8))
        }
        let result = try await client.evaluateExperiments(appUserId: "u", appVersion: nil, country: nil)
        if case .success(let dto, _, _, _, _) = result {
            XCTAssertEqual(dto.negativeTtlSeconds, 71)
            XCTAssertEqual(dto.hasActiveExperiments, true)
        }
    }
}
