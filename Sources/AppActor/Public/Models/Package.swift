import Foundation
import StoreKit

/// Billing cycle length for an auto-renewable subscription package.
public struct AppActorSubscriptionPeriod: Sendable, Codable, Hashable {

    /// Calendar unit of the subscription period.
    public enum Unit: String, Sendable, Codable, Hashable {
        case day
        case week
        case month
        case year
    }

    /// Number of ``unit`` intervals per renewal cycle.
    public let value: Int

    /// Calendar unit of the renewal interval.
    public let unit: Unit

    public init(value: Int, unit: Unit) {
        self.value = value
        self.unit = unit
    }

    init(storeKitPeriod period: Product.SubscriptionPeriod) {
        self.value = period.value
        switch period.unit {
        case .day: self.unit = .day
        case .week: self.unit = .week
        case .month: self.unit = .month
        case .year: self.unit = .year
        @unknown default: self.unit = .month
        }
    }
}

/// Introductory or promotional StoreKit offer attached to a subscription package.
public struct AppActorSubscriptionOffer: Sendable, Codable, Hashable {

    /// Classification of a StoreKit subscription offer.
    public enum OfferType: String, Sendable, Codable, Hashable {
        case introductory
        case promotional
        case winBack
    }

    /// How the discounted or trial offer is billed.
    public enum PaymentMode: String, Sendable, Codable, Hashable {
        case freeTrial
        case payAsYouGo
        case payUpFront
    }

    /// Offer identifier (`nil` for introductory offers; required for promotional/win-back offers).
    public let id: String?

    /// Offer classification.
    public let type: OfferType

    /// Offer billing structure.
    public let paymentMode: PaymentMode

    /// Offer price as a `Decimal`. `0` for `.freeTrial`.
    public let price: Decimal

    /// Localized offer price string formatted by StoreKit (e.g. `"$0.00"` or `"$1.99"`).
    public let localizedPriceString: String

    /// Duration of a single offer billing period.
    public let period: AppActorSubscriptionPeriod

    /// Number of offer billing periods included in the offer.
    public let periodCount: Int

    public init(
        id: String? = nil,
        type: OfferType,
        paymentMode: PaymentMode,
        price: Decimal,
        localizedPriceString: String,
        period: AppActorSubscriptionPeriod,
        periodCount: Int
    ) {
        self.id = id
        self.type = type
        self.paymentMode = paymentMode
        self.price = price
        self.localizedPriceString = localizedPriceString
        self.period = period
        self.periodCount = periodCount
    }

    init(storeKitOffer offer: Product.SubscriptionOffer) {
        self.id = offer.id
        switch offer.type {
        case .introductory:
            self.type = .introductory
        case .promotional:
            self.type = .promotional
        default:
            self.type = .winBack
        }
        switch offer.paymentMode {
        case .freeTrial:
            self.paymentMode = .freeTrial
        case .payAsYouGo:
            self.paymentMode = .payAsYouGo
        case .payUpFront:
            self.paymentMode = .payUpFront
        default:
            self.paymentMode = .payAsYouGo
        }
        self.price = offer.price
        self.localizedPriceString = offer.displayPrice
        self.period = AppActorSubscriptionPeriod(storeKitPeriod: offer.period)
        self.periodCount = offer.periodCount
    }
}

/// A package representing a single purchasable product within an offering.
///
/// Used in both local mode (configured via DSL) and payment mode (server-driven).
public struct AppActorPackage: Sendable, Identifiable, Hashable, Codable {

    // MARK: - Identity

    /// Canonical package identifier.
    ///
    /// For server-backed offerings this is the backend package UUID.
    /// For local or direct-purchase flows it remains the caller-provided identifier.
    public let id: String

    /// Developer-defined lookup key for this package within its offering (matching
    /// `<Package key="...">` in XML screens), or `nil` when not assigned.
    ///
    /// Never falls back to ``id``, ``packageType``, or ``productId``.
    public let lookupKey: String?

    /// The role of this package (e.g. `.monthly`, `.annual`).
    public let packageType: AppActorPackageType

    /// For `.custom` type packages: the original server string used to identify this package.
    /// `nil` for all standard package types.
    public let customTypeIdentifier: String?

    // MARK: - Product

    /// The store through which this package is purchased.
    public let store: AppActorStore

    /// Logical product identifier shared across backend contracts.
    public let productId: String

    /// Store-specific product identifier used to resolve native store products.
    /// On iOS this typically matches App Store Connect's product identifier.
    public let storeProductId: String?

    /// Android base plan identifier when present. `nil` for iOS or one-time products.
    public let basePlanId: String?

    /// Android offer identifier when present. `nil` for iOS or products without offers.
    public let offerId: String?

    /// Localized price string (e.g. `"$9.99"`).
    public let localizedPriceString: String

    // MARK: - Payment-Only Fields

    /// The offering identifier this package belongs to. `nil` in local mode or direct product purchases.
    public let offeringId: String?

    /// Display name for this package.
    public let displayName: String?

    /// Optional metadata from the server.
    public let metadata: [String: String]?

    /// Number of tokens granted by this package, when token products are enabled.
    public let tokenAmount: Int?

    /// Sort position within the offering. `nil` in local mode.
    public let position: Int?

    /// The product's price as a `Decimal`. `nil` in local mode.
    public let price: Decimal?

    /// ISO 4217 currency code (e.g. `"USD"`). `nil` in local mode.
    public let currencyCode: String?

    /// The product type string from the server (e.g. `"subscription"`, `"consumable"`).
    public let productType: String?

    /// Localized display name of the product.
    public let productName: String?

    /// Localized product description.
    public let productDescription: String?

    /// The subscription group identifier from StoreKit. `nil` for non-subscription products or in local mode.
    public let subscriptionGroupId: String?

    /// Renewal cycle duration for auto-renewable subscriptions (e.g. `1 month`, `1 year`).
    /// `nil` for non-subscriptions or when StoreKit product metadata is unavailable.
    public let subscriptionPeriod: AppActorSubscriptionPeriod?

    /// StoreKit introductory offer (free trial, pay-as-you-go, or pay-up-front), if configured.
    public let introductoryOffer: AppActorSubscriptionOffer?

    /// The latest confirmed eligibility. Returns `false` while the check is pending.
    /// Use ``checkIntroOfferEligibility()`` before deciding which offer text to show.
    public var isEligibleForIntroOffer: Bool {
        introductoryOffer != nil && (introOfferCheck?.isEligible ?? storedIntroEligibility)
    }

    /// Waits for this package's shared background check without fetching products again.
    /// Packages decoded from JSON only have the eligibility snapshot recorded at encoding.
    public func checkIntroOfferEligibility() async -> Bool {
        await introOfferCheck?.wait()
        return isEligibleForIntroOffer
    }

    private var storedIntroEligibility: Bool
    private var introEligibilityCleared: Bool = false
    var introOfferCheck: AppActorIntroOfferCheck?

    /// `true` when intro-offer eligibility was invalidated (e.g. login/logout/sync) and no live
    /// check has replaced it yet.
    @_spi(AppActorScreens)
    public var needsIntroOfferEligibilityRefresh: Bool {
        introductoryOffer != nil && introEligibilityCleared && introOfferCheck == nil
    }

    /// StoreKit promotional offers configured on the subscription product.
    public let promotionalOffers: [AppActorSubscriptionOffer]

    /// Backing StoreKit 2 `Product` instance resolved during offering enrichment.
    /// Transient: excluded from `Codable` cache encoding and `Equatable`/`Hashable` identity.
    public let storeProduct: Product?

    // MARK: - CodingKeys

    private enum CodingKeys: String, CodingKey {
        case id
        case lookupKey
        case packageType
        case customTypeIdentifier
        case store
        case productId
        case storeProductId
        case basePlanId
        case offerId
        case localizedPriceString
        case offeringId
        case legacyServerId = "serverId"
        case displayName
        case metadata
        case tokenAmount
        case position
        case price
        case currencyCode
        case productType
        case productName
        case productDescription
        case subscriptionGroupId
        case subscriptionPeriod
        case introductoryOffer
        case isEligibleForIntroOffer
        case promotionalOffers
    }

    // MARK: - Normalization

    /// Normalizes a raw `lookupKey` by trimming surrounding whitespace/newlines and converting
    /// empty/blank values to `nil`.
    static func normalizeLookupKey(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    // MARK: - Codable

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try container.decode(String.self, forKey: .id)
        lookupKey = Self.normalizeLookupKey(
            try container.decodeIfPresent(String.self, forKey: .lookupKey)
        )
        packageType = try container.decode(AppActorPackageType.self, forKey: .packageType)
        customTypeIdentifier = try container.decodeIfPresent(String.self, forKey: .customTypeIdentifier)
        store = (try? container.decodeIfPresent(AppActorStore.self, forKey: .store)) ?? .appStore
        productId = try container.decode(String.self, forKey: .productId)
        storeProductId = try container.decodeIfPresent(String.self, forKey: .storeProductId)
        basePlanId = try container.decodeIfPresent(String.self, forKey: .basePlanId)
        offerId = try container.decodeIfPresent(String.self, forKey: .offerId)
        localizedPriceString = try container.decode(String.self, forKey: .localizedPriceString)
        offeringId = try container.decodeIfPresent(String.self, forKey: .offeringId)
        let legacyServerId = try container.decodeIfPresent(String.self, forKey: .legacyServerId)
        if offeringId != nil,
           UUID(uuidString: decodedId) == nil,
           let legacyServerId,
           !legacyServerId.isEmpty {
            id = legacyServerId
        } else {
            id = decodedId
        }
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        metadata = try container.decodeIfPresent([String: String].self, forKey: .metadata)
        tokenAmount = try container.decodeIfPresent(Int.self, forKey: .tokenAmount)
        position = try container.decodeIfPresent(Int.self, forKey: .position)
        price = try container.decodeIfPresent(Decimal.self, forKey: .price)
        currencyCode = try container.decodeIfPresent(String.self, forKey: .currencyCode)
        productType = try container.decodeIfPresent(String.self, forKey: .productType)
        productName = try container.decodeIfPresent(String.self, forKey: .productName)
        productDescription = try container.decodeIfPresent(String.self, forKey: .productDescription)
        subscriptionGroupId = try container.decodeIfPresent(String.self, forKey: .subscriptionGroupId)
        subscriptionPeriod = try container.decodeIfPresent(AppActorSubscriptionPeriod.self, forKey: .subscriptionPeriod)
        introductoryOffer = try container.decodeIfPresent(AppActorSubscriptionOffer.self, forKey: .introductoryOffer)
        storedIntroEligibility = (try container.decodeIfPresent(Bool.self, forKey: .isEligibleForIntroOffer)) ?? false
        promotionalOffers = (try container.decodeIfPresent([AppActorSubscriptionOffer].self, forKey: .promotionalOffers)) ?? []
        storeProduct = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(lookupKey, forKey: .lookupKey)
        try container.encode(packageType, forKey: .packageType)
        try container.encodeIfPresent(customTypeIdentifier, forKey: .customTypeIdentifier)
        try container.encode(store, forKey: .store)
        try container.encode(productId, forKey: .productId)
        try container.encodeIfPresent(storeProductId, forKey: .storeProductId)
        try container.encodeIfPresent(basePlanId, forKey: .basePlanId)
        try container.encodeIfPresent(offerId, forKey: .offerId)
        try container.encode(localizedPriceString, forKey: .localizedPriceString)
        try container.encodeIfPresent(offeringId, forKey: .offeringId)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        try container.encodeIfPresent(metadata, forKey: .metadata)
        try container.encodeIfPresent(tokenAmount, forKey: .tokenAmount)
        try container.encodeIfPresent(position, forKey: .position)
        try container.encodeIfPresent(price, forKey: .price)
        try container.encodeIfPresent(currencyCode, forKey: .currencyCode)
        try container.encodeIfPresent(productType, forKey: .productType)
        try container.encodeIfPresent(productName, forKey: .productName)
        try container.encodeIfPresent(productDescription, forKey: .productDescription)
        try container.encodeIfPresent(subscriptionGroupId, forKey: .subscriptionGroupId)
        try container.encodeIfPresent(subscriptionPeriod, forKey: .subscriptionPeriod)
        try container.encodeIfPresent(introductoryOffer, forKey: .introductoryOffer)
        try container.encode(isEligibleForIntroOffer, forKey: .isEligibleForIntroOffer)
        try container.encode(promotionalOffers, forKey: .promotionalOffers)
    }

    // MARK: - Hashable / Equatable

    public static func == (lhs: AppActorPackage, rhs: AppActorPackage) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    // MARK: - Internal Init (used by SDK adapters only)

    init(
        id: String,
        lookupKey: String? = nil,
        packageType: AppActorPackageType,
        customTypeIdentifier: String?,
        store: AppActorStore = .appStore,
        productId: String,
        storeProductId: String? = nil,
        basePlanId: String? = nil,
        offerId: String? = nil,
        localizedPriceString: String,
        offeringId: String? = nil,
        displayName: String?,
        metadata: [String: String]?,
        tokenAmount: Int? = nil,
        position: Int?,
        price: Decimal?,
        currencyCode: String?,
        productType: String?,
        productName: String?,
        productDescription: String?,
        subscriptionGroupId: String? = nil,
        subscriptionPeriod: AppActorSubscriptionPeriod? = nil,
        introductoryOffer: AppActorSubscriptionOffer? = nil,
        isEligibleForIntroOffer: Bool = false,
        promotionalOffers: [AppActorSubscriptionOffer] = [],
        storeProduct: Product? = nil
    ) {
        self.id = id
        self.lookupKey = Self.normalizeLookupKey(lookupKey)
        self.packageType = packageType
        self.customTypeIdentifier = customTypeIdentifier
        self.store = store
        self.productId = productId
        self.storeProductId = storeProductId
        self.basePlanId = basePlanId
        self.offerId = offerId
        self.localizedPriceString = localizedPriceString
        self.offeringId = offeringId
        self.displayName = displayName
        self.metadata = metadata
        self.tokenAmount = tokenAmount
        self.position = position
        self.price = price
        self.currencyCode = currencyCode
        self.productType = productType
        self.productName = productName
        self.productDescription = productDescription
        self.subscriptionGroupId = subscriptionGroupId
        self.subscriptionPeriod = subscriptionPeriod
        self.introductoryOffer = introductoryOffer
        self.storedIntroEligibility = isEligibleForIntroOffer
        self.promotionalOffers = promotionalOffers
        self.storeProduct = storeProduct
    }

    init(
        id: String,
        lookupKey: String? = nil,
        packageType: AppActorPackageType,
        customTypeIdentifier: String?,
        productId: String,
        localizedPriceString: String,
        displayName: String?,
        metadata: [String: String]?,
        tokenAmount: Int? = nil,
        position: Int?,
        price: Decimal?,
        currencyCode: String?,
        productType: String?,
        productName: String?,
        productDescription: String?,
        subscriptionPeriod: AppActorSubscriptionPeriod? = nil,
        introductoryOffer: AppActorSubscriptionOffer? = nil,
        isEligibleForIntroOffer: Bool = false,
        promotionalOffers: [AppActorSubscriptionOffer] = [],
        storeProduct: Product? = nil
    ) {
        self.init(
            id: id,
            lookupKey: lookupKey,
            packageType: packageType,
            customTypeIdentifier: customTypeIdentifier,
            store: .appStore,
            productId: productId,
            storeProductId: productId,
            localizedPriceString: localizedPriceString,
            displayName: displayName,
            metadata: metadata,
            tokenAmount: tokenAmount,
            position: position,
            price: price,
            currencyCode: currencyCode,
            productType: productType,
            productName: productName,
            productDescription: productDescription,
            subscriptionPeriod: subscriptionPeriod,
            introductoryOffer: introductoryOffer,
            isEligibleForIntroOffer: isEligibleForIntroOffer,
            promotionalOffers: promotionalOffers,
            storeProduct: storeProduct
        )
    }

    func clearingIntroOfferEligibility() -> AppActorPackage {
        var copy = self
        copy.storedIntroEligibility = false
        copy.introEligibilityCleared = true
        copy.introOfferCheck = nil
        return copy
    }
}
