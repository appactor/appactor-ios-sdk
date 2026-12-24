# Changelog

## 0.0.3

- Added `.expired` case to `AppActorWebPurchaseRedemptionResult` for `404 redemption_token_expired` responses (mapped to `"expired"` in `AppActorPlugin`).
- Sent an internal, in-memory-only 32-byte URL-safe base64 `retryKey` with Stripe web redemption requests, scoped by `(session, identity, appUserId, token)` and cleared on identity changes and reset.
- Hardened `redeemWebPurchase` against concurrent `logIn` / `logOut` / `reset` transitions by failing fast when the identity gate is busy and re-verifying session, identity, user ID, and gate state after every critical await.

## 0.0.2

- Typed integration context API (`AppActorIntegrationIdentifier`, `AppActorIntegrationConsentPurpose`, `AppActorIntegrationConsentDecision`, `AppActorIntegrationEnvironment`) and 5 public methods (`setIntegrationConsent`, `setIntegrationIdentifier`, `setIntegrationIdentifiers`, `clearIntegrationIdentifier`, opt-in `collectDeviceIdentifiers(idfa:)`).
- Keychain-backed encrypted install sessions/proofs (`AfterFirstUnlockThisDeviceOnly`) with nonce-required response signing, `responseLogger` proof redaction, and offline-logout narrowing queue.
- Non-blocking `integrationInstallId` attachment across purchase and silent sync receipt requests.
- RevenueCat-aligned `PrivacyInfo.xcprivacy` with zero `AdSupport` / `AppTrackingTransparency` linking.
- `AppActorPlugin` bridge support for all 5 integration methods and `options.integration_environment`.

## 0.0.1

Initial Swift release for AppActor subscriptions, purchases and entitlements.
Swift Package Manager provides the AppActor library for native apps and AppActorPlugin for cross-platform bridges.
