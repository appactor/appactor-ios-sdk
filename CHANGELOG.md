# Changelog

## 0.1.22

- Render Screen Builder layouts with skew, custom transform origins, dashed and dotted borders, wrapping choices and fine-grained font weights.
- Preload the project fonts needed for the first two pages, cache verified font files and use system fonts while a requested face is unavailable.

## 0.1.21

- Keep the first receipt’s profile update pending if a launch acknowledgement arrives during receipt preparation. A late acknowledgement no longer schedules an extra update for the next receipt.

## 0.1.20

- Send the device profile and fetch customer info in one signed request on eligible anonymous first launches. Concurrent customer reads share the startup request.
- Keep unconfirmed profile changes queued for retry and reuse the latest device information before the first receipt.

## 0.1.19

- Cross-dissolve between iOS flow screens for 0.5 seconds on replace and reset. Push and back use native navigation transitions.
- Keep sheet presentation separate, respect Reduce Motion and apply the latest navigation state after an in-progress transition.

## 0.1.18

- Build the iOS telemetry observer in Swift 6 language mode.
- Use the SDK’s continuous clock for media deadlines and reject pending previews after a reset.
- Match carousel preload order to the initial state and handle page values outside the integer range.
- Refresh resized images from higher-resolution cache entries and protect video files from eviction during playback setup.
- Preload the first two pages alongside a later video, with a shared 15-second wait limit for placement resolution and media. Remaining downloads continue in the background.
- Share in-flight image requests across sizes and play cached videos without downloading poster images.
- Keep the presentation active when navigation replaces the root screen and defer visibility changes until SwiftUI finishes updating.

## 0.1.17

- Limited video players to active content and nearby pages, restored audio sessions, and disabled external video playback.
- Reduced screen decoding work on the main thread, fixed currency comparisons and regional language fallback, and expanded VoiceOver translations.

## 0.1.14

### Changed

- **Priority-Lane Media Preloading:** Simplified screen media preloading to a two-phase priority-lane waterfall with URL-level image coalescing.
- **Layout, Media & Text Refinements:** Improved single-axis flexible image sizing, shadow-only rim rendering, semantic text metrics, marquee/text-field behavior, and landscape handling.
- **Identity, Restore & Navigation Hardening:** Wired `user.*` context evaluation, gated direct purchases during identity transitions, fixed tab snap-back, and scoped attributed restore drain checks to restored transaction IDs.

## 0.1.13

### Changed

- **Checkout, Hit-Testing & Safe-Area Hardening:** Hardened intro-offer eligibility refreshes, silent-sync token scoping, restore revocation fallback, button hit-testing (including zero-opacity buttons), aspect-ratio bounds, keyboard safe-area avoidance, and outer shadows.
- **Media, Text & Motion Fixes:** Hardened video audio session handling, rich-text clipping, hoisted keyboard toolbars, text metrics, input controls, and motion animations.

## 0.1.12

### Added

- **UIKit Hosting & Global Event Stream:** Added `AppActorScreenViewController` and global `AppActorUI.onEvent`, with automatic post-dismiss closure cleanup.

## 0.1.11

### Changed

- **Hit-Testing & API Simplification:** Fixed `Button` offset hit-testing, simplified the `AppActorUI` dismiss API, and removed the legacy permission handler.

## 0.1.10

### Added

- **Dynamic Safe-Area & Frame-0 Preload Cache:** Added dynamic `safeTop`/`safeBottom` element insets, `Stack`/`Text` layout improvements, and Frame-0 preload image caching.

## 0.1.9

### Changed

- **Custom Action Events:** Emits `ScreenEvent.customAction` directly on `onEvent` when no custom handler is registered.

## 0.1.8

### Added

- **Review Requests & Lifecycle Actions:** Added `requestReview`, screen `onAppear` hooks, and post-action navigation support.

## 0.1.7

### Added

- **Dynamic Paywalls & Interactive Components:** Added dynamic paywall binding, onboarding answer bindings, carousel and accordion capabilities, and image focal-point positioning.

## 0.1.6

### Fixed

- **Introductory Offer Eligibility:** Refreshes intro-offer eligibility live when presenting a screen.

## 0.1.5

### Added

- **Cross-Platform Plugin JWT Bridge (`AppActorPlugin`):** Added `set_identity_token_provider_enabled`, `complete_identity_token_request`, `log_in_with_identity_token`, and the `identity_token_requested` event for Flutter, React Native, and Capacitor wrappers.

## 0.1.4

### Added

- **Provider JWT Authentication:** Added `AppActorIdentityTokenProvider`, `AppActorOptions.identityTokenProvider`, `AppActor.shared.setIdentityTokenProvider(_:)`, and `AppActor.shared.logInWithIdentityToken()` with dual-header authentication (`X-API-Key` + `Authorization: Bearer <jwt>`) and single-retry `401` token refresh.
- **Synchronous `AppActor.configure(...)`:** Added a non-blocking synchronous `AppActor.configure(apiKey:appUserId:options:)` overload for `App.init()` and `AppDelegate`, alongside `AppActor.shared.isConfigured` and `AppActor.shared.customerInfoStream`.
- **SwiftUI Convenience APIs (`AppActorUI`):** Added `AppActorScreenView(placementKey:...)`, `.presentScreenIfNeeded(placementKey:requiredEntitlement:...)`, and `.onWebPurchaseRedemption(matching:perform:)`.

## 0.1.3

### Added

- **Media Preloading & Video Cache:** Preloads screen images and videos ahead of display and caches up to 75 MiB of MP4 videos on disk with automatic eviction.
- **Automatic Telemetry Flush:** Flushes queued screen telemetry at startup, when entering the background, and when connectivity is restored.
- **Expanded Localization:** Added built-in localized strings across 17 locales for validation feedback, checkout confirmation, and navigation labels.

### Improved

- **Local Targeting Attributes:** Persists known local customer attributes across launches so targeting stays consistent offline and across user changes.
- **Layout & Dynamic Type:** Improved text scaling, input validation styling, countdown and progress views, and tabs/accordion layout behavior.

## 0.1.2

### Changed

- **Streamlined Startup Logging:** Moved detailed timing and internal lifecycle startup logs to `.debug` and replaced them at `.info` with a single readiness summary line (`✅ Ready in ... ms (configure: ... ms · api: ... ms · storekit: ... ms)`). The configured log line is also now more concise.
- **Clearer Offering Warnings:** Updated offering validation warnings to clearly state when an active package or offering has no iOS StoreKit product configured instead of ending with a blank list.

## 0.1.1

### Changed

- **Consolidated Swift Package Products:** Streamlined the package to 3 library products: `AppActor`, `AppActorUI`, and `AppActorPlugin`. The `AppActorUIPlugin` library target has been merged into `AppActorPlugin`, which now combines the billing bridge and the modal screen UI bridge (`AppActorUIPlugin` and `AppActorUIPluginDelegate` remain available unchanged from `import AppActorPlugin`).
- **Validation:** `complete_screen_action` now returns error `1002` (`decoding_failed`) when an explicitly provided `action_id` is blank or whitespace-only, while preserving omitted and `null` values as optional.

## 0.1.0

Initial public release of the AppActor iOS SDK (`AppActor`, `AppActorScreens`, `AppActorUI`, and `AppActorPlugin`).

### Highlights

- **Purchases & Subscriptions:** StoreKit 2 purchasing, introductory offer eligibility checks, customer info caching with ETag revalidation, receipt retry queuing, restore/sync reconciliation, and web purchase redemption (including expired-token handling and scoped idempotency retry keys).
- **Identity & Lifecycle:** Anonymous and identified user lifecycle (`configure`, `logIn`, `logOut`, `reset`) with strict identity-transition fencing and background task cancellation.
- **Offerings & Remote Config:** Cached offerings and packages with synchronous `cachedOfferings` access, fallback offerings support, and remote configuration retrieval.
- **Integration Context & Privacy:** Typed integration consent and identifier APIs (`setIntegrationConsent`, `setIntegrationIdentifier`, `setIntegrationIdentifiers`, `clearIntegrationIdentifier`, opt-in `collectDeviceIdentifiers(idfa:)`), Keychain-backed install sessions, and a zero-tracking `PrivacyInfo.xcprivacy` manifest.
- **Server-Driven Screens & Placements:** Signed screen manifests, deterministic bucketing, campaign presentation rules, telemetry batching, SwiftUI screen rendering (`AppActorUI`), and motion/interactive component support.
- **Cross-Platform Bridge:** `AppActorPlugin` request router and event bridge exposing core billing, offerings, redemption, and integration APIs.
