import Foundation
import Testing
@testable import ContextPanelCore

let resetTransitionNow = Date(timeIntervalSince1970: 1_800_000_000)

func resetTransitionSnapshot(provider: Provider = .openAI, firstUsed: Int = 100, secondUsed: Int = 20,
                                 firstExpiry: TimeInterval = 3 * 86_400,
                                 secondExpiry: TimeInterval = 2 * 86_400,
                                 secondResetCount: Int = 1,
                                 secondState: AccountCapacityState? = nil,
                                 refillInterval: TimeInterval = 4 * 86_400,
                                 observedAt: Date = resetTransitionNow) -> WidgetSnapshot {
    let now = resetTransitionNow
    let ids = ["empty", "use-last"]
    return WidgetSnapshot(state: .ready, generatedAt: observedAt,
        limits: zip(ids, [firstUsed, secondUsed]).map { id, used in
            UsageLimit(provider: provider, accountID: id, accountName: id, label: "Weekly",
                       windowLabel: "weekly", unit: .percent, used: used, limit: 100,
                       resetsAt: now.addingTimeInterval(refillInterval), lastUpdatedAt: observedAt, confidence: .observed,
                       note: provider == .openAI ? "plan: pro" : nil)
        }, reports: zip(ids, [firstExpiry, secondExpiry]).map { id, expiry in
            let dates = Array(repeating: now.addingTimeInterval(expiry), count: id == ids[1] ? secondResetCount : 1)
            return StoredProviderReport(provider: provider, accountID: id, accountName: id, generatedAt: observedAt,
                resetCredits: ProviderResetCreditSummary(availableCount: dates.count, observedAt: observedAt, coverage: .complete,
                                                        knownExpiries: dates, generalWeeklyOnly: true),
                status: .healthy, errorMessage: nil)
        }, status: .limited, message: "Current", accountDisplayMetadata: ids.map { id in
            AccountDisplayMetadata(id: AccountDisplayMetadata.safeID(provider, id), configurationID: id,
                                   provider: provider, label: id, showInWidgets: id == "empty",
                                   agentUse: id == "use-last" ? .last : .normal, readState: id == "use-last" ? secondState : nil)
        })
}

@Test func widgetSchedulesTheIndependentExpiryPromptBoundary() {
    let snapshot = resetTransitionSnapshot(firstExpiry: 30 * 3_600)
    let boundary = resetTransitionNow.addingTimeInterval(30 * 3_600 - ResetAssessment.expiringWithin)
    #expect(snapshot.resetCreditSurfaceTransitionDates(now: resetTransitionNow).contains(boundary))
}

private func deliver(_ snapshot: WidgetSnapshot, at now: Date, after state: LimitWarningState) -> (events: [LimitWarningEvent], state: LimitWarningState) {
    let settings = LimitWarningSettings(isEnabled: true)
    let notices = snapshot.resetNotices(now: now)
    let result = LimitWarningEvaluator.evaluate(settings: settings, state: state, snapshot: snapshot.usageSnapshot,
                                                now: now, resetNotices: notices)
    var delivery = LimitWarningNotificationCommitPlan(currentState: state, targetState: result.state, snapshot: snapshot.usageSnapshot,
                                                      settings: settings, resetNotices: notices)
    for event in result.events { delivery.commitDeliveredEvent(for: event.laneID) }
    return (result.events, delivery.persistedState)
}

@Test func resetHeadsUpCanEscalateOnceOnTheSameFreshReading() throws {
    let baseline = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58, secondExpiry: 24 * 3_600)
    let account = try #require(baseline.accountOverview(now: resetTransitionNow).accounts.first { $0.metadata.useLast })
    let valueLost = try #require(account.resetAssessment?.nextValueTransitionDate(for: account, now: resetTransitionNow))
    // Put the final-hour alert and the value drop inside the lifetime of one fresh reading.
    let boundary = valueLost.addingTimeInterval(-60)
    let observedAt = boundary.addingTimeInterval(-60)
    let snapshot = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58,
        secondExpiry: ResetAssessment.lastChanceInterval + boundary.timeIntervalSince(resetTransitionNow), observedAt: observedAt)
    #expect(snapshot.resetCreditSurfaceTransitionDates(now: observedAt).contains(boundary))
    let early = deliver(snapshot, at: observedAt, after: .empty)
    let reminder = try #require(snapshot.resetNotices(now: observedAt).first?.expiryReminder)
    #expect(early.events.map(\.title) == [reminder])
    #expect(deliver(snapshot, at: observedAt, after: early.state).events.isEmpty)
    let urgent = deliver(snapshot, at: boundary, after: early.state)
    let prompt = try #require(snapshot.resetNotices(now: boundary).first?.prompt)
    #expect(urgent.events.map(\.title) == [prompt])
    #expect(deliver(snapshot, at: boundary, after: urgent.state).events.isEmpty)
    #expect(snapshot.resetNotices(now: valueLost).first?.expiryReminder == reminder)
    #expect(deliver(snapshot, at: valueLost, after: urgent.state).events.isEmpty)
    let firstSeenWhenUrgent = deliver(snapshot, at: boundary, after: .empty)
    #expect(deliver(snapshot, at: valueLost, after: firstSeenWhenUrgent.state).events.isEmpty)

    let nextOffer = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58,
        secondExpiry: valueLost.timeIntervalSince(resetTransitionNow) + 4 * 3_600, observedAt: valueLost)
    let nextReminder = try #require(nextOffer.resetNotices(now: valueLost).first?.expiryReminder)
    #expect(deliver(nextOffer, at: valueLost, after: urgent.state).events.map(\.title) == [nextReminder])
}

@Test func staleReadingDoesNotRearmADeliveredResetReminder() throws {
    let expiry = 8.0 * 3_600
    let current = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58, secondExpiry: expiry)
    let first = deliver(current, at: resetTransitionNow, after: .empty)
    let reminder = try #require(current.resetNotices(now: resetTransitionNow).first?.expiryReminder)
    #expect(first.events.map(\.title) == [reminder])
    let staleAt = resetTransitionNow.addingTimeInterval(SnapshotFreshness.appMaximumAge + 1)
    #expect(current.resetNotices(now: staleAt).isEmpty)
    let gap = deliver(current, at: staleAt, after: first.state)
    let freshAt = staleAt.addingTimeInterval(60)
    let refreshed = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58, secondExpiry: expiry, observedAt: freshAt)
    #expect(refreshed.resetNotices(now: freshAt).first?.expiryReminder == reminder)
    #expect(deliver(refreshed, at: freshAt, after: gap.state).events.isEmpty)
}

@Test func redeemingOneResetCanPromptTheNextWithTheSameExpiry() throws {
    let expiry = 4.0 * 3_600
    let two = resetTransitionSnapshot(firstUsed: 59, secondUsed: 100, secondExpiry: expiry, secondResetCount: 2)
    let first = deliver(two, at: resetTransitionNow, after: .empty)
    let prompt = try #require(two.resetNotices(now: resetTransitionNow).first?.prompt)
    #expect(first.events.contains { $0.title == prompt })
    let refilledAt = resetTransitionNow.addingTimeInterval(300)
    let refilled = resetTransitionSnapshot(firstUsed: 59, secondUsed: 0, secondExpiry: expiry, observedAt: refilledAt)
    let afterRedemption = deliver(refilled, at: refilledAt, after: first.state)
    let emptyAt = refilledAt.addingTimeInterval(2 * 3_600)
    let emptyAgain = resetTransitionSnapshot(firstUsed: 59, secondUsed: 100, secondExpiry: expiry, observedAt: emptyAt)
    #expect(emptyAgain.resetNotices(now: emptyAt).first?.prompt == prompt)
    let next = deliver(emptyAgain, at: emptyAt, after: afterRedemption.state)
    #expect(next.events.contains { $0.title == prompt })
    #expect(deliver(emptyAgain, at: emptyAt, after: next.state).events.isEmpty)
}

@Test(arguments: [Provider.openAI, .anthropic])
func widgetSchedulesLossOfResetValueWithinFreshReading(provider: Provider) {
    let thresholdHours = provider == .openAI
        ? ResetAssessment.outOfQuotaThreshold * 7 * 24 / 100
        : ResetAssessment.outOfQuotaThreshold / ResetAssessment.claudeDefaultRate
    let snapshot = resetTransitionSnapshot(provider: provider, secondUsed: 100,
                                           refillInterval: thresholdHours * 3_600 + 60)
    let afterCrossing = resetTransitionNow.addingTimeInterval(120)
    #expect(snapshot.resetCreditSurfaceTransitionDates(now: resetTransitionNow).contains {
        $0 > resetTransitionNow && $0 < afterCrossing
    })
}
