import Foundation
import StoreKit

extension AppActorPaymentProcessor {
    // MARK: - Drain Loop

    /// Executes one drain pass over finishable and ready items. Returns `true` if work was performed.
    @discardableResult
    func drainOnce() async -> Bool {
        guard !isStopped else { return false }
        // Purge expired posted ledger entries on every drain (90 days retention)
        store.purgeExpiredLedgerEntries(olderThan: 90 * 24 * 60 * 60)
        let purgedDeadLetters = store.purgeExpiredDeadLetters()
        if purgedDeadLetters > 0 {
            Log.receipts.info("Purged \(purgedDeadLetters) expired dead-lettered item(s)")
        }

        // Hydrate persisted cooldown on first drain (survives app restart)
        if rateLimitCooldownUntil == nil, let persisted = store.getRateLimitCooldown() {
            if persisted > clock() {
                rateLimitCooldownUntil = persisted
                Log.receipts.debug("Restored rate-limit cooldown until \(persisted)")
            } else {
                // Expired — clear from disk
                store.setRateLimitCooldown(nil)
            }
        }

        var hasWork = true
        var didWork = false

        while hasWork && !isStopped && !Task.isCancelled {
            hasWork = false
            let now = clock()

            // Finish items awaiting completion and prune non-dead-lettered ledger duplicates.
            let allItems = store.snapshot()
            let finishItems = allItems.filter { $0.phase == .needsFinish }
            for item in finishItems {
                hasWork = true
                didWork = true
                await finishAndRemove(item)
                guard !isStopped else { return didWork }
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: Self.isRevokedItem(item)
                ))
            }
            // Remove stale non-dead-lettered items already recorded in the posted ledger.
            let stalePosted = allItems.filter {
                $0.phase != .needsFinish && $0.phase != .deadLettered && isAlreadyPosted($0)
            }
            for item in stalePosted {
                hasWork = true
                didWork = true
                await finishAndRemove(item)
                guard !isStopped else { return didWork }
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: Self.isRevokedItem(item)
                ))
                Log.receipts.debug("[key=\(item.key)] Removed stale item — already in posted ledger")
            }

            // Respect global rate-limit cooldown before claiming items.
            if let cooldown = rateLimitCooldownUntil {
                if now < cooldown {
                    Log.receipts.debug("Rate-limit cooldown active, skipping POST cycle")
                    break
                } else {
                    // Cooldown expired — clear
                    rateLimitCooldownUntil = nil
                    store.setRateLimitCooldown(nil)
                }
            }

            // Claim ready items and transition them to `.posting`.
            guard !isStopped else { return false }
            let claimed = store.claimReady(limit: maxConcurrentPosts, now: now)

            if !claimed.isEmpty {
                // Skip items already being posted in-flight.
                let newWork = claimed.filter { !inFlight.contains($0.key) }

                if !newWork.isEmpty {
                    hasWork = true
                    didWork = true

                    // Track in-flight keys and tasks before awaiting any of them
                    var spawned: [Task<Void, Never>] = []
                    spawned.reserveCapacity(newWork.count)
                    for item in newWork {
                        if inFlightUserIds.values.contains(item.appUserId) {
                            markOverlappingSameUserPosts()
                        }
                        let entryId = UUID()
                        inFlight.insert(item.key)
                        inFlightUserIds[item.key] = item.appUserId
                        let task = Task<Void, Never> { [weak self] in
                            await Self.$currentInFlightEntryId.withValue(entryId) {
                                _ = await self?.processItem(item, entryId: entryId)
                            }
                        }
                        inFlightTasks[item.key] = InFlightTaskEntry(id: entryId, task: task)
                        spawned.append(task)
                    }

                    await withTaskCancellationHandler {
                        for task in spawned {
                            await task.value
                        }
                    } onCancel: {
                        for task in spawned {
                            task.cancel()
                        }
                    }
                }
            }
        }

        return didWork
    }

    // MARK: - Item Processing

    /// POSTs a single item to the server and handles the response.
    private func processItem(_ item: AppActorPaymentQueueItem, entryId: UUID) async {
        defer {
            inFlight.remove(item.key)
            if inFlightTasks[item.key]?.id == entryId {
                inFlightTasks.removeValue(forKey: item.key)
                inFlightUserIds.removeValue(forKey: item.key)
            }
        }
        guard !isStopped else { return }
        await beforeReceipt(item.appUserId)
        guard !isStopped else { return }
        let request = Self.makeRequest(from: item)
        let isRevoked = Self.isRevokedItem(item)

        do {
            let response = try await client.postReceipt(request)
            guard !isStopped else { return }
            let outcome = await handleResponse(item: item, response: response)
            recordDrainOutcome(outcome)
        } catch where isStopped {
            return
        } catch let paymentError as AppActorError where paymentError.kind == .decoding {
            // HTTP 200 decoding error: keep unfinished and retryable instead of dead-lettering
            // or calling transaction.finish() so paid purchases are never silently lost.
            let delay = Self.unverifiedResponseBackoffDelay(attempt: item.attemptCount + 1)
            Log.receipts.warn("[key=\(item.key)] Decode mismatch (attempt \(item.attemptCount + 1)) — keeping unfinished for retry: \(paymentError.localizedDescription)")
            scheduleRetry(
                item: item,
                backoff: delay,
                errorDescription: "decode_mismatch: \(paymentError.localizedDescription)",
                errorCode: "DECODE_MISMATCH"
            )
            recordDrainOutcome(ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: false,
                hadCompleteVerifiedCustomer: false,
                hadFailureOrRetry: true,
                hadRevocation: isRevoked
            ))
        } catch {
            if let appError = error as? AppActorError, appError.isRetryableReceiptClientError {
                let delay = nextDelay(attempt: item.attemptCount + 1, serverRetryAfter: appError.retryAfterSeconds)
                Log.receipts.warn("[key=\(item.key)] Deferred client error treated as retryable: \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: appError.code)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            } else if let appError = error as? AppActorError, appError.isPermanentClientError {
                // Only verified payload rejections (400, non-merge 409, 413, 422) dead-letter permanently.
                // Consumable purchases NEVER call finishTransaction or markPosted on HTTP 4xx failures so
                // paid consumable tokens are never destroyed without explicit backend fulfillment.
                var updated = item
                updated.attemptCount += 1
                updated.claimedAt = nil
                let isConsumable = item.isConsumable == true
                let rejectionErrorCode = appError.code ?? "HTTP_\(appError.httpStatus ?? 0)"
                let rejectionResult = AppActorReceiptPostResult.permanentlyRejected(
                    errorCode: rejectionErrorCode,
                    message: error.localizedDescription,
                    requestId: appError.requestId
                )
                rememberCompletedResult(key: item.key, result: rejectionResult)
                if !isConsumable {
                    store.markPosted(key: item.ledgerKey)
                }
                updated.phase = .deadLettered
                updated.lastError = "permanent_client_error: \(error.localizedDescription)"
                store.update(updated)
                if !isConsumable {
                    await finishTransaction(updated)
                }

                Log.receipts.warn("[key=\(item.key)] Permanent client error (HTTP \(appError.httpStatus ?? 0)) — dead-lettered (consumable=\(isConsumable))")
                emitEvent(.permanentlyRejected(
                    transactionId: item.transactionId,
                    errorCode: rejectionErrorCode
                ), item: item)
                emitEvent(.deadLettered(
                    transactionId: item.transactionId,
                    attemptCount: updated.attemptCount,
                    lastErrorCode: rejectionErrorCode
                ), item: item)
                resumeContinuation(key: item.key, result: rejectionResult)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked || rejectionErrorCode == "REVOKED_TRANSACTION"
                ))
            } else if let appError = error as? AppActorError, appError.isSignatureError {
                let delay = Self.unverifiedResponseBackoffDelay(attempt: item.attemptCount + 1)
                Log.receipts.warn("[key=\(item.key)] Signature/clock verification failed (queued for retry): \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: appError.code)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            } else if let appError = error as? AppActorError, appError.isTransient {
                let effectiveErrorCode = appError.code ?? (appError.httpStatus == 429 ? "RATE_LIMIT_EXCEEDED" : nil)
                let delay = nextDelay(attempt: item.attemptCount + 1, serverRetryAfter: appError.retryAfterSeconds)
                if Self.isRateLimitCode(effectiveErrorCode) {
                    let cooldownDate = clock().addingTimeInterval(delay)
                    rateLimitCooldownUntil = cooldownDate
                    store.setRateLimitCooldown(cooldownDate)
                    Log.receipts.debug("[key=\(item.key)] Rate-limit cooldown set until \(cooldownDate)")
                }
                Log.receipts.warn("[key=\(item.key)] Transient receipt POST failure (queued for retry): \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: effectiveErrorCode)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            } else {
                let delay = error is CancellationError
                    ? Self.backoffDelay(attempt: item.attemptCount + 1)
                    : Self.unverifiedResponseBackoffDelay(attempt: item.attemptCount + 1)
                Log.receipts.warn("[key=\(item.key)] Receipt POST failed (queued for retry): \(error.localizedDescription)")
                scheduleRetry(item: item, backoff: delay, errorDescription: error.localizedDescription, errorCode: (error as? AppActorError)?.code)
                recordDrainOutcome(ReceiptProcessingOutcome(
                    userId: item.appUserId,
                    succeeded: false,
                    hadCompleteVerifiedCustomer: false,
                    hadFailureOrRetry: true,
                    hadRevocation: isRevoked
                ))
            }
        }
    }

    /// Handles the server response for a POSTed item.
    private func handleResponse(item: AppActorPaymentQueueItem, response: AppActorReceiptPostResponse) async -> ReceiptProcessingOutcome {
        let isRevokedItem = Self.isRevokedItem(item)
        switch response.status {
        case "ok":
            if item.isConsumable == true {
                guard response.finishTransaction == true, response.customer != nil else {
                    let delay = nextDelay(
                        attempt: item.attemptCount + 1,
                        serverRetryAfter: response.retryAfterSeconds
                    )
                    Log.receipts.warn("[key=\(item.key)] Consumable OK response missing explicit finishTransaction=true or customer confirmation — leaving unfinished")
                    scheduleRetry(
                        item: item,
                        backoff: delay,
                        errorDescription: "consumable_confirmation_missing",
                        errorCode: "CONSUMABLE_UNCONFIRMED"
                    )
                    return ReceiptProcessingOutcome(
                        userId: item.appUserId,
                        succeeded: false,
                        hadCompleteVerifiedCustomer: false,
                        hadFailureOrRetry: true,
                        hadRevocation: isRevokedItem
                    )
                }
            }

            let verification = AppActorVerificationResult.from(signatureVerified: response.signatureVerified)
            let customerInfo = response.customer.map {
                AppActorCustomerInfo(dto: $0, appUserId: item.appUserId, requestDate: response.requestDate,
                                     requestId: response.requestId).withVerification(verification)
            }
            var commitKeyRegistered = false
            defer {
                if commitKeyRegistered {
                    inFlightCommitKeys.remove(item.key)
                    if let remainingWaiters = postCommitWaiters.removeValue(forKey: item.key) {
                        for waiter in remainingWaiters {
                            waiter.resume(returning: .alreadyPosted)
                        }
                    }
                }
            }
            if customerInfo != nil {
                inFlightCommitKeys.insert(item.key)
                commitKeyRegistered = true
            }
            let shouldFinish = response.finishTransaction ?? true
            if shouldFinish {
                await markPostedFinishAndRemove(item)
            } else {
                store.markPosted(key: item.ledgerKey)
                transactionMap.removeValue(forKey: item.key)
                store.remove(key: item.key)
            }

            Log.receipts.info("[key=\(item.key)] Transaction \(item.transactionId) posted ok (request_id: \(response.requestId ?? "none"), finish: \(response.finishTransaction ?? true))")
            emitEvent(.postedOk(transactionId: item.transactionId), item: item)
            if let customerInfo {
                await onCustomerInfoUpdated?(customerInfo, AppActorReceiptCustomerUpdateContext(item: item))
                inFlightCommitKeys.remove(item.key)
                commitKeyRegistered = false
                let waiters = postCommitWaiters.removeValue(forKey: item.key) ?? []
                for waiter in waiters {
                    waiter.resume(returning: .success(customerInfo))
                }
                if waiters.isEmpty && !isStopped {
                    rememberCompletedResult(key: item.key, result: .success(customerInfo))
                }
            } else if !isStopped {
                rememberCompletedResult(key: item.key, result: .success(nil))
            }
            resumeContinuation(key: item.key, result: .success(customerInfo))
            return ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: true,
                hadCompleteVerifiedCustomer: response.customer != nil && response.signatureVerified,
                hadFailureOrRetry: false,
                hadRevocation: isRevokedItem
            )

        case "permanent_error":
            let errorCode = response.error?.code
            let shouldFinish = response.finishTransaction ?? true
            let rejectionResult = AppActorReceiptPostResult.permanentlyRejected(
                errorCode: errorCode,
                message: response.error?.message,
                requestId: response.requestId
            )

            if shouldFinish {
                rememberCompletedResult(key: item.key, result: rejectionResult)
                await markPostedFinishAndRemove(item)
            } else {
                // When finishTransaction=false (consumable protection): do NOT mark as posted
                // and do NOT finish the StoreKit transaction. The transaction stays in
                // Transaction.unfinished so sweepUnfinished can re-enqueue it on next launch,
                // giving the server another chance to process it.
                transactionMap.removeValue(forKey: item.key)
                store.remove(key: item.key)
            }

            Log.receipts.warn("Receipt rejected by server (code: \(errorCode ?? "unknown"), finish: \(shouldFinish))")
            emitEvent(.permanentlyRejected(transactionId: item.transactionId, errorCode: errorCode), item: item)
            resumeContinuation(key: item.key, result: rejectionResult)
            let isRevoked = errorCode == "REVOKED_TRANSACTION" || isRevokedItem
            if errorCode == "REVOKED_TRANSACTION" {
                onRevokedTransaction?()
            }
            return ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: false,
                hadCompleteVerifiedCustomer: false,
                hadFailureOrRetry: true,
                hadRevocation: isRevoked
            )

        default:
            let errorCode = response.error?.code
            let backoff = nextDelay(
                attempt: item.attemptCount + 1,
                serverRetryAfter: response.retryAfterSeconds
            )
            if Self.isRateLimitCode(errorCode) {
                let cooldownDate = clock().addingTimeInterval(backoff)
                rateLimitCooldownUntil = cooldownDate
                store.setRateLimitCooldown(cooldownDate)
                Log.receipts.debug("[key=\(item.key)] Rate-limit cooldown set until \(cooldownDate)")
            }
            let reason = response.status == "retryable_error"
                ? "retryable_error\(errorCode.map { ": \($0)" } ?? "")"
                : "unknown status: \(response.status)"
            Log.receipts.debug("[key=\(item.key)] Retry scheduled (attempt \(item.attemptCount + 1), code: \(errorCode ?? "none"))")
            scheduleRetry(item: item, backoff: backoff, errorDescription: reason, errorCode: errorCode)
            return ReceiptProcessingOutcome(
                userId: item.appUserId,
                succeeded: false,
                hadCompleteVerifiedCustomer: false,
                hadFailureOrRetry: true,
                hadRevocation: isRevokedItem
            )
        }
    }

    private func scheduleRetry(
        item: AppActorPaymentQueueItem,
        backoff: TimeInterval,
        errorDescription: String,
        errorCode: String?
    ) {
        var updated = item
        updated.attemptCount += 1
        updated.claimedAt = nil
        updated.phase = .needsPost
        updated.nextRetryAt = clock().addingTimeInterval(backoff)
        updated.lastError = errorDescription
        store.update(updated)

        emitEvent(.retryScheduled(
            transactionId: item.transactionId,
            attempt: updated.attemptCount,
            nextAttemptAt: updated.nextRetryAt,
            errorCode: errorCode
        ), item: item)
        resumeContinuation(key: item.key, result: .queued)
    }

    // MARK: - Finish + Remove

    /// Finishes the StoreKit transaction while retaining the record in the store for diagnostics.
    private func finishTransaction(_ item: AppActorPaymentQueueItem) async {
        if let transaction = transactionMap.removeValue(forKey: item.key) {
            // A revoked transaction is finished only once the server has its revocation. StoreKit
            // can deliver the revocation while the purchase is being posted or waits to be
            // finished; unfinished, the next sweep posts it.
            guard transaction.revocationDate == nil || store.isPosted(key: item.revocationLedgerKey) else {
                Log.receipts.info("[key=\(item.key)] Revocation not posted yet — left unfinished for the next sweep")
                return
            }
            await transaction.finish()
            Log.receipts.debug("[key=\(item.key)] Transaction \(item.transactionId) finished")
        } else {
            Log.receipts.debug("[key=\(item.key)] Transaction \(item.transactionId) already finished")
        }
    }

    /// Finishes the StoreKit transaction and removes the item from the store.
    ///
    /// Uses `transactionMap` to find the live transaction reference.
    /// If not in the map, the transaction was already finished elsewhere
    /// (e.g. by `sweepUnfinished` at boot). Removes the item regardless.
    private func finishAndRemove(_ item: AppActorPaymentQueueItem) async {
        await finishTransaction(item)
        guard !isStopped else { return }
        store.remove(key: item.key)
    }

    /// Atomically marks an item as posted, transitions to `.needsFinish`, and finishes
    /// the StoreKit transaction — all with a single disk write for crash safety.
    private func markPostedFinishAndRemove(_ item: AppActorPaymentQueueItem) async {
        var updated = item
        updated.phase = .needsFinish
        updated.claimedAt = nil
        store.markPostedAndUpdate(key: item.ledgerKey, item: updated)
        await finishAndRemove(updated)
    }

    // MARK: - Continuation Management

    private func resumeContinuation(key: String, result: AppActorReceiptPostResult) {
        // Cancel timeout task on normal completion.
        timeoutTasks.removeValue(forKey: key)?.cancel()
        if let continuation = pendingResults.removeValue(forKey: key) {
            continuation.resume(returning: result)
        }
    }

    /// Resumes a pending purchase continuation with `.queued` on timeout.
    /// No-op if the continuation was already resumed by the drain loop (exactly-once guarantee).
    func timeoutContinuation(key: String) {
        timeoutTasks.removeValue(forKey: key) // Clean up self-reference
        if let continuation = pendingResults.removeValue(forKey: key) {
            Log.receipts.debug("[key=\(key)] Purchase await timed out, returning .queued")
            continuation.resume(returning: .queued)
        }
    }

    private func rememberCompletedResult(key: String, result: AppActorReceiptPostResult) {
        purgeExpiredCompletedResults()
        completedResults[key] = CompletedReceiptResult(result: result, recordedAt: Date())
    }

    func purgeExpiredCompletedResults(referenceDate: Date = Date()) {
        let cutoff = referenceDate.addingTimeInterval(-Self.completedResultRetention)
        completedResults = completedResults.filter { $0.value.recordedAt >= cutoff }
    }

    // MARK: - Static Helpers

    /// Builds a `PaymentQueueItem` from a verified StoreKit transaction.
    static func makePaymentQueueItem(
        from transaction: Transaction,
        jws: String,
        source: AppActorPaymentQueueItem.Source,
        appUserId: String,
        jwsPayload: [String: Any]? = nil,
        environment: AppActorTransactionEnvironment? = nil,
        signedAppTransactionInfo: String? = nil,
        offeringId: String? = nil,
        packageId: String? = nil,
        screenContext: AppActorScreenContext? = nil,
        clientPurchaseContext: AppActorClientPurchaseContext? = nil,
        integrationInstallId: String? = nil
    ) -> AppActorPaymentQueueItem {
        let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
        let resolvedJWSPayload = jwsPayload ?? AppActorASATransactionSupport.decodeJWSPayload(jws)
        let resolvedEnvironment = (
            environment ?? AppActorASATransactionSupport.resolveEnvironment(
                for: transaction,
                jwsPayload: resolvedJWSPayload
            )
        ).rawValue

        var storefront: String? = nil
        if #available(iOS 17.0, macOS 14.0, *) {
            storefront = transaction.storefrontCountryCode
        }

        let now = Date()
        let transactionId = String(transaction.id)
        let resolvedContext = clientPurchaseContext ?? AppActorClientPurchaseContext.forQueueSource(source, observedAt: now)
        let resolvedScreenContext = screenContext ?? resolvedContext.screenContext
        return AppActorPaymentQueueItem(
            key: AppActorPaymentQueueItem.makeKey(transactionId: transactionId),
            bundleId: bundleId,
            environment: resolvedEnvironment,
            transactionId: transactionId,
            jws: jws,
            signedAppTransactionInfo: signedAppTransactionInfo,
            appUserId: appUserId,
            productId: transaction.productID,
            isConsumable: transaction.productType == .consumable,
            originalTransactionId: String(transaction.originalID),
            storefront: storefront,
            offeringId: offeringId,
            packageId: packageId,
            screenContext: resolvedScreenContext,
            clientPurchaseContext: resolvedContext,
            integrationInstallId: AppActorIntegrationValidation.normalizeOptionalInstallId(integrationInstallId),
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: now,
            firstSeenAt: now,
            lastSeenAt: now,
            lastError: nil,
            sources: [source],
            sourceIntent: Self.sourceIntent(for: source),
            claimedAt: nil
        )
    }

    /// Builds a `AppActorReceiptPostRequest` from a `AppActorPaymentQueueItem`.
    static func makeRequest(from item: AppActorPaymentQueueItem) -> AppActorReceiptPostRequest {
        let context = item.attemptCount > 0
            ? item.clientPurchaseContext?.replacingDeliverySource(.queueRetry)
            : item.clientPurchaseContext
        return AppActorReceiptPostRequest(
            appUserId: item.appUserId,
            appId: item.bundleId,
            environment: item.environment,
            bundleId: item.bundleId,
            storefront: item.storefront,
            sourceIntent: AppActorPaymentQueueItem.resolvedSourceIntent(
                stored: item.sourceIntent,
                sources: item.sources
            ).rawValue,
            signedTransactionInfo: item.jws,
            signedAppTransactionInfo: item.signedAppTransactionInfo,
            transactionId: item.transactionId,
            productId: item.productId,
            idempotencyKey: item.key,
            originalTransactionId: item.originalTransactionId,
            offeringId: item.offeringId,
            packageId: item.packageId,
            screenContext: item.screenContext ?? context?.screenContext,
            clientPurchaseAttemptStartedAt: context?.clientPurchaseAttemptStartedAtString,
            clientObservedAt: context?.clientObservedAtString,
            clientDeliverySource: context?.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: context?.clientPurchaseAttemptId,
            sdkOriginated: context?.sdkOriginated,
            sdkVersion: context?.sdkVersion,
            integrationInstallId: item.integrationInstallId
        )
    }

    private static func sourceIntent(for source: AppActorPaymentQueueItem.Source) -> AppActorPaymentQueueItem.SourceIntent {
        switch source {
        case .restore:
            return .restore
        case .sweep:
            return .sync
        case .transactionUpdates:
            return .queue
        case .purchase:
            return .purchase
        }
    }

    private static func sourceIntent(for sources: Set<AppActorPaymentQueueItem.Source>) -> AppActorPaymentQueueItem.SourceIntent {
        AppActorPaymentQueueItem.inferredSourceIntent(from: sources)
    }

    /// Preserve checkout latency, then spread retries across devices.
    static func backoffDelay(attempt: Int, jitter: Double = 0) -> TimeInterval {
        switch attempt {
        case 0:  return 0       // Immediate
        case 1:  return 0.75    // 750ms
        case 2:  return 3
        default: return min(300, 3 * pow(2, Double(attempt) - 2)) * (1 + jitter)
        }
    }

    /// Exponential backoff (capped at 10 minutes) for unverified responses or unexpected errors.
    static func unverifiedResponseBackoffDelay(attempt: Int) -> TimeInterval {
        min(pow(2, Double(attempt)), 10 * 60)
    }

    /// Computes retry delay, respecting server `retryAfterSeconds` if provided.
    /// Background queue retries should honor the server throttle contract even if
    /// the delay exceeds the interactive purchase await timeout.
    private func nextDelay(attempt: Int, serverRetryAfter: Double?) -> TimeInterval {
        Self.retryDelay(attempt: attempt, serverRetryAfter: serverRetryAfter, jitter: jitter())
    }

    static func retryDelay(attempt: Int, serverRetryAfter: Double?, jitter: Double = 0) -> TimeInterval {
        let backoff = backoffDelay(attempt: attempt, jitter: jitter)
        guard let serverDelay = serverRetryAfter,
              serverDelay.isFinite, serverDelay > 0 else {
            return backoff
        }
        return max(backoff, min(Date.distantFuture.timeIntervalSince1970, serverDelay * (1 + abs(jitter))))
    }

    /// Scans `Transaction.unfinished` to re-obtain a `Transaction` by ID.
    static func findUnfinishedTransaction(id: String) async -> Transaction? {
        for await result in Transaction.unfinished {
            if case .verified(let tx) = result, String(tx.id) == id {
                return tx
            }
        }
        return nil
    }

    // MARK: - Private

    static func isRevokedItem(_ item: AppActorPaymentQueueItem) -> Bool {
        item.ledgerKey == item.revocationLedgerKey
    }

    func markOverlappingSameUserPosts() {
        guard !activeDrainCollectors.isEmpty else { return }
        for id in activeDrainCollectors.keys {
            activeDrainCollectors[id]?.hadOverlappingSameUserPosts = true
        }
    }

    func recordDrainOutcome(_ outcome: ReceiptProcessingOutcome) {
        guard !activeDrainCollectors.isEmpty else { return }
        for id in activeDrainCollectors.keys {
            guard var summary = activeDrainCollectors[id] else { continue }
            summary.processedCount += 1
            if outcome.succeeded {
                summary.succeededCount += 1
                if !outcome.hadCompleteVerifiedCustomer {
                    summary.allSucceededHadCompleteVerifiedCustomer = false
                }
            }
            if let userId = outcome.userId {
                summary.postedUserIds.insert(userId)
            }
            if outcome.hadFailureOrRetry {
                summary.hadFailuresOrRetries = true
            }
            if outcome.hadRevocation {
                summary.hadRevocations = true
            }
            activeDrainCollectors[id] = summary
        }
    }

    func emitEvent(_ event: AppActorReceiptPipelineEvent, item: AppActorPaymentQueueItem) {
        if let handler = onPipelineEvent {
            handler(AppActorReceiptPipelineEventDetail(
                event: event, productId: item.productId, appUserId: item.appUserId
            ))
        }
    }
}
