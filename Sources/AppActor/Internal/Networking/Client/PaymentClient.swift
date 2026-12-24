import Foundation
import os

// MARK: - Protocol

/// Abstraction for payment HTTP calls. Enables testing with mocks.
protocol AppActorPaymentClientProtocol: Sendable {
    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult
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

    // Experiments
    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult
    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool

    // Experiment sticky-token aware overloads (default implementations preserve mock compatibility)
    func login(_ request: AppActorLoginRequest, stickyToken: String?) async throws -> AppActorLoginResult
    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?, stickyToken: String?) async throws -> AppActorExperimentsEvaluateFetchResult
    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO, stickyToken: String?) async throws -> AppActorExperimentExposureFetchResult

    // ASA (Apple Search Ads)
    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO

    // Integration Context v1
    func createIntegrationSession(appUserId: String, request: IntegrationSessionCreateRequest) async throws -> IntegrationSessionResponseDTO
    func getIntegrationContext(appUserId: String, installId: String, installProof: String) async throws -> IntegrationContextStateResponseDTO
    func postIntegrationContext(appUserId: String, request: IntegrationContextWriteRequest, installProof: String) async throws -> IntegrationContextWriteResponseDTO
    func postLogout(_ request: IntegrationLogoutRequest, installProof: String) async throws -> AppActorMutationResult
}

extension AppActorPaymentClientProtocol {
    func fetchCustomer(appUserId: String, eTag: String?) async throws -> (AppActorCustomerFetchResult, ResponseMetadata) {
        (try await getCustomer(appUserId: appUserId, eTag: eTag), ResponseMetadata())
    }

    func fetchRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?, cachedBodySha256: String?) async throws -> (AppActorRemoteConfigFetchResult, ResponseMetadata) {
        (try await getRemoteConfigs(appUserId: appUserId, appVersion: appVersion, country: country, eTag: eTag), ResponseMetadata())
    }

    func fetchOfferings(eTag: String?, cachedBodySha256: String?) async throws -> (AppActorOfferingsFetchResult, ResponseMetadata) {
        (try await getOfferings(eTag: eTag), ResponseMetadata())
    }

    func login(_ request: AppActorLoginRequest, stickyToken: String?) async throws -> AppActorLoginResult {
        try await login(request)
    }

    func evaluateExperiments(
        appUserId: String,
        appVersion: String?,
        country: String?,
        stickyToken: String?
    ) async throws -> AppActorExperimentsEvaluateFetchResult {
        try await evaluateExperiments(appUserId: appUserId, appVersion: appVersion, country: country)
    }

    func postExperimentExposure(
        appUserId: String,
        request: AppActorExperimentExposureRequestDTO,
        stickyToken: String?
    ) async throws -> AppActorExperimentExposureFetchResult {
        let accepted = try await postExperimentExposure(appUserId: appUserId, request: request)
        return AppActorExperimentExposureFetchResult(accepted: accepted, stickyToken: nil)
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

    private let baseURL: URL
    private let apiKey: String
    private let headerMode: AppActorPaymentConfiguration.HeaderMode
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let maxRetries: Int
    private let verifySignatures: Bool
    private let requireSignatures: Bool
    private let responseLogger: (@Sendable (_ path: String, _ status: Int, _ body: Data) -> Void)?
    private static let signatureTargetHeader = "X-AppActor-Signature-Target"
    private static let signatureTargetPathQuery = "path-query"
    private static let signatureBindingHeader = "X-AppActor-Signature-Binding"
    private static let signatureStatusHeader = "X-AppActor-Signature-Status"
    private static let signatureApiKeyHeader = "X-AppActor-Signature-Api-Key"
    private static let remoteConfigRequiresUserContextHeader = "X-AppActor-Remote-Config-Requires-User-Context"
    private static let experimentStickyHeader = AppActorExperimentStickyToken.headerName
    private static let installProofHeader = "x-appactor-install-proof"

    private static func stickyAction(from response: HTTPURLResponse) -> AppActorExperimentStickyAction? {
        response.value(forHTTPHeaderField: "X-AppActor-Experiment-Sticky-Action")
            .flatMap { AppActorExperimentStickyAction(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    }

    init(
        baseURL: URL,
        apiKey: String,
        headerMode: AppActorPaymentConfiguration.HeaderMode = .bearer,
        session: URLSession? = nil,
        maxRetries: Int = 3,
        verifySignatures: Bool = true,
        requireSignatures: Bool = true,
        responseLogger: (@Sendable (_ path: String, _ status: Int, _ body: Data) -> Void)? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.headerMode = headerMode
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
        try await login(request, stickyToken: nil)
    }

    func login(_ request: AppActorLoginRequest, stickyToken: String?) async throws -> AppActorLoginResult {
        let path = "/v1/payment/login"
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let sanitizedSticky = AppActorExperimentStickyToken.sanitize(stickyToken) {
            urlRequest.setValue(sanitizedSticky, forHTTPHeaderField: Self.experimentStickyHeader)
        }
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30

        Log.network.debug("login request → \(Self.loggedPath(path))")

        return try await performRetryableRequest(urlRequest, path: path, sentNonce: nonce) { data, http, signatureVerified, requestId in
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
            let responseSticky = AppActorExperimentStickyToken.sanitize(
                http.value(forHTTPHeaderField: Self.experimentStickyHeader)
            )
            return AppActorLoginResult(
                appUserId: dto.appUserId,
                customerInfo: customerInfo,
                customerETag: responseETag,
                requestId: dto.requestId ?? requestId,
                signatureVerified: signatureVerified,
                experimentStickyToken: responseSticky,
                stickyAction: Self.stickyAction(from: http)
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

    // MARK: - Experiments

    func evaluateExperiments(
        appUserId: String,
        appVersion: String?,
        country: String?
    ) async throws -> AppActorExperimentsEvaluateFetchResult {
        try await evaluateExperiments(appUserId: appUserId, appVersion: appVersion, country: country, stickyToken: nil)
    }

    func evaluateExperiments(
        appUserId: String,
        appVersion: String?,
        country: String?,
        stickyToken: String?
    ) async throws -> AppActorExperimentsEvaluateFetchResult {
        let path = "/v1/experiments/evaluate"
        guard var components = URLComponents(url: try url(encodedPath: path), resolvingAgainstBaseURL: false) else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "app_user_id", value: appUserId)
        ]
        if let appVersion { queryItems.append(URLQueryItem(name: "app_version", value: appVersion)) }
        if let country { queryItems.append(URLQueryItem(name: "country", value: country)) }
        setQuery(queryItems, on: &components)

        guard let url = components.url else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let sanitizedSticky = AppActorExperimentStickyToken.sanitize(stickyToken) {
            urlRequest.setValue(sanitizedSticky, forHTTPHeaderField: Self.experimentStickyHeader)
        }
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.timeoutInterval = 30

        Log.network.debug("experiments evaluate → \(Self.loggedPath(path))")

        return try await performRetryableRequest(urlRequest, path: path, sentNonce: nonce) { data, http, signatureVerified, requestId in
            guard (200..<300).contains(http.statusCode) else {
                throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
            }
            do {
                let envelope = try self.decoder.decode(
                    AppActorPaymentResponse<AppActorExperimentsEvaluateResponseDTO>.self, from: data
                )
                let responseSticky = AppActorExperimentStickyToken.sanitize(
                    http.value(forHTTPHeaderField: Self.experimentStickyHeader)
                ) ?? AppActorExperimentStickyToken.sanitize(envelope.data.stickyToken)
                var evaluation = envelope.data
                evaluation.hasActiveExperiments = http.value(forHTTPHeaderField: "X-AppActor-Has-Active-Experiments")
                    .flatMap { Bool($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
                    ?? evaluation.hasActiveExperiments
                if let ttl = http.value(forHTTPHeaderField: "X-AppActor-Experiments-Negative-Ttl").flatMap(Double.init), ttl.isFinite {
                    evaluation.negativeTtlSeconds = ttl
                }
                evaluation.revision = http.value(forHTTPHeaderField: "X-AppActor-Experiments-Revision") ?? evaluation.revision
                return .success(
                    evaluation,
                    requestId: envelope.requestId ?? requestId,
                    signatureVerified: signatureVerified,
                    stickyToken: responseSticky,
                    stickyAction: Self.stickyAction(from: http)
                )
            } catch {
                Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                throw AppActorError.decodingError(error, requestId: requestId)
            }
        }
    }

    func postExperimentExposure(
        appUserId: String,
        request: AppActorExperimentExposureRequestDTO
    ) async throws -> Bool {
        try await postExperimentExposure(appUserId: appUserId, request: request, stickyToken: nil).accepted
    }

    func postExperimentExposure(
        appUserId: String,
        request: AppActorExperimentExposureRequestDTO,
        stickyToken: String?
    ) async throws -> AppActorExperimentExposureFetchResult {
        let path = "/v1/experiments/exposures"
        guard var components = URLComponents(url: try url(encodedPath: path), resolvingAgainstBaseURL: false) else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        setQuery([URLQueryItem(name: "app_user_id", value: appUserId)], on: &components)

        guard let url = components.url else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let sanitizedSticky = AppActorExperimentStickyToken.sanitize(stickyToken) {
            urlRequest.setValue(sanitizedSticky, forHTTPHeaderField: Self.experimentStickyHeader)
        }
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30

        Log.network.debug("experiment exposure → \(Self.loggedPath(path))")

        return try await performRetryableRequest(urlRequest, path: path, sentNonce: nonce) { data, http, signatureVerified, requestId in
            guard (200..<300).contains(http.statusCode) else {
                throw AppActorError.serverError(httpStatus: http.statusCode, code: "UNEXPECTED_STATUS", message: nil, details: nil, requestId: requestId)
            }
            do {
                let envelope = try self.decoder.decode(AppActorExperimentExposureResponseDTO.self, from: data)
                let responseSticky = AppActorExperimentStickyToken.sanitize(
                    http.value(forHTTPHeaderField: Self.experimentStickyHeader)
                )
                return AppActorExperimentExposureFetchResult(
                    accepted: envelope.accepted,
                    stickyToken: responseSticky,
                    signatureVerified: signatureVerified,
                    stickyAction: Self.stickyAction(from: http)
                )
            } catch {
                Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                throw AppActorError.decodingError(error, requestId: requestId)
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

    // MARK: - Integration Context v1

    func createIntegrationSession(
        appUserId: String,
        request: IntegrationSessionCreateRequest
    ) async throws -> IntegrationSessionResponseDTO {
        let path = "/v1/payment/users/\(encodedPathSegment(appUserId))/integration-context/sessions"
        var urlRequest = URLRequest(url: try url(encodedPath: path))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30
        let nonce = applyAuth(to: &urlRequest, path: path)

        let envelope: AppActorPaymentResponse<IntegrationSessionResponseDTO> = try await performIntegrationRequest(
            urlRequest,
            path: path,
            sentNonce: nonce
        )
        return envelope.data
    }

    func getIntegrationContext(
        appUserId: String,
        installId: String,
        installProof: String
    ) async throws -> IntegrationContextStateResponseDTO {
        let path = "/v1/payment/users/\(encodedPathSegment(appUserId))/integration-context"
        guard var components = URLComponents(url: try url(encodedPath: path), resolvingAgainstBaseURL: false) else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        setQuery([URLQueryItem(name: "installId", value: installId)], on: &components)
        guard let targetURL = components.url else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        var urlRequest = URLRequest(url: targetURL)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(installProof, forHTTPHeaderField: Self.installProofHeader)
        urlRequest.timeoutInterval = 30
        let nonce = applyAuth(to: &urlRequest, path: path)

        let envelope: AppActorPaymentResponse<IntegrationContextStateResponseDTO> = try await performIntegrationRequest(
            urlRequest,
            path: path,
            sentNonce: nonce
        )
        return envelope.data
    }

    func postIntegrationContext(
        appUserId: String,
        request: IntegrationContextWriteRequest,
        installProof: String
    ) async throws -> IntegrationContextWriteResponseDTO {
        let path = "/v1/payment/users/\(encodedPathSegment(appUserId))/integration-context"
        var urlRequest = URLRequest(url: try url(encodedPath: path))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(installProof, forHTTPHeaderField: Self.installProofHeader)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30
        let nonce = applyAuth(to: &urlRequest, path: path)

        let envelope: AppActorPaymentResponse<IntegrationContextWriteResponseDTO> = try await performIntegrationRequest(
            urlRequest,
            path: path,
            sentNonce: nonce
        )
        return envelope.data
    }

    func postLogout(
        _ request: IntegrationLogoutRequest,
        installProof: String
    ) async throws -> AppActorMutationResult {
        let path = "/v1/payment/logout"
        var urlRequest = URLRequest(url: try url(encodedPath: path))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(installProof, forHTTPHeaderField: Self.installProofHeader)
        urlRequest.httpBody = try encoder.encode(request)
        urlRequest.timeoutInterval = 30
        let nonce = applyAuth(to: &urlRequest, path: path)

        do {
            let (data, http, signatureVerified) = try await performRawRequest(urlRequest, path: path, sentNonce: nonce)
            let requestId = extractRequestId(from: data)
            guard (200..<300).contains(http.statusCode) else {
                throw makeServerError(
                    statusCode: http.statusCode,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
            }
            return AppActorMutationResult(requestId: requestId)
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

    private func performIntegrationRequest<Response: Decodable>(
        _ urlRequest: URLRequest,
        path: String,
        sentNonce: String?
    ) async throws -> Response {
        do {
            let (data, http, signatureVerified) = try await performRawRequest(urlRequest, path: path, sentNonce: sentNonce)
            let requestId = extractRequestId(from: data)
            guard (200..<300).contains(http.statusCode) else {
                throw makeServerError(
                    statusCode: http.statusCode,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )
            }
            do {
                return try decoder.decode(Response.self, from: data)
            } catch {
                Log.network.error("Decode failed for \(Self.loggedPath(path)): \(error)")
                throw AppActorError.decodingError(error, requestId: requestId)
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

    // MARK: - ASA Endpoints

    func postASAAttribution(
        _ request: AppActorASAAttributionRequest
    ) async throws -> AppActorASAAttributionResponseDTO {
        try await postASA(path: "/v1/asa/attribution", body: request)
    }

    /// Fire-and-forget style POST for ASA attribution.
    /// Single attempt — retry is managed by ASAManager.
    /// ASA responses use flat `{ status, ... }` format (not the standard `{ data, requestId }` envelope).
    private func postASA<Body: Encodable, Response: Decodable>(
        path: String,
        body: Body
    ) async throws -> Response {
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.httpBody = try encoder.encode(body)
        urlRequest.timeoutInterval = 30

        do {
            let (data, http, signatureVerified) = try await performRawRequest(urlRequest, path: path, sentNonce: nonce)
            let requestId = extractRequestId(from: data)

            switch http.statusCode {
            case 200..<300:
                do {
                    return try decoder.decode(Response.self, from: data)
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
                Log.network.error("\(http.statusCode) \(Self.loggedPath(path)): code=\(serverError.code ?? "nil") message=\(serverError.message ?? "nil")")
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

    private func performMutation<Body: Encodable>(
        method: String,
        path: String,
        body: Body?
    ) async throws -> AppActorMutationResult {
        var urlRequest = URLRequest(url: try url(encodedPath: path))
        urlRequest.httpMethod = method
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try encoder.encode(body)
        }
        let nonce = applyAuth(to: &urlRequest, path: path)
        urlRequest.timeoutInterval = 30

        do {
            let (data, http, signatureVerified) = try await performRawRequest(urlRequest, path: path, sentNonce: nonce)
            let requestId = extractRequestId(from: data)

            switch http.statusCode {
            case 200..<300:
                return AppActorMutationResult(requestId: requestId)

            case 429:
                throw makeServerError(
                    statusCode: 429,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )

            case 400..<500:
                throw makeServerError(
                    statusCode: http.statusCode,
                    data: data,
                    http: http,
                    requestId: requestId,
                    signatureVerified: signatureVerified
                )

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

    // MARK: - Internal Networking

    /// Normalize an ETag value: trim whitespace, return nil if empty.
    private func normalizeETag(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Whether a 304's ETag revalidates the one sent: an absent one does; otherwise the weak
    /// comparison the server uses (RFC 7232 §2.3.2, lib/response.ts `etagMatches`), where tags
    /// match when they are equal once a `W/` prefix is dropped.
    private func etagMatches(_ returned: String?, sent: String) -> Bool {
        guard let returned = normalizeETag(returned) else { return true }
        return AppActorETagManager.weakETagsMatch(returned, sent)
    }

    private func parseBooleanHeader(_ value: String?) -> Bool? {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return nil }
        switch normalized {
        case "true", "1", "yes":
            return true
        case "false", "0", "no":
            return false
        default:
            return nil
        }
    }

    /// The URL for a path whose dynamic segments are already percent-encoded (by
    /// `encodedPathSegment`). `appendingPathComponent` would encode the '%' again, and
    /// "auth0|x" would reach the server as "auth0%7Cx", another user.
    private func url(encodedPath path: String) throws -> URL {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        return url
    }

    /// Sets `items` as the query. URLQueryItem leaves '+' raw, and the server's query parser
    /// reads a raw '+' as a space, so "ana+ios@x.com" would reach it as another user. It goes
    /// out as %2B, as OkHttp sends it on Android. The signed target is read back from this URL.
    private func setQuery(_ items: [URLQueryItem], on components: inout URLComponents) {
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    private func encodedPathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Applies authentication header and optionally generates a nonce for response signature verification.
    /// - Returns: The generated nonce string if one was sent, `nil` for nonce-free endpoints.
    private func applyAuth(to request: inout URLRequest, path: String) -> String? {
        if path.hasPrefix(PublicCatalog.prefix) {
            request.httpShouldHandleCookies = false
            request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
            return nil
        }
        switch headerMode {
        case .bearer:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .apiKey:
            request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        }

        guard EndpointSigningPolicy.forPath(path).needsNonce else {
            request.setValue(Self.signatureTargetPathQuery, forHTTPHeaderField: Self.signatureTargetHeader)
            return nil
        }

        let nonce = ResponseSignatureVerifier.generateNonce()
        request.setValue(nonce, forHTTPHeaderField: "X-AppActor-Nonce")
        // Asks the server to sign method, path + query and body next to the nonce, so a
        // response to a rewritten request can't pass as the answer to this one; the response
        // status, so a signed answer can't pass under another one; and the API key, so another
        // project's signed answer can't pass as this app's.
        request.setValue("request", forHTTPHeaderField: Self.signatureBindingHeader)
        request.setValue("include", forHTTPHeaderField: Self.signatureStatusHeader)
        request.setValue("include", forHTTPHeaderField: Self.signatureApiKeyHeader)
        return nonce
    }

    /// The path as logged, with the app user ID masked: release builds keep warn and error lines
    /// in the device's unified log, and the ID is only percent-encoded in the path.
    static func loggedPath(_ path: String) -> String {
        for prefix in ["/v1/customers/", "/v1/payment/users/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            let tail = rest.firstIndex(of: "/").map { rest[$0...] } ?? ""
            return prefix + "{appUserId}" + tail
        }
        return path
    }

    /// Returns the exact request target (path + query) used by response signing.
    /// Query params are part of the signature so targeted resources cannot be replayed across contexts.
    ///
    /// The server reads the target back through the WHATWG URL parser, which percent-encodes
    /// `'` in the query of an https URL. Foundation leaves `'` raw there, so it is encoded
    /// here the same way; it is the only query character the two treat differently.
    static func signatureRequestTarget(for request: URLRequest, fallbackPath: String) -> String {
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

    /// Executes a single HTTP request (no retry). Returns raw (Data, HTTPURLResponse, signatureVerified).
    /// Verifies the Ed25519 response signature when enabled.
    /// The `signatureVerified` flag is `true` only when signature verification actually passed,
    /// `false` if verification was skipped (signatures not required, or an unsigned 304).
    private func performRawRequest(
        _ urlRequest: URLRequest,
        path: String,
        sentNonce: String?,
        cachedBodySha256: String? = nil
    ) async throws -> (Data, HTTPURLResponse, Bool) {
        Log.network.debug("→ \(urlRequest.httpMethod ?? "?") \(Self.loggedPath(path))")

        let (data, response) = try await session.data(for: urlRequest)

        guard let http = response as? HTTPURLResponse else {
            throw AppActorError.networkError(URLError(.badServerResponse))
        }

        let requestId = extractRequestId(from: data)
        if http.statusCode == 304 {
            Log.network.debug("← 304 \(Self.loggedPath(path)) (not modified)")
        } else {
            Log.network.debug("← \(http.statusCode) \(Self.loggedPath(path))\(requestId.map { " [\($0)]" } ?? "")")
        }

        // Log rate-limit headers for observability
        logRateLimitHeaders(from: http, path: path)

        // Verify response signature for 2xx, 304 validators, and 4xx error envelopes.
        var signatureVerified = false
        let isSuccessOrValidator = (200..<300).contains(http.statusCode) || http.statusCode == 304
        let isClientError = (400..<500).contains(http.statusCode)
        if verifySignatures && (isSuccessOrValidator || isClientError) {
            let result = ResponseSignatureVerifier.verifyWithClockCalibration(
                response: http,
                body: data,
                sentNonce: sentNonce,
                apiKey: apiKey,
                requestPath: Self.signatureRequestTarget(for: urlRequest, fallbackPath: path),
                method: urlRequest.httpMethod ?? "GET",
                requestBody: urlRequest.httpBody,
                sentETag: urlRequest.value(forHTTPHeaderField: "If-None-Match"),
                cachedBodySha256: cachedBodySha256
            )

            switch result {
            case .success:
                signatureVerified = true
                Log.signing.debug("Signature verified for \(Self.loggedPath(path))")
            case .unsigned, .signatureMissing:
                guard isSuccessOrValidator else {
                    Log.signing.debug("Unsigned \(http.statusCode) response on \(Self.loggedPath(path)) — treated as unverified")
                    break
                }
                if http.statusCode == 304 {
                    Log.signing.warn("304 response signature missing for \(Self.loggedPath(path)); forcing fresh validation")
                    break
                }
                // The server signs every JSON response on both the nonce and the salt routes, so
                // a 2xx without its signature had the headers stripped on the way. Only a response
                // with no signature at all passes, and only when signatures aren't required.
                if result == .signatureMissing || requireSignatures {
                    Log.signing.error("Response signature missing for \(Self.loggedPath(path))")
                    throw AppActorError.signatureError(.signatureMissing, requestId: requestId)
                }
                Log.signing.debug("Unsigned response accepted for \(Self.loggedPath(path)) (signatures not required)")
            case .signatureInvalid:
                guard isSuccessOrValidator else {
                    Log.signing.warn("Invalid signature on \(http.statusCode) response for \(Self.loggedPath(path))")
                    break
                }
                Log.signing.error("Response signature INVALID for \(Self.loggedPath(path))")
                throw AppActorError.signatureError(.signatureVerificationFailed, requestId: requestId)
            case .timestampOutOfRange:
                guard isSuccessOrValidator else { break }
                Log.signing.error("Response timestamp out of range for \(Self.loggedPath(path))")
                throw AppActorError.signatureError(.signatureTimestampOutOfRange, requestId: requestId)
            case .nonceMismatch:
                guard isSuccessOrValidator else { break }
                Log.signing.error("Response nonce mismatch for \(Self.loggedPath(path))")
                throw AppActorError.signatureError(.nonceMismatch, requestId: requestId)
            case .publicKeyUnavailable:
                guard isSuccessOrValidator else { break }
                Log.signing.error("Ed25519 public key unavailable")
                throw AppActorError.signatureError(.signatureVerificationFailed, requestId: requestId)
            case .intermediateCertInvalid:
                guard isSuccessOrValidator else { break }
                Log.signing.error("Intermediate key certification invalid for \(Self.loggedPath(path))")
                throw AppActorError.signatureError(.intermediateCertInvalid, requestId: requestId)
            case .intermediateKeyExpired:
                guard isSuccessOrValidator else { break }
                Log.signing.error("Intermediate signing key expired for \(Self.loggedPath(path))")
                throw AppActorError.signatureError(.intermediateKeyExpired, requestId: requestId)
            }
        }

        if !Self.shouldRedactResponseLogger(path: path) {
            responseLogger?(path, http.statusCode, data)
        }
        return (data, http, signatureVerified)
    }

    /// Never forward raw `/integration-context/sessions` bodies to `responseLogger`
    /// so the one-time `installProof` secret is never logged or persisted in diagnostics.
    static func shouldRedactResponseLogger(path: String) -> Bool {
        let normalizedPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        return normalizedPath.hasSuffix("/integration-context/sessions")
    }

    // MARK: - Retry Helper

    /// Generic retry loop with exponential backoff + jitter, shared by all retryable endpoints.
    ///
    /// Handles:
    /// - Exponential backoff with jitter (base 1s, cap 30s, overall cap 120s)
    /// - ETag stripping on retry (prevents 304 loop)
    /// - Fresh nonce per attempt for unique response binding
    /// - 429 with Retry-After header parsing
    /// - 4xx → throw immediately (except 429)
    /// - 5xx → retry
    /// - Network errors (timeout, offline, connection lost) → retry
    /// - CancellationError → propagate
    ///
    /// - Parameters:
    ///   - urlRequest: The initial request. ETag is set on first attempt only.
    ///   - path: The API path for logging.
    ///   - eTag: Optional ETag for conditional request (first attempt only).
    ///   - additionalNonRetryHandler: Optional handler for custom non-retryable status codes
    ///     (e.g. 404 for customer not found). Return a value to short-circuit, or nil to fall through.
    ///   - onSuccess: Maps raw (data, http, signatureVerified, requestId) to the return type.
    private func performRetryableRequest<T>(
        _ urlRequest: URLRequest,
        path: String,
        sentNonce: String?,
        eTag: String? = nil,
        cachedBodySha256: String? = nil,
        additionalNonRetryHandler: ((_ statusCode: Int, _ data: Data, _ signatureVerified: Bool, _ requestId: String?) throws -> T?)? = nil,
        onSuccess: (_ data: Data, _ http: HTTPURLResponse, _ signatureVerified: Bool, _ requestId: String?) throws -> T
    ) async throws -> T {
        var mutableRequest = urlRequest
        var currentNonce = sentNonce
        var lastError: Error = AppActorError.networkError(URLError(.unknown))
        var retryAfterOverride: TimeInterval?
        var skipDelayForImmediateETagRetry = false

        // Exposures have durable retry semantics. Persist a failed attempt before the app exits.
        let attempts = path == "/v1/experiments/exposures" ? 1 : maxRetries
        for attempt in 0..<attempts {
            if attempt > 0 {
                if skipDelayForImmediateETagRetry {
                    skipDelayForImmediateETagRetry = false
                } else {
                    let base = min(pow(2.0, Double(attempt - 1)), 30.0)
                    let jitter = Double.random(in: 0..<base)
                    let ownDelay = base + jitter
                    let delay = min(max(ownDelay, retryAfterOverride ?? 0), 120.0)
                    retryAfterOverride = nil
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                // Strip stale ETag on retry to avoid 304 loop
                mutableRequest.setValue(nil, forHTTPHeaderField: "If-None-Match")
                // Fresh nonce per attempt for unique response binding (only if endpoint uses nonce)
                if currentNonce != nil {
                    let freshNonce = ResponseSignatureVerifier.generateNonce()
                    mutableRequest.setValue(freshNonce, forHTTPHeaderField: "X-AppActor-Nonce")
                    currentNonce = freshNonce
                }
            } else if let normalized = normalizeETag(eTag) {
                mutableRequest.setValue(normalized, forHTTPHeaderField: "If-None-Match")
            }

            do {
                let (data, http, signatureVerified) = try await performRawRequest(mutableRequest, path: path, sentNonce: currentNonce, cachedBodySha256: cachedBodySha256)
                let requestId = extractRequestId(from: data)

                switch http.statusCode {
                case 200..<300:
                    return try onSuccess(data, http, signatureVerified, requestId)

                case 304:
                    let sentETag = mutableRequest.value(forHTTPHeaderField: "If-None-Match")
                    if verifySignatures && !signatureVerified {
                        if sentETag != nil {
                            lastError = AppActorError.signatureError(.signatureMissing, requestId: requestId)
                            skipDelayForImmediateETagRetry = true
                            Log.signing.warn("Unsigned 304 for \(Self.loggedPath(path)); retrying once without ETag")
                            continue
                        }
                        throw AppActorError.signatureError(.signatureMissing, requestId: requestId)
                    }
                    // A 304 revalidates only the validator this request sent. Its nonce-mode
                    // signature doesn't cover the ETag, so a proxy that rewrote If-None-Match to
                    // `*` once would otherwise get a stale cached body re-stamped with the
                    // server's current ETag, and every genuine 304 after it would keep it. A 304
                    // that doesn't match is retried once without a validator; a 304 to a request
                    // that sent none is an answer the server never gives, and is refused.
                    guard let sentETag, etagMatches(http.value(forHTTPHeaderField: "ETag"), sent: sentETag) else {
                        lastError = AppActorError.serverError(
                            httpStatus: 304,
                            code: "CACHE_INCONSISTENCY",
                            message: "Server returned 304 for a validator this request did not send",
                            details: nil,
                            requestId: requestId
                        )
                        guard sentETag != nil else { throw lastError }
                        skipDelayForImmediateETagRetry = true
                        Log.network.warn("304 for \(Self.loggedPath(path)) doesn't match the sent ETag; retrying once without it")
                        continue
                    }
                    // Let onSuccess handle 304 too (for ETag-based endpoints)
                    return try onSuccess(data, http, signatureVerified, requestId)

                case 429:
                    let serverError = makeServerError(
                        statusCode: 429,
                        data: data,
                        http: http,
                        requestId: requestId,
                        signatureVerified: signatureVerified
                    )
                    retryAfterOverride = serverError.retryAfterSeconds
                    lastError = serverError
                    Log.network.warn("Rate limited on \(Self.loggedPath(path)), retrying…")
                    continue

                case 408:
                    lastError = makeServerError(
                        statusCode: 408,
                        data: data,
                        http: http,
                        requestId: requestId,
                        signatureVerified: signatureVerified
                    )
                    Log.network.warn("Request timeout (408) on \(Self.loggedPath(path)), retrying…")
                    continue

                case 400..<500:
                    // Check custom handler first (e.g. 404 for customer)
                    if let handler = additionalNonRetryHandler,
                       let result = try handler(http.statusCode, data, signatureVerified, requestId) {
                        return result
                    }
                    let serverError = makeServerError(
                        statusCode: http.statusCode,
                        data: data,
                        http: http,
                        requestId: requestId,
                        signatureVerified: signatureVerified
                    )
                    // The server asks the SDK to re-drive a login that met another identity merge
                    // in progress: retried like a 5xx (Android does the same).
                    if serverError.isConcurrentIdentityMergeConflict {
                        lastError = serverError
                        Log.network.warn("\(http.statusCode) \(Self.loggedPath(path)): identity merge in progress, retrying…")
                        continue
                    }
                    Log.network.error("\(http.statusCode) \(Self.loggedPath(path)): code=\(serverError.code ?? "nil") message=\(serverError.message ?? "nil")")
                    throw serverError

                default:
                    // 5xx — retry
                    let serverError = makeServerError(
                        statusCode: http.statusCode,
                        data: data,
                        http: http,
                        requestId: requestId,
                        signatureVerified: signatureVerified
                    )
                    retryAfterOverride = serverError.retryAfterSeconds
                    lastError = serverError
                    Log.network.warn("\(http.statusCode) \(Self.loggedPath(path)), retrying…")
                    continue
                }

            } catch let error as AppActorError {
                throw error
            } catch let error as URLError
                where error.code == .timedOut
                   || error.code == .notConnectedToInternet
                   || error.code == .networkConnectionLost {
                lastError = AppActorError.networkError(error)
                Log.network.warn("Network error on \(Self.loggedPath(path)): \(error.localizedDescription), retrying…")
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                Log.network.error("Network error on \(Self.loggedPath(path)): \(error.localizedDescription)")
                throw AppActorError.networkError(error)
            }
        }

        Log.network.error("All retries exhausted for \(Self.loggedPath(path))")
        throw lastError
    }

    // MARK: - Helpers

    private func extractRequestId(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["requestId"] as? String
    }

    /// Builds the `AppActorError.serverError` for a non-2xx/3xx HTTP status by parsing the
    /// server error envelope and applying the shared 429 / 4xx / 5xx field mapping.
    ///
    /// This is the single source of truth for status→error mapping across all endpoints
    /// (postReceipt, postASA, performMutation, and the retryable loop). It is intentionally
    /// PURE: it performs no logging, no `continue`/`throw` control flow, and no retry-state
    /// mutation. Callers own logging and decide whether to throw or store as `lastError`,
    /// and read `retryAfterSeconds` off the returned error for backoff purposes.
    ///
    /// - 429 → defaults `code` to `RATE_LIMIT_EXCEEDED`, `message` to `Rate limited`, and
    ///   resolves the retry delay from the `Retry-After` header, falling back to the envelope.
    /// - 400..<500 → uses envelope `code`/`message` verbatim (no defaults), carrying `scope`
    ///   and `retryAfterSeconds` from the envelope.
    /// - default (incl. 5xx) → defaults `code` to `INTERNAL_ERROR` and resolves the retry delay
    ///   from the `Retry-After` header, falling back to the envelope; no `scope`.
    private func makeServerError(
        statusCode: Int,
        data: Data,
        http: HTTPURLResponse,
        requestId: String?,
        signatureVerified: Bool = false
    ) -> AppActorError {
        let errorInfo = parseErrorEnvelope(from: data)

        switch statusCode {
        case 429:
            let retryAfter = parseRetryAfterHeader(http.value(forHTTPHeaderField: "Retry-After"))
                ?? errorInfo?.retryAfterSeconds
            return AppActorError.serverError(
                httpStatus: 429,
                code: errorInfo?.code ?? "RATE_LIMIT_EXCEEDED",
                message: errorInfo?.message ?? "Rate limited",
                details: errorInfo?.details,
                requestId: requestId,
                scope: errorInfo?.scope,
                retryAfterSeconds: retryAfter,
                isSignatureVerified: signatureVerified
            )

        case 400..<500:
            return AppActorError.serverError(
                httpStatus: statusCode,
                code: errorInfo?.code,
                message: errorInfo?.message,
                details: errorInfo?.details,
                requestId: requestId,
                scope: errorInfo?.scope,
                retryAfterSeconds: errorInfo?.retryAfterSeconds,
                isSignatureVerified: signatureVerified
            )

        default:
            let retryAfter = parseRetryAfterHeader(http.value(forHTTPHeaderField: "Retry-After"))
                ?? errorInfo?.retryAfterSeconds
            return AppActorError.serverError(
                httpStatus: statusCode,
                code: errorInfo?.code ?? "INTERNAL_ERROR",
                message: errorInfo?.message,
                details: errorInfo?.details,
                requestId: requestId,
                retryAfterSeconds: retryAfter,
                isSignatureVerified: signatureVerified
            )
        }
    }

    private func parseErrorEnvelope(from data: Data) -> AppActorErrorResponse.ErrorPayload? {
        guard let parsed = try? JSONDecoder().decode(AppActorErrorResponse.self, from: data) else {
            guard let receiptResponse = try? JSONDecoder().decode(AppActorReceiptPostResponse.self, from: data),
                  let receiptError = receiptResponse.error else {
                return nil
            }
            return AppActorErrorResponse.ErrorPayload(
                code: receiptError.code,
                message: receiptError.message,
                details: nil,
                scope: nil,
                retryAfterSeconds: receiptResponse.retryAfterSeconds
            )
        }
        return parsed.error
    }

    // MARK: - Rate Limit Helpers

    /// Parses the `Retry-After` HTTP header value into seconds.
    /// Supports integer seconds (e.g. "47") and HTTP-date format (RFC 7231).
    /// Returns nil if the header is missing, unparseable, or non-positive.
    ///
    /// Values above 3600s (1 hour) are intentionally rejected as a safety cap —
    /// a malicious or misconfigured server could otherwise stall the client indefinitely.
    /// Combined with the 120s per-retry cap in the backoff loop, the effective maximum
    /// sleep is 120s regardless of the header value.
    private func parseRetryAfterHeader(_ value: String?) -> TimeInterval? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }

        // Try integer seconds first (most common for APIs)
        if let seconds = Double(raw), seconds > 0, seconds <= 3600 {
            return seconds
        }

        // Try HTTP-date format (e.g. "Wed, 21 Oct 2015 07:28:00 GMT")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            let delta = date.timeIntervalSinceNow
            if delta > 0, delta <= 3600 { return delta }
        }

        return nil
    }

    /// Logs rate-limit headers from the HTTP response for debugging.
    private func logRateLimitHeaders(from http: HTTPURLResponse, path: String) {
        let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset")
        let limit = http.value(forHTTPHeaderField: "X-RateLimit-Limit")

        if remaining != nil || reset != nil || limit != nil {
            Log.network.debug(
                "Rate-limit headers for \(Self.loggedPath(path)): " +
                "limit=\(limit ?? "–") remaining=\(remaining ?? "–") reset=\(reset ?? "–")"
            )
        }
    }
}
