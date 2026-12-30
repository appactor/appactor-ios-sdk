import Foundation
import os
import XCTest
@_spi(AppActorScreens) @testable import AppActor

private final class IdentityTokenTestURLProtocol: URLProtocol {
    static let state = OSAllocatedUnfairLock(initialState: State())

    struct State: @unchecked Sendable {
        var requests: [URLRequest] = []
        var bodies: [Data] = []
        var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        let bodyData = Self.readBody(from: req)
        let handler = Self.state.withLock { state -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? in
            state.requests.append(req)
            state.bodies.append(bodyData)
            return state.handler
        }

        do {
            guard let handler else {
                throw URLError(.badServerResponse)
            }
            let (response, data) = try handler(req)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func reset() {
        state.withLock {
            $0.requests = []
            $0.bodies = []
            $0.handler = nil
        }
    }

    static var requests: [URLRequest] {
        state.withLock { $0.requests }
    }

    static var bodies: [Data] {
        state.withLock { $0.bodies }
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

final class IdentityTokenAuthTests: XCTestCase {

    private let apiKey = "pk_test_jwt_identity"
    private let baseURL = URL(string: "https://api.appactor.test")!

    override func tearDown() async throws {
        IdentityTokenTestURLProtocol.reset()
        await AppActor.shared.reset()
        try await super.tearDown()
    }

    private func makeClient(
        headerMode: AppActorPaymentConfiguration.HeaderMode = .bearer,
        maxRetries: Int = 2,
        identityTokenProvider: AppActorIdentityTokenProvider? = nil
    ) -> AppActorPaymentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IdentityTokenTestURLProtocol.self]
        return AppActorPaymentClient(
            baseURL: baseURL,
            apiKey: apiKey,
            headerMode: headerMode,
            session: URLSession(configuration: config),
            maxRetries: maxRetries,
            verifySignatures: false,
            requireSignatures: false,
            identityTokenProvider: identityTokenProvider
        )
    }

    func testAuthenticatedRequestsSendDualHeadersAndPublicCatalogNeverReceivesJWT() async throws {
        let providerCalls = OSAllocatedUnfairLock(initialState: [Bool]())
        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let path = request.url?.path ?? ""
                let body: String
                if path.hasSuffix("/offerings") {
                    body = #"{"data":{"currentOffering":null,"offerings":[],"productEntitlements":{}},"requestId":"req_off"}"#
                } else if path.hasPrefix("/v1/customers/") {
                    body = #"{"customer":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"requestId":"req_cust"}"#
                } else {
                    body = #"{"customerInfo":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"syncedTransactions":1,"ownershipTransferred":false,"requestId":"req_red"}"#
                }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(body.utf8))
            }
        }

        let bearerClient = makeClient(headerMode: .bearer) { forceRefresh in
            providerCalls.withLock { $0.append(forceRefresh) }
            return "  eyJ.jwt.token  "
        }

        _ = try await bearerClient.getOfferings(eTag: nil)
        _ = try await bearerClient.getCustomer(appUserId: "usr_123", eTag: nil)
        _ = try await bearerClient.postRedeemStripe(
            AppActorStripeRedemptionRequest(appUserId: "usr_123", token: "red_tok")
        )

        let apiKeyClient = makeClient(headerMode: .apiKey) { forceRefresh in
            providerCalls.withLock { $0.append(forceRefresh) }
            return "eyJ.jwt.apikeymode"
        }
        _ = try await apiKeyClient.getCustomer(appUserId: "usr_123", eTag: nil)

        let requests = IdentityTokenTestURLProtocol.requests
        XCTAssertEqual(requests.count, 4)

        // Public catalog route: ONLY X-API-Key, never Authorization JWT.
        XCTAssertTrue(requests[0].url?.path.hasPrefix(PublicCatalog.prefix) == true)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))

        // Non-catalog requests in .bearer mode: dual headers with trimmed JWT.
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer eyJ.jwt.token")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer eyJ.jwt.token")

        // Non-catalog request in .apiKey mode: dual headers as well.
        XCTAssertEqual(requests[3].value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertEqual(requests[3].value(forHTTPHeaderField: "Authorization"), "Bearer eyJ.jwt.apikeymode")

        // Provider was never called for the public catalog request.
        XCTAssertEqual(providerCalls.withLock { $0 }, [false, false, false])
    }

    func testNilIdentityTokenFallsBackToAPIKeyOnly() async throws {
        let tokenBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (
                    response,
                    Data(#"{"customer":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"requestId":"req_anon"}"#.utf8)
                )
            }
        }

        let bearerClient = makeClient(headerMode: .bearer) { _ in
            tokenBox.withLock { $0 }
        }
        _ = try await bearerClient.getCustomer(appUserId: "appactor-anon-1", eTag: nil)
        tokenBox.withLock { $0 = "   \n  " }
        _ = try await bearerClient.getCustomer(appUserId: "appactor-anon-1", eTag: nil)

        tokenBox.withLock { $0 = nil }
        let apiKeyClient = makeClient(headerMode: .apiKey) { _ in
            tokenBox.withLock { $0 }
        }
        _ = try await apiKeyClient.getCustomer(appUserId: "appactor-anon-1", eTag: nil)

        let requests = IdentityTokenTestURLProtocol.requests
        XCTAssertEqual(requests.count, 3)

        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer \(apiKey)")
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "X-API-Key"))

        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer \(apiKey)")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "X-API-Key"))

        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Authorization"))
    }

    func testUnauthorized401RefreshesTokenOnceWithFreshNonceAndDoesNotLoop() async throws {
        // Part 1: Retryable GET succeeds after 1x 401 refresh with fresh nonce and stripped ETag.
        let calls = OSAllocatedUnfairLock(initialState: [Bool]())
        let attempt = OSAllocatedUnfairLock(initialState: 0)
        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let index = attempt.withLock { count in
                    count += 1
                    return count
                }
                let isFirst = index == 1
                let status = isFirst ? 401 : 200
                let body = isFirst
                    ? #"{"error":{"code":"UNAUTHORIZED","message":"Expired JWT"},"requestId":"req_401"}"#
                    : #"{"customer":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"requestId":"req_ok"}"#
                return (
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }
        }

        let client = makeClient { forceRefresh in
            calls.withLock { $0.append(forceRefresh) }
            return forceRefresh ? "refreshed_jwt" : "stale_jwt"
        }

        let result = try await client.getCustomer(appUserId: "usr_1", eTag: "\"etag_v1\"")
        guard case .fresh(_, _, let requestId, _) = result else {
            return XCTFail("Expected .fresh customer after 401 refresh retry")
        }
        XCTAssertEqual(requestId, "req_ok")
        XCTAssertEqual(calls.withLock { $0 }, [false, true])

        let firstGet = IdentityTokenTestURLProtocol.requests[0]
        let retryGet = IdentityTokenTestURLProtocol.requests[1]
        XCTAssertEqual(firstGet.value(forHTTPHeaderField: "Authorization"), "Bearer stale_jwt")
        XCTAssertEqual(firstGet.value(forHTTPHeaderField: "If-None-Match"), "\"etag_v1\"")
        XCTAssertEqual(retryGet.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed_jwt")
        XCTAssertEqual(retryGet.value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertNil(retryGet.value(forHTTPHeaderField: "If-None-Match"))
        let firstNonce = try XCTUnwrap(firstGet.value(forHTTPHeaderField: "X-AppActor-Nonce"))
        let retryNonce = try XCTUnwrap(retryGet.value(forHTTPHeaderField: "X-AppActor-Nonce"))
        XCTAssertNotEqual(firstNonce, retryNonce)

        // Part 2: Single-attempt POST (postRedeemStripe) also refreshes once on 401 and succeeds.
        IdentityTokenTestURLProtocol.reset()
        calls.withLock { $0 = [] }
        attempt.withLock { $0 = 0 }
        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let index = attempt.withLock { count in
                    count += 1
                    return count
                }
                let isFirst = index == 1
                let status = isFirst ? 401 : 200
                let body = isFirst
                    ? #"{"error":{"code":"UNAUTHORIZED","message":"Expired JWT"},"requestId":"req_401"}"#
                    : #"{"customerInfo":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}},"syncedTransactions":1,"ownershipTransferred":false,"requestId":"req_red_ok"}"#
                return (
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }
        }

        let redeemResult = try await client.postRedeemStripe(
            AppActorStripeRedemptionRequest(appUserId: "usr_1", token: "tok_1")
        )
        guard case .success(_, _, _, let redeemRequestId, _) = redeemResult else {
            return XCTFail("Expected redeem success after 401 refresh retry")
        }
        XCTAssertEqual(redeemRequestId, "req_red_ok")
        XCTAssertEqual(calls.withLock { $0 }, [false, true])
        XCTAssertEqual(IdentityTokenTestURLProtocol.requests.count, 2)
        XCTAssertNotEqual(
            IdentityTokenTestURLProtocol.requests[0].value(forHTTPHeaderField: "X-AppActor-Nonce"),
            IdentityTokenTestURLProtocol.requests[1].value(forHTTPHeaderField: "X-AppActor-Nonce")
        )

        // Part 3: Persistent 401 stops after a single refresh (no retry loop).
        IdentityTokenTestURLProtocol.reset()
        calls.withLock { $0 = [] }
        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let body = #"{"error":{"code":"UNAUTHORIZED","message":"Invalid JWT"},"requestId":"req_401_perm"}"#
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }
        }

        do {
            _ = try await client.getCustomer(appUserId: "usr_1", eTag: nil)
            XCTFail("Expected 401 error after retry also returns 401")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 401)
        }
        XCTAssertEqual(calls.withLock { $0 }, [false, true])
        XCTAssertEqual(IdentityTokenTestURLProtocol.requests.count, 2)

        // Part 4: If the refreshed retry hits a transport error and the loop retries,
        // the forced refresh budget is already consumed so provider(true) is never called again.
        IdentityTokenTestURLProtocol.reset()
        calls.withLock { $0 = [] }
        attempt.withLock { $0 = 0 }
        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let index = attempt.withLock { count in
                    count += 1
                    return count
                }
                if index == 2 {
                    throw URLError(.timedOut)
                }
                let body = #"{"error":{"code":"UNAUTHORIZED","message":"Invalid JWT"},"requestId":"req_401_retry_timeout"}"#
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }
        }

        do {
            _ = try await client.getCustomer(appUserId: "usr_1", eTag: nil)
            XCTFail("Expected 401 error after timeout retry")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 401)
        }
        XCTAssertEqual(calls.withLock { $0 }, [false, true, false])
        XCTAssertEqual(IdentityTokenTestURLProtocol.requests.count, 3)
    }

    @MainActor
    func testLogInWithoutAppUserIdRejectsNilOrBlankTokenWithZeroRequests() async throws {
        let storage = InMemoryPaymentStorage()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IdentityTokenAuthTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let client = makeClient()
        let config = AppActorPaymentConfiguration(apiKey: apiKey, baseURL: baseURL)
        AppActor.shared.configureForTesting(
            config: config,
            client: client,
            storage: storage,
            etagManager: AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        )

        let calls = OSAllocatedUnfairLock(initialState: [Bool]())
        let tokenBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        AppActor.shared.setIdentityTokenProvider { forceRefresh in
            calls.withLock { $0.append(forceRefresh) }
            return tokenBox.withLock { $0 }
        }

        for candidate in [Optional<String>.none, "   \n  "] {
            calls.withLock { $0 = [] }
            tokenBox.withLock { $0 = candidate }
            do {
                _ = try await AppActor.shared.logInWithIdentityToken()
                XCTFail("Expected logInWithIdentityToken() with nil or blank token to throw validationError")
            } catch let error as AppActorError {
                XCTAssertEqual(error.kind, .validation)
            }
            XCTAssertEqual(calls.withLock { $0 }, [false])
            XCTAssertTrue(AppActor.shared.isAnonymous)
        }

        // Direct client.login with nil newAppUserId and nil token also guards with 0 HTTP calls.
        calls.withLock { $0 = [] }
        tokenBox.withLock { $0 = nil }
        do {
            _ = try await client.login(AppActorLoginRequest(currentAppUserId: "appactor-anon-1", newAppUserId: nil))
            XCTFail("Expected client.login without newAppUserId or token to throw validationError")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
        }
        XCTAssertEqual(calls.withLock { $0 }, [false])
        XCTAssertEqual(IdentityTokenTestURLProtocol.requests.count, 0)
    }

    @MainActor
    func testLogInWithoutAppUserIdSendsJWTAndAdoptsCanonicalServerAppUserId() async throws {
        let canonicalUserId = "usr_12345678-1234-4234-8234-1234567890ab"
        let storage = InMemoryPaymentStorage()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IdentityTokenAuthTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let client = makeClient()
        let config = AppActorPaymentConfiguration(apiKey: apiKey, baseURL: baseURL)
        AppActor.shared.configureForTesting(
            config: config,
            client: client,
            storage: storage,
            etagManager: AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
        )

        // Missing provider fails cleanly with validationError.
        do {
            _ = try await AppActor.shared.logInWithIdentityToken()
            XCTFail("Expected logInWithIdentityToken() without identityTokenProvider to fail")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
        }

        let anonymousId = try XCTUnwrap(AppActor.shared.appUserId)
        XCTAssertTrue(AppActor.shared.isAnonymous)

        let providerCalls = OSAllocatedUnfairLock(initialState: [Bool]())
        AppActor.shared.setIdentityTokenProvider { forceRefresh in
            providerCalls.withLock { $0.append(forceRefresh) }
            return "login_provider_jwt"
        }

        IdentityTokenTestURLProtocol.state.withLock { state in
            state.handler = { request in
                let body = """
                {"requestId":"req_jwt_login","appUserId":"\(canonicalUserId)","customer":{"entitlements":{},"subscriptions":{},"nonSubscriptions":{}}}
                """
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }
        }

        let info = try await AppActor.shared.logInWithIdentityToken()

        XCTAssertEqual(providerCalls.withLock { $0 }, [false])
        XCTAssertEqual(info.appUserId, canonicalUserId)
        XCTAssertEqual(AppActor.shared.appUserId, canonicalUserId)
        XCTAssertFalse(AppActor.shared.isAnonymous)

        let loginRequest = try XCTUnwrap(IdentityTokenTestURLProtocol.requests.first)
        XCTAssertEqual(loginRequest.url?.path, "/v1/payment/login")
        XCTAssertEqual(loginRequest.value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertEqual(loginRequest.value(forHTTPHeaderField: "Authorization"), "Bearer login_provider_jwt")

        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: IdentityTokenTestURLProtocol.bodies[0]) as? [String: Any]
        )
        XCTAssertEqual(json["currentAppUserId"] as? String, anonymousId)
        XCTAssertNil(json["newAppUserId"], "JWT-native logInWithIdentityToken() must omit newAppUserId from JSON")

        await AppActor.shared.reset()
        XCTAssertNil(AppActor.shared.paymentContext.identityTokenProvider)
    }
}
