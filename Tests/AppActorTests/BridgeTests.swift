import XCTest
@testable import AppActor

// MARK: - Bridge Error Tests

@MainActor
final class BridgeErrorTests: XCTestCase {

    // MARK: - Kind → Code Mapping

    func testNotConfiguredError() {
        let error = AppActorError.notConfigured
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_NOT_CONFIGURED)
        XCTAssertFalse(bridge.isTransient)
        XCTAssertNil(bridge.statusCode)
    }

    func testAlreadyConfiguredError() {
        let error = AppActorError.clientError(kind: .alreadyConfigured)
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_ALREADY_CONFIGURED)
        XCTAssertFalse(bridge.isTransient)
    }

    func testValidationError() {
        let error = AppActorError.validationError("bad input")
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_VALIDATION)
        XCTAssertFalse(bridge.isTransient)
    }

    func testNotAvailableError() {
        let error = AppActorError.notAvailable("iOS 16+ required")
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_NOT_AVAILABLE)
        XCTAssertFalse(bridge.isTransient)
    }

    func testNetworkError() {
        let error = AppActorError.networkError(URLError(.notConnectedToInternet))
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_NETWORK)
        XCTAssertTrue(bridge.isTransient)
    }

    func testDecodingError() {
        let error = AppActorError.decodingError(
            NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "bad json"]),
            requestId: "req-123"
        )
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_DECODING)
        XCTAssertFalse(bridge.isTransient)
        XCTAssertTrue(bridge.debugMessage?.contains("requestId=req-123") == true)
    }

    func testServerError5xx() {
        let error = AppActorError.serverError(
            httpStatus: 500,
            code: "INTERNAL",
            message: "internal error",
            details: nil,
            requestId: "req-456"
        )
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_SERVER)
        XCTAssertTrue(bridge.isTransient)
        XCTAssertEqual(bridge.statusCode, 500)
    }

    func testServerError429() {
        let error = AppActorError.serverError(
            httpStatus: 429,
            code: "RATE_LIMITED",
            message: "too many requests",
            details: nil,
            requestId: nil,
            scope: "app",
            retryAfterSeconds: 30.0
        )
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_SERVER)
        XCTAssertTrue(bridge.isTransient)
        XCTAssertEqual(bridge.statusCode, 429)
        XCTAssertTrue(bridge.debugMessage?.contains("scope=app") == true)
        XCTAssertTrue(bridge.debugMessage?.contains("retryAfter=30.0s") == true)
    }

    func testServerError4xxPermanent() {
        let error = AppActorError.serverError(
            httpStatus: 422,
            code: "VALIDATION_ERROR",
            message: "invalid receipt payload",
            details: nil,
            requestId: nil
        )
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_SERVER)
        XCTAssertFalse(bridge.isTransient)
        XCTAssertEqual(bridge.statusCode, 422)
    }

    func testServerError403RemainsRecoverableForReceiptPipeline() {
        let error = AppActorError.serverError(
            httpStatus: 403,
            code: "FORBIDDEN",
            message: "invalid key",
            details: nil,
            requestId: nil
        )
        XCTAssertFalse(error.isPermanentClientError)
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_SERVER)
        XCTAssertFalse(bridge.isTransient)
        XCTAssertEqual(bridge.statusCode, 403)
    }

    func testStoreKitProductsMissingError() {
        let error = AppActorError.storeKitProductsMissing(requestedIds: ["com.app.monthly"])
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_STORE_PRODUCTS_MISSING)
        XCTAssertFalse(bridge.isTransient)
    }

    func testCustomerNotFoundError() {
        let error = AppActorError.customerNotFound(appUserId: "user_1", requestId: "req-789")
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_CUSTOMER_NOT_FOUND)
        XCTAssertFalse(bridge.isTransient)
        XCTAssertEqual(bridge.statusCode, 404)
    }

    func testPurchaseFailedError() {
        let error = AppActorError.clientError(kind: .purchaseFailed, message: "user cancelled")
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_PURCHASE_FAILED)
    }

    func testReceiptPostFailedError() {
        let error = AppActorError.receiptPostFailed("server rejected")
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_RECEIPT_POST_FAILED)
    }

    func testReceiptQueuedForRetryError() {
        let error = AppActorError.clientError(kind: .receiptQueuedForRetry)
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_RECEIPT_QUEUED_FOR_RETRY)
        XCTAssertTrue(bridge.isTransient)
    }

    func testPurchaseAlreadyInProgressError() {
        let error = AppActorError.purchaseAlreadyInProgress
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_PURCHASE_ALREADY_IN_PROGRESS)
        XCTAssertFalse(bridge.isTransient)
    }

    func testProductNotAvailableError() {
        let error = AppActorError.clientError(kind: .productNotAvailableInStorefront)
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_PRODUCT_NOT_AVAILABLE)
    }

    func testSignatureVerificationErrors() {
        let signatureKinds: [AppActorError.Kind] = [
            .signatureVerificationFailed,
            .signatureTimestampOutOfRange,
            .signatureMissing,
            .nonceMismatch,
            .intermediateCertInvalid,
            .intermediateKeyExpired,
        ]
        for kind in signatureKinds {
            let error = AppActorError.clientError(kind: kind)
            let bridge = AppActorBridgeError(from: error)
            XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_SIGNATURE_VERIFICATION_FAILED,
                           "Kind \(kind) should map to SIGNATURE_VERIFICATION_FAILED")
        }
    }

    // MARK: - Non-AppActorError

    func testUnknownErrorMapping() {
        let error = NSError(domain: "test", code: 42, userInfo: [NSLocalizedDescriptionKey: "oops"])
        let bridge = AppActorBridgeError(from: error)
        XCTAssertEqual(bridge.code, AppActorBridgeError.CODE_UNKNOWN)
        XCTAssertFalse(bridge.isTransient)
        XCTAssertNil(bridge.statusCode)
        XCTAssertNotNil(bridge.debugMessage)
    }

    // MARK: - toDictionary

    func testToDictionaryIncludesRequiredFields() {
        let bridge = AppActorBridgeError(
            code: "SERVER",
            message: "internal error",
            isTransient: true,
            statusCode: 500,
            debugMessage: "code=INTERNAL"
        )
        let dict = bridge.toDictionary()
        XCTAssertEqual(dict["code"] as? String, "SERVER")
        XCTAssertEqual(dict["message"] as? String, "internal error")
        XCTAssertEqual(dict["isTransient"] as? Bool, true)
        XCTAssertEqual(dict["statusCode"] as? Int, 500)
        XCTAssertEqual(dict["debugMessage"] as? String, "code=INTERNAL")
    }

    func testToDictionaryIncludesStructuredFields() {
        let bridge = AppActorBridgeError(
            code: "SERVER",
            message: "too many requests",
            isTransient: true,
            statusCode: 429,
            debugMessage: "code=RATE_LIMIT_EXCEEDED, requestId=req_123",
            backendCode: "RATE_LIMIT_EXCEEDED",
            requestId: "req_123",
            scope: "app",
            retryAfterSeconds: 12.5
        )
        let dict = bridge.toDictionary()
        XCTAssertEqual(dict["backendCode"] as? String, "RATE_LIMIT_EXCEEDED")
        XCTAssertEqual(dict["requestId"] as? String, "req_123")
        XCTAssertEqual(dict["scope"] as? String, "app")
        XCTAssertEqual(dict["retryAfterSeconds"] as? Double, 12.5)
    }

    func testToDictionaryOmitsNilFields() {
        let bridge = AppActorBridgeError(
            code: "NETWORK",
            message: "no connection",
            isTransient: true
        )
        let dict = bridge.toDictionary()
        XCTAssertNil(dict["statusCode"])
        XCTAssertNil(dict["debugMessage"])
        XCTAssertEqual(dict.count, 3) // code, message, isTransient
    }

    // MARK: - Debug Message Construction

    func testDebugMessageIncludesAllParts() {
        let error = AppActorError.serverError(
            httpStatus: 429,
            code: "RATE_LIMITED",
            message: "slow down",
            details: "too many requests from IP",
            requestId: "req-abc",
            scope: "ip",
            retryAfterSeconds: 10.5
        )
        let bridge = AppActorBridgeError(from: error)
        let debug = bridge.debugMessage!
        XCTAssertTrue(debug.contains("code=RATE_LIMITED"))
        XCTAssertTrue(debug.contains("details=too many requests from IP"))
        XCTAssertTrue(debug.contains("requestId=req-abc"))
        XCTAssertTrue(debug.contains("scope=ip"))
        XCTAssertTrue(debug.contains("retryAfter=10.5s"))
    }

    func testDebugMessageNilWhenNoMetadata() {
        let error = AppActorError.clientError(kind: .notConfigured)
        let bridge = AppActorBridgeError(from: error)
        XCTAssertNil(bridge.debugMessage)
    }
}

// MARK: - Bridge Receipt Event Tests

@MainActor
final class BridgeReceiptEventTests: XCTestCase {

    func testPostedOkMapping() {
        let detail = AppActorReceiptPipelineEventDetail(
            event: .postedOk(transactionId: "tx_123"),
            productId: "com.app.monthly",
            appUserId: "user_1"
        )
        let bridge = AppActorBridgeReceiptEvent(from: detail)
        XCTAssertEqual(bridge.type, AppActorBridgeReceiptEvent.TYPE_POSTED_OK)
        XCTAssertEqual(bridge.transactionId, "tx_123")
        XCTAssertEqual(bridge.productId, "com.app.monthly")
        XCTAssertEqual(bridge.appUserId, "user_1")
        XCTAssertNil(bridge.retryCount)
        XCTAssertNil(bridge.nextAttemptAt)
        XCTAssertNil(bridge.errorCode)
        XCTAssertNil(bridge.key)
    }

    func testRetryScheduledMapping() {
        let nextAt = Date(timeIntervalSince1970: 1_700_000_000)
        let detail = AppActorReceiptPipelineEventDetail(
            event: .retryScheduled(transactionId: "tx_456", attempt: 3, nextAttemptAt: nextAt, errorCode: "TIMEOUT"),
            productId: "com.app.annual",
            appUserId: "user_2"
        )
        let bridge = AppActorBridgeReceiptEvent(from: detail)
        XCTAssertEqual(bridge.type, AppActorBridgeReceiptEvent.TYPE_RETRY_SCHEDULED)
        XCTAssertEqual(bridge.transactionId, "tx_456")
        XCTAssertEqual(bridge.retryCount, 3)
        XCTAssertNotNil(bridge.nextAttemptAt)
        XCTAssertEqual(bridge.errorCode, "TIMEOUT")
    }

    func testPermanentlyRejectedMapping() {
        let detail = AppActorReceiptPipelineEventDetail(
            event: .permanentlyRejected(transactionId: "tx_789", errorCode: "INVALID_RECEIPT"),
            productId: "com.app.lifetime",
            appUserId: "user_3"
        )
        let bridge = AppActorBridgeReceiptEvent(from: detail)
        XCTAssertEqual(bridge.type, AppActorBridgeReceiptEvent.TYPE_PERMANENTLY_REJECTED)
        XCTAssertEqual(bridge.transactionId, "tx_789")
        XCTAssertEqual(bridge.errorCode, "INVALID_RECEIPT")
        XCTAssertNil(bridge.retryCount)
    }

    func testDeadLetteredMapping() {
        let detail = AppActorReceiptPipelineEventDetail(
            event: .deadLettered(transactionId: "tx_dead", attemptCount: 10, lastErrorCode: "SERVER_ERROR"),
            productId: "com.app.weekly",
            appUserId: "user_4"
        )
        let bridge = AppActorBridgeReceiptEvent(from: detail)
        XCTAssertEqual(bridge.type, AppActorBridgeReceiptEvent.TYPE_DEAD_LETTERED)
        XCTAssertEqual(bridge.transactionId, "tx_dead")
        XCTAssertEqual(bridge.retryCount, 10)
        XCTAssertEqual(bridge.errorCode, "SERVER_ERROR")
    }

    func testDuplicateSkippedMapping() {
        let detail = AppActorReceiptPipelineEventDetail(
            event: .duplicateSkipped(key: "apple:com.app:sandbox:12345"),
            productId: "com.app.monthly",
            appUserId: "user_5"
        )
        let bridge = AppActorBridgeReceiptEvent(from: detail)
        XCTAssertEqual(bridge.type, AppActorBridgeReceiptEvent.TYPE_DUPLICATE_SKIPPED)
        XCTAssertNil(bridge.transactionId)
        XCTAssertEqual(bridge.key, "apple:com.app:sandbox:12345")
        XCTAssertNil(bridge.retryCount)
    }

    // MARK: - toDictionary

    func testToDictionaryIncludesRequiredFields() {
        let bridge = AppActorBridgeReceiptEvent(
            type: AppActorBridgeReceiptEvent.TYPE_POSTED_OK,
            transactionId: "tx_100",
            productId: "com.app.monthly",
            appUserId: "user_1"
        )
        let dict = bridge.toDictionary()
        XCTAssertEqual(dict["type"] as? String, "POSTED_OK")
        XCTAssertEqual(dict["transactionId"] as? String, "tx_100")
        XCTAssertEqual(dict["productId"] as? String, "com.app.monthly")
        XCTAssertEqual(dict["appUserId"] as? String, "user_1")
    }

    func testToDictionaryOmitsNilFields() {
        let bridge = AppActorBridgeReceiptEvent(
            type: AppActorBridgeReceiptEvent.TYPE_POSTED_OK,
            productId: "com.app.monthly",
            appUserId: "user_1"
        )
        let dict = bridge.toDictionary()
        XCTAssertNil(dict["transactionId"])
        XCTAssertNil(dict["retryCount"])
        XCTAssertNil(dict["nextAttemptAt"])
        XCTAssertNil(dict["errorCode"])
        XCTAssertNil(dict["key"])
        XCTAssertEqual(dict.count, 3) // type, productId, appUserId
    }
}
