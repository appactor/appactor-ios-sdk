import Foundation

extension AppActorPaymentClient {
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

    func performMutation<Body: Encodable>(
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

}
