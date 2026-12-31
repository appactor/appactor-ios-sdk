import CryptoKit
import Foundation
import XCTest
@_spi(AppActorScreens) import AppActor
@_spi(AppActorScreens) @testable import AppActorScreens

final class ScreenTelemetryQueueTests: XCTestCase {
    private let apiKey = "pk_test_telemetry_01"
    private let baseURL = URL(string: "https://api.appactor.test")!
    private let baseNow: TimeInterval = 1_766_874_000.123 // 2025-12-27T22:20:00.123Z

    private func makeExposure(
        environment: ScreenEnvironment = .production,
        placementId: String = "paywall_main",
        campaignId: String? = "00000000-0000-7000-8000-000000000101",
        variantId: String? = "00000000-0000-7000-8000-000000000201",
        splitVersion: Int? = 2,
        presentationId: String = "pres-\(UUID().uuidString.lowercased())",
        screenId: String = "screen_paywall_a",
        revisionId: String = "00000000-0000-7000-8000-000000000301",
        buildId: String = "00000000-0000-7000-8000-000000000401",
        occurredAt: TimeInterval? = nil,
        appUserId: String? = "user_alpha"
    ) -> ScreenShownExposure {
        ScreenShownExposure(
            placementId: placementId,
            campaignId: campaignId,
            variantId: variantId,
            splitVersion: splitVersion,
            presentationId: presentationId,
            screenId: screenId,
            revisionId: revisionId,
            buildId: buildId,
            environment: environment,
            occurredAt: occurredAt ?? baseNow,
            appUserId: appUserId
        )
    }

    private func makeHTTPResponse(url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    private func decodeBodyJSON(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Preload Emits Zero Events

    func testTenThousandPreloadPlacementsEmitZeroTelemetryEvents() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let signingKey = Curve25519.Signing.PrivateKey()
        let keyring = [ResponseSignatureVerifier.keyId(for: signingKey.publicKey): signingKey.publicKey]
        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let (artifact, gz) = ScreensTestCrypto.makeArtifact(language: "en-US", json: Data(#"{"screen":"paywall"}"#.utf8))
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])
        let variant = PublicScreenManifestVariant(
            id: "00000000-0000-7000-8000-000000000201",
            name: "Control",
            screenId: "paywall",
            screenRowId: entry.screenRowId,
            revisionId: entry.revisionId,
            buildId: entry.buildId,
            weightBp: 10_000,
            position: 0
        )
        let campaign = PublicScreenManifestCampaign(
            id: "00000000-0000-7000-8000-000000000101",
            name: "Main",
            priority: 100,
            targetScreenId: entry.screenRowId,
            targetExperimentId: nil,
            salt: "salt-1",
            splitVersion: 1,
            variants: [variant],
            startsAt: nil,
            endsAt: nil,
            targetingRules: ScreenTargetingRules(),
            frequencyCap: nil
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["paywall": entry],
            placements: [PublicScreenManifestPlacement(id: "plc-1", key: "paywall_main", campaigns: [campaign])]
        )
        let manifestJSON = String(data: try JSONEncoder().encode(manifest), encoding: .utf8)!
        let manifestBody = Data("{\"data\":\(manifestJSON),\"requestId\":\"req-1\"}".utf8)
        let manifestPath = "/v1/public/catalog/\(ScreensTestCrypto.sha256(Data(apiKey.utf8)))/screens/production/manifest"
        let now = Int64(baseNow)

        MockURLProtocol.register(sessionID: sessionID) { request in
            if request.url?.path == manifestPath {
                let headers = ScreensTestCrypto.signCatalog(
                    privateKey: signingKey,
                    apiKey: self.apiKey,
                    target: manifestPath,
                    body: manifestBody,
                    signedAt: now,
                    expiresAt: now + 3600
                )
                return (200, headers, [manifestBody], 0)
            }
            if request.url?.host == "cdn.appactor.test" {
                return (200, ["Content-Type": "application/gzip"], [gz], 0)
            }
            return (404, [:], [], 0)
        }

        let config = ScreensTestCrypto.makeConfigSnapshot(baseURL: baseURL, apiKey: apiKey)
        let repo = ScreenRepository(
            configurationProvider: { config },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: signingKey.publicKey,
            keyring: keyring,
            nowProvider: { self.baseNow },
            staleAfterSeconds: 3600
        )

        let postCount = AtomicCounter()
        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { req in
                _ = postCount.increment()
                return (Data(#"{"accepted":1}"#.utf8), self.makeHTTPResponse(url: req.url!, status: 202))
            },
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        let coordinator = PresentationCoordinator(
            repository: repo,
            configurationProvider: { config },
            storageBaseDirectory: tempDir,
            environment: .production,
            nowProvider: { self.baseNow },
            monotonicNowProvider: { 10.0 },
            telemetryQueue: queue
        )

        for _ in 0..<10_000 {
            let result = await coordinator.preloadPlacement(placementKey: "paywall_main", preferredLocales: ["en-US"])
            guard case .success = result else {
                return XCTFail("Expected preloadPlacement success, got \(result)")
            }
        }

        let queued = await queue.queuedEventCount()
        XCTAssertEqual(queued, 0)
        XCTAssertEqual(postCount.value, 0)
    }

    // MARK: - Persistence, Stable batchId Across Reload, Delete Only on 202

    func testOfflinePersistReloadRetriesWithSameBatchIdAndDeletesOnlyAckedEvents() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let offlineQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { _ in throw URLError(.notConnectedToInternet) },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )

        let enq1 = await offlineQueue.enqueue(makeExposure(presentationId: "pres-1"))
        let enq2 = await offlineQueue.enqueue(makeExposure(presentationId: "pres-2"))
        XCTAssertTrue(enq1)
        XCTAssertTrue(enq2)
        await offlineQueue.flush()

        let persistedCount = await offlineQueue.queuedEventCount()
        XCTAssertEqual(persistedCount, 2)

        // Reload into a completely fresh queue instance pointing at the same namespace directory.
        let captured = MutableBox<[(batchId: String, presentationIds: [String])]>([])
        let statusSequence = MutableBox<[Int]>([500, 200, 202])

        let reloadedQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let batchId = try XCTUnwrap(json["batchId"] as? String)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                let presIds = events.compactMap { $0["presentationId"] as? String }
                captured.value.append((batchId: batchId, presentationIds: presIds))
                let status = statusSequence.value.removeFirst()
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: status))
            },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )

        // Enqueue a 3rd event after reload; retry of the first persisted batch must keep exact original batchId & events.
        let enq3 = await reloadedQueue.enqueue(makeExposure(presentationId: "pres-3"))
        XCTAssertTrue(enq3)

        // Attempt 1: HTTP 500 -> retains all 3 events and exact pending batchId.
        await reloadedQueue.flush()
        let countAfter500 = await reloadedQueue.queuedEventCount()
        XCTAssertEqual(countAfter500, 3)

        // Attempt 2: HTTP 200 (NOT 202!) -> MUST NOT delete events; keeps exact same batchId.
        await reloadedQueue.flush()
        let countAfter200 = await reloadedQueue.queuedEventCount()
        XCTAssertEqual(countAfter200, 3)

        // Attempt 3: HTTP 202 -> deletes ONLY the 2 acked events (`pres-1`, `pres-2`), leaving `pres-3`!
        let remainingAfterFirst202 = MutableBox<Int?>(nil)
        let queueForAck = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let batchId = try XCTUnwrap(json["batchId"] as? String)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                let presIds = events.compactMap { $0["presentationId"] as? String }
                captured.value.append((batchId: batchId, presentationIds: presIds))
                if remainingAfterFirst202.value == nil {
                    remainingAfterFirst202.value = presIds.count
                    return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
                }
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 500))
            },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )
        await queueForAck.flush()

        XCTAssertEqual(captured.value.count, 4)
        let firstBatchId = captured.value[0].batchId
        XCTAssertEqual(captured.value[0].presentationIds, ["pres-1", "pres-2"])
        XCTAssertEqual(captured.value[1].batchId, firstBatchId)
        XCTAssertEqual(captured.value[1].presentationIds, ["pres-1", "pres-2"])
        XCTAssertEqual(captured.value[2].batchId, firstBatchId)
        XCTAssertEqual(captured.value[2].presentationIds, ["pres-1", "pres-2"])
        XCTAssertEqual(captured.value[3].presentationIds, ["pres-3"])
        XCTAssertNotEqual(captured.value[3].batchId, firstBatchId)

        let remaining = await queueForAck.queuedEvents()
        XCTAssertEqual(remaining.map(\.presentationId), ["pres-3"])
    }

    // MARK: - Poisoned 400 / 422 Isolation

    func testPoisoned400And422EventsAreIsolatedWithoutLosingValidSiblings() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let acceptedIds = MutableBox<[String]>([])
        let droppedIds = MutableBox<[String]>([])

        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                let presIds = events.compactMap { $0["presentationId"] as? String }
                if events.count > 1 {
                    let has400 = presIds.contains("bad-400")
                    return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: has400 ? 400 : 422))
                }
                let id = presIds[0]
                if id == "bad-400" {
                    droppedIds.value.append(id)
                    return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 400))
                }
                if id == "bad-422" {
                    droppedIds.value.append(id)
                    return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 422))
                }
                acceptedIds.value.append(id)
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
            },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )

        _ = await queue.enqueue(makeExposure(presentationId: "good-1"))
        _ = await queue.enqueue(makeExposure(presentationId: "bad-400"))
        _ = await queue.enqueue(makeExposure(presentationId: "bad-422"))
        _ = await queue.enqueue(makeExposure(presentationId: "good-2"))

        await queue.flush()

        XCTAssertEqual(acceptedIds.value, ["good-1", "good-2"])
        XCTAssertEqual(droppedIds.value, ["bad-400", "bad-422"])
        let remainingAfterPoison = await queue.queuedEventCount()
        XCTAssertEqual(remainingAfterPoison, 0)
    }

    // MARK: - 512 KiB Cap & Batch Splitting (25 Events / 32 KiB)

    func testDiskCapDropsOldestEventsAt512KiB() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { req in (Data("{}".utf8), self.makeHTTPResponse(url: req.url!, status: 500)) },
            maxQueueBytes: 512 * 1024,
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )

        let longPlacement = String(repeating: "p", count: 120)
        // Each JSON event is ~490 bytes, so 1_200 events exceed 512 KiB cleanly.
        for i in 0..<1_200 {
            _ = await queue.enqueue(makeExposure(placementId: longPlacement, presentationId: "pres-\(i)"))
        }

        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let diskBytes = try Data(contentsOf: ns.telemetryQueueFileURL).count
        XCTAssertLessThanOrEqual(diskBytes, 512 * 1024)

        let remaining = await queue.queuedEvents()
        XCTAssertLessThan(remaining.count, 1_200)
        XCTAssertGreaterThan(remaining.count, 500)
        XCTAssertEqual(remaining.last?.presentationId, "pres-1199")
        XCTAssertNotEqual(remaining.first?.presentationId, "pres-0")
    }

    func testBatchSplitObeysMax25EventsAnd32KiBBodyCap() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let observedBatches = MutableBox<[(count: Int, bytes: Int)]>([])
        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let body = try XCTUnwrap(request.httpBody)
                let json = try self.decodeBodyJSON(request)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                observedBatches.value.append((count: events.count, bytes: body.count))
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
            },
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )

        // 60 compact events -> 25 + 25 + 10.
        for i in 0..<60 {
            _ = await queue.enqueue(makeExposure(presentationId: "compact-\(i)"))
        }
        await queue.flush()
        XCTAssertEqual(observedBatches.value.map(\.count), [25, 25, 10])
        XCTAssertTrue(observedBatches.value.allSatisfy { $0.bytes <= 32 * 1024 })

        // Byte-bound split: large ~1.8 KiB appUserId forces batches smaller than 25 events to stay <= 32 KiB.
        observedBatches.value.removeAll()
        let bigUser = String(repeating: "u", count: 1_500)
        for i in 0..<25 {
            _ = await queue.enqueue(makeExposure(presentationId: "wide-\(i)", appUserId: bigUser))
        }
        await queue.flush()
        XCTAssertGreaterThan(observedBatches.value.count, 1)
        XCTAssertTrue(observedBatches.value.allSatisfy { $0.count <= 25 && $0.bytes <= 32 * 1024 })
        XCTAssertEqual(observedBatches.value.reduce(0) { $0 + $1.count }, 25)
    }

    // MARK: - Strict Flat JSON Schema & Unsigned Policy

    func testStrictFlatJSONAndUnsignedNoNonceRequestHeaders() async throws {
        XCTAssertEqual(EndpointSigningPolicy.forPath("/v1/telemetry/batch"), .unsigned)

        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let capturedRequests = MutableBox<[URLRequest]>([])
        MockURLProtocol.register(sessionID: sessionID) { request in
            capturedRequests.value.append(request)
            return (202, ["Content-Type": "application/json"], [Data(#"{"accepted":2}"#.utf8)], 0)
        }

        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            session: session,
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )

        _ = await queue.enqueue(makeExposure(environment: .production, presentationId: "pres-with-user", appUserId: "user_99"))
        _ = await queue.enqueue(makeExposure(
            environment: .production,
            campaignId: nil,
            variantId: nil,
            splitVersion: nil,
            presentationId: "pres-no-user",
            appUserId: nil
        ))
        await queue.flush()

        XCTAssertEqual(capturedRequests.value.count, 1)
        let req = capturedRequests.value[0]
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/v1/telemetry/batch")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-API-Key"), apiKey)
        XCTAssertNil(req.value(forHTTPHeaderField: "X-AppActor-Nonce"))
        XCTAssertNil(req.value(forHTTPHeaderField: "X-AppActor-Signature-Binding"))
        XCTAssertNil(req.value(forHTTPHeaderField: "X-AppActor-Signature-Status"))
        XCTAssertNil(req.value(forHTTPHeaderField: "X-AppActor-Signature-Api-Key"))

        let bodyData = try XCTUnwrap(req.httpBody ?? Self.readBodyStream(req))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(Set(root.keys), Set(["batchId", "events"]))
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(root["batchId"] as? String)))

        let events = try XCTUnwrap(root["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 2)

        let allowedKeys: Set<String> = [
            "eventId", "eventType", "environment", "occurredAt",
            "screenId", "revisionId", "buildId", "placementId",
            "campaignId", "variantId", "splitVersion", "presentationId", "appUserId", "presentationDay"
        ]
        for event in events {
            XCTAssertEqual(event["eventType"] as? String, "screen_shown")
            XCTAssertEqual(event["environment"] as? String, "production")
            XCTAssertEqual(event["presentationDay"] as? String, "2025-12-27")
            XCTAssertNil(event["screenContext"])
            XCTAssertTrue(Set(event.keys).isSubset(of: allowedKeys))
            XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(event["eventId"] as? String)))
            let occurredAt = try XCTUnwrap(event["occurredAt"] as? String)
            XCTAssertEqual(occurredAt, "2025-12-27T22:20:00.123Z")
            XCTAssertFalse(event.values.contains { $0 is NSNull })
        }

        XCTAssertEqual(events[0]["appUserId"] as? String, "user_99")
        XCTAssertNil(events[1]["appUserId"])
        XCTAssertNil(events[1]["campaignId"])
        XCTAssertNil(events[1]["variantId"])
        XCTAssertNil(events[1]["splitVersion"])
        let remainingAfterFlat = await queue.queuedEventCount()
        XCTAssertEqual(remainingAfterFlat, 0)
    }

    // MARK: - Preview Isolation & Backoff / Recovery

    func testPreviewEnvironmentEmitsZeroQueuedEvents() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previewQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .preview,
            storageBaseDirectory: tempDir,
            transport: { _ in fatalError("Preview must never send telemetry") },
            autoFlushEnabled: false
        )
        let prodQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { _ in fatalError("Preview exposure must never send telemetry") },
            autoFlushEnabled: false
        )

        let sandboxQueue = ScreenTelemetryQueue(
            baseURL: baseURL, apiKey: apiKey, environment: .sandbox, storageBaseDirectory: tempDir,
            transport: { _ in fatalError("Sandbox must never send production telemetry") }
        )
        let sandboxEnq = await sandboxQueue.enqueue(makeExposure(environment: .sandbox))
        XCTAssertFalse(sandboxEnq)
        let previewEnq = await previewQueue.enqueue(makeExposure(environment: .preview))
        let prodPreviewEnq = await prodQueue.enqueue(makeExposure(environment: .preview))
        let previewCount = await previewQueue.queuedEventCount()
        let prodCount = await prodQueue.queuedEventCount()
        XCTAssertFalse(previewEnq)
        XCTAssertFalse(prodPreviewEnq)
        XCTAssertEqual(previewCount, 0)
        XCTAssertEqual(prodCount, 0)

        let previewNS = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .preview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewNS.telemetryQueueFileURL.path))
    }

    func testRestartHonorsRetryAfterAndContinuesExponentialBackoff() async throws {
        let dir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = MutableBox(baseNow)
        let hits = AtomicCounter()
        func queue() -> ScreenTelemetryQueue {
            ScreenTelemetryQueue(
                baseURL: baseURL, apiKey: apiKey, environment: .production, storageBaseDirectory: dir,
                transport: { request in
                    let first = hits.increment() == 1
                    return (Data(), self.makeHTTPResponse(url: request.url!, status: first ? 429 : 503,
                                                          headers: first ? ["Retry-After": "12"] : [:]))
                },
                nowProvider: { now.value }, jitterProvider: { 0 }, autoFlushEnabled: false
            )
        }
        let initial = queue()
        await initial.enqueue(makeExposure())
        await initial.flush()
        now.value += 5
        let restored = queue()
        await restored.flush(respectBackoff: true)
        let retryAt = await restored.nextRetryAt
        XCTAssertEqual(retryAt, baseNow + 12)
        XCTAssertEqual(hits.value, 1)
        now.value += 7
        await restored.flush(respectBackoff: true)
        let failures = await restored.consecutiveFailures
        let nextRetry = await restored.nextRetryAt
        XCTAssertEqual(hits.value, 2)
        XCTAssertEqual(failures, 2)
        XCTAssertEqual(nextRetry, now.value + 2)
    }

    func testLegacyQueueWithoutRetryFieldsStillDelivers() async throws {
        let dir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ns = ScreenStorageNamespace(baseDirectory: dir, apiKey: apiKey, environment: .production)
        let event = try XCTUnwrap(ScreenTelemetryEvent(exposure: makeExposure()))
        let legacy = try JSONSerialization.data(withJSONObject: [
            "apiKeySha256": ns.apiKeySha256, "environment": "production",
            "events": try JSONSerialization.jsonObject(with: JSONEncoder().encode([event]))
        ])
        try ScreenStorageNamespace.ensureNoBackupDirectory(ns.rootDirectory)
        try legacy.write(to: ns.telemetryQueueFileURL)
        let queue = ScreenTelemetryQueue(baseURL: baseURL, apiKey: apiKey, environment: .production,
                                         storageBaseDirectory: dir, autoFlushEnabled: false)
        let restored = await queue.queuedEvents()
        let failures = await queue.consecutiveFailures
        XCTAssertEqual(restored, [event])
        XCTAssertEqual(failures, 0)
    }

    func testBackoffOn429HonorsRetryAfterAndNetworkRecoveryFlushesImmediately() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = MutableBox<TimeInterval>(baseNow)
        let statuses = MutableBox<[Int]>([429, 202])
        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let status = statuses.value.removeFirst()
                let headers = status == 429 ? ["Retry-After": "12"] : [:]
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: status, headers: headers))
            },
            nowProvider: { now.value },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )

        _ = await queue.enqueue(makeExposure(presentationId: "backoff-1"))
        await queue.flush()
        let failuresAfter429 = await queue.consecutiveFailures
        XCTAssertEqual(failuresAfter429, 1)
        let rawRetryAt = await queue.nextRetryAt
        let retryAt = try XCTUnwrap(rawRetryAt)
        XCTAssertEqual(retryAt, baseNow + 12.0, accuracy: 0.001)
        let countAfter429 = await queue.queuedEventCount()
        XCTAssertEqual(countAfter429, 1)

        // Respect-backoff flush before deadline is a no-op.
        await queue.flush(respectBackoff: true)
        let countDuringBackoff = await queue.queuedEventCount()
        XCTAssertEqual(countDuringBackoff, 1)

        // Network recovery bypasses active backoff and succeeds with 202.
        await queue.handleNetworkRecovered()
        let countAfterRecovery = await queue.queuedEventCount()
        let failuresAfterRecovery = await queue.consecutiveFailures
        let retryAtAfterRecovery = await queue.nextRetryAt
        XCTAssertEqual(countAfterRecovery, 0)
        XCTAssertEqual(failuresAfterRecovery, 0)
        XCTAssertNil(retryAtAfterRecovery)
    }

    func testPresentationCoordinatorCommitEnqueuesDismissFlushesAndBuilds10FieldContext() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let signingKey = Curve25519.Signing.PrivateKey()
        let keyring = [ResponseSignatureVerifier.keyId(for: signingKey.publicKey): signingKey.publicKey]
        let (session, sessionID) = MockURLProtocol.makeSession()
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let (artifact, gz) = ScreensTestCrypto.makeArtifact(language: "en-US", json: Data(#"{"screen":"pw"}"#.utf8))
        let entry = ScreensTestCrypto.makeEntry(artifacts: ["en-US": artifact])
        let variant = PublicScreenManifestVariant(
            id: "00000000-0000-7000-8000-000000000202",
            name: "V1",
            screenId: "pw",
            screenRowId: entry.screenRowId,
            revisionId: entry.revisionId,
            buildId: entry.buildId,
            weightBp: 10_000,
            position: 0
        )
        let campaign = PublicScreenManifestCampaign(
            id: "00000000-0000-7000-8000-000000000102",
            name: "C1",
            priority: 10,
            targetScreenId: entry.screenRowId,
            targetExperimentId: nil,
            salt: "s",
            splitVersion: 3,
            variants: [variant],
            startsAt: nil,
            endsAt: nil,
            targetingRules: ScreenTargetingRules(),
            frequencyCap: nil
        )
        let manifest = PublicScreenManifest(
            schemaVersion: 1,
            environment: .production,
            generation: 1,
            packBaseUrl: "https://cdn.appactor.test",
            blockedRevisionIds: [],
            entries: ["pw": entry],
            placements: [PublicScreenManifestPlacement(id: "plc-2", key: "onboarding_paywall", campaigns: [campaign])]
        )
        let manifestJSON = String(data: try JSONEncoder().encode(manifest), encoding: .utf8)!
        let manifestBody = Data("{\"data\":\(manifestJSON),\"requestId\":\"req-c\"}".utf8)
        let manifestPath = "/v1/public/catalog/\(ScreensTestCrypto.sha256(Data(apiKey.utf8)))/screens/production/manifest"
        let now = Int64(baseNow)

        MockURLProtocol.register(sessionID: sessionID) { request in
            if request.url?.path == manifestPath {
                return (200, ScreensTestCrypto.signCatalog(
                    privateKey: signingKey, apiKey: self.apiKey, target: manifestPath, body: manifestBody,
                    signedAt: now, expiresAt: now + 3600
                ), [manifestBody], 0)
            }
            if request.url?.host == "cdn.appactor.test" {
                return (200, ["Content-Type": "application/gzip"], [gz], 0)
            }
            return (404, [:], [], 0)
        }

        let config = ScreensTestCrypto.makeConfigSnapshot(baseURL: baseURL, apiKey: apiKey)
        let repo = ScreenRepository(
            configurationProvider: { config },
            session: session,
            storageBaseDirectory: tempDir,
            v1PublicKey: signingKey.publicKey,
            keyring: keyring,
            nowProvider: { self.baseNow }
        )

        let flushCount = AtomicCounter()
        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { req in
                _ = flushCount.increment()
                return (Data("{}".utf8), self.makeHTTPResponse(url: req.url!, status: 202))
            },
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        let coordinator = PresentationCoordinator(
            repository: repo,
            configurationProvider: { config },
            storageBaseDirectory: tempDir,
            environment: .production,
            nowProvider: { self.baseNow },
            monotonicNowProvider: { 1.0 },
            telemetryQueue: queue
        )

        guard case .success(let prepared) = await coordinator.presentPlacement(
            placementKey: "onboarding_paywall",
            preferredLocales: ["en-US"]
        ) else {
            return XCTFail("Expected presentPlacement success")
        }

        let ctx = try XCTUnwrap(prepared.screenContext(packageKey: "annual_pro"))
        XCTAssertEqual(ctx.placementId, "onboarding_paywall")
        XCTAssertEqual(ctx.campaignId, campaign.id)
        XCTAssertEqual(ctx.variantId, variant.id)
        XCTAssertEqual(ctx.splitVersion, 3)
        XCTAssertEqual(ctx.presentationId, prepared.presentationId)
        XCTAssertEqual(ctx.screenId, "pw")
        XCTAssertEqual(ctx.revisionId, entry.revisionId)
        XCTAssertEqual(ctx.buildId, entry.buildId)
        XCTAssertEqual(ctx.environment, "production")
        XCTAssertEqual(ctx.packageKey, "annual_pro")

        let previewPresentation = PreparedPresentation(
            presentationId: "preview-pres-1",
            placementKey: "onboarding_paywall",
            campaignId: campaign.id,
            variantId: variant.id,
            splitVersion: 3,
            screenId: "pw",
            revisionId: entry.revisionId,
            buildId: entry.buildId,
            environment: .preview,
            pack: prepared.pack,
            coordinator: coordinator
        )
        XCTAssertNil(previewPresentation.screenContext())
        XCTAssertNil(previewPresentation.screenContext(packageKey: "annual_pro"))

        let countBeforeCommit = await queue.queuedEventCount()
        XCTAssertEqual(countBeforeCommit, 0)
        let committed = await prepared.commitFirstVisibleFrame()
        XCTAssertTrue(committed)
        let countAfterCommit = await queue.queuedEventCount()
        XCTAssertEqual(countAfterCommit, 1)
        XCTAssertEqual(flushCount.value, 0)

        await prepared.dismiss()
        // Dismiss schedules telemetry flush asynchronously in a detached Task so UI dismissal never stalls.
        for _ in 0..<200 {
            let queued = await queue.queuedEventCount()
            if flushCount.value == 1 && queued == 0 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(flushCount.value, 1)
        let countAfterDismiss = await queue.queuedEventCount()
        XCTAssertEqual(countAfterDismiss, 0)
    }

    func testDebounceAutoFlushAndBatchSizeImmediateTrigger() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let flushSignal = expectation(description: "debounce flushed")
        let debounceBatches = MutableBox<[Int]>([])
        let debouncedQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                debounceBatches.value.append(events.count)
                flushSignal.fulfill()
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
            },
            debounceInterval: 0.05,
            nowProvider: { self.baseNow },
            autoFlushEnabled: true
        )

        _ = await debouncedQueue.enqueue(makeExposure(presentationId: "d-1"))
        _ = await debouncedQueue.enqueue(makeExposure(presentationId: "d-2"))
        await fulfillment(of: [flushSignal], timeout: 2.0)
        await debouncedQueue.flush()
        XCTAssertEqual(debounceBatches.value, [2])
        let debouncedRemaining = await debouncedQueue.queuedEventCount()
        XCTAssertEqual(debouncedRemaining, 0)

        let immediateSignal = expectation(description: "25 events flushed immediately")
        let immediateQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                XCTAssertEqual(events.count, 25)
                immediateSignal.fulfill()
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
            },
            debounceInterval: 60.0,
            nowProvider: { self.baseNow },
            autoFlushEnabled: true
        )
        for i in 0..<25 {
            _ = await immediateQueue.enqueue(makeExposure(environment: .production, presentationId: "imm-\(i)"))
        }
        await fulfillment(of: [immediateSignal], timeout: 2.0)
        await immediateQueue.flush()
        let immediateRemaining = await immediateQueue.queuedEventCount()
        XCTAssertEqual(immediateRemaining, 0)
    }

    // MARK: - Telemetry Queue Cap & Batch Regressions

    func testDiskCapWithActivePendingBatchPreservesInFlightBatchIdAndStaysUnder512KiB() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let initialBatch = MutableBox<(batchId: String, presentationIds: [String])?>(nil)
        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let batchId = try XCTUnwrap(json["batchId"] as? String)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                initialBatch.value = (batchId, events.compactMap { $0["presentationId"] as? String })
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 500))
            },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )

        for i in 0..<30 {
            _ = await queue.enqueue(makeExposure(presentationId: "pending-\(i)"))
        }
        await queue.flush()
        let original = try XCTUnwrap(initialBatch.value)
        XCTAssertEqual(original.presentationIds.count, 25)

        // Flood past 512 KiB while `pendingBatch` is active; oldest non-pending events must be dropped first.
        let longPlacement = String(repeating: "p", count: 120)
        for i in 0..<1_200 {
            _ = await queue.enqueue(makeExposure(placementId: longPlacement, presentationId: "overflow-\(i)"))
        }

        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let diskBytes = try Data(contentsOf: ns.telemetryQueueFileURL).count
        XCTAssertLessThanOrEqual(diskBytes, 512 * 1024)

        let retried = MutableBox<(batchId: String, presentationIds: [String])?>(nil)
        let reloaded = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let batchId = try XCTUnwrap(json["batchId"] as? String)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                if retried.value == nil {
                    retried.value = (batchId, events.compactMap { $0["presentationId"] as? String })
                    return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
                }
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 500))
            },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )
        await reloaded.flush()
        XCTAssertEqual(retried.value?.batchId, original.batchId)
        XCTAssertEqual(retried.value?.presentationIds, original.presentationIds)

        // Fresh queue filled right up to 512 KiB with pendingBatch == nil must still stay <= 512 KiB after flush attaches pendingBatch.
        let capDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: capDir) }
        let atCapBatchId = MutableBox<String?>(nil)
        let atCapQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: capDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                atCapBatchId.value = json["batchId"] as? String
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 500))
            },
            maxQueueBytes: 512 * 1024,
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )
        for i in 0..<1_200 {
            _ = await atCapQueue.enqueue(makeExposure(placementId: longPlacement, presentationId: "cap-\(i)"))
        }
        await atCapQueue.flush()
        let atCapNS = ScreenStorageNamespace(baseDirectory: capDir, apiKey: apiKey, environment: .production)
        let atCapDiskBytes = try Data(contentsOf: atCapNS.telemetryQueueFileURL).count
        XCTAssertLessThanOrEqual(atCapDiskBytes, 512 * 1024)
        XCTAssertNotNil(atCapBatchId.value)
    }

    func testHandleNetworkRecoveredDuringInFlightRetryLaterFlushExecutesForcedRetry() async throws {
        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        actor Gate {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func open() {
                guard !opened else { return }
                opened = true
                waiters.forEach { $0.resume() }
                waiters.removeAll()
            }
            func wait() async {
                guard !opened else { return }
                await withCheckedContinuation { waiters.append($0) }
            }
        }

        let attempt1Started = expectation(description: "attempt 1 started")
        let releaseAttempt1 = Gate()
        let attempts = MutableBox<[String]>([])

        let queue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let batchId = try XCTUnwrap(json["batchId"] as? String)
                attempts.value.append(batchId)
                if attempts.value.count == 1 {
                    attempt1Started.fulfill()
                    await releaseAttempt1.wait()
                    return (
                        Data("{}".utf8),
                        self.makeHTTPResponse(url: request.url!, status: 429, headers: ["Retry-After": "60"])
                    )
                }
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
            },
            nowProvider: { self.baseNow },
            jitterProvider: { 0 },
            autoFlushEnabled: false
        )

        _ = await queue.enqueue(makeExposure(presentationId: "pres-rec-inflight"))
        let flushTask = Task { await queue.flush(respectBackoff: true) }
        await fulfillment(of: [attempt1Started], timeout: 2.0)

        let recoveryTask = Task { await queue.handleNetworkRecovered() }
        while !(await queue.hasPendingForcedFlush) {
            await Task.yield()
        }
        await releaseAttempt1.open()

        await flushTask.value
        await recoveryTask.value

        XCTAssertEqual(attempts.value.count, 2)
        XCTAssertEqual(attempts.value[0], attempts.value[1])
        let remaining = await queue.queuedEventCount()
        let failures = await queue.consecutiveFailures
        let retryAt = await queue.nextRetryAt
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(failures, 0)
        XCTAssertNil(retryAt)
    }

    func testUnreadableQueueFileIsNotDeletedOnTransientReadError() async throws {
        try XCTSkipIf(geteuid() == 0, "Root bypasses chmod 000 read permission failure")

        let tempDir = ScreensTestCrypto.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { _ in throw URLError(.notConnectedToInternet) },
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        _ = await writer.enqueue(makeExposure(presentationId: "persist-1"))
        _ = await writer.enqueue(makeExposure(presentationId: "persist-2"))

        let ns = ScreenStorageNamespace(baseDirectory: tempDir, apiKey: apiKey, environment: .production)
        let fileURL = ns.telemetryQueueFileURL
        let originalData = try Data(contentsOf: fileURL)

        XCTAssertEqual(chmod(fileURL.path, 0o000), 0)
        defer { _ = chmod(fileURL.path, 0o600) }
        XCTAssertThrowsError(try Data(contentsOf: fileURL))

        let flushedPresentationIds = MutableBox<[String]>([])
        let unreadableQueue = ScreenTelemetryQueue(
            baseURL: baseURL,
            apiKey: apiKey,
            environment: .production,
            storageBaseDirectory: tempDir,
            transport: { request in
                let json = try self.decodeBodyJSON(request)
                let events = try XCTUnwrap(json["events"] as? [[String: Any]])
                flushedPresentationIds.value.append(contentsOf: events.compactMap { $0["presentationId"] as? String })
                return (Data("{}".utf8), self.makeHTTPResponse(url: request.url!, status: 202))
            },
            nowProvider: { self.baseNow },
            autoFlushEnabled: false
        )
        let fallbackCount = await unreadableQueue.queuedEventCount()
        XCTAssertEqual(fallbackCount, 0)
        let enqueuedOutage = await unreadableQueue.enqueue(makeExposure(presentationId: "outage-1"))
        XCTAssertTrue(enqueuedOutage)
        let bufferedDuringOutage = await unreadableQueue.queuedEvents()
        XCTAssertEqual(bufferedDuringOutage.map(\.presentationId), ["outage-1"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        XCTAssertEqual(chmod(fileURL.path, 0o600), 0)
        // `persist()` must not overwrite the existing disk file while `!loaded`.
        XCTAssertEqual(try Data(contentsOf: fileURL), originalData)

        let mergedAfterRecovery = await unreadableQueue.queuedEvents()
        XCTAssertEqual(mergedAfterRecovery.map(\.presentationId), ["persist-1", "persist-2", "outage-1"])

        await unreadableQueue.flush()
        XCTAssertEqual(flushedPresentationIds.value, ["persist-1", "persist-2", "outage-1"])
        let remainingAfterFlush = await unreadableQueue.queuedEventCount()
        XCTAssertEqual(remainingAfterFlush, 0)
    }

    private static func readBodyStream(_ request: URLRequest) -> Data? {
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(&buffer, count: count)
        }
        return data
    }
}
