<h1 align="center" style="border-bottom: none">
<b>
    <a href="https://appactor.com">
        AppActor
    </a>
</b>
<br>In-App Purchase Infrastructure
<br>for iOS
</h1>

<p align="center">
<a href="https://github.com/appactor/appactor-ios-sdk/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg"></a>
<img src="https://img.shields.io/badge/iOS-16%2B-blue.svg">
<img src="https://img.shields.io/badge/Swift-5.9%2B-orange.svg">
<img src="https://img.shields.io/badge/SwiftPM-compatible-orange.svg">
</p>

AppActor handles in-app purchases, subscriptions, and entitlements so you can focus on building your app.

## Installation

### Swift Package Manager

Install AppActor with Swift Package Manager (SPM). In Xcode, choose **File → Add Package Dependencies…**, enter
`https://github.com/appactor/appactor-ios-sdk.git`, and add the `AppActor` product to your app target.
The `AppActorPlugin` product is for cross-platform bridges and includes the core SDK.

For a Swift package, add the dependency to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/appactor/appactor-ios-sdk.git", from: "0.0.2")
]
```

Add `.product(name: "AppActor", package: "appactor-ios-sdk")` to your target's dependencies.

## Configuration

Call `try await AppActor.configure(...)` to handle invalid local configuration. Network and StoreKit startup run in the background. Read `AppActor.shared.cachedOfferings` synchronously from any actor. A successful `logOut()` returns Void. Customer, subscription and non-subscription timestamps are optional `Date` values.

## Quick Start

```swift
// Configure once (non-blocking: returns once local identity & disk cache are ready)
try await AppActor.configure(apiKey: "pk_YOUR_API_KEY")

// Fetch offerings (automatically applies offering-targeted A/B experiments)
let offerings = try await AppActor.shared.offerings()

// Make a purchase
if let package = offerings.current?.monthly {
    let result = try await AppActor.shared.purchase(package: package)
    _ = result
}

// Check entitlements
let isPremium = AppActor.shared.customerInfo.hasActiveEntitlement("premium")
```

## Offerings & Experiments

```swift
// All offerings, or one by its offering key (the dashboard "lookup key")
let offerings = try await AppActor.shared.offerings()
offerings.current                         // the current offering (or experiment target offering)
offerings.allOfferings                    // [AppActorOffering], current first
offerings["onboarding"]                   // by offeringKey
offerings.all["onboarding"]               // keyed by offeringKey (matches subscript)
let onboarding = try await AppActor.shared.offering("onboarding")   // fetch + lookup in one call

// Experiments — 5-minute cached batch evaluated via POST /v1/experiments/evaluate, never optional
let paywall = try await AppActor.shared.experiment("paywall_test")
if paywall.isVariant("annual_first") { showAnnualFirst() }
paywall.variantKey                        // "control", "annual_first", … or nil when not enrolled

let showOnboarding = try await AppActor.shared.experiment("has_onboard").boolValue(default: true)
let title = try await AppActor.shared.experiment("onboarding_flow")["title"]?.stringValue ?? "Welcome"
```

### Introductory offers

`offerings()` returns prices without waiting for introductory eligibility. Only packages
with an introductory offer need a check. Each subscription group runs one shared check
independently, so an alternate offering can be ready before the default one.
Render the regular price first, then update the offer label from a view task.

```swift
if let package = offerings.current?.monthly,
   let offer = package.introductoryOffer,
   offer.paymentMode == .freeTrial,
   await package.checkIntroOfferEligibility(),
   !Task.isCancelled {
    // Show the trial for this package.
}
```

`package.isEligibleForIntroOffer` reads the latest result synchronously. It stays
`false` until eligibility is confirmed. A read alone does not trigger a UI update.
If a customer refresh changes the user's App Store subscriptions, fetch packages
again with `offerings()`. Previously held packages lose their eligibility result.
The plugin's `get_offerings` returns prices immediately without waiting for eligibility; call `check_intro_offer_eligibility` to await the shared background check for a package.

## Customer Attributes & Profile Context

`setAttributes(_:)` is for developer-defined custom attributes only. Custom keys
must not start with `$`; AppActor automatically collects privacy-safe system
profile keys during configure so the API can route them into the server
profile-current store instead of the custom attributes table.

```swift
try await AppActor.shared.setAttributes([
    "plan": "pro",
    "favorite_category": "watch_faces"
])
```

`configure()` sends supported privacy-safe system context such as `$appVersion`,
`$appBuild`, `$sdkVersion`, `$platform`, `$osVersion`, `$osBuild`, `$deviceModel`,
`$bundleId`, `$locale`, `$timezone`, `$localeCountry`, and `$storefrontCountry`
when available. `$ipCountry` is server/proxy-derived; the iOS SDK does not perform
IP geolocation.

Use `setEmail(_:)`, `setDisplayName(_:)`, and `setPhoneNumber(_:)` for reserved
customer profile fields (pass `nil` to clear).

## Payment Restore & Retry Policy

`configure()` starts the SDK, identifies the local AppActor user, fetches offerings,
starts the StoreKit watcher, drains any locally queued receipts, and refreshes
customer info. It does **not** call `AppStore.sync()`, auto-restore the full
StoreKit history, or quietly scan all historical purchases during startup.

For anonymous users, an app reinstall creates a new local AppActor user unless
your app passes a stable `appUserId`. To recover previous App Store purchases
after reinstall, call `syncPurchases()` from your own account recovery flow or
show a user-triggered restore button that calls `restorePurchases()`.

Apps with their own account system should configure AppActor with the same stable
`appUserId` for that account on every install. That keeps entitlements attached to
the account and avoids relying on restore as the primary identity mechanism.

Consumable, token, and credit products should be granted only after your backend
accepts the receipt and AppActor returns an `ok` receipt result/customer update.
Retryable receipt failures remain queued for later delivery and should not be
treated as final backend credit grants.

## Documentation

Visit [appactor.com/docs](https://appactor.com/docs) for full documentation.

## Contributing

- Open an issue for bug reports or feature requests
- Email us at [sdk@appactor.com](mailto:sdk@appactor.com)

## License

MIT License. See [LICENSE](LICENSE) for details.
