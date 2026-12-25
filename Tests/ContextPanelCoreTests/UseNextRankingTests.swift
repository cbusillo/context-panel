import Foundation
import Testing
@testable import ContextPanelCore
@testable import ContextPanelSettingsUI

// Acceptance scenarios from #791: the revised spec with Chris's final amendments.

private let rankNow = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 3_600

private struct Fixture {
    var name: String
    var provider: Provider = .openAI
    var weeklyUsed: Int? = 0
    /// Hours to the weekly reset; nil marks an unstarted OpenAI clock (reset a week after the reading).
    var resetHours: Double? = 100
    var burn: Double? = nil
    var useLast = false
    var neverForAgents = false
    var isEnabled = true
    var showInWidgets = true
    var sourceConfigured = true
    var readState: AccountCapacityState? = nil
    var signInExpired = false
    var fiveHourUsed: Int? = nil
    var fiveHourResetHours: Double = 3
    var fiveHourBurn: Double? = nil
    var modelWindow: (label: String, used: Int)? = nil
    var modelResetHours: Double = 120
    var bankedExpiryHours: [Double] = []
    var bankedCountOnly = false
    var unrecognizedResets = 0
    var observedAgo: TimeInterval = 0
    /// Readings arrive only when the provider is used, as with AGY's callback.
    var eventDriven = false
    /// OpenAI says usage credits keep the account working past its used-up plan quota.
    var onCredits = false
    var codexPlan: String? = "pro"
    var cyberAccess: Bool? = nil

    var family: String { provider == .openAI ? "Codex" : provider == .anthropic ? "Claude" : "Gemini" }
    var id: String { AccountDisplayMetadata.safeID(provider, name) }

    func limits(now: Date) -> [UsageLimit] {
        let observed = now.addingTimeInterval(-observedAgo)
        var limits = [UsageLimit(provider: provider, accountID: name, configuredAccountID: name, accountName: name,
            label: "\(family) Weekly", windowLabel: "Weekly", modelLabel: family, unit: .percent, used: weeklyUsed, limit: 100,
            resetsAt: resetHours.map { now.addingTimeInterval($0 * hour) } ?? observed.addingTimeInterval(168 * hour),
            lastUpdatedAt: observed, confidence: .observed, freshnessMode: eventDriven ? .eventDriven : nil, note: provider == .openAI ? codexPlan.map { "plan: " + $0 } : nil)]
        if let fiveHourUsed {
            limits.append(UsageLimit(provider: provider, accountID: name, configuredAccountID: name, accountName: name,
                label: "\(family) 5-hour", windowLabel: "5-hour", modelLabel: family, unit: .percent, used: fiveHourUsed,
                limit: 100, resetsAt: now.addingTimeInterval(fiveHourResetHours * hour), lastUpdatedAt: observed, confidence: .observed))
        }
        if let modelWindow {
            limits.append(UsageLimit(provider: provider, accountID: name, configuredAccountID: name, accountName: name,
                label: "\(modelWindow.label) Weekly", windowLabel: "Weekly", modelLabel: modelWindow.label, unit: .percent,
                used: modelWindow.used, limit: 100, resetsAt: now.addingTimeInterval(modelResetHours * hour), lastUpdatedAt: observed,
                confidence: .observed))
        }
        return limits
    }

    func report(now: Date) -> StoredProviderReport {
        let observed = now.addingTimeInterval(-observedAgo)
        let banked = bankedExpiryHours.isEmpty ? nil : ProviderResetCreditSummary(
            availableCount: bankedExpiryHours.count, observedAt: observed, coverage: bankedCountOnly ? .countOnly : .complete,
            knownExpiries: bankedExpiryHours.map { now.addingTimeInterval($0 * hour) }, unrecognizedKindCount: unrecognizedResets, generalWeeklyOnly: unrecognizedResets == 0)
        return StoredProviderReport(provider: provider, accountID: name, configuredAccountID: name, accountName: name,
                                    generatedAt: observed, resetCredits: banked, cyberAccess: cyberAccess, status: signInExpired ? .failure : .healthy,
                                    accessState: signInExpired ? ProviderAccessState(kind: .signInExpired)
                                        : onCredits ? ProviderAccessState(kind: .paidFallbackActive) : .unknown, errorMessage: nil)
    }

    func rates(now: Date) -> [String: ObservedBurnRate] {
        var rates: [String: ObservedBurnRate] = [:]
        let limits = limits(now: now)
        if let burn { rates[limits[0].id] = ObservedBurnRate(limitID: limits[0].id, unitsPerHour: burn, observedDurationHours: 6, sampleCount: 20) }
        if let fiveHourBurn, fiveHourUsed != nil {
            rates[limits[1].id] = ObservedBurnRate(limitID: limits[1].id, unitsPerHour: fiveHourBurn, observedDurationHours: 2, sampleCount: 10)
        }
        return rates
    }
}

private func overview(_ fixtures: [Fixture], now: Date = rankNow, widgetsOnly: Bool = false,
                      evidence: UseNextEvidence = UseNextEvidence()) -> AccountOverview {
    AccountOverview(snapshot: UsageSnapshot(generatedAt: now, limits: fixtures.flatMap { $0.limits(now: now) }),
        reports: fixtures.map { $0.report(now: now) },
        metadata: fixtures.map { AccountDisplayMetadata(id: $0.id, configurationID: $0.id, provider: $0.provider,
                                                        label: $0.name, isEnabled: $0.isEnabled, showInWidgets: $0.showInWidgets,
                                                        agentUse: $0.neverForAgents ? .never : $0.useLast ? .last : .normal, sourceConfigured: $0.sourceConfigured, readState: $0.readState) },
        now: now, widgetsOnly: widgetsOnly, accountBurnRates: Dictionary(uniqueKeysWithValues: fixtures.map { ($0.name, $0.rates(now: now)) }),
        launchEvidence: evidence)
}

private func ranking(_ fixtures: [Fixture], provider: Provider = .openAI, evidence: UseNextEvidence = UseNextEvidence(),
                     now: Date = rankNow) -> UseNextRanking {
    overview(fixtures, now: now, evidence: evidence).useNextRanking(provider: provider)
}

@Test func providerCoverageContinuesAcrossStaggeredRefills() throws {
    let first = Fixture(name: "first", weeklyUsed: 94, resetHours: 10, burn: 0.8)
    let later = Fixture(name: "later", weeklyUsed: 50, resetHours: 30, burn: 0.2, showInWidgets: false)
    let view = overview([first, later], widgetsOnly: true)
    let forecast = try #require(view.paceForecast(provider: .openAI))
    let natural = try #require(forecast.coverage?.natural)
    #expect(natural.reachesLookahead)
    #expect(!natural.runsOutBeforeRefill)
    #expect(view.providersRunningShort.isEmpty)
    #expect(!view.providerHeadline(compact: true).contains("runs out"))
    let account = try #require(view.accounts.first)
    #expect(AccountAlarm.outcomeToken(account, account.horizon(now: rankNow)) == .critical)
    #expect(AccountTerms.coverageOutlook(forecast, now: rankNow).tone == .available)
}

@Test func providerCoverageShowsALaterGapWithoutAnEarlyRunOutWarning() throws {
    let first = Fixture(name: "first", weeklyUsed: 75, resetHours: 10, burn: 3)
    let later = Fixture(name: "later", weeklyUsed: 50, resetHours: 30, burn: 2)
    let view = overview([first, later])
    let forecast = try #require(view.paceForecast(provider: .openAI))
    let natural = try #require(forecast.coverage?.natural)
    #expect(natural.until == rankNow.addingTimeInterval(55 * hour))
    #expect(view.providersRunningShort.isEmpty)
    let outlook = AccountTerms.coverageOutlook(forecast, now: rankNow)
    #expect(outlook.tone == .available)
    #expect(outlook.line.hasPrefix("Covered for ~"))
}

@Test func bankedResetCanExtendCoverageWithoutClearingTheProviderWarning() throws {
    let claude = Fixture(name: "claude", provider: .anthropic, weeklyUsed: 95, resetHours: 12,
                         burn: 2, fiveHourUsed: 100, bankedExpiryHours: [20])
    let openAI = Fixture(name: "openai", weeklyUsed: 20, resetHours: 12, burn: 0.4)
    let view = overview([claude, openAI])
    let forecast = try #require(view.paceForecast(provider: .anthropic))
    let coverage = try #require(forecast.coverage)
    #expect(coverage.natural.until == rankNow.addingTimeInterval(2.5 * hour))
    #expect(coverage.withBankedResets?.until == rankNow.addingTimeInterval(62 * hour))
    #expect(view.providersRunningShort == [.anthropic])
    #expect(view.providerHeadline(compact: true) == "Claude runs out early.")
    let outlook = AccountTerms.coverageOutlook(forecast, now: rankNow)
    #expect(outlook.tone == .critical)
    #expect(outlook.banked?.hasPrefix("If you apply banked resets") == true)
}

@Test func providerCoverageStartsAnUntouchedOpenAIClockWhenItStartsSpending() throws {
    let first = Fixture(name: "first", weeklyUsed: 60, resetHours: 24, burn: 1.25)
    let untouched = Fixture(name: "untouched", weeklyUsed: 0, resetHours: nil)
    let coverage = try #require(ranking([first, untouched]).forecast?.coverage)
    // At hour 24 the first account refills and the untouched account's week starts.
    // Their 200 points last 160 hours. Neither refills again until hour 192.
    #expect(coverage.natural.until == rankNow.addingTimeInterval(184 * hour))
}

@Test func providerCoverageRetainsAnIdleGoogleReadingAndItsAssumedRefill() throws {
    var google = Fixture(name: "google", provider: .google, weeklyUsed: 90, resetHours: 10, burn: 2,
                         observedAgo: 72 * hour, eventDriven: true)
    let before = try #require(ranking([google], provider: .google).forecast?.coverage)
    #expect(before.natural.until == rankNow.addingTimeInterval(5 * hour))
    #expect(before.natural.runsOutBeforeRefill)
    google.resetHours = -1
    let after = try #require(ranking([google], provider: .google).forecast?.coverage)
    #expect(after.natural.reachesLookahead)
    #expect(!after.natural.runsOutBeforeRefill)
}

@Test func codexExpiredSignInNeverInventsLaunchCapacity() {
    let rows = [
        Fixture(name: "unknown", weeklyUsed: nil, signInExpired: true),
        Fixture(name: "exhausted", weeklyUsed: 100, signInExpired: true),
        Fixture(name: "paused", isEnabled: false, signInExpired: true),
        Fixture(name: "missing", sourceConfigured: false, signInExpired: true),
        Fixture(name: "short-exhausted", signInExpired: true, fiveHourUsed: 100),
    ]
    #expect(ranking(rows).entries.isEmpty)
    #expect(ranking(rows).launchOrder.isEmpty)
}

@Test func expiredCodexReadingPreservesOnlyRecentOrdinaryStaleSiblings() {
    let expired = Fixture(name: "expired", weeklyUsed: 20, signInExpired: true, observedAgo: 7_200)
    let recent = Fixture(name: "recent", weeklyUsed: 20, resetHours: 1,
                         observedAgo: UseNextRanking.staleListMaximumAge - 60)
    let old = Fixture(name: "old", weeklyUsed: 20, resetHours: 1,
                      observedAgo: UseNextRanking.staleListMaximumAge + 60)
    let result = ranking([expired, recent, old])
    #expect(result.entry(expired) != nil)
    #expect(result.entry(recent) != nil)
    #expect(result.entry(recent)?.notes.contains(AccountCapacityState.stale.displayText) == true)
    #expect(result.entry(old) == nil)
    #expect(!result.basedOnStaleReadings)
    #expect(result.useNextAccountID == result.launchOrder.first)
    #expect(result.useNextAccountID == recent.id)
}

@Test(arguments: [-1.0, 1.0])
func expiredCodexModelWaitNoteEndsAtItsOwnReset(resetHours: Double) throws {
    let model = (label: "Sample model", used: 100)
    let saved = Fixture(name: "saved", weeklyUsed: 20, resetHours: -1, signInExpired: true,
                        modelWindow: model, modelResetHours: resetHours, observedAgo: 7_200)
    let entry = try #require(ranking([saved]).entry(saved))
    #expect(entry.notes.contains { $0.contains(model.label) } == (resetHours > 0))
}

@Test(arguments: [100.0, -1])
func savedBurnCannotMakeAnUnreadableCushionSpendableOrPriceLaunches(_ resetHours: Double) throws {
    let healthy = Fixture(name: "healthy", weeklyUsed: 50, resetHours: 20, burn: 0.2)
    let saved = Fixture(name: "saved", weeklyUsed: 20, resetHours: resetHours, burn: 50,
                        signInExpired: true, observedAgo: 7_200)
    let evidence = UseNextEvidence(receipts: [healthy, saved].map {
        LaunchReceipt(provider: .openAI, accountID: $0.id, launchedAt: rankNow.addingTimeInterval(-60))
    })
    let baseline = AccountOverview.pointsPerLaunch(rows: overview([healthy]).accounts, evidence: evidence,
        now: rankNow, multipleUseLast: false)
    #expect(AccountOverview.pointsPerLaunch(rows: overview([healthy, saved]).accounts, evidence: evidence,
        now: rankNow, multipleUseLast: false) == baseline)
    var personal = saved
    personal.useLast = true
    let entry = try #require(ranking([healthy, personal]).entry(personal))
    #expect(entry.reserve == entry.remaining)
    #expect(!entry.canLaunch)
}

private extension UseNextRanking {
    func entry(_ fixture: Fixture) -> Entry? { entries.first { $0.accountID == fixture.id } }
    func exclusion(_ fixture: Fixture) -> Exclusion? { excluded.first { $0.accountID == fixture.id } }
}

@Test func quotaThatResetsFirstDrainsAboveTheDirectorsCushionBeforeALaterBankedReset() throws {
    let later = Fixture(name: "later", provider: .anthropic, weeklyUsed: 14, resetHours: 160,
                        burn: 2, bankedExpiryHours: [700])
    let personal = Fixture(name: "personal", provider: .anthropic, weeklyUsed: 36, resetHours: 80,
                           burn: 0.1, useLast: true)
    let result = ranking([later, personal], provider: .anthropic)
    #expect(result.useNextAccountID == personal.id)
    #expect(result.entry(personal)?.reserve != nil)
    #expect(result.launchOrder.first == result.useNextAccountID)
}

@Test func lastPlanQuotaPrecedesCreditsEvenInsideTheDirectorsCushion() {
    let personal = Fixture(name: "personal", weeklyUsed: 81, resetHours: 4, burn: 5, useLast: true)
    let credits = ["one", "two"].map { Fixture(name: $0, weeklyUsed: 100, resetHours: 4, onCredits: true) }
    let result = ranking([personal] + credits)
    #expect(result.useNextAccountID == personal.id)
    #expect(Set(result.launchOrder) == [personal.id])
}

@Test func accountStrategyCapsHeavyDemandUntilTheNextProviderRefill() throws {
    let first = Fixture(name: "first", weeklyUsed: 50, resetHours: 100, burn: 2.15)
    let later = Fixture(name: "later", weeklyUsed: 50, resetHours: 140, burn: 2.15)
    let result = ranking([first, later])
    #expect(result.useNextAccountID == first.id)
    #expect(result.targetPointsPerHour == 1)
    #expect(result.entry(later)?.targetPointsPerHour == 0)
    let zero = try #require(result.entry(first)?.depleteBy)
    #expect(zero == rankNow.addingTimeInterval(50 * hour))
    let forecast = try #require(result.forecast)
    #expect(forecast.runsOutBeforeRefill)
    #expect(forecast.pacePerHour == 4.3)
    #expect(forecast.capacityUntilRefillPoints == 100)
}

@Test func accountStrategyCountsRealResetsAsConditionalCapacity() throws {
    let first = Fixture(name: "first", weeklyUsed: 50, resetHours: 100, burn: 1, bankedExpiryHours: [200])
    let later = Fixture(name: "later", weeklyUsed: 50, resetHours: 140, burn: 1)
    let forecast = try #require(ranking([first, later]).forecast)
    #expect(forecast.capacityUntilRefillPoints == 200)
    #expect(forecast.sustainablePointsPerHour == 2)
    #expect(forecast.requiresBankedReset)
    #expect(!forecast.runsOutBeforeRefill)
}

@Test func accountStrategyReplansAfterTheFirstRefillInsteadOfMaintainingTheOldDemand() throws {
    let early = Fixture(name: "early", weeklyUsed: 90, resetHours: 12, burn: 2.15)
    let later = Fixture(name: "later", weeklyUsed: 40, resetHours: 84, burn: 2.15)
    let before = try #require(ranking([early, later]).targetPointsPerHour)
    var refilled = early
    refilled.weeklyUsed = 0
    refilled.resetHours = 168
    var remaining = later
    remaining.weeklyUsed = 82
    remaining.resetHours = 72
    let after = ranking([refilled, remaining])
    #expect(try #require(after.targetPointsPerHour) < before)
    #expect(try #require(after.targetPointsPerHour) * remaining.resetHours! <= 100 + 100 - Double(remaining.weeklyUsed!))
}

@Test func accountStrategyAllocatesTheProviderTargetAcrossParallelShortWindows() throws {
    let a = Fixture(name: "a", provider: .anthropic, weeklyUsed: 10, resetHours: 24, burn: 1,
        fiveHourUsed: 50, fiveHourResetHours: 1, fiveHourBurn: 5)
    var b = a
    b.name = "b"
    let result = ranking([a, b], provider: .anthropic)
    let first = try #require(result.entry(a)?.targetPointsPerHour)
    let second = try #require(result.entry(b)?.targetPointsPerHour)
    #expect(first > 0 && second > 0)
    #expect(result.targetPointsPerHour == first + second)
    #expect((first + second) * a.resetHours! >= 2 * (100 - Double(a.weeklyUsed!)))
    #expect(Set(result.launchOrder) == [a.id, b.id])
}

@Test func creditWorkHasAMeasuredTargetWhenEveryWeeklyBurnIsZero() throws {
    let account = Fixture(name: "credit-only", weeklyUsed: 100, resetHours: 100, burn: 0, onCredits: true)
    let runway = 12.0
    let remainingHours = 6.0
    let evidence = UseNextEvidence(credits: [account.id: UsageCreditCapacity(available: true, runwayHours: runway,
        expiresAt: rankNow.addingTimeInterval(remainingHours * hour), observedAt: rankNow)])
    let result = overview([account], evidence: evidence)
    let entry = try #require(result.useNextRanking(provider: .openAI).entry(account))
    #expect(entry.targetPointsPerHour == nil)
    #expect(entry.creditWorkloadMultiplier == runway / remainingHours)
    #expect(result.useNext(provider: .openAI)?.id == account.id)
    #expect(result.paceForecast(provider: .openAI)?.expiryNeedsMoreWork == true)
    let other = Fixture(name: "quota", weeklyUsed: 50, resetHours: 24, burn: 1)
    let mixed = ranking([account, other], evidence: evidence)
    #expect(try #require(mixed.targetPointsPerHour) > 0)
    #expect(mixed.entry(account)?.targetPointsPerHour == nil)
}

@Test func paidShortWindowFallbackRetainsTheWeeklyQuotaDeadlineAndLoad() throws {
    let account = Fixture(name: "fallback", weeklyUsed: 40, resetHours: 10, burn: 0.1,
        fiveHourUsed: 100, onCredits: true)
    let result = ranking([account])
    #expect(result.forecast?.capacityUntilRefillPoints == 100 - Double(account.weeklyUsed!))
    #expect(result.entry(account)?.depleteBy == nil)
    var opened = account
    opened.fiveHourUsed = 0
    opened.resetHours = account.resetHours! - account.fiveHourResetHours
    let after = ranking([opened])
    #expect(after.entry(opened)?.deadline == rankNow.addingTimeInterval(opened.resetHours! * hour))
    #expect(try #require(after.targetPointsPerHour) * opened.resetHours! >= 100 - Double(opened.weeklyUsed!))
    let free = Fixture(name: "free", weeklyUsed: 50, resetHours: 60, burn: 0.1)
    #expect(ranking([account, free]).useNextAccountID == free.id)
}

// #1213: ordinary accounts stay available while earlier launches are awaiting a reading.
@Test func pendingLaunchesNeverHoldBackAnOrdinaryAccount() throws {
    let account = Fixture(name: "pending", weeklyUsed: 90, resetHours: 100, burn: 1)
    let receipts = (1...3).map { LaunchReceipt(provider: .openAI, accountID: account.id, launchedAt: rankNow.addingTimeInterval(-Double($0) * 10)) }
    let result = ranking([account], evidence: UseNextEvidence(receipts: receipts))
    #expect(result.useNextAccountID == account.id)
    #expect(result.nextCapacityAt == nil)
    #expect(UseNextRanking.allocate(result.entries, launches: 2, counts: result.entries.reduce(into: [:]) { $0[$1.accountID] = $1.pendingLaunches })
        == [account.id, account.id])
}

@Test func blockedWeeklyQuotaDoesNotBecomeAnotherAccountsImmediateDepletionTarget() throws {
    var gated = Fixture(name: "gated", weeklyUsed: 20, resetHours: 10, burn: 0,
        fiveHourUsed: 100, fiveHourResetHours: 3)
    var free = Fixture(name: "free", weeklyUsed: 70, resetHours: 150, burn: 0)
    let waiting = ranking([gated, free])
    let alone = ranking([free])
    #expect(waiting.entry(free)?.targetPointsPerHour == alone.entry(free)?.targetPointsPerHour)
    var opened = gated
    opened.fiveHourUsed = 0
    opened.resetHours = gated.resetHours! - gated.fiveHourResetHours
    #expect(ranking([opened, free]).useNextAccountID == opened.id)
    #expect(try #require(ranking([opened, free]).entry(opened)?.targetPointsPerHour) > alone.targetPointsPerHour!)
    // Measured demand can keep B productive until A's gate opens, then replan again at A's refill.
    gated.burn = 2
    free.burn = 2
    let working = ranking([gated, free])
    #expect(working.targetPointsPerHour == (gated.burn! + free.burn!))
    opened.burn = gated.burn
    free.weeklyUsed = 82
    free.resetHours = 147
    #expect(ranking([opened, free]).useNextAccountID == opened.id)
    opened.weeklyUsed = 0
    opened.resetHours = UseNextRanking.weekHours
    free.resetHours = 140
    let afterRefill = ranking([opened, free])
    let quota = 200 - Double(opened.weeklyUsed! + free.weeklyUsed!)
    #expect(try #require(afterRefill.targetPointsPerHour) * free.resetHours! <= quota)
}

@Test func unknownOtherQuotaKeepsTheCushionAndExplainsHowToResolveIt() throws {
    let personal = Fixture(name: "personal", provider: .anthropic, weeklyUsed: 98, burn: 0, useLast: true)
    let unreadable = Fixture(name: "unreadable", provider: .anthropic, weeklyUsed: nil, readState: .unavailable)
    let result = ranking([personal, unreadable], provider: .anthropic)
    #expect(result.useNextAccountID == nil)
    #expect(abs(try #require(result.entry(personal)?.reserve) - (100 - Double(personal.weeklyUsed!))) < 0.001)
    #expect(result.exclusion(unreadable) != nil)
}

@Test func accountStrategyPlansZeroBeforeAResetExpiresWithoutSkippingEarlierQuota() throws {
    let reset = Fixture(name: "reset", weeklyUsed: 50, resetHours: 100, burn: 0.1, bankedExpiryHours: [48, 48])
    let earlier = Fixture(name: "earlier", weeklyUsed: 80, resetHours: 5, burn: 0.1)
    let result = ranking([reset, earlier])
    #expect(result.useNextAccountID == earlier.id)
    let view = overview([reset])
    let next = view.useNextRanking(provider: .openAI)
    #expect(try #require(next.targetPointsPerHour) > 0.1)
    #expect(try #require(next.entry(reset)?.depleteBy) < rankNow.addingTimeInterval(48 * hour - ResetAssessment.expiringWithin))
    #expect(next.entry(reset)?.deadline == rankNow.addingTimeInterval(48 * hour))
    let reason = try #require(AccountTerms.useNextReason(next, overview: view))
    #expect(reason.contains(AccountTerms.bankedResetExpiresLegend))
    let expiry = try #require(next.entry(reset)?.bankedResetExpiresAt)
    #expect(reason.contains(AccountPaceText.when(expiry, now: rankNow)))
}

@Test func accountStrategyUsesCreditExpiryAndMeasuredSpendToPlanQuotaDepletion() throws {
    let credits = Fixture(name: "credits", weeklyUsed: 50, resetHours: 100, burn: 1)
    let other = Fixture(name: "other", weeklyUsed: 50, resetHours: 20, burn: 1)
    let capacity = UsageCreditCapacity(available: true, runwayHours: 50, expiresAt: rankNow.addingTimeInterval(10 * hour),
        observedAt: rankNow)
    let result = ranking([other, credits], evidence: UseNextEvidence(credits: [credits.id: capacity]))
    let entry = try #require(result.entry(credits))
    #expect(result.useNextAccountID == credits.id)
    #expect(entry.targetPointsPerHour == 10)
    #expect(entry.depleteBy == rankNow.addingTimeInterval(5 * hour))
    #expect(result.forecast?.creditRunwayUnknown == false)
}

@Test func accountStrategyDoesNotInventCreditRunwayWhenSpendIsUnknown() throws {
    let account = Fixture(name: "account", weeklyUsed: 50, burn: 1)
    let capacity = UsageCreditCapacity(available: true, runwayHours: nil, expiresAt: rankNow.addingTimeInterval(10 * hour),
        observedAt: rankNow)
    let result = ranking([account], evidence: UseNextEvidence(credits: [account.id: capacity]))
    #expect(result.forecast?.creditRunwayUnknown == true)
    #expect(result.forecast?.runsOutBeforeRefill == true)
    #expect(result.forecast?.coverage?.natural.runsOutBeforeRefill == true)
    #expect(result.forecast?.capacityUntilRefillPoints == 50)
    let availableAtRunOut = UsageCreditCapacity(available: true, runwayHours: nil,
        expiresAt: rankNow.addingTimeInterval(60 * hour), observedAt: rankNow)
    let uncertain = ranking([account], evidence: UseNextEvidence(credits: [account.id: availableAtRunOut]))
    let coverage = try #require(uncertain.forecast?.coverage)
    #expect(coverage.thenCredits == true)
    #expect(coverage.natural.until == rankNow.addingTimeInterval(50 * hour))
    #expect(!coverage.natural.runsOutBeforeRefill)
    var expired = capacity
    expired = UsageCreditCapacity(available: true, runwayHours: 50, expiresAt: rankNow.addingTimeInterval(-1),
        observedAt: rankNow)
    #expect(ranking([account], evidence: UseNextEvidence(credits: [account.id: expired])).forecast?.creditRunwayUnknown == false)
}

@Test func accountStrategyKeepsCreditsWorkingWhenOtherQuotaHasAShortWindowHold() throws {
    let credits = Fixture(name: "credits", weeklyUsed: 100, resetHours: 50, onCredits: true)
    let gated = Fixture(name: "gated", weeklyUsed: 60, resetHours: 20, fiveHourUsed: 100)
    let view = overview([gated, credits])
    let choice = view.useNextRanking(provider: .openAI)
    #expect(choice.useNextAccountID == credits.id)
    let reason = try #require(AccountTerms.useNextReason(choice, overview: view))
    let exclusion = try #require(choice.exclusion(gated))
    #expect(reason.contains(exclusion.label))
    #expect(reason.contains(exclusion.reason))
    let personal = Fixture(name: "personal", weeklyUsed: 98, burn: 0, useLast: true)
    #expect(ranking([gated, credits, personal]).useNextAccountID == credits.id)
    var paidGate = gated
    paidGate.onCredits = true
    #expect(ranking([paidGate]).useNextAccountID == paidGate.id)
    var empty = credits
    empty.onCredits = false
    #expect(ranking([empty]).useNextAccountID == nil)
}

// Breaks if a pace-based 5-hour hold reads as a nearly used window (#1257).
@Test func fiveHourHoldSaysWhetherTheWindowIsNearlyUsedOrThePaceWouldFinishIt() throws {
    let paced = Fixture(name: "paced", weeklyUsed: 10, resetHours: 100, burn: 1,
        fiveHourUsed: 21, fiveHourResetHours: 3.3, fiveHourBurn: 28.2)
    let full = Fixture(name: "full", weeklyUsed: 10, resetHours: 100, burn: 1, fiveHourUsed: 97)
    let result = ranking([paced, full])
    let pace = try #require(result.exclusion(paced)).reason
    let nearlyUsed = try #require(result.exclusion(full)).reason
    #expect(pace != nearlyUsed)
    #expect(pace.contains("79% left") && pace.contains("28% an hour"))
}

@Test func accountStrategyCapsTargetsAtTheKnownShortWindowAndDoesNotPromiseImpossibleDepletion() throws {
    let limited = Fixture(name: "limited", weeklyUsed: 80, resetHours: 0.5, burn: 1,
        fiveHourUsed: 95, fiveHourResetHours: 0.1, fiveHourBurn: 10)
    let result = ranking([limited])
    let entry = try #require(result.entry(limited))
    let remaining = try #require(entry.targetPointsPerHour) * 0.5
    #expect(remaining < entry.remaining)
    #expect(entry.depleteBy == nil)
}

@Test func accountStrategyProjectsPendingLaunchesAgainstShortRoomAndUsesSmallerUnmeasuredBatches() throws {
    let first = Fixture(name: "first", weeklyUsed: 50, resetHours: 10, burn: 1,
        fiveHourUsed: 90, fiveHourResetHours: 1, fiveHourBurn: 2)
    let later = Fixture(name: "later", weeklyUsed: 10, resetHours: 100, burn: 1)
    let pending = LaunchReceipt(provider: .openAI, accountID: first.id, launchedAt: rankNow.addingTimeInterval(-60))
    let observed = LaunchReceipt(provider: .openAI, accountID: later.id, launchedAt: rankNow.addingTimeInterval(-hour))
    let result = ranking([first, later], evidence: UseNextEvidence(receipts: [pending, observed]))
    #expect(result.useNextAccountID == later.id)
    let unmeasured = ranking([first, later])
    #expect(unmeasured.launchOrder.prefix(2) == [first.id, later.id])
}

@Test func accountStrategyRetainsEventDrivenCreditDeadlines() throws {
    let account = Fixture(name: "account", weeklyUsed: 50, resetHours: 100, burn: 1,
        observedAgo: 2 * hour, eventDriven: true)
    let expiry = rankNow.addingTimeInterval(10 * hour)
    let capacity = UsageCreditCapacity(available: true, runwayHours: 20, expiresAt: expiry,
        observedAt: rankNow.addingTimeInterval(-2 * hour))
    let result = ranking([account], evidence: UseNextEvidence(credits: [account.id: capacity]))
    #expect(result.entry(account)?.deadline == expiry)
}

@Test func accountStrategySpendsEarlierCreditsBeforeAdvisingABankedResetOnTheSameAccount() throws {
    let empty = Fixture(name: "empty", weeklyUsed: 100, resetHours: 100, burn: 1,
        bankedExpiryHours: [48], onCredits: true)
    let capacity = UsageCreditCapacity(available: true, runwayHours: 8,
        expiresAt: rankNow.addingTimeInterval(24 * hour), observedAt: rankNow)
    let evidence = UseNextEvidence(credits: [empty.id: capacity])
    let result = overview([empty], evidence: evidence)
    #expect(result.useNext(provider: .openAI)?.id == empty.id)
    #expect(result.useNextRanking(provider: .openAI).entry(empty)?.spendsCreditsBeforeReset == true)
    #expect(result.accounts.first?.resetAssessment?.recommended == false)
    var nearLead = empty
    nearLead.bankedExpiryHours = [ResetAssessment.expiringWithin / hour + 0.01]
    let near = ranking([nearLead], evidence: evidence)
    #expect(try #require(near.entry(nearLead)?.creditWorkloadMultiplier) < 1)
    var exhausted = empty
    exhausted.onCredits = false
    #expect(overview([exhausted]).accounts.first?.resetAssessment?.recommended == true)
}

@Test func accountStrategyPlansForCreditsBeyondTheNextRefillRatherThanWaitingForTheLastWeek() throws {
    let account = Fixture(name: "account", weeklyUsed: 30, resetHours: 100, burn: 0.7)
    let capacity = UsageCreditCapacity(available: true, runwayHours: 200,
        expiresAt: rankNow.addingTimeInterval(1_000 * hour), observedAt: rankNow)
    let result = ranking([account], evidence: UseNextEvidence(credits: [account.id: capacity]))
    let forecast = try #require(result.forecast)
    #expect(forecast.expiryNeedsMoreWork)
    #expect(try #require(result.targetPointsPerHour) > forecast.pacePerHour)
    #expect(result.entry(account)?.deadline == rankNow.addingTimeInterval(100 * hour))
}

@Test func accountStrategyHoldsOnlyTheCushionAndSpendsItWhenItIsTheLastQuota() throws {
    let personal = Fixture(name: "personal", weeklyUsed: 98, resetHours: 5, burn: 0, useLast: true)
    let other = Fixture(name: "other", weeklyUsed: 80, resetHours: 100, burn: 0)
    let together = ranking([personal, other])
    #expect(together.useNextAccountID == other.id)
    #expect(together.entry(personal)?.targetPointsPerHour == 0)
    #expect(together.entry(personal)?.depleteBy == nil)
    let empty = Fixture(name: "empty", weeklyUsed: 100, resetHours: 100)
    let lastWithQuota = ranking([personal, empty])
    #expect(lastWithQuota.useNextAccountID == personal.id)
    #expect(lastWithQuota.entry(personal)?.reserve == 0)
    #expect(lastWithQuota.entry(personal)?.depleteBy == rankNow.addingTimeInterval(5 * hour))
}

@Test func accountStrategyIncludesOtherQuotaNeededBeforeProtectedCreditsCanBeSpent() throws {
    let personal = Fixture(name: "personal", weeklyUsed: 98, resetHours: 100, burn: 1, useLast: true)
    let other = Fixture(name: "other", weeklyUsed: 50, resetHours: 100, burn: 1)
    let expiry = rankNow.addingTimeInterval(10 * hour)
    let capacity = UsageCreditCapacity(available: true, runwayHours: 20, expiresAt: expiry, observedAt: rankNow)
    let result = ranking([personal, other], evidence: UseNextEvidence(credits: [personal.id: capacity]))
    #expect(result.useNextAccountID == other.id)
    #expect(result.targetPointsPerHour == 7.2)
    #expect(result.entry(personal)?.depleteBy == nil)
    #expect(result.entry(other)?.deadline == expiry)
}

@Test func accountStrategyDoesNotDrainTheDirectorsCushionWhileOtherQuotaWaitsOnAShortGate() throws {
    let personal = Fixture(name: "personal", weeklyUsed: 98, burn: 0, useLast: true)
    let gated = Fixture(name: "gated", weeklyUsed: 50, resetHours: 100, burn: 0, fiveHourUsed: 100)
    let result = ranking([personal, gated])
    #expect(result.useNextAccountID == nil)
    #expect(abs((result.entry(personal)?.reserve ?? 0) - 2) < 0.001)
    #expect(result.nextCapacityAt == rankNow.addingTimeInterval(gated.fiveHourResetHours * hour))
}

@Test func rankingFollowsNeedRatherThanPercentLeft() {
    let soon = Fixture(name: "soon", provider: .anthropic, weeklyUsed: 60, resetHours: 10, burn: 0)
    let later = Fixture(name: "later", provider: .anthropic, weeklyUsed: 0, resetHours: 150, burn: 0)
    let result = ranking([later, soon], provider: .anthropic)
    #expect(result.entries.map(\.accountID) == [soon.id, later.id])
    #expect(result.useNextAccountID == soon.id)
}

// #848: an event-driven reading whose reset passed with no use since is assumed full and still ranks,
// over a whole window from now, behind an account that would lose measured capacity sooner.
@Test func assumedResetRanksAsAFreshWindowBehindMeasuredNeed() throws {
    let quiet = Fixture(name: "gemini-quiet", provider: .google, weeklyUsed: 40, resetHours: -2, burn: 0.1,
                        observedAgo: 22 * hour, eventDriven: true)
    let alone = ranking([quiet], provider: .google)
    let entry = try #require(alone.entry(quiet))
    #expect(alone.exclusion(quiet) == nil)
    #expect(alone.useNextAccountID == quiet.id)
    #expect(alone.launchOrder.first == quiet.id)
    #expect(entry.remaining == 100)
    #expect(entry.deadline == rankNow.addingTimeInterval(168 * hour))
    #expect(!entry.unstarted)
    #expect(entry.notes.contains(AccountTerms.assumedResetLaunch))

    let measured = Fixture(name: "gemini-measured", provider: .google, weeklyUsed: 50, resetHours: 20, burn: 0.5)
    let both = ranking([quiet, measured], provider: .google)
    #expect(both.entries.map(\.accountID) == [measured.id, quiet.id])
}

@Test func receiptsStopCountingOnceTwoLaterReadingsOrHalfAnHourPass() {
    let a = Fixture(name: "a", weeklyUsed: 40, resetHours: 100, burn: 0)
    let receipt = LaunchReceipt(provider: .openAI, accountID: a.id, launchedAt: rankNow.addingTimeInterval(-10 * 60))
    let readings = [rankNow.addingTimeInterval(-6 * 60), rankNow.addingTimeInterval(-1 * 60)]
    #expect(ranking([a], evidence: UseNextEvidence(receipts: [receipt], accountReadingTimes: [a.id: readings])).entry(a)?.pendingLaunches == 0)
    #expect(ranking([a], evidence: UseNextEvidence(receipts: [receipt], readingTimes: readings)).entry(a)?.pendingLaunches == 1)
    #expect(ranking([a], evidence: UseNextEvidence(receipts: [receipt], readingTimes: readings,
        accountReadingTimes: [a.id: []])).entry(a)?.pendingLaunches == 1)
    let old = LaunchReceipt(provider: .openAI, accountID: a.id, launchedAt: rankNow.addingTimeInterval(-31 * 60))
    #expect(ranking([a], evidence: UseNextEvidence(receipts: [old])).entry(a)?.pendingLaunches == 0)
}

@Test func oneSavedReadingNeverRetiresAReceiptEvenWhenItsObservationTimeDiffers() {
    let a = Fixture(name: "a", weeklyUsed: 40, resetHours: 100, burn: 0)
    let receipt = LaunchReceipt(provider: .openAI, accountID: a.id, launchedAt: rankNow.addingTimeInterval(-10 * 60))
    // One refresh: the provider observation (now) and the save a little earlier are the same reading.
    let evidence = UseNextEvidence(receipts: [receipt], readingTimes: [rankNow.addingTimeInterval(-9 * 60)])
    #expect(ranking([a], evidence: evidence).entry(a)?.pendingLaunches == 1)
}

// 7. Two accounts marked use-last: configuration error; use-last is ignored.
// 8. Marking a second use-last account moves the mark, with a notice.
@Test func markingASecondUseLastAccountMovesTheMark() {
    var accounts = [
        LocalProviderAccountConfiguration(id: "a", provider: .openAI, connectorKind: .codexRateLimits, displayName: "A", agentUse: .last),
        LocalProviderAccountConfiguration(id: "b", provider: .openAI, connectorKind: .codexRateLimits, displayName: "B"),
        LocalProviderAccountConfiguration(id: "c", provider: .anthropic, connectorKind: .claudeOAuthUsage, displayName: "C", agentUse: .last),
    ]
    let notice = accounts.setAgentUse("b", .last)
    #expect(accounts.map { $0.agentUse == .last } == [false, true, true])
    #expect(notice?.contains("A") == true && notice?.contains("B") == true)
    #expect(accounts.setAgentUse("b", .normal) == nil)
    #expect(accounts.map { $0.agentUse == .last } == [false, false, true])
}

// 9. Claude at 4 points left on its 5-hour window: excluded until its 5-hour reset.
@Test func claudeFiveHourGateExcludesUntilTheFiveHourReset() throws {
    let blocked = Fixture(name: "blocked", provider: .anthropic, weeklyUsed: 10, resetHours: 100, burn: 1,
                          fiveHourUsed: 96, fiveHourResetHours: 2)
    let result = ranking([blocked], provider: .anthropic)
    let exclusion = try #require(result.exclusion(blocked))
    #expect(exclusion.until == rankNow.addingTimeInterval(2 * hour))
    #expect(result.useNextAccountID == nil)
    #expect(result.nextCapacityAt == rankNow.addingTimeInterval(2 * hour))

    // Also gated when its 5-hour burn would use the rest before that window resets.
    let pressed = Fixture(name: "pressed", provider: .anthropic, weeklyUsed: 10, resetHours: 100, burn: 1,
                          fiveHourUsed: 50, fiveHourResetHours: 3, fiveHourBurn: 20)
    #expect(ranking([pressed], provider: .anthropic).exclusion(pressed) != nil)
}

// 10. All accounts stale: last list with its age; the launcher uses or refuses under the 30-minute rule.
@Test func staleListIsPublishedWithItsAgeAndSteersLaunchesOnlyWhileYoung() throws {
    let young = Fixture(name: "young", weeklyUsed: 30, resetHours: 50, burn: 0.1, observedAgo: 20 * 60)
    let fresh = ranking([young])
    #expect(fresh.basedOnStaleReadings)
    #expect(fresh.readingsObservedAt == rankNow.addingTimeInterval(-20 * 60))
    #expect(fresh.useNextAccountID == nil)
    #expect(fresh.launchOrder.first == young.id)

    var old = young
    old.observedAgo = 40 * 60
    let aged = ranking([old])
    #expect(aged.basedOnStaleReadings && !aged.entries.isEmpty)
    #expect(aged.launchOrder.isEmpty)
}

// #1078: plan quota that would refill unused first, then accounts spending usage credits, then the use-last cushion.
// 11. Provider-wide refill: recorded and excluded from burn.
@Test func providerWideRefillIsDetectedAndNeverCountsAsBurn() throws {
    func reading(_ at: Date, used: [Int], reset: Date, banked: Int = 2) -> StoredUsageSnapshot {
        let names = ["x", "y"]
        let limits = zip(names, used).map { name, used in
            UsageLimit(provider: .openAI, accountID: name, configuredAccountID: name, accountName: name, label: "Codex Weekly",
                       windowLabel: "Weekly", modelLabel: "Codex", unit: .percent, used: used, limit: 100, resetsAt: reset,
                       lastUpdatedAt: at, confidence: .observed)
        }
        let reports = names.map { StoredProviderReport(provider: .openAI, accountID: $0, configuredAccountID: $0, accountName: $0,
            generatedAt: at, resetCredits: ProviderResetCreditSummary(availableCount: banked, observedAt: at, coverage: .countOnly),
            status: .healthy, errorMessage: nil) }
        return StoredUsageSnapshot(savedAt: at, snapshot: UsageSnapshot(generatedAt: at, limits: limits), reports: reports)
    }
    let oldReset = rankNow.addingTimeInterval(72 * hour)
    let newReset = rankNow.addingTimeInterval(167 * hour)
    let readings = [
        reading(rankNow.addingTimeInterval(-2 * hour), used: [40, 50], reset: oldReset),
        reading(rankNow.addingTimeInterval(-1 * hour), used: [45, 55], reset: oldReset),
        reading(rankNow.addingTimeInterval(-0.5 * hour), used: [0, 0], reset: newReset),
        reading(rankNow, used: [2, 2], reset: newReset),
    ]
    let events = ProviderRefillDetector.events(readings: readings)
    #expect(events.count == 1)
    #expect(events.first?.detectedAt == rankNow.addingTimeInterval(-0.5 * hour))
    #expect(Set(events.first?.accountIDs ?? []) == Set(["x", "y"].map { AccountDisplayMetadata.safeID(.openAI, $0) }))

    // A banked reset spent on the accounts is not a provider-wide refill.
    var spent = readings
    spent[2] = reading(rankNow.addingTimeInterval(-0.5 * hour), used: [0, 0], reset: newReset, banked: 1)
    #expect(ProviderRefillDetector.events(readings: spent).isEmpty)

    // A third account that carries on as usual doesn't hide the other two refilling.
    var mixed = readings
    for index in [1, 2] {
        var limits = mixed[index].snapshot.limits
        limits.append(UsageLimit(provider: .openAI, accountID: "z", configuredAccountID: "z", accountName: "z", label: "Codex Weekly",
                                 windowLabel: "Weekly", modelLabel: "Codex", unit: .percent, used: 20 + index, limit: 100,
                                 resetsAt: oldReset, lastUpdatedAt: mixed[index].savedAt, confidence: .observed))
        mixed[index] = StoredUsageSnapshot(savedAt: mixed[index].savedAt,
            snapshot: UsageSnapshot(generatedAt: mixed[index].savedAt, limits: limits), reports: mixed[index].reports)
    }
    #expect(ProviderRefillDetector.events(readings: mixed).first?.accountIDs.count == 2)

    // Two logins that publish as one account are one account, not a provider-wide refill.
    #expect(ProviderRefillDetector.events(readings: readings, resolve: { _ in "openai-0" }).isEmpty)

    // Burn across the refill counts only real use: 5 points an hour before, 4 an hour after.
    let rates = MainLimitBurnRateEstimator.observedBurnRates(current: readings[3].snapshot, history: readings, now: rankNow,
                                                             minimumObservation: 0, minimumUsableIntervals: 1)
    let weekly = try #require(rates.values.first)
    #expect(weekly.unitsPerHour < 20)
}

// #1078: a refill shows only on accounts that had used quota, whatever state the others are in.
@Test func providerRefillIsDetectedAcrossAsymmetricAccountStates() {
    struct State { var used: Int; var reset: Date; var banked: ProviderResetCreditSummary? }
    func reading(_ at: Date, _ accounts: [String: State]) -> StoredUsageSnapshot {
        let names = accounts.keys.sorted()
        let limits = names.map { name in
            UsageLimit(provider: .openAI, accountID: name, configuredAccountID: name, accountName: name, label: "Codex Weekly",
                       windowLabel: "Weekly", modelLabel: "Codex", unit: .percent, used: accounts[name]!.used, limit: 100,
                       resetsAt: accounts[name]!.reset, lastUpdatedAt: at, confidence: .observed)
        }
        let reports = names.map { StoredProviderReport(provider: .openAI, accountID: $0, configuredAccountID: $0, accountName: $0,
            generatedAt: at, resetCredits: accounts[$0]!.banked, status: .healthy, errorMessage: nil) }
        return StoredUsageSnapshot(savedAt: at, snapshot: UsageSnapshot(generatedAt: at, limits: limits), reports: reports)
    }
    func banked(_ count: Int, expiries: [Date] = [], at: Date) -> ProviderResetCreditSummary {
        ProviderResetCreditSummary(availableCount: count, observedAt: at, coverage: expiries.isEmpty ? .countOnly : .complete,
                                   knownExpiries: expiries)
    }
    let before = rankNow.addingTimeInterval(-hour)
    let oldReset = rankNow.addingTimeInterval(72 * hour)
    let newReset = rankNow.addingTimeInterval(167 * hour)
    let unstartedBefore = State(used: 0, reset: before.addingTimeInterval(168 * hour), banked: banked(1, at: before))
    let unstartedAfter = State(used: 0, reset: rankNow.addingTimeInterval(168 * hour), banked: banked(1, at: rankNow))
    func ids(_ events: [ProviderRefillEvent]) -> [[String]] { events.map(\.accountIDs) }
    let x = AccountDisplayMetadata.safeID(.openAI, "x")
    let y = AccountDisplayMetadata.safeID(.openAI, "y")

    // One account used, one never started: the used one alone shows the refill. Also when it was at 0%.
    for used in [40, 100] {
        let events = ProviderRefillDetector.events(readings: [
            reading(before, ["x": State(used: used, reset: oldReset, banked: banked(2, at: before)), "y": unstartedBefore]),
            reading(rankNow, ["x": State(used: 0, reset: newReset, banked: banked(2, at: rankNow)), "y": unstartedAfter]),
        ])
        #expect(ids(events) == [[x]])
    }

    // A lone jump while another used account carries on, or with no banked count to rule out a spent reset, is not one.
    #expect(ProviderRefillDetector.events(readings: [
        reading(before, ["x": State(used: 40, reset: oldReset, banked: banked(2, at: before)),
                         "y": State(used: 20, reset: oldReset, banked: banked(2, at: before))]),
        reading(rankNow, ["x": State(used: 0, reset: newReset, banked: banked(2, at: rankNow)),
                          "y": State(used: 21, reset: oldReset, banked: banked(2, at: rankNow))]),
    ]).isEmpty)
    #expect(ProviderRefillDetector.events(readings: [
        reading(before, ["x": State(used: 40, reset: oldReset, banked: nil), "y": State(used: 0, reset: oldReset, banked: nil)]),
        reading(rankNow, ["x": State(used: 0, reset: newReset, banked: nil), "y": State(used: 0, reset: oldReset, banked: nil)]),
    ]).isEmpty)

    // Readings hours apart still place the refill between them.
    let overnight = rankNow.addingTimeInterval(-8 * hour)
    #expect(ids(ProviderRefillDetector.events(readings: [
        reading(overnight, ["x": State(used: 40, reset: oldReset, banked: banked(2, at: overnight)),
                            "y": State(used: 60, reset: oldReset, banked: banked(2, at: overnight))]),
        reading(rankNow, ["x": State(used: 0, reset: newReset, banked: banked(2, at: rankNow)),
                          "y": State(used: 0, reset: newReset, banked: banked(2, at: rankNow))]),
    ])) == [[x, y].sorted()])

    // A banked reset granted, or one that expired between the readings, is not a spent reset.
    let expiry = rankNow.addingTimeInterval(-0.5 * hour)
    #expect(ids(ProviderRefillDetector.events(readings: [
        reading(before, ["x": State(used: 40, reset: oldReset, banked: banked(1, at: before)),
                         "y": State(used: 60, reset: oldReset, banked: banked(2, expiries: [expiry, newReset], at: before))]),
        reading(rankNow, ["x": State(used: 0, reset: newReset, banked: banked(2, at: rankNow)),
                          "y": State(used: 0, reset: newReset, banked: banked(1, expiries: [newReset], at: rankNow))]),
    ])) == [[x, y].sorted()])
}

// 12–15. OpenAI reset prompts: one plain line only when clearly worth it; value and reasoning in the detail view.
@Test func openAIResetPromptsAppearOnlyWhenClearlyWorthIt() throws {
    func assessment(_ fixture: Fixture) throws -> ResetAssessment {
        try #require(overview([fixture]).accounts.first?.resetAssessment)
    }
    let emptyEarly = try assessment(Fixture(name: "empty", weeklyUsed: 100, resetHours: 4.7 * 24, bankedExpiryHours: [200]))
    #expect(emptyEarly.trigger == .outOfQuota)
    #expect(abs((emptyEarly.value ?? 0) - 67.1) < 0.2)
    #expect(emptyEarly.prompt?.contains("empty") == true)

    let emptyLate = try assessment(Fixture(name: "late", weeklyUsed: 100, resetHours: 0.3 * 24, bankedExpiryHours: [200]))
    #expect(abs((emptyLate.value ?? 0) - 4.3) < 0.2)
    #expect(emptyLate.prompt == nil && !emptyLate.detail.isEmpty)

    let expiring = try assessment(Fixture(name: "expiring", weeklyUsed: 30, resetHours: 5.7 * 24, bankedExpiryHours: [0.5, 200]))
    #expect(expiring.trigger == .expiring)
    #expect(abs((expiring.value ?? 0) - 11.4) < 0.2)
    #expect(expiring.recommended && !expiring.notYetApplicable)

    let lapsing = try assessment(Fixture(name: "lapsing", weeklyUsed: 30, resetHours: 0.6 * 24, bankedExpiryHours: [0.5]))
    #expect(abs((lapsing.value ?? 0) + 61.4) < 0.2)
    #expect(lapsing.prompt == nil)
}

// 16 (amended by Q64). Claude resets are full weekly refills; a grant of another kind is flagged, not valued.
@Test func claudeGrantOfAnotherKindIsFlaggedInsteadOfValued() throws {
    func grants(_ clears: String) -> Data {
        Data("""
        {"cedar_ember":{"eligible":true,"grants":[{"id":"g1","resets_total":1,"resets_left":1,
        "ends_at":"2026-10-22T16:00:00Z","clears":[\(clears)]}]}}
        """.utf8)
    }
    let observed = ISO8601DateFormatter().date(from: "2026-10-08T00:00:00Z")!
    #expect(ClaudeResetCreditParser.summary(from: grants("\"seven_day\",\"five_hour\""), observedAt: observed)?.unrecognizedKindCount == 0)
    #expect(ClaudeResetCreditParser.summary(from: grants(""), observedAt: observed)?.unrecognizedKindCount == 1)
    #expect(ClaudeResetCreditParser.summary(from: grants("\"five_hour\""), observedAt: observed)?.unrecognizedKindCount == 1)
    // A model's weekly window alone is not the general weekly refill.
    #expect(ClaudeResetCreditParser.summary(from: grants("\"seven_day_opus\""), observedAt: observed)?.unrecognizedKindCount == 1)

    let flagged = Fixture(name: "flagged", provider: .anthropic, weeklyUsed: 100, resetHours: 100, bankedExpiryHours: [200],
                          unrecognizedResets: 1)
    let assessment = try #require(overview([flagged]).accounts.first?.resetAssessment)
    #expect(assessment.unrecognizedKind && assessment.value == nil && assessment.prompt == nil)
}

// Claude reset value: what the account can still spend before its fixed refill.
@Test func claudeExpiringResetIsValuedByWhatCanStillBeSpent() throws {
    let hours = 93 / ResetAssessment.claudeDefaultRate
    let account = Fixture(name: "claude", provider: .anthropic, weeklyUsed: 30, resetHours: hours, bankedExpiryHours: [0.5])
    let assessment = try #require(overview([account]).accounts.first?.resetAssessment)
    #expect(assessment.trigger == .expiring)
    #expect(abs((assessment.value ?? 0) - 23) < 0.2)
    #expect(assessment.recommended)
}

// 17. gpt-reserve at 0 while the Codex window is at 50%: the account stays ranked, gated only for that model.
@Test func emptyModelWindowLeavesTheAccountRanked() throws {
    let account = Fixture(name: "reserve", weeklyUsed: 50, resetHours: 100, burn: 0.1, modelWindow: ("gpt-reserve", 100))
    let result = ranking([account])
    let entry = try #require(result.entry(account))
    #expect(entry.remaining == 50)
    #expect(entry.notes.contains { $0.contains("gpt-reserve") })
    #expect(result.useNextAccountID == account.id)
}

// 18. Unknown expiry: no trigger B.
@Test func unknownExpiryNeverTriggersTheExpiringPrompt() throws {
    let account = Fixture(name: "unknown", weeklyUsed: 30, resetHours: 100, bankedExpiryHours: [10], bankedCountOnly: true)
    let assessment = try #require(overview([account]).accounts.first?.resetAssessment)
    #expect(assessment.trigger == .notNeeded && assessment.prompt == nil)
}

// 19. Nothing rankable: Use next "none", with the next capacity time.
@Test func nothingRankablePublishesTheNextCapacityTime() {
    let first = Fixture(name: "first", weeklyUsed: 100, resetHours: 30)
    let second = Fixture(name: "second", weeklyUsed: 100, resetHours: 10)
    let result = ranking([first, second])
    #expect(result.useNextAccountID == nil && result.entries.isEmpty)
    #expect(result.nextCapacityAt == rankNow.addingTimeInterval(10 * hour))
}

@Test(arguments: [0, 1, 104])
func receiptCountsCannotChangeTheUseLastCushion(_ count: Int) throws {
    let other = Fixture(name: "agents", weeklyUsed: 10, resetHours: 80, burn: 1)
    let personal = Fixture(name: "personal", weeklyUsed: 10, resetHours: 100, burn: 0.6, useLast: true)
    let receipts = [other] + Array(repeating: personal, count: count)
    let evidence = UseNextEvidence(receipts: receipts.map {
        LaunchReceipt(provider: .openAI, accountID: $0.id, launchedAt: rankNow.addingTimeInterval(-hour))
    })
    let entry = try #require(ranking([other, personal], evidence: evidence).entry(personal))
    #expect(abs(try #require(entry.reserve) - 60) < 0.01)
}

@Test func aQuietDayCannotEraseTheWeekToDateCushion() throws {
    let personal = Fixture(name: "personal", weeklyUsed: 40, resetHours: 96, burn: 0, useLast: true)
    let other = Fixture(name: "agents", weeklyUsed: 5, resetHours: 120, burn: 0)
    let entry = try #require(ranking([personal, other]).entry(personal))
    let elapsed = UseNextRanking.weekHours - 96
    #expect(abs(try #require(entry.reserve) - 40.0 / elapsed * 96) < 0.001)
    #expect(entry.canLaunch)
}

@Test func missingPaceHoldsTheBalanceWhileMeasuredZeroHoldsTheFloor() throws {
    var personal = Fixture(name: "personal", weeklyUsed: 0, resetHours: nil, useLast: true)
    let other = Fixture(name: "agents", weeklyUsed: 10, resetHours: 80, burn: 1)
    let unread = try #require(ranking([personal, other]).entry(personal))
    #expect(unread.reserve == 100)
    #expect(!unread.canLaunch)

    personal.burn = 0
    let measured = try #require(ranking([personal, other]).entry(personal))
    #expect(measured.reserve == UseNextRanking.useLastFloor)
    #expect(measured.canLaunch)
}

@Test func anEarlierResetSpendsRealSurplusButProjectedPicksStopAtTheCushion() throws {
    let personal = Fixture(name: "personal", weeklyUsed: 25, resetHours: 8, burn: 3.125, useLast: true)
    var other = Fixture(name: "agents", weeklyUsed: 25, resetHours: 80, burn: 25.0 / 24)
    let receipt = LaunchReceipt(provider: .openAI, accountID: other.id, launchedAt: rankNow.addingTimeInterval(-hour))
    let evidence = UseNextEvidence(receipts: [receipt])

    let result = ranking([other, personal], evidence: evidence)
    #expect(result.entry(personal)?.reserve == 25)
    let surplusPicks = [personal.id, personal.id]
    #expect(result.launchOrder.prefix(surplusPicks.count + 1).elementsEqual(surplusPicks + [other.id]))
    #expect(result.launchOrder.dropFirst(surplusPicks.count).allSatisfy { $0 == other.id })

    other.fiveHourUsed = 100
    #expect(ranking([other, personal], evidence: evidence).launchOrder == surplusPicks)
}

@Test func providerRoomNamesSpareOnPaceAndShortAndOrdersSoonerRoomFirst() throws {
    let later = Fixture(name: "later", weeklyUsed: 10, resetHours: 100, burn: 0.1)
    let sooner = Fixture(name: "sooner", provider: .google, weeklyUsed: 50, resetHours: 30, burn: 0.2)
    let short = Fixture(name: "short", provider: .anthropic, weeklyUsed: 90, resetHours: 100, burn: 1)
    let rooms = overview([short, sooner, later]).providerRooms(now: rankNow)
    #expect(rooms.map(\.provider) == [.google, .openAI, .anthropic])
    #expect(rooms.map(\.state) == [.spare, .spare, .short])
    #expect(rooms.last?.runsOutAt != nil)
}

// 14 unused of 137 left read as "only 10% left, conserve" to every model tested; it is on pace, not scarce.
@Test func providerUsingMostOfItsQuotaIsOnPaceNotSpare() throws {
    let busy = Fixture(name: "busy", provider: .anthropic, weeklyUsed: 30, resetHours: 100, burn: 0.62)
    let room = try #require(overview([busy]).providerRooms(now: rankNow).first)
    #expect(room.state == .onPace)
    #expect(room.line.contains("on pace"))
}

@Test func providerRoomNeverCountsABankedResetAsRoom() {
    let used = Fixture(name: "used", provider: .anthropic, weeklyUsed: 100, resetHours: 100, burn: 0, bankedExpiryHours: [20])
    let room = overview([used]).providerRooms(now: rankNow)[0]
    #expect(room.state != .spare)
    #expect(room.bankedResetExpiresAt == rankNow.addingTimeInterval(20 * hour))
    #expect(room.line.contains("only the Director applies it"))
}

// #1241: a measured pace with unmeasured credit spend names that reason and still reports this week's room.
@Test func unknownOutlookFromUnmeasuredCreditsSaysWhyAndKeepsTheNearTermRoom() throws {
    let account = Fixture(name: "credited", weeklyUsed: 18, resetHours: 101, burn: 0.67)
    let credits = UseNextEvidence(credits: [account.id: UsageCreditCapacity(available: true, runwayHours: nil,
        expiresAt: rankNow.addingTimeInterval(23 * 24 * hour), observedAt: rankNow)])
    let room = try #require(overview([account], evidence: credits).providerRooms(now: rankNow).first)
    #expect(room.state == .unknown && room.unknownReason == .creditSpendUnmeasured)
    let points = try #require(room.refillsUnusedPoints)
    #expect(points >= 1 && room.line.contains("\(Int(points))"))
    let plain = try #require(overview([account]).providerRooms(now: rankNow).first)
    #expect(plain.state != .unknown && plain.unknownReason == nil)
}

// #1311: plan quota's end is known even when the credits after it aren't measured.
@Test func unmeasuredCreditsKeepThePlanQuotaRunOutOnEverySurface() throws {
    let account = Fixture(name: "credited", weeklyUsed: 50, resetHours: 100, burn: 1)
    let credits = UseNextEvidence(credits: [account.id: UsageCreditCapacity(available: true, runwayHours: nil,
        expiresAt: rankNow.addingTimeInterval(200 * hour), observedAt: rankNow)])
    let view = overview([account], evidence: credits)
    let runOut = rankNow.addingTimeInterval(50 * hour)
    let outlook = AccountTerms.coverageOutlook(view.paceForecast(provider: .openAI), now: rankNow)
    #expect(outlook.compact.contains(AccountPaceText.approximately(runOut, now: rankNow)) && outlook.compact.contains("credits"))
    #expect(outlook.tone == .secondary)
    #expect(view.providersRunningShort.isEmpty)
    for compact in [true, false] {
        let headline = view.providerHeadline(compact: compact)
        #expect(headline.contains("credits") && !headline.localizedCaseInsensitiveContains("unknown"))
    }
    let room = try #require(view.providerRooms(now: rankNow).first)
    #expect(room.state == .unknown && room.runsOutAt == nil)
    #expect(room.line.contains(ContextPanelDateFormatting.accountReset(runOut, compact: true)))
    // The same account without credits is a real run-out.
    #expect(overview([account]).providersRunningShort == [.openAI])
}

@Test func quotaNoteSignatureMovesOnlyWithAStateChangeAndItsBriefStandsAlone() throws {
    let roomy = Fixture(name: "roomy", weeklyUsed: 10, resetHours: 100, burn: 0.1)
    let drifted = Fixture(name: "roomy", weeklyUsed: 12, resetHours: 99, burn: 0.1)
    let drained = Fixture(name: "roomy", weeklyUsed: 90, resetHours: 100, burn: 1)
    let note = overview([roomy]).quotaNote(now: rankNow)
    #expect(overview([drifted]).quotaNote(now: rankNow).signature == note.signature)
    #expect(overview([drained]).quotaNote(now: rankNow).signature != note.signature)
    #expect(note.brief.contains("OpenAI spare until") && note.brief.contains("never invent work"))
    #expect(note.full.hasPrefix(QuotaNote.guardLine) && note.full.contains("prepare options for the Director"))
}

@Test func cyberUseNextRanksOnlyAccountsWithCyberAccess() {
    let sooner = Fixture(name: "sooner", weeklyUsed: 10, resetHours: 20, cyberAccess: false)
    let later = Fixture(name: "later", weeklyUsed: 10, resetHours: 60, cyberAccess: true)
    let unknown = Fixture(name: "unknown", weeklyUsed: 10, resetHours: 40)
    let view = overview([sooner, later, unknown])
    #expect(view.useNextRanking(provider: .openAI).useNextAccountID == sooner.id)
    #expect(view.cyberUseNextRanking(provider: .openAI)?.useNextAccountID == later.id)
    #expect(overview([sooner, unknown]).cyberUseNextRanking(provider: .openAI) == nil)
}

// #1226: a Never account is never picked, keeps its quota in the forecast, and returns when set back.
@Test func neverForAgentsAccountIsSkippedButStillCountsInTheForecast() throws {
    var sooner = Fixture(name: "sooner", weeklyUsed: 10, resetHours: 20, burn: 0.5)
    let later = Fixture(name: "later", weeklyUsed: 10, resetHours: 60, burn: 0.5)
    let normal = ranking([sooner, later])
    sooner.neverForAgents = true
    let skipped = ranking([sooner, later])
    #expect(normal.useNextAccountID == sooner.id)
    #expect(skipped.useNextAccountID == later.id && !skipped.launchOrder.contains(sooner.id))
    let entry = try #require(skipped.entries.first { $0.accountID == sooner.id })
    #expect(!entry.canLaunch && entry.reason.hasPrefix(AccountTerms.notForAgents))
    #expect(normal.forecast?.coverage != nil && skipped.forecast?.coverage == normal.forecast?.coverage)
    sooner.neverForAgents = false
    #expect(ranking([sooner, later]).useNextAccountID == sooner.id)
}

// #1226: a Never account's own state never steers agents: not their next capacity, targets, notes or the Last hold.
@Test func neverForAgentsAccountDoesNotSteerAgentAccounts() throws {
    let normalEmpty = Fixture(name: "normal", weeklyUsed: 100, resetHours: 48)
    let neverEmpty = Fixture(name: "never", weeklyUsed: 100, resetHours: 2, neverForAgents: true)
    let waiting = ranking([normalEmpty, neverEmpty])
    #expect(waiting.useNextAccountID == nil)
    #expect(waiting.nextCapacityAt == rankNow.addingTimeInterval(48 * hour))
    #expect(!waiting.excluded.contains { $0.accountID == neverEmpty.id })

    let agent = Fixture(name: "agent", weeklyUsed: 60, resetHours: 100, burn: 0.4)
    let busyNever = Fixture(name: "busy", weeklyUsed: 10, resetHours: 50, burn: 1.5, neverForAgents: true)
    let target = { (fixtures: [Fixture]) in ranking(fixtures).entries.first { $0.accountID == agent.id }?.targetPointsPerHour }
    #expect(target([agent, busyNever]) != nil && target([agent, busyNever]) == target([agent]))

    let claudeAgent = Fixture(name: "claude-agent", provider: .anthropic, weeklyUsed: 20, resetHours: 100, burn: 0.5)
    let claudeNever = Fixture(name: "claude-never", provider: .anthropic, weeklyUsed: 20, resetHours: 100, burn: 0.5, neverForAgents: true)
    let claude = ranking([claudeAgent, claudeNever], provider: .anthropic)
    #expect(claude.entries.first { $0.accountID == claudeNever.id }?.reason == AccountTerms.notForAgents + ".")

    let last = Fixture(name: "last", weeklyUsed: 50, resetHours: 100, useLast: true)
    let otherNever = Fixture(name: "other-never", weeklyUsed: 10, resetHours: 100, neverForAgents: true)
    #expect(ranking([last, otherNever]).useNextAccountID == last.id)
}

@Test func manySmallLaunchesCannotEraseTheDirectorsCushionOnAnySharedSurface() throws {
    let personal = Fixture(name: "personal", provider: .anthropic, weeklyUsed: 90, resetHours: 24.5, burn: 0.68, useLast: true)
    let other = Fixture(name: "agents", provider: .anthropic, weeklyUsed: 20, resetHours: 101, burn: 0.25)
    let fixtures = [personal, other]
    let receipts = fixtures.flatMap { fixture in
        (1...(fixture.useLast ? 104 : 5)).map { index in
            LaunchReceipt(provider: fixture.provider, accountID: fixture.id,
                launchedAt: rankNow.addingTimeInterval(-hour - Double(index)))
        }
    }
    let evidence = UseNextEvidence(receipts: receipts)
    let app = overview(fixtures, evidence: evidence)
    let stored = StoredUsageSnapshot(savedAt: rankNow,
        snapshot: UsageSnapshot(generatedAt: rankNow, limits: fixtures.flatMap { $0.limits(now: rankNow) }),
        reports: fixtures.map { $0.report(now: rankNow) })
    let configuration = AccountConfigurationDocument(updatedAt: rankNow, accounts: fixtures.map {
        LocalProviderAccountConfiguration(id: $0.name, provider: .anthropic, connectorKind: .claudeOAuthUsage,
            displayName: $0.name, agentUse: $0.useLast ? .last : nil)
    })
    let history = [3.0, 1.5].map { hoursAgo in
        let date = rankNow.addingTimeInterval(-hoursAgo * hour)
        let earlier = fixtures.map { fixture in
            var reading = fixture
            reading.resetHours = fixture.resetHours.map { $0 + hoursAgo }
            reading.weeklyUsed = fixture.weeklyUsed.map { $0 - (fixture.useLast ? Int((hoursAgo * 0.68).rounded()) : 1) }
            return reading
        }
        return StoredUsageSnapshot(savedAt: date,
            snapshot: UsageSnapshot(generatedAt: date, limits: earlier.flatMap { $0.limits(now: date) }),
            reports: earlier.map { $0.report(now: date) })
    }
    let agent = AgentAccountSnapshot(configuration: configuration, stored: stored, history: history + [stored],
        now: rankNow, receipts: receipts)
    let widget = WidgetSnapshot(state: .ready, generatedAt: rankNow,
        limits: stored.snapshot.limits, reports: stored.reports, status: .healthy, message: "",
        accountDisplayMetadata: app.accounts.map(\.metadata),
        accountBurnRates: Dictionary(uniqueKeysWithValues: fixtures.map { ($0.name, $0.rates(now: rankNow)) }),
        launchEvidence: evidence).accountOverview(now: rankNow, widgetsOnly: true)

    #expect(agent.answers.useNext.first?.accountID == other.id)
    #expect(widget.widgetPicks.first?.account?.id == other.id)
    #expect(widget.widgetPicks.first?.isRecommendation == true)
    let rankings = [app.useNextRanking(provider: .anthropic), widget.useNextRanking(provider: .anthropic),
                    try #require(agent.ranking.first { $0.provider == .anthropic })]
    for result in rankings {
        let held = try #require(result.entry(personal))
        #expect(!held.burnEstimated)
        #expect(abs(try #require(held.reserve) - 10) < 0.001)
        #expect(held.availablePoints == 0)
        #expect(held.targetPointsPerHour == 0)
        #expect(!held.canLaunch)
        #expect(result.useNextAccountID == other.id)
        #expect(!result.launchOrder.contains(personal.id))
    }
}

@Test func deadlinesWithinAnHourTieAndPreferTheLargerAllowance() {
    let used = Fixture(name: "used", weeklyUsed: 50, resetHours: 100)
    let full = Fixture(name: "full", weeklyUsed: 1, resetHours: 100.3)
    #expect(ranking([used, full]).useNextAccountID == full.id)
    let later = Fixture(name: "later", weeklyUsed: 1, resetHours: 102)
    #expect(ranking([used, later]).useNextAccountID == used.id)
}

// #1003: the cushion is planned personal use before the reset, so it tapers toward the floor instead of being held.
@Test func launchReceiptStoreReadsOnlyWellFormedRecentReceipts() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: LaunchReceiptStore.directoryName)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let id = AccountDisplayMetadata.safeID(.openAI, "a")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(LaunchReceipt(provider: .openAI, accountID: id, launchedAt: rankNow.addingTimeInterval(-60)))
        .write(to: directory.appending(path: "recent.json"))
    try encoder.encode(LaunchReceipt(provider: .openAI, accountID: id, launchedAt: rankNow.addingTimeInterval(-2 * LaunchReceiptStore.lookback)))
        .write(to: directory.appending(path: "old.json"))
    try encoder.encode(LaunchReceipt(provider: .anthropic, accountID: id, launchedAt: rankNow))
        .write(to: directory.appending(path: "wrong-provider.json"))
    try Data("not json".utf8).write(to: directory.appending(path: "broken.json"))
    let loaded = LaunchReceiptStore.load(rootDirectory: root, now: rankNow)
    #expect(loaded.map(\.accountID) == [id])
    #expect(loaded.map(\.launchedAt) == [rankNow.addingTimeInterval(-60)])
    #expect(loaded.first?.receiptID != nil)
    #expect(LaunchReceiptStore.load(rootDirectory: root, now: rankNow).map(\.receiptID) == loaded.map(\.receiptID))
    #expect(LaunchReceiptStore.load(rootDirectory: root.appending(path: "missing"), now: rankNow).isEmpty)
}

// #1234: agents see an account set to For agents: Never exactly as if it didn't exist.
@Test func agentSnapshotLeavesOutNeverAccounts() throws {
    let agent = Fixture(name: "agent-account", weeklyUsed: 40, resetHours: 100, burn: 0.3)
    let never = Fixture(name: "never-account", weeklyUsed: 5, resetHours: 20, burn: 0.2, neverForAgents: true)
    func snapshot(_ fixtures: [Fixture]) -> AgentAccountSnapshot {
        let configuration = AccountConfigurationDocument(updatedAt: rankNow, accounts: fixtures.map {
            LocalProviderAccountConfiguration(id: $0.name, provider: .openAI, connectorKind: .codexRateLimits, displayName: $0.name,
                                              authPath: "/not/read/\($0.name)", agentUse: $0.neverForAgents ? .never : nil)
        })
        let stored = StoredUsageSnapshot(savedAt: rankNow,
            snapshot: UsageSnapshot(generatedAt: rankNow, limits: fixtures.flatMap { $0.limits(now: rankNow) }),
            reports: fixtures.map { $0.report(now: rankNow) })
        return AgentAccountSnapshot(configuration: configuration, stored: stored, history: [], now: rankNow)
    }
    let withNever = snapshot([agent, never])
    #expect(!withNever.accounts.contains { $0.id == never.id })
    #expect(!withNever.ranking.flatMap(\.entries).contains { $0.accountID == never.id })
    #expect(!withNever.ranking.flatMap(\.excluded).contains { $0.accountID == never.id })
    let alone = snapshot([agent])
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    encoder.dateEncodingStrategy = .iso8601
    #expect(try encoder.encode(withNever.answers) == encoder.encode(alone.answers))
}

@Test func agentSnapshotPublishesTheRankingAndAnswersWithItsFirstEntry() throws {
    let a = Fixture(name: "agent-account", weeklyUsed: 40, resetHours: 100, burn: 0)
    let b = Fixture(name: "personal-account", weeklyUsed: 99, resetHours: 80, useLast: true, bankedExpiryHours: [200])
    let configuration = AccountConfigurationDocument(updatedAt: rankNow, accounts: [a, b].map {
        LocalProviderAccountConfiguration(id: $0.name, provider: .openAI, connectorKind: .codexRateLimits, displayName: $0.name,
                                          authPath: "/not/read/\($0.name)", agentUse: $0.useLast ? .last : nil)
    })
    let stored = StoredUsageSnapshot(savedAt: rankNow,
        snapshot: UsageSnapshot(generatedAt: rankNow, limits: [a, b].flatMap { $0.limits(now: rankNow) }),
        reports: [a, b].map { $0.report(now: rankNow) })
    let receipt = LaunchReceipt(provider: .openAI, accountID: a.id, launchedAt: rankNow.addingTimeInterval(-60))
    let pending = AgentAccountSnapshot(configuration: configuration, stored: stored, history: [], now: rankNow, receipts: [receipt])
    #expect(pending.ranking.first?.entry(a)?.pendingLaunches == 1)
    #expect(pending.answers.useNext.first?.accountID == a.id)
    let snapshot = AgentAccountSnapshot(configuration: configuration, stored: stored, history: [], now: rankNow)
    let openAI = try #require(snapshot.ranking.first { $0.provider == .openAI })
    #expect(snapshot.answers.useNext.first?.accountID == openAI.useNextAccountID)
    #expect(snapshot.resetPrompts.isEmpty)
    #expect(snapshot.configurationErrors.isEmpty)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let json = try #require(try JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any])
    let answers = try #require(json["answers"] as? [String: Any])
    let recommendations = try #require(answers["useNext"] as? [[String: Any]])
    let recommendation = try #require(recommendations.first)
    #expect(recommendation["accountID"] as? String == a.id)
    let reason = try #require(recommendation["reason"] as? String)
    let reset = try #require(a.limits(now: rankNow).first?.resetsAt)
    #expect(reason.hasPrefix(a.name + " "))
    let remaining = try #require(openAI.entry(a)?.remaining)
    #expect(reason.contains(AccountNumbers.percentWithSign(remaining / 100)))
    #expect(reason.contains(AccountPaceText.when(reset, now: rankNow)))
    #expect(reason.contains(b.name))
    #expect(reason.contains(AccountTerms.useLast.lowercased()))
    let multiline = reason.contains(where: \.isNewline)
    #expect(!multiline)
    #expect(json["ranking"] is [Any] && json["resetPrompts"] is [Any] && json["providerRefills"] is [Any])
}

// #794, #1079: in a slow week an empty account alone is not a reason to apply its reset.
@Test(arguments: [Provider.openAI, .anthropic])
func resetWaitsForEveryProviderAccountIncludingUseLast(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let personal = Fixture(name: "personal", provider: provider, weeklyUsed: 99, useLast: true)
    let result = overview([empty, personal])
    let assessment = try #require(result.accounts.first { $0.id == empty.id }?.resetAssessment)
    #expect(assessment.trigger == .notNeeded)
    #expect(assessment.prompt == nil)
}

@Test(arguments: [Provider.openAI, .anthropic])
func emptyProviderPromptsForOneSoonestExpiringWorthwhileReset(_ provider: Provider) throws {
    let later = Fixture(name: "later", provider: provider, weeklyUsed: 100, bankedExpiryHours: [300])
    let soon = Fixture(name: "soon", provider: provider, weeklyUsed: 100, useLast: true, bankedExpiryHours: [200, 400])
    let noReset = Fixture(name: "no-reset", provider: provider, weeklyUsed: 100)
    let otherProvider = Fixture(name: "other", provider: provider == .openAI ? .anthropic : .openAI)
    for fixtures in [[later, soon, noReset, otherProvider], [soon, later, noReset, otherProvider]] {
        let result = overview(fixtures)
        let prompts = result.accounts.compactMap(\.resetAssessment).filter(\.recommended)
        #expect(prompts.map(\.accountID) == [soon.id])
        #expect(prompts.first?.trigger == .outOfQuota)
        #expect(prompts.first?.expiresAt == rankNow.addingTimeInterval(200 * hour))
        #expect(result.accounts.first { $0.id == soon.id }?.bankedAdvice?.title == prompts.first?.title)
    }
}

@Test func resetExpiryHeadsUpPreservesTheDirectorsWholeCushion() throws {
    let personal = Fixture(name: "personal", weeklyUsed: 58, resetHours: 150, burn: 0.5,
                           useLast: true, bankedExpiryHours: [23.63, 180, 200, 240])
    let work = Fixture(name: "work", weeklyUsed: 59, resetHours: 120, bankedExpiryHours: [50, 180, 240])
    let panel = overview([personal, work])
    let order = panel.useNextRanking(provider: .openAI)
    #expect(order.useNextAccountID == work.id)
    let held = try #require(order.entry(personal))
    #expect(held.reserve == held.remaining && held.targetPointsPerHour == 0)
    let advice = try #require(panel.accounts.first { $0.id == personal.id }?.resetAssessment)
    #expect(!advice.recommended && advice.prompt == nil)
    let expiry = try #require(advice.expiresAt)
    let reminder = try #require(advice.noticeLine)
    #expect(reminder.contains(personal.name) && reminder.contains(ContextPanelDateFormatting.resetDeadline(expiry)))
    #expect(advice.useFirstPrompt == nil)
}

@Test(arguments: [Provider.openAI, .anthropic])
func resetExpiryWarnsBeforeItRecommendsRedeeming(_ provider: Provider) throws {
    let expiryBoundary = ResetAssessment.expiringWithin / hour
    let lastChance = ResetAssessment.lastChanceInterval / hour
    for hoursLeft in [expiryBoundary + 0.01, expiryBoundary, lastChance + 0.01, lastChance] {
        let expiring = Fixture(name: "expiring", provider: provider, weeklyUsed: 60, bankedExpiryHours: [hoursLeft])
        let usable = Fixture(name: "usable", provider: provider, weeklyUsed: 0)
        let result = overview([expiring, usable])
        let assessment = try #require(result.accounts.first { $0.id == expiring.id }?.resetAssessment)
        #expect(assessment.trigger == .expiring)
        #expect((assessment.noticeLine != nil) == (hoursLeft <= expiryBoundary))
        #expect(assessment.recommended == (hoursLeft <= lastChance))
        #expect(assessment.useFirstPrompt == nil)
        let target = try #require(result.useNextRanking(provider: provider).targetPointsPerHour)
        let quota = [expiring, usable].reduce(0.0) { $0 + 100 - Double($1.weeklyUsed!) }
        #expect(target * hoursLeft <= quota)
    }
}

@Test(arguments: [Provider.openAI, .anthropic])
func emptyAccountCanRedeemBeforeItsExpiringResetLosesValue(_ provider: Provider) throws {
    let usable = Fixture(name: "usable", provider: provider, weeklyUsed: 0)
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, resetHours: 36, burn: 0.5,
                        bankedExpiryHours: [24])
    let panel = overview([empty, usable])
    #expect(panel.useNextRanking(provider: provider).forecast?.requiresBankedReset == false)
    let advice = try #require(panel.accounts.first { $0.id == empty.id }?.resetAssessment)
    #expect(advice.prompt != nil)
}

@Test(arguments: [Provider.openAI, .anthropic])
func hiddenAccountQuotaStillHoldsWidgetResetPrompt(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let hidden = Fixture(name: "hidden", provider: provider, weeklyUsed: 50, useLast: true, showInWidgets: false)
    let result = overview([empty, hidden], widgetsOnly: true)
    #expect(result.accounts.map(\.id) == [empty.id])
    #expect(result.accounts.first?.resetAssessment?.prompt == nil)
}

@Test(arguments: [Provider.openAI, .anthropic])
func disabledAndUnconfiguredAccountsDoNotHoldResetPrompt(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let disabled = Fixture(name: "disabled", provider: provider, isEnabled: false)
    let unconfigured = Fixture(name: "unconfigured", provider: provider, sourceConfigured: false)
    let assessment = try #require(overview([empty, disabled, unconfigured]).accounts.first?.resetAssessment)
    #expect(assessment.trigger == .outOfQuota && assessment.recommended)
}

@Test(arguments: [Provider.openAI, .anthropic])
func unknownOrStaleQuotaDoesNotProveProviderEmpty(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let unknown = Fixture(name: "unknown", provider: provider, weeklyUsed: nil)
    let stale = Fixture(name: "stale", provider: provider, weeklyUsed: 100, observedAgo: 3_600)
    for sibling in [unknown, stale] {
        let assessment = try #require(overview([empty, sibling]).accounts.first?.resetAssessment)
        #expect(assessment.trigger == .notNeeded && assessment.prompt == nil)
    }
}

@Test(arguments: [Provider.openAI, .anthropic])
func soonestResetThatIsNotWorthApplyingDoesNotHideWorthwhileReset(_ provider: Provider) throws {
    let lowValue = Fixture(name: "low-value", provider: provider, weeklyUsed: 100, resetHours: 1, bankedExpiryHours: [100])
    let worthwhile = Fixture(name: "worthwhile", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let assessments = overview([lowValue, worthwhile]).accounts.compactMap(\.resetAssessment)
    #expect(assessments.filter(\.recommended).map(\.accountID) == [worthwhile.id])
}

@Test(arguments: [Provider.openAI, .anthropic])
func agentSnapshotAndPanelShareProviderResetPrompts(_ provider: Provider) throws {
    let first = Fixture(name: "first", provider: provider, weeklyUsed: 100, bankedExpiryHours: [300])
    for (used, expiryHours, expectsNotice) in [(100, 200.0, true), (99, 200.0, false), (58, 23.63, true)] {
        let second = Fixture(name: "second", provider: provider, weeklyUsed: used, useLast: true, bankedExpiryHours: [expiryHours])
        let fixtures = [first, second]
        let configuration = AccountConfigurationDocument(updatedAt: rankNow, accounts: fixtures.map {
            LocalProviderAccountConfiguration(id: $0.name, provider: provider,
                connectorKind: provider == .openAI ? .codexRateLimits : .claudeOAuthUsage, displayName: $0.name,
                authPath: "/not/read/\($0.name)", agentUse: $0.useLast ? .last : nil)
        })
        let stored = StoredUsageSnapshot(savedAt: rankNow,
            snapshot: UsageSnapshot(generatedAt: rankNow, limits: fixtures.flatMap { $0.limits(now: rankNow) }),
            reports: fixtures.map { $0.report(now: rankNow) })
        let snapshot = AgentAccountSnapshot(configuration: configuration, stored: stored, history: [], now: rankNow)
        let panel = AccountOverview(snapshot: stored.snapshot, reports: stored.reports,
            metadata: AccountDisplayMetadata.local(configuration: configuration.accounts, stored: stored, now: rankNow), now: rankNow)
        let panelPrompts = panel.accounts.compactMap(\.resetAssessment).filter { $0.noticeLine != nil }
        #expect(snapshot.resetPrompts.map(\.accountID) == panelPrompts.map(\.accountID))
        #expect(snapshot.resetPrompts.map(\.line) == panelPrompts.compactMap(\.noticeLine))
        #expect(snapshot.resetPrompts.map(\.accountID) == (expectsNotice ? [second.id] : []))
        // Agents relay the line alone, and one email can label accounts at several providers.
        #expect(snapshot.resetPrompts.allSatisfy { $0.line.contains(provider.accountDisplayName) })
    }
}

@Test(arguments: [Provider.openAI, .anthropic])
func disconnectedAccountCannotHoldProviderResetPrompt(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let disconnected = Fixture(name: "disconnected", provider: provider, readState: .notConnected)
    let result = overview([empty, disconnected])
    #expect(result.accounts.first { $0.id == disconnected.id }?.state == .notConnected)
    let assessment = try #require(result.accounts.first { $0.id == empty.id }?.resetAssessment)
    #expect(assessment.trigger == .outOfQuota && assessment.recommended)
}

@Test(arguments: [Provider.openAI, .anthropic])
func failedReadCannotProveProviderEmpty(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let failed = Fixture(name: "failed", provider: provider, weeklyUsed: 100, readState: .unavailable)
    let assessment = try #require(overview([empty, failed]).accounts.first?.resetAssessment)
    #expect(assessment.trigger == .notNeeded && !assessment.recommended)
}

@Test(arguments: [Provider.openAI, .anthropic])
func emptyProviderWithTwoExpiringResetsStillOffersOne(_ provider: Provider) throws {
    let soon = Fixture(name: "soon", provider: provider, weeklyUsed: 100, bankedExpiryHours: [6])
    let later = Fixture(name: "later", provider: provider, weeklyUsed: 100, bankedExpiryHours: [12])
    let result = overview([later, soon])
    #expect(result.accounts.compactMap(\.resetAssessment).filter(\.recommended).map(\.accountID) == [soon.id])
    let held = try #require(result.accounts.first { $0.id == later.id }?.resetAssessment)
    #expect(held.prompt == nil && held.value != nil)
    #expect(held.detail.contains(soon.name))
    #expect(result.accounts.first { $0.id == later.id }?.bankedAdvice?.title == held.title)
}

@Test(arguments: [Provider.openAI, .anthropic])
func knownResetExpiryPrecedesUnknownExpiry(_ provider: Provider) {
    let known = Fixture(name: "known", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let unknown = Fixture(name: "unknown", provider: provider, weeklyUsed: 100, bankedExpiryHours: [10], bankedCountOnly: true)
    for fixtures in [[unknown, known], [known, unknown]] {
        let assessments = overview(fixtures).accounts.compactMap(\.resetAssessment)
        #expect(assessments.first { $0.accountID == unknown.id }?.expiresAt == nil)
        #expect(assessments.filter(\.recommended).map(\.accountID) == [known.id])
    }
}

@Test(arguments: [Provider.openAI, .anthropic])
@MainActor func resetDeadlineDetailsUseCompleteProviderAdvice(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    let personal = Fixture(name: "personal", provider: provider, weeklyUsed: 50, useLast: true)
    let later = Fixture(name: "later", provider: provider, weeklyUsed: 100, bankedExpiryHours: [300])
    for fixtures in [[empty, personal], [empty, later]] {
        let panel = overview(fixtures)
        let stored = StoredUsageSnapshot(savedAt: rankNow,
            snapshot: UsageSnapshot(generatedAt: rankNow, limits: fixtures.flatMap { $0.limits(now: rankNow) }),
            reports: fixtures.map { $0.report(now: rankNow) })
        for fixture in fixtures {
            let report = fixture.report(now: rankNow)
            let account = try #require(panel.accounts.first { $0.id == fixture.id })
            let diagnostics = AccountOverview.Diagnostics(account: account, snapshot: stored.snapshot, reports: stored.reports)
            let deadlines = BankedResetDeadlinesView(reports: [report],
                presentationDate: rankNow, adviceByAccountID: diagnostics.bankedAdvice)
            #expect(deadlines.advice(for: report) == account.bankedAdvice)
        }
    }
}

@Test(arguments: [Provider.openAI, .anthropic])
@MainActor func sharedResetAdviceSurvivesUnverifiedIDsAndMatchesAgentSnapshot(_ provider: Provider) throws {
    let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, bankedExpiryHours: [200])
    for personalUsed in [50, 100] {
        let personal = Fixture(name: "personal", provider: provider, weeklyUsed: personalUsed, useLast: true,
            showInWidgets: false)
        let fixtures = [empty, personal]
        let configuration = AccountConfigurationDocument(updatedAt: rankNow, accounts: fixtures.map {
            LocalProviderAccountConfiguration(id: $0.name, provider: provider,
                connectorKind: provider == .openAI ? .codexRateLimits : .claudeOAuthUsage, displayName: $0.name,
                authPath: "/not/read/\($0.name)", showInWidgets: $0.showInWidgets, agentUse: $0.useLast ? .last : nil)
        }, publisherID: "test-publisher")
        let stored = StoredUsageSnapshot(savedAt: rankNow,
            snapshot: UsageSnapshot(generatedAt: rankNow, limits: fixtures.flatMap { $0.limits(now: rankNow) }),
            reports: fixtures.map { $0.report(now: rankNow) })
        let remote = CompanionSyncDocument(storedSnapshot: StoredUsageSnapshot(savedAt: rankNow,
            snapshot: UsageSnapshot(generatedAt: rankNow, limits: [])), publishedAt: rankNow)
        let shared = MacSharedAccountPresentation.make(stored: stored, configuration: configuration.accounts,
            publisherID: configuration.publisherID, remote: remote, accountIntentDocument: configuration, now: rankNow)
        let panel = shared.accountOverview(now: rankNow, maximumAge: SnapshotFreshness.appMaximumAge)
        let selected = try #require(panel.accounts.first { $0.metadata.label == empty.name })
        #expect(selected.id != empty.id) // This fixture exercises the companion identity mapping.
        let diagnostics = AccountOverview.Diagnostics(account: selected, snapshot: shared.usageSnapshot, reports: shared.reports)
        let report = try #require(diagnostics.reports.first)
        #expect(diagnostics.bankedAdvice[report.accountID] == selected.bankedAdvice)
        #expect(selected.bankedAdvice != nil)
        let deadlines = BankedResetDeadlinesView(reports: diagnostics.reports,
            presentationDate: rankNow, adviceByAccountID: diagnostics.bankedAdvice)
        #expect(deadlines.advice(for: report) == selected.bankedAdvice)
        let snapshot = AgentAccountSnapshot(configuration: configuration, stored: stored, history: [], now: rankNow,
            sharedDocument: remote)
        let prompts = panel.accounts.compactMap(\.resetAssessment).filter(\.recommended)
        #expect(snapshot.resetPrompts.map(\.accountID) == prompts.map(\.accountID))
        #expect(snapshot.resetPrompts.count == (personalUsed == 100 ? 1 : 0))
    }
}

@Test(arguments: [false, true], [false, true])
func companionRankingMatchesMacExportWithLaunchHistory(verified: Bool, legacyReceipts: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let personal = Fixture(name: "personal", provider: .anthropic, weeklyUsed: 36, resetHours: 100,
                           useLast: true, fiveHourUsed: 9, cyberAccess: true)
    let agents = Fixture(name: "agents", provider: .anthropic, weeklyUsed: 100, resetHours: 100, cyberAccess: false)
    let fixtures = [personal, agents]
    let identityKey = ProviderAccountIdentityKey.generate()
    let materials = try fixtures.map {
        try #require(ProviderAccountIdentityMaterial(provider: .anthropic, kind: .claudeAccountUUID, identifier: $0.name))
    }
    let rawIDs = zip(fixtures, materials).map { $1.localHistoryID(configurationID: $0.name) }
    let identities = zip(materials, rawIDs).map { material, rawID in
        identityKey.identity(for: material).bound(toLocalAccountID: rawID)
    }
    let configuration = AccountConfigurationDocument(updatedAt: rankNow, accounts: fixtures.map {
        LocalProviderAccountConfiguration(id: $0.name, provider: .anthropic, connectorKind: .claudeOAuthUsage,
            displayName: $0.name, agentUse: $0.useLast ? .last : nil)
    })
    let configStore = AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json"))
    try configStore.save(configuration)
    let history = (0...2).reversed().map { hoursAgo in
        let date = rankNow.addingTimeInterval(-Double(hoursAgo) * hour)
        return StoredUsageSnapshot(savedAt: date,
            snapshot: UsageSnapshot(generatedAt: date, limits: zip(fixtures, rawIDs).flatMap { fixture, rawID in
                var earlier = fixture
                earlier.weeklyUsed = (fixture.weeklyUsed ?? 0) - hoursAgo
                earlier.resetHours = (fixture.resetHours ?? 0) + Double(hoursAgo)
                earlier.fiveHourResetHours += Double(hoursAgo)
                return earlier.limits(now: date).map { $0.reidentified(accountID: rawID, configuredAccountID: fixture.name) }
            }), reports: fixtures.indices.map { index in
                let fixture = fixtures[index]
                return StoredProviderReport(provider: .anthropic, accountID: rawIDs[index], configuredAccountID: fixture.name,
                    accountName: fixture.name, generatedAt: date, cyberAccess: fixture.cyberAccess, status: .healthy, errorMessage: nil,
                    sharedAccountIdentity: verified ? identities[index] : nil)
            })
    }
    let stored = try #require(history.last)
    let snapshotStore = JSONSnapshotStore(rootDirectory: root.appending(path: "Snapshots"))
    for reading in history { try snapshotStore.save(reading) }
    let receiptDirectory = root.appending(path: LaunchReceiptStore.directoryName)
    try FileManager.default.createDirectory(at: receiptDirectory, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let receipts = try fixtures.enumerated().map { index, fixture in
        let limit = try #require(stored.snapshot.limits.first { $0.configuredAccountID == fixture.name })
        let id = legacyReceipts ? AccountDisplayMetadata.safeID(.anthropic, CompanionLimit(limit: limit).companionAccountID)
            : verified ? AccountDisplayMetadata.safeID(.anthropic, CompanionLimit(limit: limit,
            identityConfiguredAccountID: nil, sharedIdentity: identities[index]).companionAccountID)
            : AccountDisplayMetadata.safeID(.anthropic, limit.accountID)
        let receipt = LaunchReceipt(provider: .anthropic, accountID: id, launchedAt: rankNow.addingTimeInterval(-hour))
        try encoder.encode(receipt).write(to: receiptDirectory.appending(path: "receipt-\(index).json"))
        return receipt
    }
    let rates = AccountBurnRateEstimator.observedBurnRates(current: stored.snapshot, history: history, now: rankNow)
    let sync = CompanionSyncStore(documentURL: root.appending(path: "sync.json"))
    let publisher = CompanionSyncPublisher(stores: CompanionSyncStoreSet(stores: [sync]),
        widgetPreferencesStore: WidgetDisplayPreferencesStore(preferencesURL: root.appending(path: "widget.json")),
        fastModeForecastSettingsStore: FastModeForecastSettingsStore(settingsURL: root.appending(path: "forecast.json")),
        accountConfigurationURL: configStore.configurationURL)
    #expect(publisher.publish(storedSnapshot: stored, publishedAt: rankNow, accountBurnRates: rates).succeeded)
    let document = try #require(sync.load(policy: SnapshotStoreStalenessPolicy(maximumAge: SnapshotFreshness.companionProviderMaximumAge), now: rankNow).document)
    let decoded = try CompanionSyncPayloadCodec.decode(CompanionSyncPayloadCodec.encode(document))
    let merged = decoded.mergingForRemotePublish(existing: decoded, now: rankNow)
    let widget = WidgetSnapshot.fromCompanionSync(CompanionSyncLoadResult(document: merged, status: .healthy), now: rankNow)
    let phone = widget
        .accountOverview(now: rankNow, maximumAge: SnapshotFreshness.companionProviderMaximumAge)
    let exported = try AgentAccountSnapshot.read(rootDirectory: root, now: rankNow)
    let published = try #require(exported.ranking.first { $0.provider == .anthropic })
    let preview = publisher.presentationDocument(storedSnapshot: stored, now: rankNow, accountBurnRates: rates)
    #expect(WidgetSnapshot.fromCompanionSync(CompanionSyncLoadResult(document: preview, status: .healthy), now: rankNow)
        .accountOverview(now: rankNow).useNext(provider: .anthropic)?.metadata.label == personal.name)
    if verified { #expect(phone.useNextRanking(provider: .anthropic) == published) }
    let selectedID = try #require(exported.answers.useNext.first { $0.provider == .anthropic }?.accountID)
    let cyberID = try #require(exported.answers.useNextCyber.first { $0.provider == .anthropic }?.accountID)
    #expect(exported.accounts.first { $0.id == cyberID }?.label == personal.name)
    #expect(phone.accounts.map(\.cyberAccess).sorted { ($0 ?? false) && !($1 ?? false) } == [true, false])
    #expect(phone.useNext(provider: .anthropic)?.metadata.label == exported.accounts.first { $0.id == selectedID }?.label)
    #expect(phone.useNext(provider: .anthropic)?.metadata.label == personal.name)
    #expect(phone.filtered(to: .anthropic).useNext(provider: .anthropic)?.metadata.label == personal.name)
    #expect(phone.launchEvidence.receipts.count == receipts.count)
    let selected = try #require(phone.useNext(provider: .anthropic))
    let removed = CompanionSyncDocument(snapshot: decoded.snapshot, accountDisplayMetadata: decoded.accountDisplayMetadata,
        removedDisplayIDs: [selected.id], launchEvidence: decoded.launchEvidence).applyingGlobalRemovals()
    #expect(removed.launchEvidence?.receipts.contains { $0.accountID == selected.id } == false)
    #expect(removed.launchEvidence?.accountReadingTimes?[selected.id] == nil)
    let withoutReceipts = phone.useNextRanking(provider: .anthropic, evidence: UseNextEvidence())
    #expect(withoutReceipts.useNextAccountID == selected.id)
    #expect(withoutReceipts.entries.first?.reserve == 0)

}

@Test(arguments: [false, true], [false, true])
func sharedLaunchMergeKeepsDistinctEventsAndAcknowledgesOnlyTheRetainedObservation(hasRemoval: Bool, hasAlias: Bool) throws {
    let observed = rankNow.addingTimeInterval(-60)
    let account = Fixture(name: "shared", observedAgo: 60)
    let stored = StoredUsageSnapshot(savedAt: observed,
        snapshot: UsageSnapshot(generatedAt: observed, limits: account.limits(now: rankNow)),
        reports: [account.report(now: rankNow)])
    let snapshot = CompanionSnapshot(storedSnapshot: stored, publishedAt: observed)
    let id = AccountDisplayMetadata.safeID(.openAI, try #require(snapshot.limits.first).companionAccountID)
    let receipts = ["publisher-one", "publisher-two"].map {
        LaunchReceipt(provider: .openAI, accountID: id, launchedAt: rankNow.addingTimeInterval(-30), receiptID: $0)
    }
    let existing = CompanionSyncDocument(snapshot: snapshot,
        launchEvidence: UseNextEvidence(receipts: [receipts[0]], accountReadingTimes: [id: [observed]],
            credits: [id: UsageCreditCapacity(available: true, runwayHours: 8, expiresAt: rankNow.addingTimeInterval(hour), observedAt: observed)]))
    let failure = StoredProviderReport(provider: .openAI, accountID: account.name, configuredAccountID: account.name,
        accountName: account.name, generatedAt: rankNow, status: .failure, errorMessage: nil)
    let material = try #require(ProviderAccountIdentityMaterial(provider: .openAI, kind: .chatGPTAccountID, identifier: "unrelated"))
    let identity = ProviderAccountIdentityKey.generate().identity(for: material)
    let alias = CompanionAccountIdentityAlias(provider: .openAI, legacyAccountID: "unrelated-legacy",
        replacementAccountID: identity.accountID, configurationID: "unrelated-configuration", observedAt: rankNow, reusableIdentity: nil)
    let failed = CompanionSyncDocument(storedSnapshot: StoredUsageSnapshot(savedAt: rankNow,
        snapshot: UsageSnapshot(generatedAt: rankNow, limits: []), reports: [failure]),
        removedDisplayIDs: hasRemoval ? [AccountDisplayMetadata.safeID(.openAI, "unrelated-removed")] : nil,
        accountIdentityAliases: hasAlias ? [alias] : nil,
        launchEvidence: UseNextEvidence(receipts: [receipts[1]],
            accountReadingTimes: [id: [rankNow.addingTimeInterval(-10), rankNow]],
            credits: [id: UsageCreditCapacity(available: true, runwayHours: 50, expiresAt: rankNow.addingTimeInterval(2 * hour), observedAt: rankNow)]))
    let merged = failed.mergingForRemotePublish(existing: existing, now: rankNow)
    let evidence = try #require(merged.launchEvidence)
    #expect(Set(evidence.receipts.compactMap(\.receiptID)) == Set(receipts.compactMap(\.receiptID)))
    #expect(evidence.accountReadingTimes?[id] == [observed])
    #expect(evidence.credits?[id] == existing.launchEvidence?.credits?[id])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let roundTrip = try JSONDecoder.contextPanelISO8601.decode(UseNextEvidence.self, from: encoder.encode(evidence))
    #expect(roundTrip == evidence)
    let rows = WidgetSnapshot.fromCompanionSync(CompanionSyncLoadResult(document: existing, status: .healthy), now: rankNow)
        .accountOverview(now: rankNow).accounts
    #expect(AccountOverview.pendingReceipts(evidence: evidence, rows: rows, now: rankNow)[id]?.count == receipts.count)
    #expect(merged.mergingForRemotePublish(existing: merged, now: rankNow).launchEvidence?.receipts.count == receipts.count)
    let expired = evidence.merging(UseNextEvidence(), now: rankNow.addingTimeInterval(LaunchReceiptStore.lookback))
    #expect(expired.receipts.isEmpty)
}

@Test func launchEvidenceFitsTheCloudKitRecordAtTheSupportedReceiptStoreCapacity() throws {
    let id = AccountDisplayMetadata.safeID(.anthropic, "synthetic")
    let receipts = (0..<(2 * LaunchReceiptStore.maximumFileCount)).map {
        LaunchReceipt(provider: .anthropic, accountID: id, launchedAt: rankNow.addingTimeInterval(-Double($0)),
            receiptID: AccountDisplayMetadata.safeID(.anthropic, "event-\($0)"))
    }
    let document = CompanionSyncDocument(snapshot: CompanionSnapshot(generatedAt: rankNow, publishedAt: rankNow,
        limits: [], providerStatuses: [], promptCacheSummaries: []),
        launchEvidence: UseNextEvidence(receipts: receipts, readingTimes: [rankNow], accountReadingTimes: [id: [rankNow]]))
    let encoded = try CompanionSyncPayloadCodec.encode(document)
    let decoded = try CompanionSyncPayloadCodec.decode(encoded)
    #expect(decoded.launchEvidence == document.launchEvidence)
    let roundTrip = try #require(decoded.launchEvidence).receipts
    #expect(roundTrip.sorted { ($0.receiptID ?? "") < ($1.receiptID ?? "") }
        == receipts.sorted { ($0.receiptID ?? "") < ($1.receiptID ?? "") })
    // Apple's CKRecord limit excludes assets, but this payload is an inline bytes field.
    #expect(encoded.count < 1_000_000)
    print("Companion payload with \(receipts.count) launch receipts: \(encoded.count) bytes")
}

@Test func openAIResetIsNotApplicableAtEightyPercentLeftAndWarnsEarlyEnough() throws {
    // The launch plan starts early; the Director's notification uses the application window.
    let gated = Fixture(name: "gated", weeklyUsed: 15, burn: 1, bankedExpiryHours: [29])
    let warning = try #require(overview([gated]).accounts.first?.resetAssessment)
    #expect(warning.notYetApplicable && warning.trigger == .expiring)
    #expect(!warning.recommended && warning.prompt == nil && warning.useFirstPrompt == nil)
    var within = gated
    within.bankedExpiryHours = [ResetAssessment.expiringWithin / hour]
    #expect(overview([within]).accounts.first?.resetAssessment?.useFirstPrompt != nil)
    within.bankedExpiryHours = [0.5]
    let lastChance = try #require(overview([within]).accounts.first?.resetAssessment)
    #expect(lastChance.useFirstPrompt != nil && lastChance.prompt == nil)
    var early = gated
    early.bankedExpiryHours = [31]
    let before = try #require(overview([early]).accounts.first?.resetAssessment)
    #expect(before.notYetApplicable && before.trigger == .expiring)
    var under = gated
    under.weeklyUsed = 21
    #expect(overview([under]).accounts.first?.resetAssessment?.notYetApplicable == false)
    var claude = gated
    claude.provider = .anthropic
    #expect(overview([claude]).accounts.first?.resetAssessment?.notYetApplicable == false)
    // At a tenth of a point an hour, 90% left needs about 110 hours, so a reset 120 hours out already warns.
    let slow = Fixture(name: "slow", weeklyUsed: 10, resetHours: 160, burn: 0.1, bankedExpiryHours: [120])
    #expect(overview([slow]).accounts.first?.resetAssessment?.trigger == .expiring)
}

@Test func claudeRefillIsValuedAtAMeasuredIdlePace() throws {
    let idle = Fixture(name: "idle", provider: .anthropic, weeklyUsed: 80, resetHours: 48, burn: 0, bankedExpiryHours: [0.5])
    #expect(overview([idle]).accounts.first?.resetAssessment?.recommended == false)
    var unmeasured = idle
    unmeasured.burn = nil
    #expect(overview([unmeasured]).accounts.first?.resetAssessment?.recommended == true)
}

@Test func openAIResetStartsAFreshWeekWhileClaudeNeedsTimeToUseItsRefill() throws {
    // Each account is empty, so its provider runs out; the reset's value differs by provider.
    for provider in [Provider.openAI, .anthropic] {
        let empty = Fixture(name: "empty", provider: provider, weeklyUsed: 100, resetHours: 48, burn: 0.2, bankedExpiryHours: [100])
        let advice = try #require(overview([empty]).accounts.first?.resetAssessment)
        #expect(advice.trigger == .outOfQuota)
        // OpenAI gains the two days its next refill moves earlier; Claude can use only what its pace spends by the same end date.
        #expect(advice.recommended == (provider == .openAI))
        var faster = empty
        faster.burn = 1
        #expect(overview([faster]).accounts.first?.resetAssessment?.recommended == true)
    }
}

@Test func resetAdviceNotifiesOnceThroughLimitWarnings() throws {
    let empty = Fixture(name: "empty", weeklyUsed: 100, bankedExpiryHours: [100])
    let notice = try #require(overview([empty]).accounts.first?.resetAssessment)
    let settings = LimitWarningSettings(isEnabled: true)
    let snapshot = UsageSnapshot(generatedAt: rankNow, limits: [])
    let first = LimitWarningEvaluator.evaluate(settings: settings, state: .empty, snapshot: snapshot, now: rankNow, resetNotices: [notice])
    #expect(first.events.map(\.title) == [notice.prompt])
    let again = LimitWarningEvaluator.evaluate(settings: settings, state: first.state, snapshot: snapshot, now: rankNow, resetNotices: [notice])
    #expect(again.events.isEmpty)
    let plan = LimitWarningNotificationCommitPlan(currentState: first.state, targetState: again.state, snapshot: snapshot,
                                                  settings: settings, resetNotices: [notice])
    #expect(plan.persistedState == first.state)
    let ended = LimitWarningEvaluator.evaluate(settings: settings, state: first.state, snapshot: snapshot,
                                               now: try #require(notice.expiresAt))
    #expect(ended.state.records.isEmpty)
}

@Test func expiredCodexResetUsesAPlanningAssumptionWithoutChangingItsSavedMeasurement() throws {
    let saved = Fixture(name: "saved", weeklyUsed: 20, resetHours: 1, burn: 50,
                        signInExpired: true, fiveHourUsed: 50, fiveHourResetHours: 1, fiveHourBurn: 50, observedAgo: 7_200)
    let healthy = Fixture(name: "healthy", weeklyUsed: 50, resetHours: 20, burn: 0.2)
    func result(at now: Date) -> UseNextRanking {
        AccountOverview(snapshot: UsageSnapshot(generatedAt: now,
            limits: saved.limits(now: rankNow) + healthy.limits(now: now)),
            reports: [saved.report(now: rankNow), healthy.report(now: now)], now: now,
            accountBurnRates: [saved.name: saved.rates(now: rankNow), healthy.name: healthy.rates(now: now)])
            .useNextRanking(provider: .openAI)
    }
    let original = result(at: rankNow)
    let later = result(at: rankNow.addingTimeInterval(86_400))
    let before = try #require(original.entry(saved))
    let after = try #require(later.entry(saved))
    #expect(later.useNextAccountID == healthy.id)
    #expect(after.burnEstimated)
    #expect(after.burn == later.entry(healthy)?.burn)
    #expect(after.notes.contains(AccountTerms.codexSignInExpired))
    #expect(later.launchOrder.contains(saved.id))
    let exhausted = Fixture(name: "exhausted", weeklyUsed: 100, resetHours: -1,
                            signInExpired: true, observedAgo: 7_200)
    let view = overview([exhausted])
    let ranking = view.useNextRanking(provider: .openAI)
    let assumed = try #require(ranking.entry(exhausted))
    #expect(assumed.remaining == 100)
    #expect(assumed.notes.contains(AccountTerms.assumedResetLaunch))
    #expect(!assumed.unstarted)
    #expect(view.accounts.first?.remainingFraction == 0)
    #expect(view.accounts.first?.windows.first?.used == exhausted.weeklyUsed)
    #expect(view.accounts.first?.windows.first?.isCurrent == false)
    #expect(view.accounts.first?.windows.first?.confidence == .observed)
    #expect(view.accounts.first?.observedAt == rankNow.addingTimeInterval(-exhausted.observedAgo))
    let reason = try #require(AccountTerms.useNextReason(ranking, overview: view))
    #expect(reason.contains(AccountTerms.codexSignInExpired))
    #expect(reason.contains(AccountNumbers.percentWithSign(assumed.remaining / 100)))
}

@Test func twoUseLastAccountsAreAConfigurationErrorAndUseLastIsIgnored() {
    let first = Fixture(name: "first", weeklyUsed: 10, resetHours: 100, burn: 0, useLast: true)
    let second = Fixture(name: "second", weeklyUsed: 20, resetHours: 100, burn: 0, useLast: true)
    let accounts = overview([first, second])
    #expect(accounts.configurationErrors == ["multipleUseLast:openai"])
    let result = accounts.useNextRanking(provider: .openAI)
    #expect(result.multipleUseLast)
    #expect(result.entries.allSatisfy { $0.reserve == nil })
}


@Test func useLastCushionTapersAsItsResetNears() throws {
    let agentOnly = Fixture(name: "agents", weeklyUsed: 10, resetHours: 100, burn: 1)
    let reserves = try [55.0, 24, 6, 1].map { hours in
        let useLast = Fixture(name: "use-last", weeklyUsed: 29, resetHours: hours, burn: 0.67, useLast: true)
        let entry = try #require(ranking([agentOnly, useLast]).entry(useLast))
        return try #require(entry.reserve)
    }
    #expect(abs(reserves[0] - 36.85) < 0.01)
    #expect(zip(reserves, reserves.dropFirst()).allSatisfy { $0 > $1 })
    // In the final hours only the floor is held, so the account is planned to end near zero.
    #expect(reserves.last == UseNextRanking.useLastFloor)
}

@Test func expiringCreditsHoldTheResetBeforeQuotaIsEmpty() throws {
    let account = Fixture(name: "credits", weeklyUsed: 80, resetHours: 120, burn: 1, bankedExpiryHours: [12])
    let credits = UsageCreditCapacity(available: true, runwayHours: 2, expiresAt: rankNow.addingTimeInterval(6 * hour), observedAt: rankNow)
    let evidence = UseNextEvidence(credits: [account.id: credits])
    let result = overview([account], evidence: evidence)
    #expect(result.useNextRanking(provider: .openAI).entry(account)?.spendsCreditsBeforeReset == true)
    #expect(try !#require(result.accounts.first?.resetAssessment).recommended)

    var gated = account
    gated.fiveHourUsed = 100
    let blocked = overview([gated], evidence: evidence)
    #expect(blocked.useNextRanking(provider: .openAI).entries.isEmpty)
    #expect(try !#require(blocked.accounts.first?.resetAssessment).recommended)
}

@Test func releasedPersonalQuotaCountsTowardRunway() throws {
    let only = Fixture(name: "last", weeklyUsed: 98, resetHours: 5, burn: 0.1, useLast: true)
    let result = ranking([only])
    let forecast = try #require(result.forecast)
    #expect(result.entry(only)?.reserve == 0)
    #expect(!forecast.runsOutBeforeRefill)
    #expect(abs(forecast.refillsUnused - 1.5) < 0.001)
}

@Test func generalLaunchCannotUseModelOnlyWeeklyOrStaleWeeklyQuota() {
    let fixture = Fixture(name: "mixed", weeklyUsed: 50, fiveHourUsed: 10, modelWindow: ("reserve", 1))
    let limits = fixture.limits(now: rankNow)
    let stale = fixture.limits(now: rankNow.addingTimeInterval(-4 * hour))[0]
    for weekly in [[], [stale]] {
        let source = UsageSnapshot(generatedAt: rankNow, limits: weekly + limits.dropFirst())
        let accounts = AccountOverview(snapshot: source, reports: [fixture.report(now: rankNow)], now: rankNow)
        #expect(accounts.useNextRanking(provider: .openAI).launchOrder.isEmpty)
    }
}

@Test func savedLaunchOrderExpiresAtThirtyMinutes() {
    let account = Fixture(name: "old", weeklyUsed: 10, readState: .stale, observedAgo: UseNextRanking.staleListMaximumAge)
    let snapshot = UsageSnapshot(generatedAt: rankNow, limits: account.limits(now: rankNow))
    let result = AccountOverview(snapshot: snapshot, reports: [account.report(now: rankNow)], now: rankNow, isSavedSnapshot: true)
    #expect(result.useNextRanking(provider: .openAI).launchOrder.isEmpty)
}

@Test func savingCarriedForwardLimitsDoesNotAcknowledgeALaunch() throws {
    let account = Fixture(name: "unchanged", weeklyUsed: 30)
    let receipt = LaunchReceipt(provider: .openAI, accountID: account.id, launchedAt: rankNow.addingTimeInterval(-600))
    let limits = account.limits(now: receipt.launchedAt.addingTimeInterval(-10))
    let readings = [-300.0, 0].map { seconds in
        let date = rankNow.addingTimeInterval(seconds)
        return StoredUsageSnapshot(savedAt: date, snapshot: UsageSnapshot(generatedAt: date, limits: limits), reports: [])
    }
    let evidence = UseNextEvidence.make(stored: readings[1], history: [readings[0]], configuration: [],
                                        publisherID: nil, receipts: [receipt], shared: false)
    #expect(ranking([account], evidence: evidence).entry(account)?.pendingLaunches == 1)

    struct SavedEvidence: Encodable {
        var receipts: [LaunchReceipt]
        var accountReadingTimes: [String: [Date]]
    }
    let legacy = SavedEvidence(receipts: [receipt], accountReadingTimes: [account.id: readings.map(\.savedAt)])
    let decoded = try JSONDecoder().decode(UseNextEvidence.self, from: JSONEncoder().encode(legacy))
    #expect(ranking([account], evidence: decoded).entry(account)?.pendingLaunches == 1)
}

@Test func fullOpenAIWeekKeepsItsClockWhenOnlyTheCoveredShortWindowRefills() throws {
    let plus = Fixture(name: "covered", weeklyUsed: 0, resetHours: 120, fiveHourUsed: 90, bankedExpiryHours: [12])
    func assess(_ plan: String?) throws -> ResetAssessment {
        var account = plus
        account.codexPlan = plan
        return try #require(overview([account]).accounts.first?.resetAssessment)
    }
    let shortOnly = try assess("Plus")
    #expect(!shortOnly.notYetApplicable)
    #expect(shortOnly.value == nil)
    #expect(try !assess("team").notYetApplicable)
    #expect(try assess("prolite").notYetApplicable)
    #expect(try assess("Pro").notYetApplicable)
    let unknown = try assess(nil)
    #expect(!unknown.recommended && !unknown.notYetApplicable && unknown.value == nil)
}

@Test func monthlyCodexResetUsesTheMonthlyAllowanceAndNeverInventsAWeeklyValue() throws {
    let go = Fixture(name: "monthly", bankedExpiryHours: [12])
    for (used, window) in [(10, "4-week"), (40, "30-day")] {
        let reading = UsageLimit(provider: .openAI, accountID: go.name, accountName: go.name, label: "Codex " + window,
            windowLabel: window, modelLabel: "Codex", unit: .percent, used: used, limit: 100,
            resetsAt: rankNow.addingTimeInterval(100 * hour), lastUpdatedAt: rankNow, confidence: .observed, note: "plan: go")
        let source = UsageSnapshot(generatedAt: rankNow, limits: [reading])
        let assessment = try #require(AccountOverview(snapshot: source, reports: [go.report(now: rankNow)],
                                                      now: rankNow).accounts.first?.resetAssessment)
        #expect(assessment.notYetApplicable == (used == 10))
        #expect(assessment.value == nil && !assessment.recommended)
    }
}
