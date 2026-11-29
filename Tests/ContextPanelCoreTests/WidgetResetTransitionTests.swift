import Foundation
import Testing
@testable import ContextPanelCore

let resetTransitionNow = Date(timeIntervalSince1970: 1_800_000_000)

func resetTransitionSnapshot(provider: Provider = .openAI, firstUsed: Int = 100, secondUsed: Int = 20,
                                 firstExpiry: TimeInterval = 3 * 86_400,
                                 secondExpiry: TimeInterval = 2 * 86_400,
                                 secondState: AccountCapacityState? = nil,
                                 refillInterval: TimeInterval = 4 * 86_400) -> WidgetSnapshot {
    let now = resetTransitionNow
    let ids = ["empty", "use-last"]
    return WidgetSnapshot(state: .ready, generatedAt: now,
        limits: zip(ids, [firstUsed, secondUsed]).map { id, used in
            UsageLimit(provider: provider, accountID: id, accountName: id, label: "Weekly",
                       windowLabel: "weekly", unit: .percent, used: used, limit: 100,
                       resetsAt: now.addingTimeInterval(refillInterval), lastUpdatedAt: now, confidence: .observed,
                       note: provider == .openAI ? "plan: pro" : nil)
        }, reports: zip(ids, [firstExpiry, secondExpiry]).map { id, expiry in
            StoredProviderReport(provider: provider, accountID: id, accountName: id, generatedAt: now,
                resetCredits: ProviderResetCreditSummary(availableCount: 1, observedAt: now, coverage: .complete,
                                                        earliestKnownExpiry: now.addingTimeInterval(expiry), generalWeeklyOnly: true),
                status: .healthy, errorMessage: nil)
        }, status: .limited, message: "Current", accountDisplayMetadata: ids.map { id in
            AccountDisplayMetadata(id: AccountDisplayMetadata.safeID(provider, id), configurationID: id,
                                   provider: provider, label: id, showInWidgets: id == "empty",
                                   useLast: id == "use-last", readState: id == "use-last" ? secondState : nil)
        })
}

@Test func widgetSchedulesTheIndependentExpiryPromptBoundary() {
    let snapshot = resetTransitionSnapshot(firstExpiry: 30 * 3_600)
    let boundary = resetTransitionNow.addingTimeInterval(30 * 3_600 - ResetAssessment.expiringWithin)
    #expect(snapshot.resetCreditSurfaceTransitionDates(now: resetTransitionNow).contains(boundary))
}

@Test func resetHeadsUpCanEscalateOnceOnTheSameFreshReading() throws {
    let boundary = resetTransitionNow.addingTimeInterval(60)
    let valueLost = boundary.addingTimeInterval(120)
    // Weekly value is the share of a week until natural refill, minus the 42% still available.
    let thresholdInterval = (42 + ResetAssessment.expiringThreshold) / 100 * 7 * 86_400
    let snapshot = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58,
        secondExpiry: ResetAssessment.lastChanceInterval + boundary.timeIntervalSince(resetTransitionNow),
        refillInterval: thresholdInterval + 120)
    #expect(snapshot.resetCreditSurfaceTransitionDates(now: resetTransitionNow).contains(boundary))

    let settings = LimitWarningSettings(isEnabled: true)
    func deliver(_ snapshot: WidgetSnapshot, at now: Date, after state: LimitWarningState) -> (events: [LimitWarningEvent], state: LimitWarningState) {
        let notices = snapshot.resetNotices(now: now)
        let result = LimitWarningEvaluator.evaluate(settings: settings, state: state, snapshot: snapshot.usageSnapshot,
                                                    now: now, resetNotices: notices)
        var delivery = LimitWarningNotificationCommitPlan(currentState: state, targetState: result.state, snapshot: snapshot.usageSnapshot,
                                                         settings: settings, resetNotices: notices)
        for event in result.events { delivery.commitDeliveredEvent(for: event.laneID) }
        return (result.events, delivery.persistedState)
    }
    let early = deliver(snapshot, at: resetTransitionNow, after: .empty)
    let reminder = try #require(snapshot.resetNotices(now: resetTransitionNow).first?.expiryReminder)
    #expect(early.events.map(\.title) == [reminder])
    #expect(deliver(snapshot, at: resetTransitionNow, after: early.state).events.isEmpty)
    let urgent = deliver(snapshot, at: boundary, after: early.state)
    let prompt = try #require(snapshot.resetNotices(now: boundary).first?.prompt)
    #expect(urgent.events.map(\.title) == [prompt])
    #expect(deliver(snapshot, at: boundary, after: urgent.state).events.isEmpty)
    #expect(snapshot.resetNotices(now: valueLost).first?.expiryReminder == reminder)
    #expect(deliver(snapshot, at: valueLost, after: urgent.state).events.isEmpty)
    let firstSeenWhenUrgent = deliver(snapshot, at: boundary, after: .empty)
    #expect(deliver(snapshot, at: valueLost, after: firstSeenWhenUrgent.state).events.isEmpty)

    let nextOffer = resetTransitionSnapshot(firstUsed: 59, secondUsed: 58, secondExpiry: 4 * 3_600)
    let nextReminder = try #require(nextOffer.resetNotices(now: valueLost).first?.expiryReminder)
    #expect(deliver(nextOffer, at: valueLost, after: urgent.state).events.map(\.title) == [nextReminder])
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
