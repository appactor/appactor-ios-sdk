import XCTest
import SwiftUI
import CoreGraphics
import os
@_spi(AppActorScreens) @testable import AppActor
@testable import AppActorScreens
@testable import AppActorUI

final class ScreenCapabilitiesTests: XCTestCase {
    // MARK: - 1. `package` Scope in `<Match>` & `<Route>` + Live Re-Evaluation

    @MainActor
    func testPackageScopeMatchRouteNoSelectionAndLiveRefresh() async throws {
        var packages: [ScreenPackageSummary] = [
            ScreenPackageSummary(
                id: "annual",
                name: "Annual",
                priceString: "$39.99",
                priceAmount: 39.99,
                currencyCode: "USD",
                currencySymbol: "$",
                periodUnit: .year,
                periodCount: 1,
                introOfferUnit: .day,
                introOfferCount: 7,
                isTrial: true
            ),
            ScreenPackageSummary(
                id: "seasonal",
                name: "Seasonal",
                priceString: "$29.99",
                priceAmount: 29.99,
                currencyCode: "USD",
                currencySymbol: "$",
                periodUnit: .month,
                periodCount: 6,
                introOfferUnit: .month,
                introOfferCount: 1,
                introOfferPriceString: "$4.99",
                isTrial: false
            ),
            ScreenPackageSummary(
                id: "monthly",
                name: "Monthly",
                priceString: "$9.99",
                priceAmount: 9.99,
                currencyCode: "USD",
                currencySymbol: "$",
                periodUnit: .month,
                periodCount: 1
            )
        ]

        let matchNode = ScreenNode(
            type: "Match",
            properties: [
                "cases": .array([
                    .object([
                        "when": .string("package.key == 'annual' && package.offerType == 'freeTrial'"),
                        "child": .object(["type": .string("Text"), "text": .string("Trial Annual")])
                    ]),
                    .object([
                        "when": .string("package.offerType == 'introDiscount'"),
                        "child": .object(["type": .string("Text"), "text": .string("Intro Promo")])
                    ]),
                    .object([
                        "when": .string("package.key == null && package.key != 'annual'"),
                        "child": .object(["type": .string("Text"), "text": .string("No Selection")])
                    ])
                ]),
                "default": .object(["type": .string("Text"), "text": .string("Standard Plan")])
            ]
        )

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "pkg-scope-flow",
            language: "en-US",
            direction: .ltr,
            entry: "paywall",
            screens: [
                ResolvedScreen(
                    id: "paywall",
                    defaultPackage: "annual",
                    body: ScreenBodySection(child: matchNode)
                ),
                ResolvedScreen(id: "trial_confirm"),
                ResolvedScreen(id: "intro_confirm"),
                ResolvedScreen(id: "standard_confirm")
            ]
        )

        let session = try ScreenPresentationSession(
            flow: flow,
            packageProvider: { packages }
        )

        // Initial selection: annual freeTrial.
        XCTAssertEqual(session.conditionContext().package?["key"], .string("annual"))
        XCTAssertEqual(session.conditionContext().package?["hasOffer"], .bool(true))
        XCTAssertEqual(session.conditionContext().package?["offerType"], .string("freeTrial"))
        if case .case(let index, _, _) = MatchBranchSelector.select(matchNode: matchNode, context: session.conditionContext()) {
            XCTAssertEqual(index, 0)
        } else {
            XCTFail("Expected annual freeTrial branch")
        }

        // Switching selected package bumps stateRevision and flips <Match> live.
        let revBefore = session.stateRevision
        session.selectPackage(packageKey: "seasonal")
        XCTAssertGreaterThan(session.stateRevision, revBefore)
        XCTAssertEqual(session.conditionContext().package?["offerType"], .string("introDiscount"))
        if case .case(let index, _, _) = MatchBranchSelector.select(matchNode: matchNode, context: session.conditionContext()) {
            XCTAssertEqual(index, 1)
        } else {
            XCTFail("Expected introDiscount branch")
        }

        // Selecting a package with no offer flips to default branch.
        session.selectPackage(packageKey: "monthly")
        XCTAssertEqual(session.conditionContext().package?["hasOffer"], .bool(false))
        XCTAssertEqual(session.conditionContext().package?["offerType"], .string("none"))
        if case .default = MatchBranchSelector.select(matchNode: matchNode, context: session.conditionContext()) {
            // Expected
        } else {
            XCTFail("Expected default branch for monthly no-offer")
        }

        // Clearing selection explicitly binds `package.key = null` (never omitted) so `package.key == null && package.key != 'annual'` is true.
        session.selectPackage(packageKey: nil)
        let nullPkg = session.conditionContext().package
        XCTAssertEqual(nullPkg?["key"], .null)
        XCTAssertEqual(nullPkg?["hasOffer"], .bool(false))
        XCTAssertEqual(nullPkg?["offerType"], .string("none"))
        XCTAssertEqual(ConditionEvaluator.evaluate("package.key == null", context: session.conditionContext()).value, .bool(true))
        XCTAssertEqual(ConditionEvaluator.evaluate("package.key != 'annual'", context: session.conditionContext()).value, .bool(true))
        if case .case(let index, _, _) = MatchBranchSelector.select(matchNode: matchNode, context: session.conditionContext()) {
            XCTAssertEqual(index, 2)
        } else {
            XCTFail("Expected null-key branch")
        }

        // Live intro-offer eligibility change on selected package updates `<Route when="package.*">`.
        session.selectPackage(packageKey: "annual")
        let routes: [JSONValue] = [
            .object([
                "when": .array([.object(["when": .string("package.offerType == 'freeTrial'"), "expr": .object([
                    "type": .string("binary"),
                    "operator": .string("=="),
                    "left": .object(["type": .string("selector"), "scope": .string("package"), "key": .string("offerType")]),
                    "right": .object(["type": .string("literal"), "value": .string("freeTrial")])
                ])])]),
                "screen": .string("trial_confirm")
            ]),
            .object([
                "when": .array([.object(["when": .string("package.offerType == 'introDiscount'"), "expr": .object([
                    "type": .string("binary"),
                    "operator": .string("=="),
                    "left": .object(["type": .string("selector"), "scope": .string("package"), "key": .string("offerType")]),
                    "right": .object(["type": .string("literal"), "value": .string("introDiscount")])
                ])])]),
                "screen": .string("intro_confirm")
            ])
        ]

        // Simulate eligibility revoked for annual -> routes to fallback `standard_confirm`.
        packages[0] = ScreenPackageSummary(
            id: "annual",
            name: "Annual",
            priceString: "$39.99",
            priceAmount: 39.99,
            currencyCode: "USD",
            currencySymbol: "$",
            periodUnit: .year,
            periodCount: 1
        )
        session.notifyStateChanged()
        XCTAssertEqual(session.conditionContext().package?["hasOffer"], .bool(false))
        let navResult = await session.handleNavigationAction([
            "type": .string("navigate"),
            "screen": .string("standard_confirm"),
            "routes": .array(routes)
        ])
        XCTAssertTrue(navResult.ok)
        XCTAssertEqual(session.activeScreen?.id, "standard_confirm")
    }

    @MainActor
    func testLiveIntroOfferEligibilityRefreshReEvaluatesPackageMatchAndRoute() async throws {
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let ready = expectation(description: "intro eligibility check started")
        let introCheck = AppActorIntroOfferCheck(priority: .utility) {
            await withCheckedContinuation { cont in
                gate.withLock { $0 = cont }
                ready.fulfill()
            }
        }
        let offer = AppActorSubscriptionOffer(
            id: nil,
            type: .introductory,
            paymentMode: .freeTrial,
            price: 0,
            localizedPriceString: "$0.00",
            period: AppActorSubscriptionPeriod(value: 7, unit: .day),
            periodCount: 1
        )
        var package = AppActorPackage(
            id: "pkg-annual",
            lookupKey: "annual",
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "prod_annual",
            storeProductId: "prod_annual",
            localizedPriceString: "$49.99",
            offeringId: "off-1",
            displayName: "Annual Pro",
            metadata: nil,
            position: 0,
            price: 49.99,
            currencyCode: "USD",
            productType: "subscription",
            productName: "Annual Pro",
            productDescription: nil,
            subscriptionPeriod: AppActorSubscriptionPeriod(value: 1, unit: .year),
            introductoryOffer: offer,
            isEligibleForIntroOffer: false
        )
        package.introOfferCheck = introCheck
        let offering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [package]
        )
        let offerings = AppActorOfferings(current: offering, all: ["default": offering])

        let matchNode = ScreenNode(
            type: "Match",
            properties: [
                "cases": .array([
                    .object([
                        "when": .string("package.hasOffer && package.offerType == 'freeTrial'"),
                        "child": .object(["type": .string("Text"), "text": .string("Free Trial Active")])
                    ])
                ]),
                "default": .object(["type": .string("Text"), "text": .string("No Offer")])
            ]
        )
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "live-intro-refresh",
            language: "en-US",
            direction: .ltr,
            entry: "paywall",
            screens: [
                ResolvedScreen(id: "paywall", defaultPackage: "annual", body: ScreenBodySection(child: matchNode)),
                ResolvedScreen(id: "trial_screen"),
                ResolvedScreen(id: "standard_screen")
            ]
        )

        let session = try ScreenPresentationSession(flow: flow, offeringsProvider: { offerings })

        // Before eligibility finishes: `hasOffer` is false, Match hits default, `{offerReminderDay}` is nil.
        XCTAssertEqual(session.conditionContext().package?["hasOffer"], .bool(false))
        XCTAssertEqual(session.conditionContext().package?["offerType"], .string("none"))
        XCTAssertNil(session.packageVariableValue("offerReminderDay", packageKey: "annual"))
        if case .default = MatchBranchSelector.select(matchNode: matchNode, context: session.conditionContext()) {
            // Expected
        } else {
            XCTFail("Expected default branch before eligibility refresh")
        }

        let revBefore = session.stateRevision
        await fulfillment(of: [ready], timeout: 2.0)
        gate.withLock { cont in
            cont?.resume(returning: true)
            cont = nil
        }
        await session.introEligibilityRefreshTask?.value

        // After async eligibility refresh: revision bumped, Match flips to freeTrial, reminder day resolves, Route picks trial_screen.
        XCTAssertGreaterThan(session.stateRevision, revBefore)
        XCTAssertEqual(session.conditionContext().package?["hasOffer"], .bool(true))
        XCTAssertEqual(session.conditionContext().package?["offerType"], .string("freeTrial"))
        XCTAssertEqual(session.packageVariableValue("offerReminderDay", packageKey: "annual"), "5")
        if case .case(let idx, _, _) = MatchBranchSelector.select(matchNode: matchNode, context: session.conditionContext()) {
            XCTAssertEqual(idx, 0)
        } else {
            XCTFail("Expected trial case branch after eligibility refresh")
        }

        let nav = await session.handleNavigationAction([
            "type": .string("navigate"),
            "screen": .string("standard_screen"),
            "routes": .array([
                .object([
                    "when": .array([.object([
                        "when": .string("package.hasOffer"),
                        "expr": .object(["type": .string("selector"), "scope": .string("package"), "key": .string("hasOffer")])
                    ])]),
                    "screen": .string("trial_screen")
                ])
            ])
        ])
        XCTAssertTrue(nav.ok)
        XCTAssertEqual(session.activeScreen?.id, "trial_screen")
    }

    // MARK: - 2. `{offerReminderDay}` & `{offerReminderDate}`

    func testOfferReminderVariablesFormulaAndFallback() {
        // Formula checks: 14->12, 7->5, 3->1, 2->1, 1->nil, 0->nil, 1 month (30)->28.
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .day, count: 14), 12)
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .week, count: 2), 12)
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .day, count: 7), 5)
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .week, count: 1), 5)
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .day, count: 3), 1)
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .day, count: 2), 1)
        XCTAssertNil(ScreenPackageSummary.offerReminderOffsetDays(unit: .day, count: 1))
        XCTAssertNil(ScreenPackageSummary.offerReminderOffsetDays(unit: .day, count: 0))
        XCTAssertEqual(ScreenPackageSummary.offerReminderOffsetDays(unit: .month, count: 1), 28)

        let turkishWords = StoreWords(
            date: ["{day} Ocak", "{day} Şubat", "{day} Mart", "{day} Nisan", "{day} Mayıs", "{day} Haziran",
                   "{day} Temmuz", "{day} Ağustos", "{day} Eylül", "{day} Ekim", "{day} Kasım", "{day} Aralık"],
            digits: "0123456789",
            free: "ücretsiz",
            percent: "%{value}",
            plural: "one",
            pricePerPeriod: "{price} / {period}",
            day: StoreWordUnit(forms: ["bare": "gün", "one": "{count} gün", "other": "{count} gün"]),
            week: StoreWordUnit(forms: ["bare": "hafta", "one": "{count} hafta", "other": "{count} hafta"]),
            month: StoreWordUnit(forms: ["bare": "ay", "one": "{count} ay", "other": "{count} ay"]),
            year: StoreWordUnit(forms: ["bare": "yıl", "one": "{count} yıl", "other": "{count} yıl"])
        )

        let today = DateComponents(year: 2026, month: 1, day: 29) // Jan 29 + 5 days = Feb 3
        let trial7 = ScreenPackageSummary(
            id: "annual",
            name: "Annual",
            priceString: "₺499",
            priceAmount: 499,
            periodUnit: .year,
            periodCount: 1,
            introOfferUnit: .day,
            introOfferCount: 7,
            isTrial: true
        )
        let vars7 = trial7.resolvedVariables(storeWords: turkishWords, language: "tr", today: today)
        XCTAssertEqual(vars7["offerDays"], "7")
        XCTAssertEqual(vars7["offerEndDate"], "5 Şubat")
        XCTAssertEqual(vars7["offerReminderDay"], "5")
        XCTAssertEqual(vars7["offerReminderDate"], "3 Şubat")

        // Localized digits (Bengali) apply identically to {offerDays} and {offerReminderDay} / {offerReminderDate}.
        let bengaliWords = StoreWords(
            date: Array(repeating: "মাস {day}", count: 12),
            digits: "০১২৩৪৫৬৭৮৯",
            free: "বিনামূল্যে"
        )
        let varsBn = trial7.resolvedVariables(storeWords: bengaliWords, language: "bn", today: DateComponents(year: 2026, month: 3, day: 10))
        XCTAssertEqual(varsBn["offerReminderDay"], "৫")
        XCTAssertEqual(varsBn["offerReminderDate"], "মাস ১৫")

        // 1-day trial -> nil -> triggers fallbackText on Text and omits span on RichText.
        let trial1 = ScreenPackageSummary(
            id: "short",
            name: "Short",
            priceString: "$4.99",
            periodUnit: .week,
            periodCount: 1,
            introOfferUnit: .day,
            introOfferCount: 1,
            isTrial: true
        )
        let vars1 = trial1.resolvedVariables(storeWords: turkishWords, language: "tr", today: today)
        XCTAssertNil(vars1["offerReminderDay"])
        XCTAssertNil(vars1["offerReminderDate"])

        let reminderTextNode = ScreenNode(
            type: "Text",
            properties: [
                "text": .array([
                    .object(["type": .string("literal"), "value": .string("Day ")]),
                    .object(["type": .string("variable"), "name": .string("offerReminderDay")]),
                    .object(["type": .string("literal"), "value": .string(" (")]),
                    .object(["type": .string("variable"), "name": .string("offerReminderDate")]),
                    .object(["type": .string("literal"), "value": .string(")")])
                ]),
                "fallbackText": .array([.object(["type": .string("literal"), "value": .string("Cancel anytime")])])
            ]
        )
        XCTAssertEqual(
            ScreenTextValueResolver.resolveText(
                node: reminderTextNode,
                language: "tr",
                variableLookup: { _, name in vars7[name] },
                fieldLookup: { _ in nil },
                stateLookup: { _ in nil }
            ),
            "Day 5 (3 Şubat)"
        )
        XCTAssertEqual(
            ScreenTextValueResolver.resolveText(
                node: reminderTextNode,
                language: "tr",
                variableLookup: { _, name in vars1[name] },
                fieldLookup: { _ in nil },
                stateLookup: { _ in nil }
            ),
            "Cancel anytime"
        )
    }

    // MARK: - 3. `ChoiceGroup.stateVar`, `answer` Scope + `includes`, Localized Labels & `{answer.*}` / `{state.*}`

    @MainActor
    func testChoiceGroupStateVarAnswerScopeIncludesAndLocaleFormatting() async throws {
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "onboarding-p3",
            language: "en-US",
            direction: .ltr,
            entry: "q1",
            state: [
                StateVarDeclaration(name: "goal", type: .string, defaultValue: .string("")),
                StateVarDeclaration(name: "tag", type: .string, defaultValue: .string("   "))
            ],
            screens: [
                ResolvedScreen(
                    id: "q1",
                    body: ScreenBodySection(child: ScreenNode(
                        type: "Column",
                        children: [
                            ScreenNode(
                                type: "ChoiceGroup",
                                children: [
                                    ScreenNode(type: "Choice", properties: ["value": .string("strength"), "label": .string("Build Strength")]),
                                    ScreenNode(type: "Choice", properties: ["value": .string("cardio"), "label": .string("Improve Cardio")]),
                                    ScreenNode(type: "Choice", properties: ["value": .string("mobility")])
                                ],
                                properties: [
                                    "name": .string("goal_q"),
                                    "select": .string("one"),
                                    "stateVar": .string("goal"),
                                    "default": .array([.string("strength")])
                                ]
                            ),
                            ScreenNode(
                                type: "ChoiceGroup",
                                children: [
                                    ScreenNode(type: "Choice", properties: ["value": .string("mon"), "label": .string("Monday")]),
                                    ScreenNode(type: "Choice", properties: ["value": .string("wed"), "label": .string("Wednesday")]),
                                    ScreenNode(type: "Choice", properties: ["value": .string("fri"), "label": .string("Friday")])
                                ],
                                properties: [
                                    "name": .string("days"),
                                    "select": .string("many"),
                                    "default": .array([])
                                ]
                            ),
                            ScreenNode(
                                type: "Switch",
                                properties: ["name": .string("reminders"), "defaultValue": .bool(true)]
                            ),
                            ScreenNode(
                                type: "Slider",
                                properties: ["name": .string("weekly_hours"), "min": .int(1), "max": .int(10), "step": .int(2), "defaultValue": .double(4.2)]
                            ),
                            ScreenNode(
                                type: "Picker",
                                properties: [
                                    "name": .string("level"),
                                    "defaultValue": .string("pro"),
                                    "options": .array([
                                        .object(["value": .string("beg"), "label": .string("Beginner")]),
                                        .object(["value": .string("pro"), "label": .string("Advanced")])
                                    ])
                                ]
                            )
                        ]
                    ))
                ),
                ResolvedScreen(id: "fri_plan"),
                ResolvedScreen(id: "general_plan")
            ]
        )

        let session = try ScreenPresentationSession(flow: flow)

        // Initial draw syncs default choice into `state.goal` (invalid empty string in stateVar falls through to default).
        XCTAssertEqual(session.stateStore.get("goal"), .string("strength"))
        // Drawn Switch, Slider (snapped 4.2 -> 5 on min=1, step=2), Picker, ChoiceGroup defaults seeded into `answer` scope immediately.
        let initialCtx = session.conditionContext()
        XCTAssertEqual(initialCtx.answer?["goal_q"], .string("strength"))
        XCTAssertEqual(initialCtx.answer?["reminders"], .bool(true))
        XCTAssertEqual(initialCtx.answer?["weekly_hours"], .int(5))
        XCTAssertEqual(initialCtx.answer?["level"], .string("pro"))
        XCTAssertEqual(initialCtx.answer?["days"], .array([]))
        XCTAssertEqual(ConditionEvaluator.evaluate("!(answer.days includes 'fri')", context: initialCtx).value, .bool(true))
        XCTAssertEqual(ConditionEvaluator.evaluate("answer.reminders == true && answer.weekly_hours == 5", context: initialCtx).value, .bool(true))

        // Tap ChoiceGroup -> updates both choices[name] and state[stateVar].
        _ = await session.tapChoice(
            groupName: "goal_q",
            value: "cardio",
            selectMode: "one",
            options: ["strength", "cardio", "mobility"],
            defaults: ["strength"],
            stateVar: "goal"
        )
        XCTAssertEqual(session.stateStore.get("goal"), .string("cardio"))
        XCTAssertEqual(session.formattedAnswerValue(for: "goal_q"), "Improve Cardio")

        // Tap multi-select choices in REVERSE declaration order -> formatted output preserves declaration order!
        _ = session.toggleChoice(groupName: "days", value: "fri", selectMode: "many", options: ["mon", "wed", "fri"])
        // Single-item select="many" stays array so `includes` works!
        XCTAssertEqual(ConditionEvaluator.evaluate("answer.days includes 'fri'", context: session.conditionContext()).value, .bool(true))

        _ = session.toggleChoice(groupName: "days", value: "mon", selectMode: "many", options: ["mon", "wed", "fri"])
        _ = session.toggleChoice(groupName: "days", value: "wed", selectMode: "many", options: ["mon", "wed", "fri"])
        XCTAssertEqual(session.formattedAnswerValue(for: "days"), "Monday, Wednesday, and Friday")

        // Turkish ListFormatter conjunction parity.
        let trChoices = ScreenAnswerCatalogEntry(
            kind: .choice,
            select: "many",
            stateVar: nil,
            choices: [
                ScreenAnswerOptionLabel(value: "a", label: "Sabah"),
                ScreenAnswerOptionLabel(value: "b", label: "Öğle"),
                ScreenAnswerOptionLabel(value: "c", label: "Akşam")
            ]
        )
        XCTAssertEqual(
            ScreenAnswerFormatter.format(raw: .array([.string("c"), .string("a"), .string("b")]), meta: trChoices, language: "tr"),
            "Sabah, Öğle ve Akşam"
        )

        // Picker maps option.label ?? option.value; Switch/Slider stringify; whitespace state falls back.
        XCTAssertEqual(session.formattedAnswerValue(for: "level"), "Advanced")
        XCTAssertEqual(session.formattedAnswerValue(for: "reminders"), "true")
        XCTAssertEqual(session.formattedAnswerValue(for: "weekly_hours"), "5")

        // `{answer.*}` & `{state.*}` in Text and RichText Span.
        let summaryText = ScreenNode(
            type: "Text",
            properties: [
                "text": .array([
                    .object(["type": .string("literal"), "value": .string("Goal: ")]),
                    .object(["type": .string("answer"), "name": .string("goal_q")]),
                    .object(["type": .string("literal"), "value": .string(" (")]),
                    .object(["type": .string("state"), "name": .string("goal")]),
                    .object(["type": .string("literal"), "value": .string(")")])
                ]),
                "fallbackText": .array([.object(["type": .string("literal"), "value": .string("Fallback")])])
            ]
        )
        XCTAssertEqual(
            ScreenTextValueResolver.resolveText(
                node: summaryText,
                language: "en-US",
                variableLookup: { _, _ in nil },
                fieldLookup: { _ in nil },
                stateLookup: { name in session.stateStore.get(name).flatMap(ScreenTextView.stringifyStateValue) },
                answerLookup: { name in session.formattedAnswerValue(for: name) }
            ),
            "Goal: Improve Cardio (cardio)"
        )

        // Empty/whitespace state var triggers fallbackText on Text and skips span on RichText.
        let blankStateText = ScreenNode(
            type: "Text",
            properties: [
                "text": .array([.object(["type": .string("state"), "name": .string("tag")])]),
                "fallbackText": .array([.object(["type": .string("literal"), "value": .string("No Tag")])])
            ]
        )
        XCTAssertEqual(
            ScreenTextValueResolver.resolveText(
                node: blankStateText,
                language: "en-US",
                variableLookup: { _, _ in nil },
                fieldLookup: { _ in nil },
                stateLookup: { name in session.stateStore.get(name).flatMap(ScreenTextView.stringifyStateValue) },
                answerLookup: { name in session.formattedAnswerValue(for: name) }
            ),
            "No Tag"
        )

        let richNode = ScreenNode(
            type: "RichText",
            properties: [
                "spans": .array([
                    .object(["text": .array([.object(["type": .string("literal"), "value": .string("Plan: ")])])]),
                    .object(["text": .array([.object(["type": .string("answer"), "name": .string("missing_q")])])]),
                    .object(["text": .array([.object(["type": .string("state"), "name": .string("tag")])])]),
                    .object(["text": .array([.object(["type": .string("answer"), "name": .string("level")])])])
                ])
            ]
        )
        let spans = ScreenTextValueResolver.resolveRichTextSpans(
            node: richNode,
            language: "en-US",
            variableLookup: { _, _ in nil },
            fieldLookup: { _ in nil },
            stateLookup: { name in session.stateStore.get(name).flatMap(ScreenTextView.stringifyStateValue) },
            answerLookup: { name in session.formattedAnswerValue(for: name) }
        )
        XCTAssertEqual(spans.map(\.text), ["Plan: ", "Advanced"])

        // Route using `answer.days includes 'fri'` navigates live AND persists untouched Switch/Slider defaults.
        let nav = await session.handleNavigationAction([
            "type": .string("navigate"),
            "screen": .string("general_plan"),
            "routes": .array([
                .object([
                    "when": .array([.object([
                        "when": .string("answer.days includes 'fri'"),
                        "expr": .object([
                            "type": .string("binary"),
                            "operator": .string("includes"),
                            "left": .object(["type": .string("selector"), "scope": .string("answer"), "key": .string("days")]),
                            "right": .object(["type": .string("literal"), "value": .string("fri")])
                        ])
                    ])]),
                    "screen": .string("fri_plan")
                ])
            ])
        ])
        XCTAssertTrue(nav.ok)
        XCTAssertEqual(session.activeScreen?.id, "fri_plan")
        XCTAssertEqual(session.stateStore.switchValue(for: "reminders"), true)
        XCTAssertEqual(session.stateStore.sliderValue(for: "weekly_hours"), 5)
    }

    @MainActor
    func testChoiceGroupStateVarPrecedenceAndTextFieldAnswerFallback() throws {
        // Valid pre-populated state[stateVar] ("cardio") overrides default ("strength"), and choices[name] overrides both.
        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "precedence-flow",
            language: "en-US",
            direction: .ltr,
            entry: "q",
            state: [StateVarDeclaration(name: "goal", type: .string, defaultValue: .string("cardio"))],
            screens: [
                ResolvedScreen(
                    id: "q",
                    body: ScreenBodySection(child: ScreenNode(
                        type: "Column",
                        children: [
                            ScreenNode(
                                type: "ChoiceGroup",
                                children: [
                                    ScreenNode(type: "Choice", properties: ["value": .string("strength"), "label": .string("Strength")]),
                                    ScreenNode(type: "Choice", properties: ["value": .string("cardio"), "label": .string("Cardio")])
                                ],
                                properties: [
                                    "name": .string("goal_q"),
                                    "select": .string("one"),
                                    "stateVar": .string("goal"),
                                    "default": .array([.string("strength")])
                                ]
                            ),
                            ScreenNode(type: "TextField", properties: ["name": .string("nick")])
                        ]
                    ))
                )
            ]
        )

        let session = try ScreenPresentationSession(flow: flow)
        XCTAssertEqual(
            session.choiceSelection(for: "goal_q", options: ["strength", "cardio"], defaults: ["strength"], stateVar: "goal"),
            ["cardio"]
        )
        XCTAssertEqual(session.stateStore.get("goal"), .string("cardio"))

        session.setChoiceSelection("goal_q", values: ["strength"], stateVar: "goal")
        XCTAssertEqual(session.stateStore.get("goal"), .string("strength"))
        XCTAssertEqual(session.formattedAnswerValue(for: "goal_q"), "Strength")

        // Blank TextField returns nil (triggering fallbackText); trimmed non-empty string resolves cleanly.
        session.setTextFieldValue("nick", value: "   \t ")
        XCTAssertNil(session.formattedAnswerValue(for: "nick"))
        session.setTextFieldValue("nick", value: "  Ada  ")
        XCTAssertEqual(session.formattedAnswerValue(for: "nick"), "Ada")
    }

    // MARK: - 4. Full-Height `<Carousel>` (`fillsHeight == true` + `flex`)

    @MainActor
    func testFullHeightCarouselParsingAndPreservingIntrinsicDefault() throws {
        let fullHeightCarousel = ScreenNode(
            type: "Carousel",
            id: "onboarding_slides",
            children: [
                ScreenNode(type: "Page", child: ScreenNode(type: "Column", properties: ["fillsHeight": .bool(true)]), properties: ["fillsHeight": .bool(true)]),
                ScreenNode(type: "Page", child: ScreenNode(type: "Container", properties: ["fillsHeight": .bool(true)]), properties: ["fillsHeight": .bool(true)])
            ],
            properties: ["fillsHeight": .bool(true), "flex": .int(1)]
        )
        let intrinsicCarousel = ScreenNode(
            type: "Carousel",
            children: [ScreenNode(type: "Page", child: ScreenNode(type: "Text", properties: ["text": .string("Intrinsic")]))]
        )

        XCTAssertEqual(fullHeightCarousel.carousel?.fillsHeight, true)
        XCTAssertEqual(ScreenSurfaceStyle.parse(from: fullHeightCarousel).fillsHeight, true)
        XCTAssertEqual(fullHeightCarousel.children?.first?.fillsHeight, true)

        XCTAssertEqual(intrinsicCarousel.carousel?.fillsHeight, false)
        XCTAssertEqual(ScreenSurfaceStyle.parse(from: intrinsicCarousel).fillsHeight, false)
        XCTAssertEqual(intrinsicCarousel.children?.first?.fillsHeight, false)

        let flow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "carousel-p3",
            language: "en-US",
            direction: .ltr,
            entry: "slides",
            screens: [ResolvedScreen(id: "slides", body: ScreenBodySection(child: fullHeightCarousel))]
        )
        let session = try ScreenPresentationSession(flow: flow)
        _ = ScreenCarouselView(node: fullHeightCarousel, session: session, screenId: "slides", path: "body")
        _ = ScreenCarouselView(node: intrinsicCarousel, session: session, screenId: "slides", path: "body.intrinsic")
    }

    // MARK: - 5. Customizable `<Accordion>`

    func testCustomizableAccordionResolvedStyleAndOpenOverrides() {
        // Baseline accordion omits customization -> preserves exact defaults.
        let baseline = ScreenNode(type: "Accordion", properties: ["title": .string("Default FAQ")])
        let baselineCollapsed = ScreenAccordionStyleResolver.resolve(node: baseline, isExpanded: false)
        let baselineExpanded = ScreenAccordionStyleResolver.resolve(node: baseline, isExpanded: true)
        XCTAssertFalse(baselineCollapsed.hasCustomTitleFont)
        XCTAssertFalse(baselineCollapsed.hasExplicitIconSize)
        XCTAssertEqual(baselineCollapsed.iconSize, 14)
        XCTAssertNil(baselineCollapsed.surfaceStyle.background)
        XCTAssertNil(baselineCollapsed.surfaceStyle.border)
        XCTAssertEqual(baselineCollapsed, baselineExpanded)

        // Customized accordion with base border (2pt) + openBackground + openBorderColor + shadow.
        let styled = ScreenNode(
            type: "Accordion",
            properties: [
                "title": .string("Styled FAQ"),
                "titleFont": .string("headline"),
                "titleFontSize": .double(18),
                "titleFontWeight": .int(700),
                "titleFontFamily": .string("Avenir Next"),
                "titleColor": .object(["light": .string("#112233FF"), "dark": .string("#DDEEFFCC")]),
                "iconColor": .object(["light": .string("#445566FF"), "dark": .string("#AABBCCFF")]),
                "iconSize": .double(20),
                "background": .object(["color": .object(["light": .string("#F2F2F7FF"), "dark": .string("#1C1C1EFF")])]),
                "border": .object(["width": .double(2), "color": .object(["light": .string("#CCCCCCFF"), "dark": .string("#333333FF")])]),
                "shadow": .object(["radius": .double(8), "color": .object(["light": .string("#00000022"), "dark": .string("#00000066")])]),
                "openBackground": .object(["light": .string("#007AFF1A"), "dark": .string("#0A84FF1A")]),
                "openBorderColor": .object(["light": .string("#007AFFFF"), "dark": .string("#0A84FFFF")])
            ]
        )

        let collapsed = ScreenAccordionStyleResolver.resolve(node: styled, isExpanded: false)
        XCTAssertTrue(collapsed.hasCustomTitleFont)
        XCTAssertEqual(collapsed.titleFontSize, 18)
        XCTAssertEqual(collapsed.titleFontWeight, 700)
        XCTAssertEqual(collapsed.titleFontFamily, "Avenir Next")
        XCTAssertTrue(collapsed.hasExplicitIconSize)
        XCTAssertEqual(collapsed.iconSize, 20)
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: collapsed.surfaceStyle.background?.color, colorScheme: .light), "#F2F2F7FF")
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: collapsed.surfaceStyle.border?.color, colorScheme: .dark), "#333333FF")
        XCTAssertEqual(collapsed.surfaceStyle.border?.width, 2)
        XCTAssertEqual(collapsed.surfaceStyle.shadow?.radius, 8)

        let expanded = ScreenAccordionStyleResolver.resolve(node: styled, isExpanded: true)
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: expanded.surfaceStyle.background?.color, colorScheme: .light), "#007AFF1A")
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: expanded.surfaceStyle.background?.color, colorScheme: .dark), "#0A84FF1A")
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: expanded.surfaceStyle.border?.color, colorScheme: .light), "#007AFFFF")
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: expanded.surfaceStyle.border?.color, colorScheme: .dark), "#0A84FFFF")
        XCTAssertEqual(expanded.surfaceStyle.border?.width, 2) // Preserves base border width
        XCTAssertEqual(expanded.surfaceStyle.shadow?.radius, 8) // Preserves shadow

        // Accordion WITHOUT base border but WITH openBorderColor defaults expanded border width to 1pt.
        let borderless = ScreenNode(
            type: "Accordion",
            properties: [
                "title": .string("No Base Border"),
                "openBorderColor": .object(["light": .string("#007AFFFF"), "dark": .string("#0A84FFFF")])
            ]
        )
        XCTAssertNil(ScreenAccordionStyleResolver.resolve(node: borderless, isExpanded: false).surfaceStyle.border)
        let borderlessExpanded = ScreenAccordionStyleResolver.resolve(node: borderless, isExpanded: true)
        XCTAssertEqual(borderlessExpanded.surfaceStyle.border?.width, 1)
        XCTAssertEqual(ScreenStyleParser.resolveHex(from: borderlessExpanded.surfaceStyle.border?.color, colorScheme: .light), "#007AFFFF")
    }

    // MARK: - 6. Percentage Image Focal Point (`image["position"]` as `{ x, y }`)

    func testPercentageImageFocalPointParsingAndCoverCropMath() throws {
        // Preset strings preserved; `{ x, y }` parsed and clamped cleanly.
        XCTAssertEqual(ScreenImagePosition.parse(from: nil), .center)
        XCTAssertEqual(ScreenImagePosition.parse(from: .string("top")), .preset("top"))
        XCTAssertEqual(ScreenImagePosition.parse(from: .string("leading")), .preset("leading"))
        XCTAssertEqual(ScreenImagePosition.parse(from: .object(["x": .double(0.5), "y": .double(0.2)])), .focalPoint(x: 0.5, y: 0.2))
        XCTAssertEqual(ScreenImagePosition.parse(from: .object(["x": .double(-0.5), "y": .double(1.5)])), .focalPoint(x: 0.0, y: 1.0))

        // Background image also parses focal point object.
        let bgSpec = ScreenBackgroundImageSpec.parse(from: .object([
            "source": .string("https://cdn.example.com/bg.jpg"),
            "contentMode": .string("cover"),
            "position": .object(["x": .double(0.25), "y": .double(0.75)])
        ]))
        XCTAssertEqual(bgSpec?.position, .focalPoint(x: 0.25, y: 0.75))

        // Portrait image (600x1000) in landscape container (300x200) under fit="cover" -> scaled 300x500.
        let portrait = CGSize(width: 600, height: 1000)
        let box = CGSize(width: 300, height: 200)

        let topLeft = try XCTUnwrap(ScreenImagePositionMath.placement(imageSize: portrait, boxSize: box, focalX: 0, focalY: 0, contentMode: "cover"))
        XCTAssertEqual(topLeft.size, CGSize(width: 300, height: 500))
        XCTAssertEqual(topLeft.origin.x, 0, accuracy: 1e-6)
        XCTAssertEqual(topLeft.origin.y, 0, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(topLeft.origin.y + topLeft.size.height, box.height)

        let faceCrop = try XCTUnwrap(ScreenImagePositionMath.placement(imageSize: portrait, boxSize: box, focalX: 0.5, focalY: 0.2, contentMode: "cover"))
        XCTAssertEqual(faceCrop.origin.x, 0, accuracy: 1e-6)
        XCTAssertEqual(faceCrop.origin.y, -60, accuracy: 1e-6) // 0.2 * (200 - 500)
        XCTAssertLessThanOrEqual(faceCrop.origin.y, 0)
        XCTAssertGreaterThanOrEqual(faceCrop.origin.y + faceCrop.size.height, box.height)

        let bottomRight = try XCTUnwrap(ScreenImagePositionMath.placement(imageSize: portrait, boxSize: box, focalX: 1, focalY: 1, contentMode: "cover"))
        XCTAssertEqual(bottomRight.origin.x, 0, accuracy: 1e-6)
        XCTAssertEqual(bottomRight.origin.y, -300, accuracy: 1e-6)
        XCTAssertEqual(bottomRight.origin.y + bottomRight.size.height, box.height, accuracy: 1e-6)

        // Landscape image (1000x500) in square container (200x200) -> scaled 400x200.
        let landscape = CGSize(width: 1000, height: 500)
        let square = CGSize(width: 200, height: 200)
        let wideLeft = try XCTUnwrap(ScreenImagePositionMath.placement(imageSize: landscape, boxSize: square, focalX: 0, focalY: 0.5, contentMode: "cover"))
        XCTAssertEqual(wideLeft.origin.x, 0, accuracy: 1e-6)
        let wideRight = try XCTUnwrap(ScreenImagePositionMath.placement(imageSize: landscape, boxSize: square, focalX: 1, focalY: 0.5, contentMode: "cover"))
        XCTAssertEqual(wideRight.origin.x, -200, accuracy: 1e-6)
        XCTAssertEqual(wideRight.origin.x + wideRight.size.width, square.width, accuracy: 1e-6)

        // Vertically stretched / flex images must NOT preserve intrinsic size (so cover + focal point apply).
        let flexImageNode = ScreenNode(
            type: "Image",
            properties: [
                "source": .string("https://cdn.example.com/hero.jpg"),
                "contentMode": .string("cover"),
                "position": .object(["x": .double(0.5), "y": .double(0.2)]),
                "flex": .int(1)
            ]
        )
        let flexImageStyle = ScreenSurfaceStyle.parse(from: flexImageNode)
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: flexImageStyle, stretchedVertically: false))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: flexImageStyle, stretchedVertically: true))
        XCTAssertTrue(ScreenImageView.shouldPreserveIntrinsicSize(style: flexImageStyle, stretchedVertically: false, stretchedHorizontally: true))
        XCTAssertFalse(ScreenImageView.shouldPreserveIntrinsicSize(style: flexImageStyle, stretchedVertically: true, stretchedHorizontally: true))
    }

    // MARK: - 7. Verifier R1 Regressions (Match-Gated stateVar, Cold Offerings Sync, openSheet Defaults, Unbounded Contain)

    @MainActor
    func testMatchGatedStateVarColdOfferingsSyncAndOpenSheetPersistence() async throws {
        // 1. ChoiceGroup(stateVar:) inside <Match when="answer.show_goal == true"> (drawn Switch default) syncs stateStore on init,
        //    and opening a bottomSheet persists untouched defaults so the sheet sees all `{answer.*}` / `answer.*` values.
        let onboardingFlow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "r1-match-sheet",
            language: "en-US",
            direction: .ltr,
            entry: "main",
            state: [StateVarDeclaration(name: "goal", type: .string, defaultValue: .string(""))],
            screens: [
                ResolvedScreen(
                    id: "main",
                    body: ScreenBodySection(child: ScreenNode(
                        type: "Column",
                        children: [
                            ScreenNode(type: "Switch", properties: ["name": .string("show_goal"), "defaultValue": .bool(true)]),
                            ScreenNode(type: "Slider", properties: ["name": .string("hours"), "min": .int(1), "max": .int(10), "step": .int(1), "defaultValue": .int(4)]),
                            ScreenNode(
                                type: "Picker",
                                properties: [
                                    "name": .string("level"),
                                    "defaultValue": .string("pro"),
                                    "options": .array([
                                        .object(["value": .string("beg"), "label": .string("Beginner")]),
                                        .object(["value": .string("pro"), "label": .string("Pro")])
                                    ])
                                ]
                            ),
                            ScreenNode(
                                type: "Match",
                                properties: [
                                    "cases": .array([
                                        .object([
                                            "when": .string("answer.show_goal == true"),
                                            "child": .object([
                                                "type": .string("ChoiceGroup"),
                                                "name": .string("goal_q"),
                                                "select": .string("one"),
                                                "stateVar": .string("goal"),
                                                "default": .array([.string("strength")]),
                                                "children": .array([
                                                    .object(["type": .string("Choice"), "value": .string("strength"), "label": .string("Build Strength")]),
                                                    .object(["type": .string("Choice"), "value": .string("cardio"), "label": .string("Cardio")])
                                                ])
                                            ])
                                        ])
                                    ])
                                ]
                            )
                        ]
                    ))
                ),
                ResolvedScreen(id: "details", presentation: .bottomSheet)
            ]
        )

        let session = try ScreenPresentationSession(flow: onboardingFlow)
        // Initial draw syncs Match-gated ChoiceGroup.stateVar into stateStore so `{state.goal}` resolves directly.
        XCTAssertEqual(session.stateStore.get("goal"), .string("strength"))

        // Opening a bottomSheet persists untouched defaults from `main` so `details` sheet can read `{answer.*}` and `answer.*`.
        let sheetResult = await session.handleNavigationAction([
            "type": .string("openSheet"),
            "screen": .string("details")
        ])
        XCTAssertTrue(sheetResult.ok)
        XCTAssertEqual(session.activeScreen?.id, "details")
        XCTAssertEqual(session.formattedAnswerValue(for: "goal_q"), "Build Strength")
        XCTAssertEqual(session.formattedAnswerValue(for: "level"), "Pro")
        XCTAssertEqual(session.formattedAnswerValue(for: "show_goal"), "true")
        XCTAssertEqual(session.formattedAnswerValue(for: "hours"), "4")
        XCTAssertEqual(session.conditionContext().answer?["show_goal"], .bool(true))
        XCTAssertEqual(session.conditionContext().answer?["hours"], .int(4))

        // 2. Cold-start loadOfferingsIfNeeded() syncs ChoiceGroup(stateVar:) inside <Match when="package.key == 'annual'">.
        let pkg = AppActorPackage(
            id: "pkg-annual",
            lookupKey: "annual",
            packageType: .annual,
            customTypeIdentifier: nil,
            store: .appStore,
            productId: "prod_annual",
            storeProductId: "prod_annual",
            localizedPriceString: "$49.99",
            offeringId: "off-1",
            displayName: "Annual",
            metadata: nil,
            position: 0,
            price: 49.99,
            currencyCode: "USD",
            productType: "subscription",
            productName: "Annual",
            productDescription: nil,
            subscriptionPeriod: AppActorSubscriptionPeriod(value: 1, unit: .year),
            introductoryOffer: nil,
            isEligibleForIntroOffer: false
        )
        let offering = AppActorOffering(
            id: "off-1",
            displayName: "Default",
            isCurrent: true,
            lookupKey: "default",
            metadata: nil,
            packages: [pkg]
        )
        let loadedOfferings = AppActorOfferings(current: offering, all: ["default": offering])

        let coldFlow = ResolvedFlow(
            schemaVersion: "1.0",
            compilerDigest: "test",
            minSdkVersion: "0.0.1",
            capabilities: [],
            id: "r1-cold-offerings",
            language: "en-US",
            direction: .ltr,
            entry: "paywall",
            state: [StateVarDeclaration(name: "plan_tier", type: .string, defaultValue: .string(""))],
            screens: [
                ResolvedScreen(
                    id: "paywall",
                    defaultPackage: "annual",
                    body: ScreenBodySection(child: ScreenNode(
                        type: "Column",
                        children: [
                            ScreenNode(type: "Package", child: ScreenNode(type: "Text", properties: ["text": .string("Annual")]), properties: ["key": .string("annual")]),
                            ScreenNode(
                                type: "Match",
                                properties: [
                                    "cases": .array([
                                        .object([
                                            "when": .string("package.key == 'annual'"),
                                            "child": .object([
                                                "type": .string("ChoiceGroup"),
                                                "name": .string("tier_q"),
                                                "select": .string("one"),
                                                "stateVar": .string("plan_tier"),
                                                "default": .array([.string("vip")]),
                                                "children": .array([
                                                    .object(["type": .string("Choice"), "value": .string("vip"), "label": .string("VIP")])
                                                ])
                                            ])
                                        ])
                                    ])
                                ]
                            )
                        ]
                    ))
                )
            ]
        )

        let coldSession = try ScreenPresentationSession(
            flow: coldFlow,
            offeringsProvider: { nil },
            offeringsLoader: { loadedOfferings }
        )
        _ = await coldSession.loadOfferingsIfNeeded()
        XCTAssertEqual(coldSession.stateStore.get("plan_tier"), .string("vip"))
    }

    func testCurrentCalendarDayUsesGregorianForOfferEndDate() throws {
        var localGregorian = Calendar(identifier: .gregorian)
        localGregorian.timeZone = TimeZone.current

        let before = Date()
        let today = ScreenPackageSummary.currentCalendarDay()
        let after = Date()

        let expectedBefore = localGregorian.dateComponents([.year, .month, .day], from: before)
        let expectedAfter = localGregorian.dateComponents([.year, .month, .day], from: after)
        XCTAssertTrue(today == expectedBefore || today == expectedAfter)

        var utcGregorian = Calendar(identifier: .gregorian)
        utcGregorian.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let baseDate = try XCTUnwrap(utcGregorian.date(from: today))
        let plusSeven = try XCTUnwrap(utcGregorian.date(byAdding: .day, value: 7, to: baseDate))
        let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        let expectedEndDate = "\(months[utcGregorian.component(.month, from: plusSeven) - 1]) \(utcGregorian.component(.day, from: plusSeven))"

        XCTAssertEqual(
            ScreenPackageSummary.formatOfferEndDate(start: today, unit: .day, count: 7, storeWords: nil),
            expectedEndDate
        )
    }
}
