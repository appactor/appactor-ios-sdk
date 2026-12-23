import Foundation
@testable import AppActor

/// Universal handler-based mock for `AppActorPaymentClientProtocol`.
///
/// Consolidates 7 nearly-identical mock client implementations across test files.
/// Each handler is optional — unset handlers return safe defaults.
/// Call tracking uses thread-safe accessors for concurrent tests.
final class MockPaymentClient: AppActorPaymentClientProtocol, @unchecked Sendable {

    // MARK: - Handlers

    var loginHandler: ((AppActorLoginRequest) async throws -> AppActorLoginResult)?
    var loginWithStickyHandler: ((AppActorLoginRequest, String?) async throws -> AppActorLoginResult)?
    var getOfferingsHandler: ((String?) async throws -> AppActorOfferingsFetchResult)?
    var getCustomerHandler: ((String, String?) async throws -> AppActorCustomerFetchResult)?
    var postReceiptHandler: ((AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse)?
    var postRestoreHandler: ((AppActorRestoreRequest) async throws -> AppActorRestoreResult)?
    var postRedeemStripeHandler: ((AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse)?
    var patchAttributesHandler: ((String, AppActorSetAttributesRequest) async throws -> AppActorMutationResult)?
    var deleteAttributeHandler: ((String, String) async throws -> AppActorMutationResult)?
    var getRemoteConfigsHandler: ((String?, String?, String?, String?) async throws -> AppActorRemoteConfigFetchResult)?
    var evaluateExperimentsHandler: ((String, String?, String?) async throws -> AppActorExperimentsEvaluateFetchResult)?
    var evaluateExperimentsWithStickyHandler: ((String, String?, String?, String?) async throws -> AppActorExperimentsEvaluateFetchResult)?
    var postExperimentExposureHandler: ((String, AppActorExperimentExposureRequestDTO) async throws -> Bool)?
    var postExperimentExposureWithStickyHandler: ((String, AppActorExperimentExposureRequestDTO, String?) async throws -> AppActorExperimentExposureFetchResult)?

    // ASA handlers
    var attributionHandler: ((AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO)?

    // Integration Context handlers
    var createIntegrationSessionHandler: ((String, IntegrationSessionCreateRequest) async throws -> IntegrationSessionResponseDTO)?
    var getIntegrationContextHandler: ((String, String, String) async throws -> IntegrationContextStateResponseDTO)?
    var postIntegrationContextHandler: ((String, IntegrationContextWriteRequest, String) async throws -> IntegrationContextWriteResponseDTO)?
    var postLogoutHandler: ((IntegrationLogoutRequest, String) async throws -> AppActorMutationResult)?

    // MARK: - Call Tracking (thread-safe)

    private let queue = DispatchQueue(label: "mock.client.lock")

    private var _loginCalls: [AppActorLoginRequest] = []
    var loginCalls: [AppActorLoginRequest] { queue.sync { _loginCalls } }

    private var _loginStickyTokens: [String?] = []
    var loginStickyTokens: [String?] { queue.sync { _loginStickyTokens } }

    private var _getOfferingsCalls: [String?] = []
    var getOfferingsCalls: [String?] { queue.sync { _getOfferingsCalls } }
    var getOfferingsCallCount: Int { queue.sync { _getOfferingsCalls.count } }

    private var _getCustomerCalls: [(appUserId: String, eTag: String?)] = []
    var getCustomerCalls: [(appUserId: String, eTag: String?)] { queue.sync { _getCustomerCalls } }

    private var _postReceiptCalls: [AppActorReceiptPostRequest] = []
    var postReceiptCalls: [AppActorReceiptPostRequest] { queue.sync { _postReceiptCalls } }

    private var _postRestoreCalls: [AppActorRestoreRequest] = []
    var postRestoreCalls: [AppActorRestoreRequest] { queue.sync { _postRestoreCalls } }

    private var _postRedeemStripeCalls: [AppActorStripeRedemptionRequest] = []
    var postRedeemStripeCalls: [AppActorStripeRedemptionRequest] { queue.sync { _postRedeemStripeCalls } }

    private var _patchAttributesCalls: [(appUserId: String, request: AppActorSetAttributesRequest)] = []
    var patchAttributesCalls: [(appUserId: String, request: AppActorSetAttributesRequest)] { queue.sync { _patchAttributesCalls } }

    private var _deleteAttributeCalls: [(appUserId: String, key: String)] = []
    var deleteAttributeCalls: [(appUserId: String, key: String)] { queue.sync { _deleteAttributeCalls } }

    private var _getRemoteConfigsCalls: [(appUserId: String?, appVersion: String?, country: String?, eTag: String?)] = []
    var getRemoteConfigsCalls: [(appUserId: String?, appVersion: String?, country: String?, eTag: String?)] {
        queue.sync { _getRemoteConfigsCalls }
    }

    private var _attributionCalls: [AppActorASAAttributionRequest] = []
    var attributionCalls: [AppActorASAAttributionRequest] { queue.sync { _attributionCalls } }

    private var _createIntegrationSessionCalls: [(appUserId: String, request: IntegrationSessionCreateRequest)] = []
    var createIntegrationSessionCalls: [(appUserId: String, request: IntegrationSessionCreateRequest)] {
        queue.sync { _createIntegrationSessionCalls }
    }

    private var _getIntegrationContextCalls: [(appUserId: String, installId: String, installProof: String)] = []
    var getIntegrationContextCalls: [(appUserId: String, installId: String, installProof: String)] {
        queue.sync { _getIntegrationContextCalls }
    }

    private var _postIntegrationContextCalls: [(appUserId: String, request: IntegrationContextWriteRequest, installProof: String)] = []
    var postIntegrationContextCalls: [(appUserId: String, request: IntegrationContextWriteRequest, installProof: String)] {
        queue.sync { _postIntegrationContextCalls }
    }

    private var _postLogoutCalls: [(request: IntegrationLogoutRequest, installProof: String)] = []
    var postLogoutCalls: [(request: IntegrationLogoutRequest, installProof: String)] {
        queue.sync { _postLogoutCalls }
    }


    // MARK: - Protocol Implementation

    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult {
        try await login(request, stickyToken: nil)
    }

    func login(_ request: AppActorLoginRequest, stickyToken: String?) async throws -> AppActorLoginResult {
        queue.sync {
            _loginCalls.append(request)
            _loginStickyTokens.append(stickyToken)
        }
        if let handler = loginWithStickyHandler {
            return try await handler(request, stickyToken)
        }
        if let handler = loginHandler {
            return try await handler(request)
        }
        return AppActorLoginResult(
            appUserId: request.newAppUserId,
            customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId),
            customerETag: "mock_hash",
            requestId: "req_mock_login",
            signatureVerified: false
        )
    }

    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult {
        queue.sync { _getOfferingsCalls.append(eTag) }
        if let handler = getOfferingsHandler {
            return try await handler(eTag)
        }
        return .fresh(
            AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
            eTag: nil,
            requestId: "req_mock_offerings",
            signatureVerified: false
        )
    }

    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        queue.sync { _getCustomerCalls.append((appUserId: appUserId, eTag: eTag)) }
        if let handler = getCustomerHandler {
            return try await handler(appUserId, eTag)
        }
        let info = AppActorCustomerInfo(appUserId: appUserId)
        return .fresh(info, eTag: nil, requestId: "req_mock_customer", signatureVerified: false)
    }

    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse {
        queue.sync { _postReceiptCalls.append(request) }
        if let handler = postReceiptHandler {
            return try await handler(request)
        }
        return AppActorReceiptPostResponse(status: "ok", requestId: "req_mock_receipt")
    }

    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult {
        queue.sync { _postRestoreCalls.append(request) }
        if let handler = postRestoreHandler {
            return try await handler(request)
        }
        return AppActorRestoreResult(
            customerInfo: AppActorCustomerInfo(appUserId: request.appUserId),
            restoredCount: request.transactions.count,
            transferred: false,
            recordedTransactionIds: Set(request.transactions.map(\.transactionId)),
            requestId: "req_mock_restore",
            customerETag: "mock_etag",
            signatureVerified: false
        )
    }

    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse {
        queue.sync { _postRedeemStripeCalls.append(request) }
        if let handler = postRedeemStripeHandler {
            return try await handler(request)
        }
        return .success(
            customerInfo: AppActorCustomerInfo(appUserId: request.appUserId),
            syncedTransactions: 1,
            ownershipTransferred: true,
            requestId: "req_mock_redeem",
            signatureVerified: false
        )
    }

    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult {
        queue.sync { _patchAttributesCalls.append((appUserId: appUserId, request: request)) }
        if let handler = patchAttributesHandler {
            return try await handler(appUserId, request)
        }
        return AppActorMutationResult(requestId: "req_mock_attributes")
    }

    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult {
        queue.sync { _deleteAttributeCalls.append((appUserId: appUserId, key: key)) }
        if let handler = deleteAttributeHandler {
            return try await handler(appUserId, key)
        }
        return AppActorMutationResult(requestId: "req_mock_attribute_delete")
    }

    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult {
        queue.sync { _getRemoteConfigsCalls.append((appUserId, appVersion, country, eTag)) }
        if let handler = getRemoteConfigsHandler {
            return try await handler(appUserId, appVersion, country, eTag)
        }
        return .fresh([], eTag: nil, requestId: "req_mock_rc", signatureVerified: false)
    }

    private var _evaluateExperimentsCalls: [(appUserId: String, appVersion: String?, country: String?)] = []
    var evaluateExperimentsCalls: [(appUserId: String, appVersion: String?, country: String?)] {
        queue.sync { _evaluateExperimentsCalls }
    }

    private var _evaluateExperimentsStickyTokens: [String?] = []
    var evaluateExperimentsStickyTokens: [String?] {
        queue.sync { _evaluateExperimentsStickyTokens }
    }

    private var _postExperimentExposureCalls: [(appUserId: String, request: AppActorExperimentExposureRequestDTO)] = []
    var postExperimentExposureCalls: [(appUserId: String, request: AppActorExperimentExposureRequestDTO)] {
        queue.sync { _postExperimentExposureCalls }
    }

    private var _postExperimentExposureStickyTokens: [String?] = []
    var postExperimentExposureStickyTokens: [String?] {
        queue.sync { _postExperimentExposureStickyTokens }
    }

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
        queue.sync {
            _evaluateExperimentsCalls.append((appUserId, appVersion, country))
            _evaluateExperimentsStickyTokens.append(stickyToken)
        }
        if let handler = evaluateExperimentsWithStickyHandler {
            return try await handler(appUserId, appVersion, country, stickyToken)
        }
        if let handler = evaluateExperimentsHandler {
            return try await handler(appUserId, appVersion, country)
        }
        return .success(
            AppActorExperimentsEvaluateResponseDTO(assignments: [:]),
            requestId: "req_mock_experiments",
            signatureVerified: false
        )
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
        queue.sync {
            _postExperimentExposureCalls.append((appUserId, request))
            _postExperimentExposureStickyTokens.append(stickyToken)
        }
        if let handler = postExperimentExposureWithStickyHandler {
            return try await handler(appUserId, request, stickyToken)
        }
        if let handler = postExperimentExposureHandler {
            let accepted = try await handler(appUserId, request)
            return AppActorExperimentExposureFetchResult(accepted: accepted, stickyToken: nil)
        }
        return AppActorExperimentExposureFetchResult(accepted: true, stickyToken: nil)
    }

    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO {
        queue.sync { _attributionCalls.append(request) }
        if let handler = attributionHandler {
            return try await handler(request)
        }
        return AppActorASAAttributionResponseDTO(
            status: "ok",
            attribution: AppActorASAAttributionResultDTO(
                attributionStatus: "attributed", appleOrgId: 1, campaignId: 100,
                campaignName: "Test", adGroupId: nil, adGroupName: nil,
                keywordId: nil, keywordName: nil, creativeSetId: nil,
                conversionType: "download", claimType: nil, region: "US",
                supplyPlacement: nil
            )
        )
    }

    func createIntegrationSession(
        appUserId: String,
        request: IntegrationSessionCreateRequest
    ) async throws -> IntegrationSessionResponseDTO {
        queue.sync { _createIntegrationSessionCalls.append((appUserId: appUserId, request: request)) }
        if let handler = createIntegrationSessionHandler {
            return try await handler(appUserId, request)
        }
        return IntegrationSessionResponseDTO(
            sessionId: "00000000-0000-4000-8000-000000000099",
            installId: request.installId,
            environment: request.environment,
            status: "active",
            installProof: "mock_install_proof_secret_1234567890",
            createdAt: "2026-12-23T00:00:00.000Z"
        )
    }

    func getIntegrationContext(
        appUserId: String,
        installId: String,
        installProof: String
    ) async throws -> IntegrationContextStateResponseDTO {
        queue.sync {
            _getIntegrationContextCalls.append((appUserId: appUserId, installId: installId, installProof: installProof))
        }
        if let handler = getIntegrationContextHandler {
            return try await handler(appUserId, installId, installProof)
        }
        return IntegrationContextStateResponseDTO(
            schemaVersion: 1,
            installId: installId,
            consents: [:],
            identifiers: []
        )
    }

    func postIntegrationContext(
        appUserId: String,
        request: IntegrationContextWriteRequest,
        installProof: String
    ) async throws -> IntegrationContextWriteResponseDTO {
        queue.sync {
            _postIntegrationContextCalls.append((appUserId: appUserId, request: request, installProof: installProof))
        }
        if let handler = postIntegrationContextHandler {
            return try await handler(appUserId, request, installProof)
        }
        let results = request.commands.map { cmd in
            switch cmd {
            case let .setConsent(opId, purpose, decision, policyVersion, expectedVersion):
                let next = expectedVersion + 1
                let snap = IntegrationConsentSnapshotDTO(
                    purpose: purpose,
                    decision: decision,
                    policyVersion: policyVersion,
                    version: next
                )
                return IntegrationContextItemResultDTO(
                    operationId: opId, kind: "set_consent", scopeKind: "user", scopeId: appUserId,
                    key: nil, purpose: purpose, clientSeq: nil, version: next,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "applied", reason: nil, currentConsent: snap
                )
            case let .setIdentifier(opId, scopeKind, scopeId, key, _, clientSeq, _, expectedServerVersion, _):
                return IntegrationContextItemResultDTO(
                    operationId: opId, kind: "set_identifier", scopeKind: scopeKind, scopeId: scopeId ?? appUserId,
                    key: key, purpose: nil, clientSeq: clientSeq, version: (expectedServerVersion ?? 0) + 1,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "applied", reason: nil, currentConsent: nil
                )
            case let .clearIdentifier(opId, scopeKind, scopeId, key, clientSeq, _):
                return IntegrationContextItemResultDTO(
                    operationId: opId, kind: "clear_identifier", scopeKind: scopeKind, scopeId: scopeId ?? appUserId,
                    key: key, purpose: nil, clientSeq: clientSeq, version: 1,
                    currentServerVersion: nil, currentConsentVersion: nil,
                    status: "applied", reason: nil, currentConsent: nil
                )
            }
        }
        return IntegrationContextWriteResponseDTO(
            schemaVersion: 1,
            installId: request.installId,
            sessionMode: "active",
            results: results
        )
    }

    func postLogout(
        _ request: IntegrationLogoutRequest,
        installProof: String
    ) async throws -> AppActorMutationResult {
        queue.sync { _postLogoutCalls.append((request: request, installProof: installProof)) }
        if let handler = postLogoutHandler {
            return try await handler(request, installProof)
        }
        return AppActorMutationResult(requestId: "req_mock_logout")
    }
}
