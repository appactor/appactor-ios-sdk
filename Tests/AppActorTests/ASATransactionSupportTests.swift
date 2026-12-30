import XCTest
@testable import AppActor

final class ASATransactionSupportTests: XCTestCase {

    func testDecodeJWSPayloadDecodesBase64UrlPayload() throws {
        let payloadData = try JSONSerialization.data(withJSONObject: [
            "environment": "Sandbox",
            "transactionReason": "PURCHASE"
        ])
        let base64Url = payloadData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let jws = "header.\(base64Url).signature"

        let decoded = AppActorASATransactionSupport.decodeJWSPayload(jws)
        XCTAssertEqual(decoded?["environment"] as? String, "Sandbox")
        XCTAssertEqual(decoded?["transactionReason"] as? String, "PURCHASE")
    }

    func testDecodeJWSPayloadReturnsNilForMalformedToken() {
        XCTAssertNil(AppActorASATransactionSupport.decodeJWSPayload("not-a-jws"))
        XCTAssertNil(AppActorASATransactionSupport.decodeJWSPayload("a.!!!.c"))
    }

    func testResolveEnvironmentUsesStoreKitBeforeJWS() {
        let environment = AppActorASATransactionSupport.resolveEnvironment(
            storeKitEnvironmentRaw: "Production",
            jwsPayload: ["environment": "Sandbox"],
            receiptFileName: "sandboxReceipt"
        )

        XCTAssertEqual(environment, .production)
    }

    func testResolveEnvironmentUsesJWSBeforeReceiptFallback() {
        let environment = AppActorASATransactionSupport.resolveEnvironment(
            storeKitEnvironmentRaw: nil,
            jwsPayload: ["environment": "Sandbox"],
            receiptFileName: "receipt"
        )

        XCTAssertEqual(environment, .sandbox)
    }

    func testResolveEnvironmentUsesReceiptFallbackForTestFlightLikeReceipts() {
        let environment = AppActorASATransactionSupport.resolveEnvironment(
            storeKitEnvironmentRaw: nil,
            jwsPayload: nil,
            receiptFileName: "sandboxReceipt"
        )

        XCTAssertEqual(environment, .sandbox)
    }

    func testResolveEnvironmentMapsXcodeAndLocalTestingToSandbox() {
        XCTAssertEqual(
            AppActorASATransactionSupport.resolveEnvironment(
                storeKitEnvironmentRaw: "xcode",
                jwsPayload: nil,
                receiptFileName: nil
            ),
            .sandbox
        )
        XCTAssertEqual(
            AppActorASATransactionSupport.resolveEnvironment(
                storeKitEnvironmentRaw: "local_testing",
                jwsPayload: nil,
                receiptFileName: nil
            ),
            .sandbox
        )
    }

    func testResolveEnvironmentReturnsUnknownWhenNoSignalsExist() {
        let environment = AppActorASATransactionSupport.resolveEnvironment(
            storeKitEnvironmentRaw: nil,
            jwsPayload: nil,
            receiptFileName: nil
        )

        XCTAssertEqual(environment, .unknown)
    }

    func testResolveReasonUsesStoreKitBeforeJWS() {
        let reason = AppActorASATransactionSupport.resolveReason(
            storeKitReasonRaw: "RENEWAL",
            jwsPayload: ["transactionReason": "PURCHASE"]
        )

        XCTAssertEqual(reason, .renewal)
    }

    func testResolveReasonUsesJWSFallback() {
        let reason = AppActorASATransactionSupport.resolveReason(
            storeKitReasonRaw: nil,
            jwsPayload: ["transactionReason": "PURCHASE"]
        )

        XCTAssertEqual(reason, .purchase)
    }

    func testResolveReasonReturnsUnknownForMissingSignal() {
        let reason = AppActorASATransactionSupport.resolveReason(
            storeKitReasonRaw: nil,
            jwsPayload: nil
        )

        XCTAssertEqual(reason, .unknown)
    }
}
