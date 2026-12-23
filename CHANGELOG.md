# Changelog

## 0.0.2

- Typed integration context API (`AppActorIntegrationIdentifier`, `AppActorIntegrationConsentPurpose`, `AppActorIntegrationConsentDecision`, `AppActorIntegrationEnvironment`) and 5 public methods (`setIntegrationConsent`, `setIntegrationIdentifier`, `setIntegrationIdentifiers`, `clearIntegrationIdentifier`, opt-in `collectDeviceIdentifiers(idfa:)`).
- Keychain-backed encrypted install sessions/proofs (`AfterFirstUnlockThisDeviceOnly`) with nonce-required response signing, `responseLogger` proof redaction, and offline-logout narrowing queue.
- Non-blocking `integrationInstallId` attachment across purchase and silent sync receipt requests.
- RevenueCat-aligned `PrivacyInfo.xcprivacy` with zero `AdSupport` / `AppTrackingTransparency` linking.
- `AppActorPlugin` bridge support for all 5 integration methods and `options.integration_environment`.

## 0.0.1

Initial Swift release for AppActor subscriptions, purchases and entitlements.
Swift Package Manager provides the AppActor library for native apps and AppActorPlugin for cross-platform bridges.
