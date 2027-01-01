import Foundation

struct AppActorLaunchRequest: Encodable, Sendable {
    let appUserId: String
    let profile: [String: AppActorAttributeValue]
}

struct AppActorLaunchResponse: Sendable {
    let info: AppActorCustomerInfo
    let requestId: String?
    let profileQueued: Bool
    let metadata: ResponseMetadata
    var eTag: String? = nil
}

extension AppActorPaymentClient {
    var supportsLaunchIdentify: Bool { currentIdentityTokenProvider() == nil && requireSignatures }

    func identifyLaunch(_ request: AppActorLaunchRequest) async throws -> AppActorLaunchResponse? {
        guard supportsLaunchIdentify else { return nil }
        let path = "/v1/payment/identify"
        var httpRequest = URLRequest(url: try url(encodedPath: path))
        httpRequest.httpMethod = "POST"
        httpRequest.timeoutInterval = 30
        httpRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.httpBody = try encoder.encode(request)
        let nonce = applyAuth(to: &httpRequest, path: path)
        do {
            return try await performRetryableRequest(httpRequest, path: path, sentNonce: nonce) { data, http, verified, requestId in
                guard http.statusCode == 200, verified else { return nil }
                return self.decodeLaunchResponse(data, http: http, expectedID: request.appUserId,
                                                 fallbackRequestId: requestId)
            }
        } catch let error as AppActorError where error.isSignatureError ||
                    [400, 404, 405, 422].contains(error.httpStatus ?? 0) {
            // Never trust an unsigned or malformed identify. Old deployments can reject the
            // route or payload. Use a separately verified GET and retain the queued PATCH.
            return nil
        }
    }

    func decodeLaunchResponse(
        _ data: Data, http: HTTPURLResponse, expectedID: String, fallbackRequestId: String? = nil
    ) -> AppActorLaunchResponse? {
        struct Response: Decodable {
            let appUserId: String
            let requestDate: String?
            let requestId: String?
            let customer: AppActorCustomerDTO
            let profileQueued: Bool?
        }
        guard let response = try? decoder.decode(Response.self, from: data),
              response.appUserId == expectedID else { return nil }
        let requestId = response.requestId ?? fallbackRequestId
        let info = AppActorCustomerInfo(dto: response.customer, appUserId: expectedID,
                                        requestDate: response.requestDate, requestId: requestId)
        // A legacy identify response may contain a valid customer but no profile acknowledgement.
        return AppActorLaunchResponse(info: info, requestId: requestId,
                                      profileQueued: response.profileQueued == true,
                                      metadata: .customer(http, body: data),
                                      eTag: normalizeETag(http.value(forHTTPHeaderField: "ETag")))
    }
}
