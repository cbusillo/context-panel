import Foundation

/// The measured workload and the provider's quota outlook.
/// Percentage points are an index across accounts, not a claim that their paid plans have equal size.
public struct ProviderPaceForecast: Codable, Equatable, Sendable {
    public let provider: Provider
    public let runsOutBeforeRefill: Bool
    public let refillsUnused: Double
    public let pacePerHour: Double
    public let paceMeasured: Bool
    public let sustainablePointsPerHour: Double
    public let capacityUntilRefillPoints: Double
    public let creditRunwayUnknown: Bool
    public let minimumExpiryPace: Double
    public let expiryNeedsMoreWork: Bool
    /// The forecast includes banked capacity conditionally: only the Director can make it available.
    public let requiresBankedReset: Bool
    public let coverage: ProviderCoverage?
    /// The first refill that arrives with quota still unused at the measured pace.
    public let roomExpiresAt: Date?
    /// The provider's soonest natural refill.
    public let nextRefillAt: Date?
    /// Plan quota left across the provider's accounts, outside any use-last cushion.
    public let remainingQuotaPoints: Double?

    init?(provider: Provider, plans: [SpendPlan], pace: Double, measured: Bool, complete: Bool, now: Date) {
        guard let refill = plans.map(\.refill).min() else { return nil }
        let hours = max(UseNextRanking.minimumHours, refill.timeIntervalSince(now) / 3_600)
        let quota = plans.reduce(0) { $0 + max(0, $1.remaining - ($1.reserve ?? 0)) }
        nextRefillAt = refill
        remainingQuotaPoints = quota
        let banked = plans.reduce(0) { $0 + $1.bankedPoints }
        let credits = plans.reduce(0) { $0 + ($1.creditPoints ?? 0) }
        self.provider = provider
        pacePerHour = pace
        paceMeasured = measured
        capacityUntilRefillPoints = quota + banked + credits
        sustainablePointsPerHour = capacityUntilRefillPoints / hours
        creditRunwayUnknown = plans.contains { $0.credits != nil && $0.creditPoints == nil }
        minimumExpiryPace = Self.expiryPace(plans, now: now)
        expiryNeedsMoreWork = minimumExpiryPace > pace || plans.contains { ($0.creditWorkloadMultiplier(now: now) ?? 0) > 1 }
        requiresBankedReset = complete && (plans.allSatisfy { $0.remaining <= 0 } || pace * hours > quota + credits)
        runsOutBeforeRefill = complete && pace * hours > capacityUntilRefillPoints
        let lanes = plans.map { (remaining: $0.remaining, hours: max(0, $0.refill.timeIntervalSince(now) / 3_600)) }
        refillsUnused = Self.unused(lanes, pace: pace)
        roomExpiresAt = Self.firstLoss(lanes, pace: pace).map { now.addingTimeInterval($0 * 3_600) }
        let alreadyEmpty = plans.allSatisfy { $0.remaining == 0 && $0.credits == nil }
        let idleGoogle = provider == .google && plans.allSatisfy { $0.row.mainWindow?.usesEventDrivenFreshness == true }
        coverage = complete && (measured || alreadyEmpty || idleGoogle) ? ProviderCoverage(plans: plans, pace: pace, now: now) : nil
    }

    static func expiryPace(_ plans: [SpendPlan], now: Date) -> Double {
        let expiries = Set(plans.flatMap { plan in
            plan.row.bankedExpiries(after: now) + [plan.credits?.expiresAt].compactMap { $0 }
        }).filter { $0 > now }
        return expiries.map { expiry in
            let protected = plans.contains { ($0.reserve ?? 0) > 0
                && ($0.credits?.expiresAt.map { $0 <= expiry } == true || $0.row.bankedExpiries(after: now).contains { $0 <= expiry }) }
            let needed = plans.reduce(0.0) { sum, plan in
                let resets = plan.row.bankedExpiries(after: now).filter { $0 <= expiry }.count
                let creditDue = plan.credits?.expiresAt.map { $0 <= expiry } == true
                let period = UseNextRanking.windowHours(plan.row.mainWindow?.period) * 3_600
                let completed = max(0, floor(expiry.timeIntervalSince(plan.refill) / period))
                let needsEmpty = protected || creditDue || resets > 0
                let latest = needsEmpty && plan.refill < expiry ? 1.0 : 0
                let current = plan.refill <= expiry || needsEmpty ? plan.remaining : 0
                return sum + current + (completed + latest + Double(max(0, resets - 1))) * 100
                    + (creditDue ? plan.creditPoints ?? 0 : 0)
            }
            return needed / max(UseNextRanking.minimumHours, expiry.timeIntervalSince(now) / 3_600)
        }.max() ?? 0
    }

    static func unused(_ lanes: [(remaining: Double, hours: Double)], pace: Double) -> Double {
        leftovers(lanes, pace: pace).reduce(0) { $0 + $1.unused }
    }

    static func firstLoss(_ lanes: [(remaining: Double, hours: Double)], pace: Double) -> Double? {
        leftovers(lanes, pace: pace).first { $0.unused >= 1 }?.hours
    }

    private static func leftovers(_ lanes: [(remaining: Double, hours: Double)], pace: Double) -> [(hours: Double, unused: Double)] {
        var clock = 0.0
        return lanes.sorted(by: { $0.hours < $1.hours }).map { lane in
            let spent = min(lane.remaining, pace * max(0, lane.hours - clock))
            if pace > 0 { clock += spent / pace }
            return (lane.hours, lane.remaining - spent)
        }
    }
}

/// Continuous coverage at the measured pace, through up to four weeks of natural refills.
public struct ProviderCoverage: Codable, Equatable, Sendable {
    public struct Runway: Codable, Equatable, Sendable {
        public let until: Date
        /// A lower bound when the forecast reached the end of its lookahead without a gap.
        public let reachesLookahead: Bool
        public let runsOutBeforeRefill: Bool
    }

    public let natural: Runway
    public let withBankedResets: Runway?
    /// True when usage credits take over at `natural.until` for a time that isn't measured yet.
    /// Optional so forecasts saved by older versions still decode.
    public let thenCredits: Bool?

    init?(plans: [SpendPlan], pace: Double, now: Date) {
        guard pace.isFinite, pace >= 0 else { return nil }
        let lanes = plans.compactMap { Lane(plan: $0, now: now) }
        guard !lanes.isEmpty, lanes.count == plans.count else { return nil }
        let base = Self.walk(lanes, pace: pace, now: now, applyingBankedResets: false)
        if !base.reachesLookahead, plans.contains(where: { plan in
            if let credits = plan.credits {
                return plan.creditPoints == nil && (credits.expiresAt ?? .distantFuture) > base.until
            }
            return plan.row.spendsUsageCredits
        }) {
            // Plan quota still lasts this long; it isn't a run-out because credits may carry the work.
            natural = Runway(until: base.until, reachesLookahead: false, runsOutBeforeRefill: false)
            withBankedResets = nil
            thenCredits = true
            return
        }
        natural = base
        thenCredits = nil
        if !natural.reachesLookahead && lanes.contains(where: { !$0.bankedExpiries.isEmpty }) {
            let extended = Self.walk(lanes, pace: pace, now: now, applyingBankedResets: true)
            withBankedResets = extended.until > natural.until ? extended : nil
        } else {
            withBankedResets = nil
        }
    }

    private struct Lane {
        let period: TimeInterval
        let startsNewWindowOnBankedReset: Bool
        var quota: Double
        var refill: Date?
        var bankedExpiries: [Date]
        var credits: Double
        let creditsExpireAt: Date?

        init?(plan: SpendPlan, now: Date) {
            guard let window = plan.row.mainWindow, window.period != .fiveHour else { return nil }
            let monthly = window.periodLabel.map { CodexResetPlan.monthlyWindowLabels.contains($0.lowercased()) } == true
            // Monthly plans cannot refill a second time within the four-week lookahead.
            period = (monthly ? 4 * UseNextRanking.weekHours : UseNextRanking.windowHours(window.period)) * 3_600
            startsNewWindowOnBankedReset = plan.row.metadata.provider == .openAI
            quota = plan.remaining
            refill = monthly ? window.naturalResetAt.flatMap { $0 > now ? $0 : nil } : plan.unstarted ? nil : plan.refill
            bankedExpiries = Array(plan.row.bankedExpiries(after: now).sorted()
                .prefix(Int(plan.bankedPoints / 100)))
            credits = plan.creditPoints ?? 0
            creditsExpireAt = plan.credits?.expiresAt
        }
    }

    private static func walk(_ initial: [Lane], pace: Double, now: Date, applyingBankedResets: Bool) -> Runway {
        let end = now.addingTimeInterval(4 * UseNextRanking.weekHours * 3_600)
        var lanes = initial
        var time = now
        var reachedRefill = false
        while time < end {
            // Start in Use next's quota order. Move a freshly refilled lane behind the ones still in flight.
            let due = lanes.filter { $0.refill == time }
            if !due.isEmpty {
                reachedRefill = true
                lanes.removeAll { $0.refill == time }
                for var lane in due {
                    lane.quota = 100
                    lane.refill = time.addingTimeInterval(lane.period)
                    lanes.append(lane)
                }
            }

            let nextRefill = lanes.compactMap(\.refill).min() ?? end
            let spendingIndex = lanes.firstIndex { $0.quota > 0 }
            let banked = applyingBankedResets ? nextBankedReset(in: lanes, at: time) : nil
            if let (index, expiry) = banked, spendingIndex == nil || expiry == time {
                // Drain ordinary quota first. An expiring reset on an empty account can be applied just before expiry.
                var lane = lanes.remove(at: index)
                lane.bankedExpiries.removeAll { $0 < time }
                lane.bankedExpiries.removeFirst()
                lane.quota = 100
                if lane.startsNewWindowOnBankedReset {
                    lane.refill = time.addingTimeInterval(lane.period)
                }
                lanes.append(lane)
            } else if let index = spendingIndex {
                if pace > 0 && lanes[index].refill == nil {
                    lanes[index].refill = time.addingTimeInterval(lanes[index].period)
                }
                let until = min(end, nextRefill, lanes[index].refill ?? end, banked?.1 ?? end)
                time = spend(&lanes[index].quota, pace: pace, from: time, until: until)
            } else if let index = lanes.firstIndex(where: { $0.credits > 0 && ($0.creditsExpireAt ?? end) > time }) {
                let until = min(end, nextRefill, lanes[index].creditsExpireAt ?? end)
                time = spend(&lanes[index].credits, pace: pace, from: time, until: until)
            } else {
                return Runway(until: time, reachesLookahead: false, runsOutBeforeRefill: !reachedRefill)
            }
        }
        return Runway(until: end, reachesLookahead: true, runsOutBeforeRefill: false)
    }

    private static func nextBankedReset(in lanes: [Lane], at time: Date) -> (Int, Date)? {
        lanes.enumerated().filter { $0.element.quota == 0 }.compactMap { index, lane in
            lane.bankedExpiries.first { $0 >= time }.map { (index, $0) }
        }.min { $0.1 < $1.1 }
    }

    private static func spend(_ quota: inout Double, pace: Double, from time: Date, until: Date) -> Date {
        let needed = pace * until.timeIntervalSince(time) / 3_600
        if quota >= needed {
            quota -= needed
            return until
        }
        let hours = quota / pace
        quota = 0
        return time.addingTimeInterval(hours * 3_600)
    }
}

/// The one banked-reset advisor (#1079). Context Panel only advises and notifies; the Director applies.
/// An OpenAI reset starts a fresh 7-day week now; a Claude reset refills quota and keeps its end date.
public struct ResetAssessment: Encodable, Equatable, Sendable {
    public enum Trigger: String, Codable, Sendable {
        case outOfQuota
        case expiring
        case notNeeded
    }

    public let accountID: String
    public let provider: Provider
    public let label: String
    public let trigger: Trigger
    /// The soonest known reset expiry.
    public let expiresAt: Date?
    let availableCount: Int
    /// Net usable points gained by applying now; nil when it can't be judged.
    public let value: Double?
    public private(set) var recommended: Bool
    public let unrecognizedKind: Bool
    /// All known covered allowances still have at least 80% remaining.
    public let notYetApplicable: Bool
    /// A scheduled warning boundary; the shared depletion plan can ask for work earlier.
    public let warnFrom: Date?
    let lastChanceAt: Date?
    public private(set) var detail: String
    private let claudeSpendRate: Double?

    /// Names the provider because one email can label accounts at several providers.
    private var resetName: String { "\(label)'s \(provider.accountDisplayName) reset" }
    /// The one plain line shown when applying is clearly worth it; nothing otherwise.
    public var prompt: String? { recommended ? "Apply \(resetName) now" : nil }
    /// The actual redemption deadline, even when the account still has quota to use.
    public var expiryReminder: String? {
        guard warningActive, !recommended, !waitingForEarlierReset, !unrecognizedKind, let expiresAt else { return nil }
        return "\(resetName) expires \(ContextPanelDateFormatting.resetDeadline(expiresAt))."
    }

    public var useFirstPrompt: String? {
        guard canUseBeforeExpiry, let expiryReminder else { return nil }
        return "\(expiryReminder) Use this account to qualify for the reset."
    }
    public var noticeLine: String? { prompt ?? useFirstPrompt ?? expiryReminder }
    private let warningActive: Bool
    private let canUseBeforeExpiry: Bool
    private var waitingForEarlierReset = false
    private var waitingForCredits = false
    private var checkInCodex = false
    public var title: String {
        if waitingForEarlierReset || waitingForCredits { return "Hold" }
        if recommended { return "Apply reset now" }
        if checkInCodex { return "Check in Codex" }
        if notYetApplicable { return "Not applicable yet" }
        if let expiryReminder { return expiryReminder }
        return trigger == .notNeeded ? "Hold" : "Not worth applying now"
    }

    enum CodingKeys: String, CodingKey {
        case accountID, provider, label, trigger, expiresAt, value, recommended, unrecognizedKind, notYetApplicable, prompt, title, detail
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accountID, forKey: .accountID)
        try container.encode(provider, forKey: .provider)
        try container.encode(label, forKey: .label)
        try container.encode(trigger, forKey: .trigger)
        try container.encode(expiresAt, forKey: .expiresAt)
        try container.encode(value.map { ($0 * 10).rounded() / 10 }, forKey: .value)
        try container.encode(recommended, forKey: .recommended)
        try container.encode(unrecognizedKind, forKey: .unrecognizedKind)
        try container.encode(notYetApplicable, forKey: .notYetApplicable)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(title, forKey: .title)
        try container.encode(detail, forKey: .detail)
    }

    static let outOfQuotaThreshold: Double = 15
    static let expiringThreshold: Double = 10
    static let expiringWithin: TimeInterval = 24 * 3_600
    static let lastChanceInterval: TimeInterval = 3_600
    static func warningDate(for expiry: Date) -> Date { expiry.addingTimeInterval(-expiringWithin) }
    static func depletionDeadline(for expiry: Date, now: Date) -> Date {
        let lead = warningDate(for: expiry)
        return lead.timeIntervalSince(now) > UseNextRanking.minimumHours * 3_600 ? lead : expiry
    }
    /// Weekly points one Claude account can spend per hour when its 5-hour window is the only limit.
    static let claudeDefaultRate = 3.8
    /// Manual redemption requires one covered allowance below this percentage.
    static let openAIApplicableBelow: Double = 80

    public static func assessments(for accounts: [AccountOverview.Account], rankings: [Provider: UseNextRanking],
                                   now: Date, credits: [String: UsageCreditCapacity] = [:]) -> [String: Self] {
        var assessments = Dictionary(accounts.compactMap { account in
            Self(account: account, ranking: rankings[account.metadata.provider], credits: credits[account.id], now: now).map { (account.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        // One apply-now prompt per provider at a time, the soonest expiry first.
        var selectedByProvider: [Provider: Self] = [:]
        for assessment in assessments.values.filter(\.recommended)
            .sorted(by: { ($0.expiresAt ?? .distantFuture, $0.accountID) < ($1.expiresAt ?? .distantFuture, $1.accountID) }) {
            if let selected = selectedByProvider[assessment.provider] {
                var held = assessment
                held.recommended = false
                held.waitingForEarlierReset = true
                held.detail += " Apply \(selected.label)'s reset first."
                assessments[held.accountID] = held
            } else {
                selectedByProvider[assessment.provider] = assessment
            }
        }
        return assessments
    }

    private init?(account: AccountOverview.Account, ranking: UseNextRanking?, credits: UsageCreditCapacity?, now: Date) {
        let provider = account.metadata.provider
        let codexPlan = provider == .openAI ? CodexResetPlan(label: account.providerPlan) : nil
        let coversShort = codexPlan == .plus || codexPlan == .business
        let monthly = codexPlan == .go
        let weekly = account.mainWindow.flatMap { $0.period == .weekly ? $0 : nil }
        let short = coversShort ? account.fiveHourGate : nil
        let primary = monthly ? account.windows.first { window in
            (window.modelLabel == nil || window.modelLabel?.lowercased() == provider.generalModelFamily)
                && window.periodLabel.map { CodexResetPlan.monthlyWindowLabels.contains($0.lowercased()) } == true
        } : weekly
        guard [.openAI, .anthropic].contains(provider),
              let banked = account.bankedResets, banked.availableCount > 0, account.bankedState == .available,
              [.available, .closeToLimit, .limited].contains(account.state) || (monthly && account.state == .unknown),
              let main = [primary, short].compactMap({ $0 }).first(where: { $0.isCurrent && $0.remainingFraction != nil }),
              let fraction = main.remainingFraction else { return nil }
        let forecast = ranking?.forecast
        let plan = ranking?.entries.first { $0.accountID == account.id }
        let left = fraction * 100
        let needsReset = forecast?.requiresBankedReset == true
        let pace = forecast?.pacePerHour ?? 0
        let soonest = account.soonestBankedExpiry(after: now)
        let unrecognized = provider == .anthropic && !banked.generalWeeklyOnly
        let covered = (coversShort ? [primary, short] : [primary]).compactMap { window in
            window.flatMap { $0.isCurrent ? $0.remainingFraction : nil }.map { $0 * 100 }
        }
        let coveredLeft = covered.min() ?? left
        let allKnown = coversShort ? covered.count == 2 : codexPlan == .pro || monthly
        let gated = provider == .openAI && allKnown && coveredLeft >= Self.openAIApplicableBelow
        let checkCoverage = provider == .openAI && (codexPlan == nil
            || !allKnown && coveredLeft >= Self.openAIApplicableBelow)
        let shortBenefit = coversShort && coveredLeft < Self.openAIApplicableBelow && (main.period == .fiveHour || left == 100)
        let allowance: String = if monthly { "monthly allowance" }
            else if coversShort, let shortLeft = short?.remainingFraction, shortLeft * 100 == coveredLeft { "five-hour allowance" }
            else { "weekly allowance" }
        let toUseFirst = coveredLeft - Self.openAIApplicableBelow + 1
        let warnFrom = soonest.map(Self.warningDate)
        let expiring = plan?.bankedResetExpiresAt != nil || warnFrom.map { now >= $0 } == true
        // An empty account has no quota to spend first, and a valuable reset can lose value while waiting.
        let trigger: Trigger = left <= 0 && (needsReset || expiring) ? .outOfQuota : expiring ? .expiring : .notNeeded
        // Claude's refill is valued at the measured pace, capped by what one account can spend; an unmeasured pace uses the cap.
        let claudeCap = Self.claudeRate(main: main, gate: account.fiveHourGate)
        let claudeSpendRate = provider == .anthropic ? forecast?.paceMeasured == true ? min(pace, claudeCap) : claudeCap : nil

        let value: Double?
        let reasoning: String
        if checkCoverage {
            value = nil
            reasoning = "Check the covered allowances in Codex Usage. A covered allowance must have less than 80% left."
        } else if monthly {
            value = nil
            reasoning = gated ? "The monthly allowance is not yet eligible." : "The monthly allowance qualifies. Check its refill in Codex Usage."
        } else if shortBenefit {
            value = nil
            reasoning = main.period == .weekly
                ? "The five-hour allowance qualifies. Applying refills it and keeps the full weekly allowance on its existing schedule."
                : "The five-hour allowance qualifies. Check the weekly allowance in Codex Usage before applying."
        } else if trigger == .notNeeded {
            value = nil
            reasoning = needsReset
                ? "At the current pace \(provider.displayName) runs out before it refills. Apply this reset once the account reaches 0%."
                : "At the current pace quota refills unused, so hold this reset until close to its expiry."
        } else if unrecognized {
            value = nil
            reasoning = "One of its resets isn't a full weekly refill, so Context Panel doesn't value it. Check it in Claude before applying."
        } else if provider == .openAI && left == 100 {
            value = 0
            reasoning = "The weekly allowance is full and keeps its existing refill time."
        } else if provider == .openAI {
            let days = account.isUnstarted(main) ? 7 : main.naturalResetAt.map { max(0, $0.timeIntervalSince(now) / 86_400) }
            value = days.map { 100 * $0 / 7 - left }
            reasoning = days.map { days in
                "\(Self.verb(value)) about \(Self.points(value)) points: it discards the \(Int(left.rounded()))% left and starts a fresh week, which moves later refills out by \(Self.days(7 - days))."
            } ?? "The weekly reset time is unknown, so the value can't be judged."
        } else {
            let hours = main.naturalResetAt.map { max(0, $0.timeIntervalSince(now) / 3_600) }
            value = hours.map { hours in
                let usable = min(100, (claudeSpendRate ?? 0) * hours)
                return usable - min(left, usable)
            }
            reasoning = value.map { value in
                "\(Self.verb(value)) about \(Self.points(value)) points it can still spend at the current pace before its weekly refill, which doesn't move."
            } ?? "The weekly refill time is unknown, so the value can't be judged."
        }
        let hasEarlierCredits = credits?.current(at: now)?.expires(before: soonest) == true || plan?.spendsCreditsBeforeReset == true
        let canUseBeforeExpiry = gated && !hasEarlierCredits && (plan?.targetPointsPerHour ?? 0) > 0
        let gateNote = gated ? [
            coversShort ? "Both covered allowances still have at least 80% left." : "The covered \(allowance) still has at least 80% left.",
            trigger == .expiring && canUseBeforeExpiry ? soonest.map {
                "Use about \(Int(toUseFirst.rounded(.up))) more percentage points of the \(allowance) before \(ContextPanelDateFormatting.resetDeadline($0)) so it can be applied."
            } : nil,
        ].compactMap { $0 } : []
        let threshold = trigger == .outOfQuota ? Self.outOfQuotaThreshold : Self.expiringThreshold
        accountID = account.id
        self.provider = provider
        label = account.metadata.label
        expiresAt = soonest
        availableCount = banked.availableCount
        unrecognizedKind = unrecognized
        self.trigger = trigger
        self.value = value
        checkInCodex = checkCoverage || shortBenefit || (monthly && !gated)
        waitingForCredits = hasEarlierCredits
        self.canUseBeforeExpiry = canUseBeforeExpiry
        warningActive = warnFrom.map { now >= $0 } == true
        lastChanceAt = soonest?.addingTimeInterval(-Self.lastChanceInterval)
        let lastChance = lastChanceAt.map { now >= $0 } == true
        recommended = (trigger == .outOfQuota || lastChance) && !gated && !unrecognized && !waitingForCredits && (value ?? -.infinity) >= threshold
        notYetApplicable = gated
        self.warnFrom = warnFrom
        self.claudeSpendRate = claudeSpendRate
        let timing = lastChance && recommended ? soonest.map { "This reset expires \(ContextPanelDateFormatting.resetDeadline($0))." } : plan?.reason
        detail = waitingForCredits
            ? "Hold this reset until the earlier-expiring usage credits are spent or expire. Follow Use next for the account order."
            : ([timing, reasoning] + gateNote).compactMap { $0 }.joined(separator: " ")
    }

    /// When time alone makes the current reset value stop meeting its recommendation threshold.
    /// Held candidates also transition, because they can become the selected reset later.
    public func nextValueTransitionDate(for account: AccountOverview.Account, now: Date) -> Date? {
        let threshold = trigger == .outOfQuota ? Self.outOfQuotaThreshold : Self.expiringThreshold
        guard trigger != .notNeeded, let value, value >= threshold,
              let main = account.mainWindow, let left = main.remainingFraction.map({ $0 * 100 }) else { return nil }
        let transition: Date
        if provider == .openAI {
            transition = now.addingTimeInterval((value - threshold) * 7 * 86_400 / 100 + 1)
        } else {
            guard let refill = main.naturalResetAt, let rate = claudeSpendRate, rate > 0 else { return nil }
            transition = refill.addingTimeInterval(-(left + threshold) / rate * 3_600 + 1)
        }
        return transition > now ? transition : nil
    }

    /// Measured from this account's own 5-hour and weekly burn when both are known.
    static func claudeRate(main: AccountOverview.Window, gate: AccountOverview.Window?) -> Double {
        guard let weekly = main.burnPoints, let short = gate?.burnPoints, weekly > 0, short > 0 else { return claudeDefaultRate }
        return min(20, 20 * weekly / short)
    }

    private static func verb(_ value: Double?) -> String {
        (value ?? 0) >= 0 ? "Applying now would add" : "Applying now would lose"
    }

    private static func points(_ value: Double?) -> Int { Int(abs(value ?? 0).rounded()) }

    private static func days(_ value: Double) -> String {
        let rounded = (max(0, value) * 10).rounded() / 10
        return rounded == 1 ? "1 day" : "\(rounded.formatted(.number.precision(.fractionLength(0...1)))) days"
    }
}

public extension AccountOverview.Account {
    func bankedExpiries(after now: Date, includeLastObserved: Bool = false) -> [Date] {
        guard bankedState == .available || includeLastObserved, let banked = bankedResets, banked.availableCount > 0,
              metadata.provider != .anthropic || banked.generalWeeklyOnly else { return [] }
        return banked.expiries(after: now)
    }

    /// The soonest known expiry of a current general-week banked reset.
    func soonestBankedExpiry(after now: Date) -> Date? { bankedExpiries(after: now).first }
}
