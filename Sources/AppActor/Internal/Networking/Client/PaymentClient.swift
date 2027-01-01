import Foundation
import os

// MARK: - Protocol

/// Abstraction for payment HTTP calls. Enables testing with mocks.
protocol AppActorPaymentClientProtocol: Sendable {
    var supportsLaunchIdentify: Bool { get }
    func identifyLaunch(_ request: AppActorLaunchRequest) async throws -> AppActorLaunchResponse?
    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult
    func login(_ request: AppActorLoginRequest, prefetchedIdentityToken: String?) async throws -> AppActorLoginResult
    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult
    func fetchOfferings(eTag: String?, cachedBodySha256: String?) async throws -> (AppActorOfferingsFetchResult, ResponseMetadata)
    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult
    func fetchCustomer(appUserId: String, eTag: String?) async throws -> (AppActorCustomerFetchResult, ResponseMetadata)
    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult
    func fetchRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?, cachedBodySha256: String?) async throws -> (AppActorRemoteConfigFetchResult, ResponseMetadata)
    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse
    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult
    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse
    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult
    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult

    // ASA (Apple Search Ads)
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO

    // Integration Context v1
    func createIntegrationSession(appUserId: String, request: IntegrationSessionCreateRequest) async throws -> IntegrationSessionResponseDTO
    func getIntegrationContext(appUserId: String, installId: String, installProof: String) async throws -> IntegrationContextStateResponseDTO
    func postIntegrationContext(appUserId: String, request: IntegrationContextWriteRequest, installProof: String) async throws -> IntegrationContextWriteResponseDTO
    func postLogout(_ request: IntegrationLogoutRequest, installProof: String) async throws -> AppActorMutationResult
    func setIdentityTokenProvider(_ provider: AppActorIdentityTokenProvider?)
}

extension AppActorPaymentClientProtocol {
    var supportsLaunchIdentify: Bool { false }
    func identifyLaunch(_ request: AppActorLaunchRequest) async throws -> AppActorLaunchResponse? { nil }
    func login(_ request: AppActorLoginRequest, prefetchedIdentityToken: String?) async throws -> AppActorLoginResult {
        try await login(request)
    }
    func setIdentityTokenProvider(_ provider: AppActorIdentityTokenProvider?) {}
    func fetchCustomer(appUserId: String, eTag: String?) async throws -> (AppActorCustomerFetchResult, ResponseMetadata) {
        (try await getCustomer(appUserId: appUserId, eTag: eTag), ResponseMetadata())
    }

    func fetchRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?, cachedBodySha256: String?) async throws -> (AppActorRemoteConfigFetchResult, ResponseMetadata) {
        (try await getRemoteConfigs(appUserId: appUserId, appVersion: appVersion, country: country, eTag: eTag), ResponseMetadata())
    }

    func fetchOfferings(eTag: String?, cachedBodySha256: String?) async throws -> (AppActorOfferingsFetchResult, ResponseMetadata) {
        (try await getOfferings(eTag: eTag), ResponseMetadata())
    }

    func createIntegrationSession(
        appUserId: String,
        request: IntegrationSessionCreateRequest
    ) async throws -> IntegrationSessionResponseDTO {
        throw AppActorError.notAvailable("Integration context endpoint is not implemented by this client.")
    }

    func getIntegrationContext(
        appUserId: String,
        installId: String,
        installProof: String
    ) async throws -> IntegrationContextStateResponseDTO {
        throw AppActorError.notAvailable("Integration context endpoint is not implemented by this client.")
    }

    func postIntegrationContext(
        appUserId: String,
        request: IntegrationContextWriteRequest,
        installProof: String
    ) async throws -> IntegrationContextWriteResponseDTO {
        throw AppActorError.notAvailable("Integration context endpoint is not implemented by this client.")
    }

    func postLogout(
        _ request: IntegrationLogoutRequest,
        installProof: String
    ) async throws -> AppActorMutationResult {
        throw AppActorError.notAvailable("Logout endpoint is not implemented by this client.")
    }
}

// MARK: - Live Client

/// URLSession-based payment API client with retry support.
final class AppActorPaymentClient: AppActorPaymentClientProtocol, Sendable {

    private let legacyCatalogRoutes = OSAllocatedUnfairLock(initialState: Set<String>())
    private let identityTokenProviderBox: OSAllocatedUnfairLock<AppActorIdentityTokenProvider?>

    func setIdentityTokenProvider(_ provider: AppActorIdentityTokenProvider?) {
        identityTokenProviderBox.withLock { $0 = provider }
    }

    func currentIdentityTokenProvider() -> AppActorIdentityTokenProvider? {
        identityTokenProviderBox.withLock { $0 }
    }

    private func catalogRequest<T>(
        _ route: String, legacyPath: String, useCatalog: Bool = true,
        fetch: (String) async throws -> T
    ) async throws -> T {
        if useCatalog && !legacyCatalogRoutes.withLock({ $0.contains(route) }) {
            let path = PublicCatalog.prefix + PublicCatalog.hash(Data(apiKey.utf8)) + "/" + route
            do {
                return try await fetch(path)
            } catch let error as AppActorError where error.httpStatus == 404 {
                _ = legacyCatalogRoutes.withLock { $0.insert(route) }
            }
        }
        return try await fetch(legacyPath)
    }

    let baseURL: URL
    let apiKey: String
    let headerMode: AppActorPaymentConfiguration.HeaderMode
    let session: URLSession
    let encoder: JSONEncoder
    let decoder: JSONDecoder
    let maxRetries: Int
    let verifySignatures: Bool
    let requireSignatures: Bool
    let responseLogger: (@Sendable (_ path: String, _ status: Int, _ body: Data) -> Void)?
    static let signatureTargetHeader = "X-AppActor-Signature-Target"
    static let signatureTargetPathQuery = "path-query"
    static let signatureBindingHeader = "X-AppActor-Signature-Binding"
    static let signatureStatusHeader = "X-AppActor-Signature-Status"
    static let signatureApiKeyHeader = "X-AppActor-Signature-Api-Key"
    private static let remoteConfigRequiresUserContextHeader = "X-AppActor-Remote-Config-Requires-User-Context"
    static let installProofHeader = "x-appactor-install-proof"

    init(
        baseURL: URL,
        apiKey: String,
        headerMode: AppActorPaymentConfiguration.HeaderMode = .bearer,
        session: URLSession? = nil,
        maxRetries: Int = 3,
        verifySignatures: Bool = true,
        requireSignatures: Bool = true,
        identityTokenProvider: AppActorIdentityTokenProvider? = nil,
        responseLogger: (@Sendable (_ path: String, _ status: Int, _ body: Data) -> Void)? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.headerMode = headerMode
        self.identityTokenProviderBox = OSAllocatedUnfairLock(initialState: identityTokenProvider)
        // Use an ephemeral session by default so URLSession's HTTP cache does NOT
        // transparently convert 304→200 (which would strip response-signing headers).
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            self.session = URLSession(configuration: config)
        }
        self.maxRetries = maxRetries
        // requireSignatures implies verifySignatures — prevent silent bypass
        self.verifySignatures = verifySignatures || requireSignatures
        self.requireSignatures = requireSignatures
        self.responseLogger = responseLogger

        let enc = JSONEncoder()
        enc.keyEncodingStrategy = .useDefaultKeys
        self.encoder = enc

        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .useDefaultKeys
        self.decoder = dec
    }

    // MARK: - Public API

    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult {
        try await login(request, prefetchedIdentityToken: nil)
    }

    func login(_ request: AppActorLoginRequest, prefetchedIdentityToken: String?) async throws -> AppActorLoginResult {
        let path = "/v1/payment/login"
        var normalizedPrefetchedToken: String?
        if let trimmed = prefetchedIdentityToken?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            normalizedPrefetchedToken = trimmed
        }
        if request.newAppUserId == nil, normalizedPrefetchedToken == nil {
            guard let provider = currentIdentityTokenProvider() else {
                throw AppActorError.validationError("logInWithIdentityToken() requires an identityTokenProvider to be configured.")
            }
            guard let token = try await Self.fetchInitialIdentityToken(using: provider, path: path) else {
                throw AppActorError.validationError("logInWithIdentityToken() requires identityTokenProvider to return a non-empty token.")
            }
            normalizedPrefetchedToken = token
        }

        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30

        Log.network.debug("login request → \(Self.loggedPath(path))")

        return try await performRetryableRequest(
            urlRequest,
            path: path,
            sentNonce: nonce,
            prefetchedIdentityToken: normalizedPrefetchedToken
        ) { data, http, signatureVerified, requestId in
            guard (200..<300).contains(http.statusCode) else {
                throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
            }
            let dto: AppActorLoginResponseDTO
            do {
                dto = try self.decoder.decode(AppActorLoginResponseDTO.self, from: data)
            } catch {
                Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                throw AppActorError.decodingError(error, requestId: requestId)
            }
            let customerInfo = AppActorCustomerInfo(
                dto: dto.customer,
                appUserId: dto.appUserId,
                requestDate: dto.requestDate,
                requestId: dto.requestId
            )
            let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
            return AppActorLoginResult(
                appUserId: dto.appUserId,
                customerInfo: customerInfo,
                customerETag: responseETag,
                requestId: dto.requestId ?? requestId,
                signatureVerified: signatureVerified
            )
        }
    }

    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult {
        try await fetchOfferings(eTag: eTag, cachedBodySha256: nil).0
    }

    func fetchOfferings(eTag: String?, cachedBodySha256: String?) async throws -> (AppActorOfferingsFetchResult, ResponseMetadata) {
        try await catalogRequest("offerings", legacyPath: "/v1/payment/offerings") { path in
            try await requestOfferings(path: path, eTag: eTag, cachedBodySha256: cachedBodySha256)
        }
    }

    private func requestOfferings(path: String, eTag: String?, cachedBodySha256: String?) async throws -> (AppActorOfferingsFetchResult, ResponseMetadata) {
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.timeoutInterval = 30

        // Older cache entries lack the raw body digest required to verify a catalog 304.
        let validator = path.hasPrefix(PublicCatalog.prefix) && cachedBodySha256 == nil ? nil : eTag
        return try await performRetryableRequest(urlRequest, path: path, sentNonce: nonce, eTag: validator, cachedBodySha256: cachedBodySha256) { data, http, signatureVerified, requestId in
            switch http.statusCode {
            case 200:
                let dto: AppActorOfferingsResponseDTO
                do {
                    let envelope = try self.decoder.decode(AppActorPaymentResponse<AppActorOfferingsResponseDTO>.self, from: data)
                    dto = envelope.data
                } catch {
                    Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                    throw AppActorError.decodingError(error, requestId: requestId)
                }
                let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
                return (.fresh(dto, eTag: responseETag, requestId: requestId, signatureVerified: signatureVerified), .catalog(http, body: data))

            case 304:
                let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
                return (.notModified(eTag: responseETag, requestId: requestId), .catalog(http, body: data))

            default:
                throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
            }
        }
    }

    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        try await fetchCustomer(appUserId: appUserId, eTag: eTag).0
    }

    func fetchCustomer(appUserId: String, eTag: String?) async throws -> (AppActorCustomerFetchResult, ResponseMetadata) {
        let path = "/v1/customers/\(encodedPathSegment(appUserId))"
        var urlRequest = URLRequest(url: try url(encodedPath: path))
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.timeoutInterval = 30

        return try await performRetryableRequest(
            urlRequest,
            path: path,
            sentNonce: nonce,
            eTag: eTag,
            additionalNonRetryHandler: { statusCode, data, signatureVerified, requestId in
                guard statusCode == 404, signatureVerified else { return nil }
                Log.network.error("404 \(Self.loggedPath(path)): customer not found")
                throw AppActorError.customerNotFound(appUserId: appUserId, requestId: requestId)
            },
            onSuccess: { data, http, signatureVerified, requestId in
                switch http.statusCode {
                case 200:
                    let dto: AppActorCustomerResponseDTO
                    do {
                        dto = try self.decoder.decode(AppActorCustomerResponseDTO.self, from: data)
                    } catch {
                        Log.network.error("Decode failed for \(Self.loggedPath(path)) (\(data.count) bytes): \(error)")
                        throw AppActorError.decodingError(error, requestId: requestId)
                    }
                    let info = AppActorCustomerInfo(dto: dto.customer, appUserId: appUserId, requestDate: dto.requestDate, requestId: dto.requestId)
                    let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
                    return (.fresh(info, eTag: responseETag, requestId: dto.requestId ?? requestId, signatureVerified: signatureVerified), .customer(http, body: data))

                case 304:
                    let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
                    return (.notModified(eTag: responseETag, requestId: requestId), .customer(http, body: data))

                default:
                    throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
                }
            }
        )
    }

    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult {
        try await fetchRemoteConfigs(appUserId: appUserId, appVersion: appVersion, country: country, eTag: eTag, cachedBodySha256: nil).0
    }

    func fetchRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?, cachedBodySha256: String?) async throws -> (AppActorRemoteConfigFetchResult, ResponseMetadata) {
        try await catalogRequest("remote-config", legacyPath: "/v1/remote-config", useCatalog: appUserId == nil) { path in
            try await requestRemoteConfigs(path: path, appUserId: appUserId, appVersion: appVersion, country: country, eTag: eTag, cachedBodySha256: cachedBodySha256)
        }
    }

    private func requestRemoteConfigs(path: String, appUserId: String?, appVersion: String?, country: String?, eTag: String?, cachedBodySha256: String?) async throws -> (AppActorRemoteConfigFetchResult, ResponseMetadata) {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        var queryItems: [URLQueryItem] = []
        if let appUserId { queryItems.append(URLQueryItem(name: "app_user_id", value: appUserId)) }
        if let appVersion { queryItems.append(URLQueryItem(name: "app_version", value: appVersion)) }
        if let country { queryItems.append(URLQueryItem(name: "country", value: country)) }
        if path.hasPrefix(PublicCatalog.prefix) {
            components.percentEncodedQuery = PublicCatalog.query(appVersion: appVersion, country: country)
        } else if !queryItems.isEmpty { setQuery(queryItems, on: &components) }

        guard let url = components.url else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.timeoutInterval = 30

        let validator = path.hasPrefix(PublicCatalog.prefix) && cachedBodySha256 == nil ? nil : eTag
        return try await performRetryableRequest(urlRequest, path: path, sentNonce: nonce, eTag: validator, cachedBodySha256: cachedBodySha256) { data, http, signatureVerified, requestId in
            switch http.statusCode {
            case 200:
                let items: [AppActorRemoteConfigItemDTO]
                do {
                    let envelope = try self.decoder.decode(AppActorPaymentResponse<[AppActorRemoteConfigItemDTO]>.self, from: data)
                    items = envelope.data
                } catch {
                    Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                    throw AppActorError.decodingError(error, requestId: requestId)
                }
                let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
                return (.fresh(
                    items,
                    eTag: responseETag,
                    requestId: requestId,
                    signatureVerified: signatureVerified,
                    requiresUserContext: self.parseBooleanHeader(
                        http.value(forHTTPHeaderField: Self.remoteConfigRequiresUserContextHeader)
                    )
                ), .catalog(http, body: data))

            case 304:
                let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
                return (.notModified(
                    eTag: responseETag,
                    requestId: requestId,
                    requiresUserContext: self.parseBooleanHeader(
                        http.value(forHTTPHeaderField: Self.remoteConfigRequiresUserContextHeader)
                    )
                ), .catalog(http, body: data))

            default:
                throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
            }
        }
    }

    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse {
        let path = "/v1/payment/receipts/apple"
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30

        // Single attempt — no HTTP-level retry. Retry is handled by ReceiptProcessor queue.
        do {
            let (data, http, signatureVerified) = try await performRawRequest(urlRequest, path: path, sentNonce: nonce)
            let requestId = extractRequestId(from: data)

            switch http.statusCode {
            case 200..<300:
                do {
                    let decoded = try decoder.decode(AppActorReceiptPostResponse.self, from: data)
                    return AppActorReceiptPostResponse(
                        status: decoded.status,
                        customer: decoded.customer,
                        error: decoded.error,
                        retryAfterSeconds: decoded.retryAfterSeconds,
                        requestId: decoded.requestId,
                        requestDate: decoded.requestDate,
                        finishTransaction: decoded.finishTransaction,
                        signatureVerified: signatureVerified
                    )
                } catch {
                    Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                    throw AppActorError.decodingError(error, requestId: requestId)
                }

            case 429:
                let serverError = makeServerError(
                    statusCode: 429,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
                Log.network.warn("Rate limited on \(Self.loggedPath(path)), retryAfter=\(serverError.retryAfterSeconds.map { "\($0)s" } ?? "–")")
                throw serverError

            case 400..<500:
                let serverError = makeServerError(
                    statusCode: http.statusCode,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
                Log.network.error("\(http.statusCode) \(Self.loggedPath(path)) (signed=\(signatureVerified)): code=\(serverError.code ?? "nil") message=\(serverError.message ?? "nil")")
                throw serverError

            default:
                throw makeServerError(
                    statusCode: http.statusCode,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
            }
        } catch let error as AppActorError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw AppActorError.networkError(error)
        }
    }

    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult {
        let path = "/v1/payment/restore/apple"
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30

        Log.network.debug("restore request → \(Self.loggedPath(path))")

        return try await performRetryableRequest(urlRequest, path: path, sentNonce: nonce) { data, http, signatureVerified, requestId in
            guard (200..<300).contains(http.statusCode) else {
                throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
            }
            let envelope: AppActorPaymentResponse<AppActorRestoreResponseData>
            do {
                envelope = try self.decoder.decode(AppActorPaymentResponse<AppActorRestoreResponseData>.self, from: data)
            } catch {
                Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                throw AppActorError.decodingError(error, requestId: requestId)
            }
            let customerInfo = AppActorCustomerInfo(
                dto: envelope.data.customer,
                appUserId: request.appUserId,
                requestDate: envelope.requestDate ?? envelope.data.requestDate
                    ?? envelope.snapshotDate ?? envelope.data.snapshotDate
                    ?? envelope.data.serverTime,
                requestId: envelope.requestId
            )
            let responseETag = self.normalizeETag(http.value(forHTTPHeaderField: "ETag"))
            return AppActorRestoreResult(
                customerInfo: customerInfo,
                restoredCount: envelope.data.restoredCount,
                transferred: envelope.data.transferred,
                recordedTransactionIds: Set(envelope.data.items.filter(\.isRecorded).map(\.transactionId)),
                conflictTransactionIds: Set(envelope.data.items.filter(\.isConflict).map(\.transactionId)),
                requestId: envelope.requestId ?? requestId,
                customerETag: responseETag,
                signatureVerified: signatureVerified
            )
        }
    }

    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse {
        let path = "/v1/payment/redemptions/stripe"
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30

        // Single attempt — redemption tokens are single-use and must not be retried automatically.
        do {
            let (data, http, signatureVerified) = try await performRawRequest(urlRequest, path: path, sentNonce: nonce)
            let requestId = extractRequestId(from: data)

            switch http.statusCode {
            case 200..<300:
                do {
                    let decoded = try decoder.decode(AppActorStripeRedemptionResponseDTO.self, from: data)
                    let resolvedRequestId = decoded.requestId ?? requestId
                    let info = decoded.customerInfo.toCustomerInfo(
                        fallbackAppUserId: request.appUserId,
                        requestId: resolvedRequestId
                    )
                    return .success(
                        customerInfo: info,
                        syncedTransactions: decoded.syncedTransactions ?? 0,
                        ownershipTransferred: decoded.ownershipTransferred ?? false,
                        requestId: resolvedRequestId,
                        signatureVerified: signatureVerified
                    )
                } catch {
                    Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                    throw AppActorError.decodingError(error, requestId: requestId)
                }

            case 404:
                if parseErrorEnvelope(from: data)?.code?.lowercased() == "redemption_token_expired" {
                    return .expired
                }
                return .invalidToken

            case 409:
                let serverError = makeServerError(
                    statusCode: 409,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
                if serverError.code?.lowercased() == "already_owned" {
                    return .alreadyOwned
                }
                throw serverError

            default:
                throw makeServerError(
                    statusCode: http.statusCode,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
            }
        } catch let error as AppActorError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw AppActorError.networkError(error)
        }
    }

    // MARK: - Customer Attributes

    func patchAttributes(
        appUserId: String,
        request: AppActorSetAttributesRequest
    ) async throws -> AppActorMutationResult {
        let encodedId = encodedPathSegment(appUserId)
        return try await performMutation(
            method: "PATCH",
            path: "/v1/payment/users/\(encodedId)/attributes",
            body: request
        )
    }

    func deleteAttribute(
        appUserId: String,
        key: String
    ) async throws -> AppActorMutationResult {
        let encodedId = encodedPathSegment(appUserId)
        let encodedKey = encodedPathSegment(key)
        return try await performMutation(
            method: "DELETE",
            path: "/v1/payment/users/\(encodedId)/attributes/\(encodedKey)",
            body: Optional<AppActorSetAttributesRequest>.none
        )
    }

}
