import XCTest
@testable import AppActor

@MainActor
final class ConfigureDurationLogTests: XCTestCase {

    private var appactor: AppActor!
    private var mockClient: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!
    private var logCollector: LockedLogCollector!

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        mockClient = MockPaymentClient()
        storage = InMemoryPaymentStorage()
        logCollector = LockedLogCollector()

        AppActorLogger.level = .debug
        let logCollector = logCollector
        AppActorLogger.testSink = { level, message in
            logCollector?.append(level: level, message: message)
        }
    }

    override func tearDown() async throws {
        AppActorLogger.testSink = nil
        AppActorLogger.level = .info
        await appactor.reset()
        logCollector = nil
        try await super.tearDown()
    }

    // MARK: - Tests

    func testBootstrapLogsDuration() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_duration",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        let capturedLogs = logCollector.snapshot()
        let bootstrapLogs = capturedLogs.filter {
            $0.message.contains("bootstrap:")
        }
        XCTAssertEqual(bootstrapLogs.count, 1, "Expected exactly one bootstrap log line")
        XCTAssertTrue(bootstrapLogs[0].message.contains("ms"), "Duration should include 'ms'")

        let startupLogs = capturedLogs.filter {
            $0.message.contains("Startup sequence total:")
        }
        XCTAssertEqual(startupLogs.count, 1, "Expected exactly one startup sequence total log line")
        XCTAssertTrue(startupLogs[0].message.contains("ms"), "Duration should include 'ms'")
        XCTAssertFalse(
            capturedLogs.contains { $0.message.contains("Configure total:") },
            "Legacy 'Configure total:' label should be replaced"
        )
    }

    func testBootstrapLogsEachStep() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_steps",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.runStartupSequence()

        let capturedLogs = logCollector.snapshot()
        let stepNames = [
            "setup/clearUnverified",
            "setup",
            "offerings/prefetchStart",
            "sweepUnfinished",
            "drainReceiptQueueAndRefreshCustomer",
            "offerings/wait",
            "subscriptionStatusSync",
            "experiments"
        ]
        for step in stepNames {
            let found = capturedLogs.contains { $0.message.contains("⏱ \(step):") }
            XCTAssertTrue(found, "Expected timing log for step '\(step)'")
        }
        XCTAssertTrue(
            capturedLogs.contains { $0.message.contains("⏱ sweepUnfinished/detail:") },
            "Expected detailed sweepUnfinished timing log"
        )
        XCTAssertEqual(
            capturedLogs.filter { $0.message.contains("⏱ offerings/prefetchStart:") }.count,
            1
        )
        XCTAssertEqual(
            capturedLogs.filter { $0.message.contains("⏱ offerings/wait:") }.count,
            1
        )
        // Any offerings/api line must reflect an actual HTTP result, not the prefetch launch step.
        let apiLogs = capturedLogs.filter { $0.message.contains("⏱ offerings/api:") }
        for line in apiLogs {
            XCTAssertTrue(
                line.message.contains("(200 fresh)") || line.message.contains("(304 not modified)"),
                "Unexpected offerings/api log line: \(line.message)"
            )
        }
    }

    func testConfigureAndStartPreparesSessionOnceAndRerunsAfterReset() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_dur_session_prep",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )

        try await appactor.configureAndStart(config, testClient: mockClient)
        await appactor.paymentContext.startupTask?.value

        let firstSession = appactor.sessionGeneration
        XCTAssertEqual(appactor.paymentContext.preparedSessionGeneration, firstSession)

        let firstLogs = logCollector.snapshot()
        XCTAssertEqual(firstLogs.filter { $0.message.contains("✅ configure() returned:") }.count, 1)
        XCTAssertEqual(firstLogs.filter { $0.message.contains("✅ Startup sequence total:") }.count, 1)
        XCTAssertEqual(firstLogs.filter { $0.message.contains("⏱ configure/localSetup:") }.count, 1)
        XCTAssertEqual(firstLogs.filter { $0.message.contains("⏱ configure/sessionPrep:") }.count, 1)
        XCTAssertEqual(firstLogs.filter { $0.message.contains("⏱ configure/customerSeed:") }.count, 1)
        XCTAssertEqual(firstLogs.filter { $0.message.contains("⏱ configure/experimentsSeed:") }.count, 1)

        await appactor.reset()
        XCTAssertNil(appactor.paymentContext.preparedSessionGeneration)

        try await appactor.configureAndStart(config, testClient: mockClient)
        await appactor.paymentContext.startupTask?.value

        XCTAssertNotEqual(appactor.sessionGeneration, firstSession)
        XCTAssertEqual(appactor.paymentContext.preparedSessionGeneration, appactor.sessionGeneration)

        let allLogs = logCollector.snapshot()
        XCTAssertEqual(allLogs.filter { $0.message.contains("⏱ configure/customerSeed:") }.count, 2)
        XCTAssertEqual(allLogs.filter { $0.message.contains("⏱ configure/experimentsSeed:") }.count, 2)
    }

    func testDirectRunStartupSequenceRunsSessionPrepOnce() async {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_dur_direct_prep",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        XCTAssertNil(appactor.paymentContext.preparedSessionGeneration)

        await appactor.runStartupSequence()

        XCTAssertEqual(appactor.paymentContext.preparedSessionGeneration, appactor.sessionGeneration)
        let capturedLogs = logCollector.snapshot()
        XCTAssertEqual(capturedLogs.filter { $0.message.contains("⏱ configure/customerSeed:") }.count, 1)
        XCTAssertEqual(capturedLogs.filter { $0.message.contains("⏱ configure/experimentsSeed:") }.count, 1)
    }

    func testBootstrapOfferingsPrefetchDoesNotEmitExperimentExposures() async {
        let defaultOffering = AppActorOffering(
            id: "uuid_off_default",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: []
        )
        let variantOffering = AppActorOffering(
            id: "uuid_off_exp",
            displayName: "Variant",
            isCurrent: false,
            lookupKey: "variant_paywall",
            metadata: nil,
            packages: []
        )
        let prebuiltOfferings = AppActorOfferings(
            current: defaultOffering,
            all: ["default": defaultOffering, "variant_paywall": variantOffering],
            productEntitlements: nil,
            verification: .verified
        )
        mockClient.evaluateExperimentsHandler = { _, _, _ in
            .success(
                AppActorExperimentsEvaluateResponseDTO(assignments: [
                    "paywall_exp": AppActorExperimentEvaluationEntryDTO(
                        inExperiment: true,
                        reason: nil,
                        experiment: .init(id: "11111111-1111-1111-1111-111111111111", key: "paywall_exp"),
                        variant: .init(
                            id: "22222222-2222-2222-2222-222222222222",
                            key: "variant_a",
                            valueType: "string",
                            payload: .string("variant_paywall"),
                            target: .init(type: "offering", offeringId: "uuid_off_exp"),
                            isHoldout: false
                        ),
                        assignedAt: "2026-12-01T00:00:00.000Z"
                    )
                ]),
                requestId: "req_eval_bootstrap_no_exposure",
                signatureVerified: true
            )
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_dur_no_exposure",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.offeringsManager?.seedCachedOfferingsForTesting(prebuiltOfferings)

        await appactor.runStartupSequence()

        XCTAssertNotNil(appactor.paymentContext.baseOfferings)
        XCTAssertEqual(appactor.paymentOfferings?.current?.id, "uuid_off_exp")
        XCTAssertTrue(mockClient.postExperimentExposureCalls.isEmpty)

        let capturedLogs = logCollector.snapshot()
        XCTAssertEqual(capturedLogs.filter { $0.message.contains("⏱ offerings/ready:") }.count, 1)
        XCTAssertTrue(
            capturedLogs.filter { $0.message.contains("⏱ offerings/api:") }.isEmpty,
            "Cached offerings bootstrap must not emit offerings/api when no HTTP fetch occurs"
        )
    }

    func testOfferingsReadyLogsPromptlyWhileCustomerRefreshIsDelayed() async {
        let defaultOffering = AppActorOffering(
            id: "uuid_off_prompt",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: []
        )
        let prebuiltOfferings = AppActorOfferings(
            current: defaultOffering,
            all: ["default": defaultOffering],
            productEntitlements: nil,
            verification: .verified
        )
        let customerStarted = expectation(description: "customer fetch started")
        let customerGate = BootstrapTestGate()
        mockClient.getCustomerHandler = { appUserId, _ in
            customerStarted.fulfill()
            await customerGate.wait()
            return .fresh(AppActorCustomerInfo(appUserId: appUserId), eTag: nil, requestId: "req_slow_cust", signatureVerified: true)
        }

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_dur_prompt_ready",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: mockClient, storage: storage)
        await appactor.offeringsManager?.seedCachedOfferingsForTesting(prebuiltOfferings)

        let startupTask = Task { await appactor.runStartupSequence() }
        await fulfillment(of: [customerStarted], timeout: 2.0)

        var readyLoggedBeforeCustomer = false
        for _ in 0..<40 {
            if logCollector.snapshot().contains(where: { $0.message.contains("⏱ offerings/ready:") }) {
                readyLoggedBeforeCustomer = true
                break
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertTrue(readyLoggedBeforeCustomer, "offerings/ready should log as soon as prefetch settles without waiting for slow customer GET")
        XCTAssertNotNil(appactor.cachedOfferings)
        XCTAssertNotNil(appactor.paymentContext.baseOfferings)

        await customerGate.open()
        await startupTask.value

        let capturedLogs = logCollector.snapshot()
        XCTAssertEqual(capturedLogs.filter { $0.message.contains("⏱ offerings/ready:") }.count, 1)
        XCTAssertEqual(capturedLogs.filter { $0.message.contains("⏱ offerings/wait:") }.count, 1)
    }
}

private actor BootstrapTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let toResume = waiters
        waiters.removeAll()
        toResume.forEach { $0.resume() }
    }
}
