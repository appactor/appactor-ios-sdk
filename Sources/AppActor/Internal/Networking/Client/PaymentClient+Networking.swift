import Foundation

extension AppActorPaymentClient {
    // MARK: - Internal Networking

    /// Normalize an ETag value: trim whitespace, return nil if empty.
    func normalizeETag(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Whether a 304's ETag revalidates the one sent: an absent one does; otherwise the weak
    /// comparison (RFC 7232 §2.3.2), where tags
    /// match when they are equal once a `W/` prefix is dropped.
    private func etagMatches(_ returned: String?, sent: String) -> Bool {
        guard let returned = normalizeETag(returned) else { return true }
        return AppActorETagManager.weakETagsMatch(returned, sent)
    }

    func parseBooleanHeader(_ value: String?) -> Bool? {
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
    func url(encodedPath path: String) throws -> URL {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw AppActorError.networkError(URLError(.badURL))
        }
        return url
    }

    /// Sets query items and percent-encodes literal `+` characters as `%2B`.
    func setQuery(_ items: [URLQueryItem], on components: inout URLComponents) {
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    func encodedPathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Applies authentication header and optionally generates a nonce for response signature verification.
    /// - Returns: The generated nonce string if one was sent, `nil` for nonce-free endpoints.
    func applyAuth(to request: inout URLRequest, path: String) -> String? {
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

        switch EndpointSigningPolicy.forPath(path) {
        case .unsigned:
            return nil
        case .nonceFree:
            request.setValue(Self.signatureTargetPathQuery, forHTTPHeaderField: Self.signatureTargetHeader)
            return nil
        case .nonceRequired:
            break
        }

        let nonce = ResponseSignatureVerifier.generateNonce()
        request.setValue(nonce, forHTTPHeaderField: "X-AppActor-Nonce")
        // Request signature binding and context headers.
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

    /// Canonical request target (path + query) used for signature verification.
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

    /// Executes a single HTTP request with optional JWT auth, retrying once on `401` after token refresh.
    func performRawRequest(
        _ urlRequest: URLRequest,
        path: String,
        sentNonce: String?,
        cachedBodySha256: String? = nil
    ) async throws -> (Data, HTTPURLResponse, Bool) {
        var allowTokenRefresh = true
        return try await performRawRequestWithAuth(
            urlRequest,
            path: path,
            sentNonce: sentNonce,
            cachedBodySha256: cachedBodySha256,
            allowTokenRefresh: &allowTokenRefresh
        )
    }

    private func applyIdentityToken(_ token: String, to request: inout URLRequest) {
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    static func fetchNormalizedIdentityToken(
        using provider: AppActorIdentityTokenProvider,
        forceRefresh: Bool
    ) async throws -> String? {
        let rawToken = try await provider(forceRefresh)
        guard let trimmed = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func fetchInitialIdentityToken(
        using provider: AppActorIdentityTokenProvider,
        path: String
    ) async throws -> String? {
        do {
            return try await fetchNormalizedIdentityToken(using: provider, forceRefresh: false)
        } catch let error as AppActorError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            Log.network.warn("Identity token provider failed for \(loggedPath(path))")
            throw AppActorError.networkError(error)
        }
    }

    func performRawRequestWithAuth(
        _ urlRequest: URLRequest,
        path: String,
        sentNonce: String?,
        cachedBodySha256: String? = nil,
        prefetchedIdentityToken: String? = nil,
        allowTokenRefresh: inout Bool
    ) async throws -> (Data, HTTPURLResponse, Bool) {
        var attemptRequest = urlRequest
        var currentNonce = sentNonce
        let isPublicCatalog = path.hasPrefix(PublicCatalog.prefix)

        if !isPublicCatalog {
            if let prefetched = prefetchedIdentityToken?.trimmingCharacters(in: .whitespacesAndNewlines), !prefetched.isEmpty {
                applyIdentityToken(prefetched, to: &attemptRequest)
            } else if let provider = currentIdentityTokenProvider() {
                if let token = try await Self.fetchInitialIdentityToken(using: provider, path: path) {
                    applyIdentityToken(token, to: &attemptRequest)
                }
            }
        }

        let initial = try await executeSingleRawRequest(
            attemptRequest,
            path: path,
            sentNonce: currentNonce,
            cachedBodySha256: cachedBodySha256
        )

        guard initial.1.statusCode == 401,
              !isPublicCatalog,
              allowTokenRefresh,
              let refreshProvider = currentIdentityTokenProvider() else {
            return initial
        }

        // Consume the single refresh before awaiting or dispatching the retry so a transport
        // error, timeout, or cancellation during refresh/retry can never force a second refresh.
        allowTokenRefresh = false

        let freshToken: String?
        do {
            freshToken = try await Self.fetchNormalizedIdentityToken(using: refreshProvider, forceRefresh: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            Log.network.warn("Identity token refresh failed after 401 for \(Self.loggedPath(path))")
            return initial
        }

        guard let freshToken else {
            return initial
        }

        attemptRequest.setValue(nil, forHTTPHeaderField: "If-None-Match")
        if currentNonce != nil {
            let freshNonce = ResponseSignatureVerifier.generateNonce()
            attemptRequest.setValue(freshNonce, forHTTPHeaderField: "X-AppActor-Nonce")
            currentNonce = freshNonce
        }
        applyIdentityToken(freshToken, to: &attemptRequest)

        return try await executeSingleRawRequest(
            attemptRequest,
            path: path,
            sentNonce: currentNonce,
            cachedBodySha256: cachedBodySha256
        )
    }

    private func executeSingleRawRequest(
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
        let expectsSignature = EndpointSigningPolicy.forPath(path) != .unsigned
        if verifySignatures && expectsSignature && (isSuccessOrValidator || isClientError) {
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
                // Reject stripped or missing signatures on 2xx responses when required.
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
                Log.signing.error("Signing certificate verification failed for \(Self.loggedPath(path))")
                throw AppActorError.signatureError(.intermediateCertInvalid, requestId: requestId)
            case .intermediateKeyExpired:
                guard isSuccessOrValidator else { break }
                Log.signing.error("Signing key expired for \(Self.loggedPath(path))")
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

    /// Retries transient failures with exponential backoff, jitter, and fresh nonces.
    func performRetryableRequest<T>(
        _ urlRequest: URLRequest,
        path: String,
        sentNonce: String?,
        eTag: String? = nil,
        cachedBodySha256: String? = nil,
        prefetchedIdentityToken: String? = nil,
        additionalNonRetryHandler: ((_ statusCode: Int, _ data: Data, _ signatureVerified: Bool, _ requestId: String?) throws -> T?)? = nil,
        onSuccess: (_ data: Data, _ http: HTTPURLResponse, _ signatureVerified: Bool, _ requestId: String?) throws -> T
    ) async throws -> T {
        var mutableRequest = urlRequest
        var currentNonce = sentNonce
        var lastError: Error = AppActorError.networkError(URLError(.unknown))
        var retryAfterOverride: TimeInterval?
        var skipDelayForImmediateETagRetry = false
        var allowTokenRefresh = true
        var pendingPrefetchedIdentityToken = prefetchedIdentityToken

        for attempt in 0..<maxRetries {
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

            let attemptPrefetchedToken = pendingPrefetchedIdentityToken
            pendingPrefetchedIdentityToken = nil
            do {
                let (data, http, signatureVerified) = try await performRawRequestWithAuth(
                    mutableRequest,
                    path: path,
                    sentNonce: currentNonce,
                    cachedBodySha256: cachedBodySha256,
                    prefetchedIdentityToken: attemptPrefetchedToken,
                    allowTokenRefresh: &allowTokenRefresh
                )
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
                    // Retry once without If-None-Match if a 304 validator does not match what was sent.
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
                    // Retry concurrent identity merge conflicts.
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

    func extractRequestId(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["requestId"] as? String
    }

    /// Maps a non-2xx/3xx HTTP response and parsed error envelope into `AppActorError`.
    func makeServerError(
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

    func parseErrorEnvelope(from data: Data) -> AppActorErrorResponse.ErrorPayload? {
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

    /// Parses `Retry-After` (delta-seconds or HTTP-date), rejecting values above 3600s.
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
