import Foundation
@testable import AppActor

final class SKTestInMemoryStorage: AppActorPaymentStorage, @unchecked Sendable {
    private var store: [String: String] = [:]
    private let lock = NSLock()

    func string(forKey key: String) -> String? {
        lock.withLock { store[key] }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock {
            if let value {
                store[key] = value
            } else {
                store.removeValue(forKey: key)
            }
        }
    }

    func remove(forKey key: String) {
        lock.withLock {
            _ = store.removeValue(forKey: key)
        }
    }
}

final class SKTestPaymentClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    var simulatedReceiptLatencyNanoseconds: UInt64 = 25_000_000
    var getOfferingsHandler: ((String?) async throws -> AppActorOfferingsFetchResult)?
    var getCustomerHandler: ((String, String?) async throws -> AppActorCustomerFetchResult)?
    var postReceiptHandler: ((AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse)?
    var postRestoreHandler: ((AppActorRestoreRequest) async throws -> AppActorRestoreResult)?

    private let lock = NSLock()
    private var _getCustomerCalls: [(appUserId: String, eTag: String?)] = []
    private var _postReceiptCalls: [AppActorReceiptPostRequest] = []
    private var _postRestoreCalls: [AppActorRestoreRequest] = []

    var getCustomerCalls: [(appUserId: String, eTag: String?)] { lock.withLock { _getCustomerCalls } }
    var postReceiptCalls: [AppActorReceiptPostRequest] { lock.withLock { _postReceiptCalls } }
    var postRestoreCalls: [AppActorRestoreRequest] { lock.withLock { _postRestoreCalls } }

    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult {
        AppActorLoginResult(
            appUserId: request.newAppUserId,
            customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId),
            customerETag: nil,
            requestId: "req_sk_login",
            signatureVerified: false
        )
    }

    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult {
        if let handler = getOfferingsHandler {
            return try await handler(eTag)
        }
        return .fresh(
            AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
            eTag: nil,
            requestId: "req_sk_offerings",
            signatureVerified: false
        )
    }

    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        lock.withLock { _getCustomerCalls.append((appUserId, eTag)) }
        if let handler = getCustomerHandler {
            return try await handler(appUserId, eTag)
        }
        return .fresh(
            AppActorCustomerInfo(appUserId: appUserId),
            eTag: nil,
            requestId: "req_sk_customer",
            signatureVerified: false
        )
    }

    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult {
        .fresh([], eTag: nil, requestId: "req_sk_rc", signatureVerified: false)
    }

    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse {
        if simulatedReceiptLatencyNanoseconds > 0 {
            // Simulate minimal HTTP round-trip so SKTestSession commits purchase/updates XPC
            // before PaymentProcessor immediately calls StoreKit Transaction.finish().
            try await Task.sleep(nanoseconds: simulatedReceiptLatencyNanoseconds)
        }
        lock.withLock { _postReceiptCalls.append(request) }
        if let handler = postReceiptHandler {
            return try await handler(request)
        }
        return AppActorReceiptPostResponse(status: "ok", requestId: "req_sk_receipt")
    }

    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult {
        lock.withLock { _postRestoreCalls.append(request) }
        if let handler = postRestoreHandler {
            return try await handler(request)
        }
        return AppActorRestoreResult(
            customerInfo: AppActorCustomerInfo(appUserId: request.appUserId),
            restoredCount: request.transactions.count,
            transferred: false,
            recordedTransactionIds: Set(request.transactions.map(\.transactionId)),
            requestId: "req_sk_restore",
            customerETag: nil,
            signatureVerified: false
        )
    }

    func postRedeemStripe(_ request: AppActorStripeRedemptionRequest) async throws -> AppActorStripeRedemptionResponse {
        .success(
            customerInfo: AppActorCustomerInfo(appUserId: request.appUserId),
            syncedTransactions: 0,
            ownershipTransferred: false,
            requestId: "req_sk_redeem",
            signatureVerified: false
        )
    }

    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult {
        AppActorMutationResult(requestId: "req_sk_attrs")
    }

    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult {
        AppActorMutationResult(requestId: "req_sk_attr_del")
    }

    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult {
        .success(AppActorExperimentsEvaluateResponseDTO(assignments: [:]), requestId: "req_sk_exp", signatureVerified: false)
    }

    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool {
        true
    }

    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO {
        AppActorASAAttributionResponseDTO(
            status: "ok",
            attribution: AppActorASAAttributionResultDTO(
                attributionStatus: "organic",
                appleOrgId: nil,
                campaignId: nil,
                campaignName: nil,
                adGroupId: nil,
                adGroupName: nil,
                keywordId: nil,
                keywordName: nil,
                creativeSetId: nil,
                conversionType: nil,
                claimType: nil,
                region: nil,
                supplyPlacement: nil
            )
        )
    }
}
