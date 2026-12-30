import XCTest
@_spi(AppActorScreens) @testable import AppActor

final class EndpointSigningPolicyTests: XCTestCase {

    // MARK: - Nonce-Free Endpoints

    func testOfferingsIsNonceFree() {
        let policy = EndpointSigningPolicy.forPath("/v1/payment/offerings")
        XCTAssertEqual(policy, .nonceFree)
        XCTAssertFalse(policy.needsNonce)
    }

    func testRemoteConfigIsNonceFree() {
        let policy = EndpointSigningPolicy.forPath("/v1/remote-config")
        XCTAssertEqual(policy, .nonceFree)
        XCTAssertFalse(policy.needsNonce)
    }

    // MARK: - Nonce-Required Endpoints

    func testIdentifyIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/payment/identify"), .nonceRequired)
    }

    func testLoginIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/payment/login"), .nonceRequired)
    }

    func testCustomerIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/customers/abc123"), .nonceRequired)
    }

    func testReceiptIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/payment/receipts/apple"), .nonceRequired)
    }

    func testRestoreIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/payment/restore/apple"), .nonceRequired)
    }

    func testASAIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/asa/attribution"), .nonceRequired)
    }

    func testUnknownPathIsNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/something-new"), .nonceRequired)
    }

    // MARK: - Unsigned Telemetry Endpoint

    func testTelemetryBatchExactMatchIsUnsigned() {
        let policy = EndpointSigningPolicy.forPath("/v1/telemetry/batch")
        XCTAssertEqual(policy, .unsigned)
        XCTAssertFalse(policy.needsNonce)
    }

    func testTelemetryVariantsStayNonceRequired() {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/telemetry/batch/extra"), .nonceRequired)
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/telemetry/batch?x=1"), .nonceRequired)
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/telemetry"), .nonceRequired)
        XCTAssertFalse(EndpointSigningPolicy.unsigned.needsNonce)
    }

    // MARK: - needsNonce

    func testNonceRequiredNeedsNonce() {
        XCTAssertTrue(EndpointSigningPolicy.nonceRequired.needsNonce)
    }

    func testNonceFreeDoesNotNeedNonce() {
        XCTAssertFalse(EndpointSigningPolicy.nonceFree.needsNonce)
    }
}
