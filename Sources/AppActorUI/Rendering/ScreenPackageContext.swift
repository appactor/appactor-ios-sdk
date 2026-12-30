import Foundation
@_spi(AppActorScreens) import AppActor
import AppActorScreens

/// Billing or offer period unit (`day`, `week`, `month`, `year`).
enum ScreenPeriodUnit: String, Sendable, Equatable {
    case day
    case week
    case month
    case year

    /// Fixed day count used for offer duration calculations.
    var daysInUnit: Int {
        switch self {
        case .day: return 1
        case .week: return 7
        case .month: return 30
        case .year: return 365
        }
    }

    /// Approximate month factor used for price-per-period normalization.
    var monthsInUnit: Double {
        switch self {
        case .day: return 12.0 / 365.0
        case .week: return 12.0 / 52.0
        case .month: return 1.0
        case .year: return 12.0
        }
    }
}

/// Read-only package summary supplying values for `Text` / `RichText` template variables and `TimelineItem.drawnFor`.
struct ScreenPackageSummary: Sendable, Equatable {
    let id: String
    let offeringKey: String?
    let name: String
    let priceString: String
    let priceAmount: Double?
    let currencyCode: String
    let currencySymbol: String
    let periodUnit: ScreenPeriodUnit?
    let periodCount: Int?
    let introOfferUnit: ScreenPeriodUnit?
    let introOfferCount: Int?
    let introOfferPriceString: String?
    let introOfferPaymentMode: AppActorSubscriptionOffer.PaymentMode?
    let introOfferCyclePeriodCount: Int?
    let introOfferCyclePeriodValue: Int?
    let isTrial: Bool
    let secondOfferUnit: ScreenPeriodUnit?
    let secondOfferCount: Int?
    let secondOfferPriceString: String?
    let secondOfferIsFree: Bool
    let savingsPercent: Int?
    let comparePriceString: String?
    let pricePerDayString: String?
    let pricePerWeekString: String?
    let pricePerMonthString: String?
    let pricePerYearString: String?
let terms: AppActorScreenPackageTerms?

    init(
        id: String,
        offeringKey: String? = nil,
        name: String,
        priceString: String,
        priceAmount: Double? = nil,
        currencyCode: String = "",
        currencySymbol: String = "",
        periodUnit: ScreenPeriodUnit? = nil,
        periodCount: Int? = nil,
        introOfferUnit: ScreenPeriodUnit? = nil,
        introOfferCount: Int? = nil,
        introOfferPriceString: String? = nil,
        isTrial: Bool = false,
        secondOfferUnit: ScreenPeriodUnit? = nil,
        secondOfferCount: Int? = nil,
        secondOfferPriceString: String? = nil,
        secondOfferIsFree: Bool = false,
        savingsPercent: Int? = nil,
        comparePriceString: String? = nil,
        pricePerDayString: String? = nil,
        pricePerWeekString: String? = nil,
        pricePerMonthString: String? = nil,
        pricePerYearString: String? = nil
    ) {
        self.id = id
        self.offeringKey = offeringKey
        self.name = name
        self.priceString = priceString
        self.priceAmount = priceAmount
        self.currencyCode = currencyCode
        self.currencySymbol = currencySymbol
        self.periodUnit = periodUnit
        self.periodCount = periodCount
        self.introOfferUnit = introOfferUnit
        self.introOfferCount = introOfferCount
        self.introOfferPriceString = introOfferPriceString
        self.introOfferPaymentMode = nil
        self.introOfferCyclePeriodCount = nil
        self.introOfferCyclePeriodValue = nil
        self.isTrial = isTrial
        self.secondOfferUnit = secondOfferUnit
        self.secondOfferCount = secondOfferCount
        self.secondOfferPriceString = secondOfferPriceString
        self.secondOfferIsFree = secondOfferIsFree
        self.savingsPercent = savingsPercent
        self.comparePriceString = comparePriceString
        self.pricePerDayString = pricePerDayString
        self.pricePerWeekString = pricePerWeekString
        self.pricePerMonthString = pricePerMonthString
        self.pricePerYearString = pricePerYearString
        self.terms = nil
    }

    init(
        id: String,
        offeringKey: String? = nil,
        name: String,
        priceString: String,
        priceAmount: Double? = nil,
        currencyCode: String = "",
        currencySymbol: String = "",
        periodUnit: ScreenPeriodUnit? = nil,
        periodCount: Int? = nil,
        introOfferUnit: ScreenPeriodUnit? = nil,
        introOfferCount: Int? = nil,
        introOfferPriceString: String? = nil,
        introOfferPaymentMode: AppActorSubscriptionOffer.PaymentMode? = nil,
        introOfferCyclePeriodCount: Int? = nil,
        introOfferCyclePeriodValue: Int? = nil,
        isTrial: Bool = false,
        secondOfferUnit: ScreenPeriodUnit? = nil,
        secondOfferCount: Int? = nil,
        secondOfferPriceString: String? = nil,
        secondOfferIsFree: Bool = false,
        savingsPercent: Int? = nil,
        comparePriceString: String? = nil,
        pricePerDayString: String? = nil,
        pricePerWeekString: String? = nil,
        pricePerMonthString: String? = nil,
        pricePerYearString: String? = nil,
        terms: AppActorScreenPackageTerms?
    ) {
        self.id = id
        self.offeringKey = offeringKey
        self.name = name
        self.priceString = priceString
        self.priceAmount = priceAmount
        self.currencyCode = currencyCode
        self.currencySymbol = currencySymbol
        self.periodUnit = periodUnit
        self.periodCount = periodCount
        self.introOfferUnit = introOfferUnit
        self.introOfferCount = introOfferCount
        self.introOfferPriceString = introOfferPriceString
        self.introOfferPaymentMode = introOfferPaymentMode
        self.introOfferCyclePeriodCount = introOfferCyclePeriodCount
        self.introOfferCyclePeriodValue = introOfferCyclePeriodValue
        self.isTrial = isTrial
        self.secondOfferUnit = secondOfferUnit
        self.secondOfferCount = secondOfferCount
        self.secondOfferPriceString = secondOfferPriceString
        self.secondOfferIsFree = secondOfferIsFree
        self.savingsPercent = savingsPercent
        self.comparePriceString = comparePriceString
        self.pricePerDayString = pricePerDayString
        self.pricePerWeekString = pricePerWeekString
        self.pricePerMonthString = pricePerMonthString
        self.pricePerYearString = pricePerYearString
        self.terms = terms
    }

    /// Maps a live `AppActorPackage` into a `ScreenPackageSummary` strictly using `lookupKey`.
    /// Returns `nil` when `lookupKey` is missing so `<Package key="...">` never matches `package.id` or `productId`.
    static func from(package: AppActorPackage, offeringKey: String? = nil) -> ScreenPackageSummary? {
        guard let lookupKey = package.lookupKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !lookupKey.isEmpty else {
            return nil
        }
        let currencyCode = package.currencyCode ?? ""
        let periodUnit = package.subscriptionPeriod.map { ScreenPeriodUnit(rawValue: $0.unit.rawValue) } ?? nil
        let eligibleIntro = package.isEligibleForIntroOffer ? package.introductoryOffer : nil
        let introUnit = eligibleIntro.flatMap { ScreenPeriodUnit(rawValue: $0.period.unit.rawValue) }
        let introCount = eligibleIntro.map { max(1, $0.period.value * max(1, $0.periodCount)) }
        let isTrial = eligibleIntro?.paymentMode == .freeTrial
        let symbol = currencyCode.isEmpty ? "" : ScreenMoneyFormatterCache.currencySymbol(for: currencyCode)

        return ScreenPackageSummary(
            id: lookupKey,
            offeringKey: offeringKey ?? package.offeringId,
            name: package.displayName ?? package.productName ?? lookupKey,
            priceString: package.localizedPriceString,
            priceAmount: package.price.map { NSDecimalNumber(decimal: $0).doubleValue },
            currencyCode: currencyCode,
            currencySymbol: symbol,
            periodUnit: periodUnit,
            periodCount: package.subscriptionPeriod?.value,
            introOfferUnit: introUnit,
            introOfferCount: introCount,
            introOfferPriceString: eligibleIntro?.localizedPriceString,
            introOfferPaymentMode: eligibleIntro?.paymentMode,
            introOfferCyclePeriodCount: eligibleIntro?.periodCount,
            introOfferCyclePeriodValue: eligibleIntro?.period.value,
            isTrial: isTrial,
            terms: AppActorScreenPackageTerms.from(package: package)
        )
    }

    /// True when the store provides an eligible introductory offer with a displayable price or free trial.
    var hasIntroOffer: Bool {
        guard periodUnit != nil, let count = periodCount, count > 0,
              introOfferUnit != nil, let offerCount = introOfferCount, offerCount > 0 else {
            return false
        }
        if isTrial {
            return true
        }
        guard let price = introOfferPriceString else { return false }
        return !price.isEmpty
    }

    /// Closed offer type for `package.offerType` (`"freeTrial" | "introDiscount" | "none"`).
    var offerType: String {
        guard hasIntroOffer else { return "none" }
        return isTrial ? "freeTrial" : "introDiscount"
    }

    /// Day offset when a trial reminder fires (`offerDays >= 3 ? offerDays - 2 : 1`), or `nil` when `offerDays < 2`.
    static func offerReminderOffsetDays(unit: ScreenPeriodUnit, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let (days, overflow) = count.multipliedReportingOverflow(by: unit.daysInUnit)
        guard !overflow, days >= 2 else { return nil }
        return days >= 3 ? days - 2 : 1
    }

    /// Length of the billing period in months, or `nil` for non-renewing items.
    var periodMonths: Double? {
        guard let periodUnit, let periodCount, periodCount > 0 else { return nil }
        return Double(periodCount) * periodUnit.monthsInUnit
    }

    /// Highest renewing price per month across a set of sibling packages.
    static func dearestPerMonth(in packages: [ScreenPackageSummary]) -> Double? {
        let monthlyRates = packages.compactMap { summary -> Double? in
            guard let price = summary.priceAmount, let months = summary.periodMonths, months > 0 else {
                return nil
            }
            return price / months
        }
        return monthlyRates.max()
    }

    /// Builds the localized template variable dictionary for this package.
    func resolvedVariables(
        storeWords: StoreWords?,
        language: String,
        dearestPerMonth: Double? = nil,
        today: DateComponents? = nil
    ) -> [String: String] {
        var vars: [String: String] = [
            "key": id,
            "name": name,
            "price": priceString
        ]
        if !currencyCode.isEmpty { vars["currencyCode"] = currencyCode }
        if !currencySymbol.isEmpty { vars["currencySymbol"] = currencySymbol }

        guard let periodUnit, let periodCount, periodCount > 0 else {
            return vars
        }

        let months = Double(periodCount) * periodUnit.monthsInUnit
        let barePeriod = Self.formatPeriod(unit: periodUnit, count: periodCount, bare: true, storeWords: storeWords)
        vars["period"] = barePeriod
        vars["pricePerPeriod"] = TemplateResolver.formatPricePerPeriod(
            price: priceString,
            period: barePeriod,
            storeWords: storeWords
        )

        let perMonth = priceAmount.map { $0 / months }
        if let perDay = pricePerDayString ?? perMonth.flatMap({ formatMoney($0 * ScreenPeriodUnit.day.monthsInUnit, language: language) }) {
            vars["pricePerDay"] = perDay
        }
        if let perWeek = pricePerWeekString ?? perMonth.flatMap({ formatMoney($0 * ScreenPeriodUnit.week.monthsInUnit, language: language) }) {
            vars["pricePerWeek"] = perWeek
        }
        if let perMonthStr = pricePerMonthString ?? perMonth.flatMap({ formatMoney($0, language: language) }) {
            vars["pricePerMonth"] = perMonthStr
        }
        if let perYear = pricePerYearString ?? perMonth.flatMap({ formatMoney($0 * ScreenPeriodUnit.year.monthsInUnit, language: language) }) {
            vars["pricePerYear"] = perYear
        }

        if hasIntroOffer, let offerUnit = introOfferUnit, let offerCount = introOfferCount {
            let freeWord = storeWords?.free ?? "free"
            let startDay = today ?? Self.currentCalendarDay()
            if isTrial {
                vars["offerPrice"] = freeWord
            } else if let introPrice = introOfferPriceString {
                if introOfferPaymentMode == .payAsYouGo,
                   let cycleCount = introOfferCyclePeriodCount,
                   cycleCount > 1 {
                    let cycleValue = max(1, introOfferCyclePeriodValue ?? 1)
                    let cycleBarePeriod = Self.formatPeriod(unit: offerUnit, count: cycleValue, bare: true, storeWords: storeWords)
                    vars["offerPrice"] = TemplateResolver.formatPricePerPeriod(
                        price: introPrice,
                        period: cycleBarePeriod,
                        storeWords: storeWords
                    )
                } else {
                    vars["offerPrice"] = introPrice
                }
            } else {
                vars["offerPrice"] = freeWord
            }
            vars["offerPeriod"] = Self.formatPeriod(unit: offerUnit, count: offerCount, bare: false, storeWords: storeWords)
            vars["offerDays"] = TemplateResolver.formatCount(offerCount * offerUnit.daysInUnit, digits: storeWords?.digits)
            if let endDate = Self.formatOfferEndDate(start: startDay, unit: offerUnit, count: offerCount, storeWords: storeWords) {
                vars["offerEndDate"] = endDate
            }
            if let reminderOffsetDays = Self.offerReminderOffsetDays(unit: offerUnit, count: offerCount) {
                vars["offerReminderDay"] = TemplateResolver.formatCount(reminderOffsetDays, digits: storeWords?.digits)
                if let reminderDate = Self.formatOfferEndDate(start: startDay, unit: .day, count: reminderOffsetDays, storeWords: storeWords) {
                    vars["offerReminderDate"] = reminderDate
                }
            }
            if let secondUnit = secondOfferUnit, let secondCount = secondOfferCount, secondCount > 0 {
                let secondPrice = secondOfferIsFree ? freeWord : secondOfferPriceString
                if let secondPrice, !secondPrice.isEmpty {
                    vars["secondOfferPrice"] = secondPrice
                    vars["secondOfferPeriod"] = Self.formatPeriod(unit: secondUnit, count: secondCount, bare: false, storeWords: storeWords)
                }
            }
        }

        if let explicitSavings = savingsPercent, explicitSavings >= 1 {
            vars["discount"] = TemplateResolver.formatPercent(String(explicitSavings), storeWords: storeWords)
            if let comparePriceString, !comparePriceString.isEmpty {
                vars["comparePrice"] = comparePriceString
            }
        } else if let dearestPerMonth, dearestPerMonth > 0, let perMonth {
            // Round down to avoid overstating savings.
            let computedDiscount = Int(floor(100.0 * (1.0 - perMonth / dearestPerMonth) + 1e-9))
            if computedDiscount >= 1 {
                vars["discount"] = TemplateResolver.formatPercent(String(computedDiscount), storeWords: storeWords)
                if let compare = comparePriceString ?? formatMoney(dearestPerMonth * months, language: language) {
                    vars["comparePrice"] = compare
                }
            }
        } else if let comparePriceString, !comparePriceString.isEmpty {
            vars["comparePrice"] = comparePriceString
        }

        return vars
    }

    static func formatPeriod(
        unit: ScreenPeriodUnit,
        count: Int,
        bare: Bool,
        storeWords: StoreWords?
    ) -> String {
        let wordUnit: StoreWordUnit?
        let fallbackSingular: String
        let fallbackPlural: String
        switch unit {
        case .day:
            wordUnit = storeWords?.day
            fallbackSingular = "day"
            fallbackPlural = "days"
        case .week:
            wordUnit = storeWords?.week
            fallbackSingular = "week"
            fallbackPlural = "weeks"
        case .month:
            wordUnit = storeWords?.month
            fallbackSingular = "month"
            fallbackPlural = "months"
        case .year:
            wordUnit = storeWords?.year
            fallbackSingular = "year"
            fallbackPlural = "years"
        }

        if bare && count == 1 {
            return wordUnit?.bare ?? fallbackSingular
        }
        return TemplateResolver.formatUnit(
            count: count,
            unit: wordUnit,
            fallbackSingular: fallbackSingular,
            fallbackPlural: fallbackPlural,
            pluralRule: storeWords?.plural ?? "one",
            digits: storeWords?.digits
        )
    }

    /// Computes the calendar end date for an introductory offer and formats it with `storeWords.date`.
    static func formatOfferEndDate(
        start: DateComponents,
        unit: ScreenPeriodUnit,
        count: Int,
        storeWords: StoreWords?
    ) -> String? {
        guard let year = start.year, let month = start.month, (1...12).contains(month), let day = start.day else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

        let endDay: (month: Int, day: Int)?
        switch unit {
        case .day, .week:
            guard let base = calendar.date(from: DateComponents(year: year, month: month, day: day)),
                  let end = calendar.date(byAdding: .day, value: count * unit.daysInUnit, to: base) else {
                return nil
            }
            endDay = (calendar.component(.month, from: end), calendar.component(.day, from: end))
        case .month, .year:
            let totalMonths = (month - 1) + (unit == .year ? count * 12 : count)
            let targetYear = year + (totalMonths / 12)
            let targetMonth = (totalMonths % 12) + 1
            guard let monthStart = calendar.date(from: DateComponents(year: targetYear, month: targetMonth, day: 1)),
                  let range = calendar.range(of: .day, in: .month, for: monthStart) else {
                return nil
            }
            endDay = (targetMonth, min(day, range.count))
        }

        guard let endDay, (1...12).contains(endDay.month) else { return nil }
        let formattedDay = TemplateResolver.formatCount(endDay.day, digits: storeWords?.digits)
        if let patterns = storeWords?.date, patterns.count == 12 {
            return TemplateResolver.resolve(patterns[endDay.month - 1], values: ["day": formattedDay])
        }
        let fallbackMonths = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        return "\(fallbackMonths[endDay.month - 1]) \(formattedDay)"
    }

    static func currentCalendarDay() -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        return calendar.dateComponents([.year, .month, .day], from: Date())
    }

    private func formatMoney(_ amount: Double, language: String) -> String? {
        ScreenMoneyFormatterCache.string(
            for: amount,
            language: language,
            currencyCode: currencyCode,
            currencySymbol: currencySymbol
        )
    }
}

private final class ScreenMoneyFormatterCache: @unchecked Sendable {
    private static let shared = ScreenMoneyFormatterCache()

    private let lock = NSLock()
    private var formatters: [String: NumberFormatter] = [:]

    private init() {}

    static func currencySymbol(for currencyCode: String) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currencyCode
        return formatter.currencySymbol ?? ""
    }

    static func string(for amount: Double, language: String, currencyCode: String, currencySymbol: String) -> String? {
        shared.format(amount: amount, language: language, currencyCode: currencyCode, currencySymbol: currencySymbol)
    }

    private func format(amount: Double, language: String, currencyCode: String, currencySymbol: String) -> String? {
        guard amount.isFinite else { return nil }
        let key = "\(language)|\(currencyCode)|\(currencySymbol)"
        lock.lock()
        defer { lock.unlock() }
        let formatter: NumberFormatter
        if let existing = formatters[key] {
            formatter = existing
        } else {
            let created = NumberFormatter()
            created.numberStyle = .currency
            created.locale = Locale(identifier: language)
            if !currencyCode.isEmpty {
                created.currencyCode = currencyCode
            }
            if !currencySymbol.isEmpty {
                created.currencySymbol = currencySymbol
            }
            if formatters.count >= 32 {
                formatters.removeAll(keepingCapacity: true)
            }
            formatters[key] = created
            formatter = created
        }
        return formatter.string(from: NSNumber(value: amount))
    }
}
