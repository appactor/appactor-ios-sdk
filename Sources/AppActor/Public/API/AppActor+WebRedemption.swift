import Foundation

// MARK: - Web Purchase Redemption Public API

extension AppActor {

    /// Parses a web-purchase redemption URL (such as a Stripe checkout bounce URL with
    /// `#token=<token>`). Returns `nil` if the URL does not contain a valid redemption token.
    public nonisolated static func parseAsWebPurchaseRedemption(_ url: URL) -> AppActorWebPurchaseRedemption? {
        AppActorWebPurchaseRedemption.parse(from: url)
    }

    /// Parses a web-purchase redemption URL (such as a Stripe checkout bounce URL with
    /// `#token=<token>`). Returns `nil` if the URL does not contain a valid redemption token.
    public nonisolated func parseAsWebPurchaseRedemption(_ url: URL) -> AppActorWebPurchaseRedemption? {
        AppActorWebPurchaseRedemption.parse(from: url)
    }

    /// Redeems a web-purchase redemption token for the current `appUserId`.
    ///
    /// Calls `POST /v1/payment/redemptions/stripe` once (no automatic retry because the
    /// token is single-use). On success, refreshes the canonical customer snapshot via
    /// `GET /v1/customers/:appUserId` so `managementUrl`, `duplicateSubscriptionStores`,
    /// subscription `isActive` flags, and cache ETag are all up to date, falling back to
    /// the redemption response payload only if the follow-up refresh fails transiently.
    ///
    /// If a purchase completes on the web without returning via a bounce link, call
    /// `try await AppActor.shared.getCustomerInfo()` before presenting a paywall or
    /// re-selling to a user who currently appears free in memory.
    public func redeemWebPurchase(_ redemption: AppActorWebPurchaseRedemption) async -> AppActorWebPurchaseRedemptionResult {
        guard paymentLifecycle == .configured,
              let client = paymentClient,
              let appUserId = paymentStorage?.currentAppUserId else {
            return .error(.notConfigured)
        }

        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        let manager = customerManager

        do {
            let response = try await client.postRedeemStripe(
                AppActorStripeRedemptionRequest(appUserId: appUserId, token: redemption.token)
            )
            guard isSessionCurrent(session),
                  paymentContext.identityGeneration == identity,
                  paymentStorage?.currentAppUserId == appUserId else {
                return .error(.stateChangedDuringOperation)
            }

            switch response {
            case .invalidToken:
                return .invalidToken
            case .alreadyOwned:
                return .alreadyOwned
            case .success(let fallbackInfo, _, _, _, let signatureVerified):
                if let manager {
                    await manager.recordMutation(appUserId: appUserId)
                    do {
                        let freshInfo = try await manager.getCustomerInfo(appUserId: appUserId, forceRefresh: true)
                        guard isSessionCurrent(session),
                              paymentContext.identityGeneration == identity,
                              paymentStorage?.currentAppUserId == appUserId else {
                            return .error(.stateChangedDuringOperation)
                        }
                        paymentContext.customerMutationGeneration &+= 1
                        await setCustomerInfoIfIdentityMatches(freshInfo, expectedAppUserId: appUserId, isMutation: true)
                        return .success(freshInfo)
                    } catch let appError as AppActorError where appError.isTransient {
                        Log.customer.warn("Customer refresh after web redemption failed transiently; using redemption snapshot")
                    } catch is CancellationError {
                        return .error(.networkError(CancellationError()))
                    } catch let appError as AppActorError {
                        // Non-transient failure on follow-up read: still surface the committed redemption snapshot
                        // without poisoning the ETag cache.
                        Log.customer.warn("Customer refresh after web redemption failed (\(appError.code ?? appError.kind.rawValue)); using redemption snapshot")
                    } catch {
                        Log.customer.warn("Customer refresh after web redemption failed; using redemption snapshot")
                    }
                    guard isSessionCurrent(session),
                          paymentContext.identityGeneration == identity,
                          paymentStorage?.currentAppUserId == appUserId else {
                        return .error(.stateChangedDuringOperation)
                    }
                    await manager.resetFreshness(appUserId: appUserId)
                }

                let verifiedFallback = fallbackInfo.withVerification(
                    AppActorVerificationResult.from(signatureVerified: signatureVerified)
                )
                paymentContext.customerMutationGeneration &+= 1
                await setCustomerInfoIfIdentityMatches(verifiedFallback, expectedAppUserId: appUserId, isMutation: true)
                return .success(verifiedFallback)
            }
        } catch let appError as AppActorError {
            return .error(appError)
        } catch is CancellationError {
            return .error(.networkError(CancellationError()))
        } catch {
            return .error(.networkError(error))
        }
    }
}
