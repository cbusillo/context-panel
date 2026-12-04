import Foundation

/// A credential-free, read-only projection of the same rows shown in All Accounts.
/// Raw diagnostics, source paths, credential IDs and cache telemetry are deliberately absent.
public struct AgentAccountSnapshot: Encodable, Sendable {
    public let schemaVersion = 1
    public let readAt: Date
    public let savedAt: Date
    public let accounts: [Account]
    public let answers: Answers
    public let deadlines: [Deadline]
    /// Each provider's combined room, pace and outlook, in the strings the app shows.
    public let providers: [ProviderDisplay]
    /// The sentence every surface leads with, and which accounts run out before their reset.
    public let headline: Headline
    /// Use next per provider (#791): the full ranked list with need, weight and reason. `answers.useNext` is its first entry.
    public let ranking: [UseNextRanking]
    /// The same expiry reminders and apply-now recommendations used for notifications, soonest expiry first.
    public let resetPrompts: [ResetPrompt]
    /// For example `multipleUseLast:openai`; while it stands, ranking ignores use-last on that provider.
    public let configurationErrors: [String]
    /// Provider-wide refills seen in the loaded reading history.
    public let providerRefills: [ProviderRefillEvent]

    public struct ResetPrompt: Encodable, Sendable {
        public let provider: Provider
        public let accountID: String
        public let line: String
        public let expiresAt: Date?
    }

    public struct Headline: Encodable, Sendable {
        public let lead: String
        public let rest: String
        public let shortCount: Int
        public let lastingCount: Int
        public let measuringCount: Int
        public let notCurrentCount: Int
        /// Soonest run-out first: the accounts in the "Runs out before reset" callout.
        public let runsOutBeforeResetAccountIDs: [String]

        public init(overview: AccountOverview, now: Date) {
            let headline = overview.headline(now: now)
            (lead, rest) = AccountTerms.headline(headline)
            shortCount = headline.shortCount
            lastingCount = headline.lastingCount
            measuringCount = headline.measuringCount
            notCurrentCount = headline.notCurrentCount
            runsOutBeforeResetAccountIDs = overview.runningShort(now: now).map(\.account.id)
        }
    }

    public struct ProviderDisplay: Encodable, Sendable {
        public let provider: Provider
        public let name: String
        public let accounts: String
        public let percentLeft: String
        public let fiveHourPercentLeft: String
        public let pace: String
        public let burn: String
        public let outlook: String
        /// The provider group's line in the Horizon overview: "3 accounts · 59% left on average · uses ~7% a day".
        public let summary: String
        /// "1 of 3 runs out before reset", or the calm outlook.
        public let summaryOutlook: String
        /// Quota that refilled unused and resets or credits that expired unused, last week and this week (#1080),
        /// from the refresh pass kept with the current snapshot. Absent until that pass has run this week.
        public let unusedCapacity: ProviderUnusedCapacity?
        /// What will refill unused at the current pace, from the provider's pace forecast, with usage credits left.
        /// Absent when the provider has no current weekly reading to forecast from.
        public let unusedAtPace: ProviderUnusedAtPace?

        public init(total: AccountProviderTotal, now: Date, unusedCapacity: ProviderUnusedCapacity? = nil,
                    unusedAtPace: ProviderUnusedAtPace? = nil) {
            provider = total.provider
            name = total.provider.accountDisplayName
            accounts = AccountTerms.accountCount(total)
            percentLeft = AccountNumbers.percentWithSign(total.longRemaining)
            fiveHourPercentLeft = AccountNumbers.percentWithSign(total.shortRemaining)
            pace = AccountNumbers.pace(total.paceRatio)
            burn = AccountTerms.burn(total.burnPerHour)
            outlook = AccountTerms.combinedOutlook(total, now: now)
            let line = AccountTerms.providerSummary(total, now: now)
            summary = line.facts
            summaryOutlook = line.outlook
            self.unusedCapacity = unusedCapacity
            self.unusedAtPace = unusedAtPace
        }
    }

    public struct Answers: Encodable, Sendable {
        public let closestAccountID: String?
        public let useNext: [Recommendation]
        /// Use next limited to accounts with cyber access, for providers where any account has it.
        public let useNextCyber: [Recommendation]
        /// Advice on where spare quota is: most unused refill first, providers that run out early last.
        public let providersByRoom: [ProviderRoom]
        /// `tightestAccountID` is the UI's word ("Tightest"); `closestAccountID` stays for existing readers.
        enum CodingKeys: CodingKey { case closestAccountID, tightestAccountID, useNext, useNextCyber, providersByRoom }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(closestAccountID, forKey: .closestAccountID)
            try container.encode(closestAccountID, forKey: .tightestAccountID)
            try container.encode(useNext, forKey: .useNext)
            try container.encode(useNextCyber, forKey: .useNextCyber)
            try container.encode(providersByRoom, forKey: .providersByRoom)
        }
    }
    public struct ProviderRoom: Encodable, Sendable {
        public let provider: Provider
        /// Quota points that refill unused at the measured pace; null without a forecast.
        public let refillsUnusedPoints: Double?
        /// When the provider's continuous coverage ends, or the lookahead it reached; null when coverage is unknown.
        public let coveredUntil: Date?
        public let runsOutBeforeRefill: Bool?
        public let line: String

        init(provider: Provider, forecast: ProviderPaceForecast?, now: Date) {
            self.provider = provider
            refillsUnusedPoints = forecast.map { $0.refillsUnused.rounded() }
            coveredUntil = forecast?.coverage?.natural.until
            runsOutBeforeRefill = forecast?.coverage?.natural.runsOutBeforeRefill
            line = provider.accountDisplayName + ": " + AccountTerms.coverageOutlook(forecast, now: now).line
        }

        static func ordered(_ rooms: [Self]) -> [Self] {
            let shortness = { (room: Self) in room.runsOutBeforeRefill == true ? 2 : room.runsOutBeforeRefill == nil ? 1 : 0 }
            return rooms.sorted { lhs, rhs in
                shortness(lhs) != shortness(rhs) ? shortness(lhs) < shortness(rhs)
                    : (lhs.refillsUnusedPoints ?? 0) > (rhs.refillsUnusedPoints ?? 0)
            }
        }
    }

    public struct Recommendation: Encodable, Sendable {
        public let provider: Provider
        public let accountID: String
        public let reason: String?
    }
    public struct Deadline: Encodable, Sendable {
        public let id: String
        public let accountID: String
        public let provider: Provider
        public let label: String
        public let expiresAt: Date
        public let observedAt: Date
        public let state: AccountCapacityState
    }

    public struct Account: Encodable, Sendable {
        public let id: String
        public let configurationID: String
        public let provider: Provider
        public let label: String
        public let state: AccountCapacityState
        public let showInWidgets: Bool
        public let useLast: Bool
        public let remainingFraction: Double?
        public let limitingWindowID: String?
        public var limitingWindowLabel: String? { display?.tightestWindow }
        public let observedAt: Date?
        public let windows: [Window]
        public let usageCredits: ProviderUsageCreditSummary?
        /// The provider lists a cyber access program for this login; null when unknown.
        public let cyberAccess: Bool?
        public let bankedResets: BankedResets
        public let display: Display?
        public let sharedAccountIdentity: SharedProviderAccountIdentity?
        public let accountIdentityStatus: ProviderAccountIdentityStatus
        /// The reset value and reasoning shown in the account detail view; null without banked resets.
        public var resetAssessment: ResetAssessment? = nil

        enum CodingKeys: String, CodingKey {
            case id, configurationID, provider, label, state, showInWidgets, useLast, remainingFraction, limitingWindowID, limitingWindowLabel, observedAt, windows, usageCredits, cyberAccess, bankedResets, display, sharedAccountIdentity, primaryAccountID, accountIdentityStatus, resetAssessment
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(configurationID, forKey: .configurationID)
            try container.encode(provider, forKey: .provider)
            try container.encode(label, forKey: .label)
            try container.encode(state, forKey: .state)
            try container.encode(showInWidgets, forKey: .showInWidgets)
            try container.encode(useLast, forKey: .useLast)
            try container.encode(remainingFraction, forKey: .remainingFraction)
            try container.encode(limitingWindowID, forKey: .limitingWindowID)
            try container.encode(limitingWindowLabel, forKey: .limitingWindowLabel)
            try container.encode(observedAt, forKey: .observedAt)
            try container.encode(windows, forKey: .windows)
            try container.encode(usageCredits, forKey: .usageCredits)
            try container.encode(cyberAccess, forKey: .cyberAccess)
            try container.encode(bankedResets, forKey: .bankedResets)
            try container.encode(display, forKey: .display)
            try container.encodeIfPresent(sharedAccountIdentity?.bound(toLocalAccountID: nil).bound(toUserScope: nil), forKey: .sharedAccountIdentity)
            try container.encodeIfPresent(sharedAccountIdentity?.accountID, forKey: .primaryAccountID)
            try container.encode(accountIdentityStatus, forKey: .accountIdentityStatus)
            try container.encode(resetAssessment, forKey: .resetAssessment)
        }
    }

    /// The exact words and numbers the app and widgets show for this account, from the same
    /// shared formatting (`AccountTerms`, `AccountNumbers`, `AccountPaceText`), in this Mac's time zone.
    public struct Display: Encodable, Sendable {
        public let provider: String
        public let state: String
        public let percentLeft: String
        public let tightestWindow: String?
        public let resets: String?
        public let pace: String
        public let paceWord: String
        public let runOut: String?
        public let banked: String?
        public let useNext: Bool
        public let windows: [WindowDisplay]
        /// Horizon: what happens to the week before its reset, in the words beside the shape.
        public let outcome: String
        public let outcomeDetail: String
        public let outcomeShort: String
        public let runsOutBeforeReset: Bool
        public let runsOutAt: Date?
        /// Share expected to be left at the reset at the observed burn; nil while measuring or not current.
        public let spareFraction: Double?

        public struct WindowDisplay: Encodable, Sendable {
            public let id: String
            public let name: String
            public let percentLeft: String
            public let resets: String?
            public let evenPacePercentLeft: String?
        }

        public init(account: AccountOverview.Account, isNext: Bool, now: Date) {
            provider = account.metadata.provider.accountDisplayName
            state = account.stateText
            percentLeft = account.remainingText
            tightestWindow = account.limitingWindow.map { ConnectorRedactor.safeErrorDescription($0.label) }
            resets = account.limitingWindow.flatMap { AccountTerms.reset($0, now: now) }
            let ratio = account.paceRatio(now: now)
            pace = AccountNumbers.pace(ratio)
            paceWord = AccountTerms.paceWord(ratio)
            runOut = account.earliestRunOut(now: now).map { AccountTerms.runOut($0.date, now: now) }
            banked = account.bankedResets.flatMap { $0.availableCount > 0
                ? AccountTerms.bankedCount($0.availableCount, current: account.bankedState == .available) : nil }
            useNext = isNext
            let horizon = account.horizon(now: now)
            (outcome, outcomeDetail) = AccountTerms.outcome(account, horizon, now: now)
            outcomeShort = AccountTerms.outcomeShort(account, horizon, now: now)
            runsOutBeforeReset = horizon.runsOutBeforeReset
            runsOutAt = horizon.runOutAt
            spareFraction = horizon.spare
            windows = account.orderedWindows.map { window in
                WindowDisplay(id: window.id, name: ConnectorRedactor.safeErrorDescription(window.shortLabel), percentLeft: AccountNumbers.window(window),
                    resets: AccountTerms.reset(window, now: now),
                    evenPacePercentLeft: window.evenPaceRemaining(now: now).map(AccountNumbers.percentWithSign))
            }
        }
    }

    public struct Window: Encodable, Sendable {
        public let id: String
        public let label: String
        public let period: MainLimitWindow?
        public let remainingFraction: Double?
        public let unit: UsageUnit
        public let used: Int?
        public let limit: Int?
        public let naturalResetAt: Date?
        public let observedAt: Date?
        public let burn: Burn?
        /// Pace over only the last two hours (#1085), for steering within a check; null with too little recent history.
        /// `burn` stays the conservative maximum the panel's warnings use.
        public let recentBurn: Burn?
        public let confidence: UsageConfidence
        public let presentationAssumption: UsagePresentationAssumption?
        public let isCurrent: Bool

        enum CodingKeys: String, CodingKey {
            case id, label, period, remainingFraction, unit, used, limit, naturalResetAt, observedAt, burn, recentBurn, confidence, presentationAssumption, isCurrent
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(label, forKey: .label)
            try container.encode(period, forKey: .period)
            try container.encode(remainingFraction, forKey: .remainingFraction)
            try container.encode(unit, forKey: .unit)
            try container.encode(used, forKey: .used)
            try container.encode(limit, forKey: .limit)
            try container.encode(naturalResetAt, forKey: .naturalResetAt)
            try container.encode(observedAt, forKey: .observedAt)
            try container.encode(burn, forKey: .burn)
            try container.encode(recentBurn, forKey: .recentBurn)
            try container.encode(confidence, forKey: .confidence)
            try container.encode(presentationAssumption, forKey: .presentationAssumption)
            try container.encode(isCurrent, forKey: .isCurrent)
        }
    }

    public struct Burn: Encodable, Sendable {
        public let unitsPerHour: Double
        public let observedDurationHours: Double
        public let sampleCount: Int

        /// A measured pace; a whole-window average (no samples) is not exported.
        init?(_ rate: ObservedBurnRate?) {
            guard let rate, rate.sampleCount > 0 else { return nil }
            unitsPerHour = rate.unitsPerHour
            observedDurationHours = rate.observedDurationHours
            sampleCount = rate.sampleCount
        }
    }

    public struct BankedResets: Encodable, Sendable {
        public let state: AccountCapacityState
        public let summary: ProviderResetCreditSummary?
        public let unknownExpiryCount: Int?

        enum CodingKeys: String, CodingKey { case state, summary, unknownExpiryCount }

        init(state: AccountCapacityState, summary: ProviderResetCreditSummary?) {
            self.state = state
            self.summary = summary
            // Older publishers stored only the earliest expiry even with complete
            // coverage. Expose the missing date count rather than promising a schedule.
            let datedCount = summary.map { $0.knownExpiries.isEmpty
                ? ($0.earliestKnownExpiry == nil ? 0 : 1) : $0.knownExpiries.count }
            unknownExpiryCount = summary.map { max(0, $0.availableCount - (datedCount ?? 0)) }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(state, forKey: .state)
            try container.encode(summary, forKey: .summary)
            try container.encode(unknownExpiryCount, forKey: .unknownExpiryCount)
        }
    }

    public init(
        configuration: AccountConfigurationDocument,
        stored: StoredUsageSnapshot,
        history: [StoredUsageSnapshot],
        now: Date,
        sharedDocument: CompanionSyncDocument? = nil,
        receipts: [LaunchReceipt] = []
    ) {
        readAt = now
        savedAt = stored.savedAt
        let presented = stored.snapshot.presented(at: now)
        let rates = AccountBurnRateEstimator.observedBurnRates(
            current: stored.snapshot, history: history, now: now
        )
        let recentRates = AccountBurnRateEstimator.observedBurnRates(current: stored.snapshot, history: history, now: now,
                                                                     recentOnly: AccountBurnRateEstimator.recentWindow)
        let localEvidence = UseNextEvidence.make(stored: stored, history: history,
            configuration: configuration.accounts, publisherID: configuration.publisherID, receipts: receipts,
            shared: sharedDocument != nil || stored.reports.contains { $0.sharedAccountIdentity != nil },
            enteredCreditExpiries: configuration.enteredUsageCreditExpiries)
        let canonical: WidgetSnapshot? = if sharedDocument != nil || stored.reports.contains(where: { $0.sharedAccountIdentity != nil }) {
            MacSharedAccountPresentation.make(stored: stored, configuration: configuration.accounts,
                publisherID: configuration.publisherID, remote: sharedDocument, accountIntentDocument: configuration,
                now: now, rates: rates, launchEvidence: localEvidence)
        } else { nil }
        let overview = canonical?.accountOverview(now: now, maximumAge: SnapshotFreshness.appMaximumAge)
            ?? AccountOverview(snapshot: stored.snapshot, reports: stored.reports,
                metadata: AccountDisplayMetadata.local(configuration: configuration.accounts, stored: stored, now: now), now: now,
                accountBurnRates: rates, launchEvidence: localEvidence)
        let readings = history + [stored]
        // History rows resolve to the IDs this snapshot publishes, through the same key shared presentation uses.
        let resolve = UseNextEvidence.accountResolver(readings: readings, configuration: configuration.accounts,
            publisherID: configuration.publisherID, shared: canonical != nil)
        ranking = Provider.allCases.filter { provider in overview.accounts.contains { $0.metadata.provider == provider } }
            .map { overview.useNextRanking(provider: $0) }
        let nextIDs = Set(ranking.compactMap(\.useNextAccountID))
        let recommendation = { (ranking: UseNextRanking) -> Recommendation? in
            ranking.useNextAccountID.map { Recommendation(provider: ranking.provider, accountID: $0,
                                                          reason: AccountTerms.useNextReason(ranking, overview: overview)) }
        }
        answers = Answers(closestAccountID: overview.closest?.id, useNext: ranking.compactMap(recommendation),
            useNextCyber: ranking.compactMap { overview.cyberUseNextRanking(provider: $0.provider) }.compactMap(recommendation),
            providersByRoom: ProviderRoom.ordered(ranking.map {
                ProviderRoom(provider: $0.provider, forecast: overview.paceForecast(provider: $0.provider), now: now)
            }))
        let assessments = Dictionary(overview.accounts.compactMap { account in account.resetAssessment.map { (account.id, $0) } },
                                     uniquingKeysWith: { first, _ in first })
        resetPrompts = assessments.values.compactMap { assessment -> ResetPrompt? in
            guard let line = assessment.noticeLine else { return nil }
            return ResetPrompt(provider: assessment.provider, accountID: assessment.accountID, line: line, expiresAt: assessment.expiresAt)
        }.sorted { ($0.expiresAt ?? .distantFuture, $0.accountID) < ($1.expiresAt ?? .distantFuture, $1.accountID) }
        configurationErrors = overview.configurationErrors
        providerRefills = ProviderRefillDetector.events(readings: readings, resolve: resolve)
        let unused = stored.unusedCapacity.flatMap { $0.isSameWeek(as: now) ? $0.providers : nil } ?? []
        providers = overview.providerTotals(now: now).map { total in
            ProviderDisplay(total: total, now: now, unusedCapacity: unused.first { $0.provider == total.provider },
                unusedAtPace: overview.paceForecast(provider: total.provider).map {
                    ProviderUnusedAtPace(forecast: $0, stored: stored,
                        enteredCreditExpiry: configuration.enteredUsageCreditExpiries[total.provider], resolve: resolve)
                })
        }
        headline = Headline(overview: overview, now: now)
        deadlines = overview.deadlines.map {
            Deadline(id: $0.id, accountID: $0.accountID, provider: $0.provider, label: $0.label,
                     expiresAt: $0.expiresAt, observedAt: $0.observedAt, state: $0.state)
        }
        if let canonical {
            // Usage credits stay local: find each published row's local report through the key shared presentation uses.
            let creditKeys = stored.snapshot.limits.compactMap { limit -> (String, ProviderUsageCreditSummary)? in
                let report = stored.reports.first { $0.provider == limit.provider && $0.accountID == limit.accountID }
                return report?.usageCredits.map { (AccountDisplayMetadata.safeID(limit.provider, MacSharedAccountPresentation.accountKey(
                    limit: limit, report: report, configuration: configuration.accounts, publisherID: configuration.publisherID)), $0) }
            } + stored.reports.compactMap { report in
                report.sharedAccountIdentity.flatMap { identity in
                    report.usageCredits.map { (AccountDisplayMetadata.safeID(report.provider, identity.accountID), $0) }
                }
            }
            let usageCredits = Dictionary(creditKeys, uniquingKeysWith: { first, _ in first })
            // The recent pace stays local too: match each published window to its local limit as shared burn does.
            let recentKeys = stored.selectingSharedAccountObservations().snapshot.limits.compactMap { local -> (String, ObservedBurnRate)? in
                guard let rate = recentRates[local.accountID]?[local.id] else { return nil }
                let report = stored.reports.first { $0.provider == local.provider && $0.accountID == local.accountID }
                return (AccountDisplayMetadata.safeID(local.provider, MacSharedAccountPresentation.accountKey(limit: local, report: report,
                    configuration: configuration.accounts, publisherID: configuration.publisherID)) + "\n" + local.label, rate)
            }
            let recentBurns = Dictionary(recentKeys, uniquingKeysWith: { first, _ in first })
            accounts = overview.accounts.map { account in
                let report = canonical.reports.first { AccountDisplayMetadata.safeID($0.provider, $0.accountID) == account.id && $0.provider == account.metadata.provider }
                let limits = canonical.limits.filter { AccountDisplayMetadata.safeID($0.provider, $0.accountID) == account.id && $0.provider == account.metadata.provider }
                return Account(id: account.id, configurationID: account.metadata.configurationID,
                    provider: account.metadata.provider, label: ConnectorRedactor.safeErrorDescription(account.metadata.label, preservingTypedEmail: true), state: account.state,
                    showInWidgets: account.metadata.showInWidgets, useLast: account.metadata.useLast,
                    remainingFraction: account.remainingFraction, limitingWindowID: account.limitingWindow?.id,
                    observedAt: account.observedAt, windows: limits.map { limit in
                        let id = AccountDisplayMetadata.safeID(limit.provider, limit.id)
                        let window = account.windows.first { $0.id == id }
                        let current = [.available, .closeToLimit, .limited].contains(account.state) && window?.isCurrent == true
                        let rate = current ? canonical.accountBurnRates?[limit.accountID]?[limit.id] : nil
                        return Window(id: id, label: ConnectorRedactor.safeErrorDescription(limit.label),
                            period: window?.period, remainingFraction: window?.remainingFraction,
                            unit: limit.unit, used: limit.used, limit: limit.limit, naturalResetAt: limit.resetsAt,
                            observedAt: limit.lastUpdatedAt,
                            burn: Burn(rate),
                            recentBurn: current ? Burn(recentBurns[account.id + "\n" + limit.label]) : nil,
                            confidence: limit.confidence, presentationAssumption: limit.presentationAssumption,
                            isCurrent: window?.isCurrent ?? false)
                    },
                    usageCredits: usageCredits[account.id],
                    cyberAccess: account.cyberAccess,
                    bankedResets: BankedResets(state: account.bankedState, summary: account.bankedResets),
                    display: Display(account: account, isNext: nextIDs.contains(account.id), now: now),
                    sharedAccountIdentity: report?.sharedAccountIdentity,
                    accountIdentityStatus: report?.accountIdentityStatus ?? .unverified,
                    resetAssessment: assessments[account.id])
            }
            return
        }
        accounts = AccountCapacity.rows(configuration: configuration.accounts,
            snapshot: presented, reports: stored.reports, now: now).map { row in
            let shared = overview.accounts.first { $0.id == AccountDisplayMetadata.safeID(row.provider, row.id) }
            let current = [.available, .closeToLimit, .limited].contains(shared?.state ?? row.state)
            let summary = row.report?.resetCredits?.presented(at: now)
            let resetState: AccountCapacityState
            if !row.isEnabled { resetState = .off }
            else if row.isNotConnected { resetState = .notConnected }
            else if row.state == .unavailable { resetState = .unavailable }
            else if let summary {
                let age = now.timeIntervalSince(summary.observedAt)
                let expired = summary.availableCount > 0 && summary.earliestKnownExpiry.map { $0 <= now } == true
                resetState = age < -60 || age > SnapshotFreshness.appMaximumAge || expired
                    || abs((row.report?.generatedAt ?? summary.observedAt).timeIntervalSince(summary.observedAt)) > 1 ? .stale : .available
            } else { resetState = .unknown }
            return Account(
                id: ConnectorRedactor.localAccountID(provider: row.provider, stableID: row.id),
                configurationID: ConnectorRedactor.localAccountID(provider: row.provider, stableID: row.configuredAccountID),
                provider: row.provider,
                // AccountCapacity names come only from configured local names/aliases.
                // Provider-derived identity and diagnostic labels keep ordinary redaction.
                label: ConnectorRedactor.safeErrorDescription(row.name, preservingTypedEmail: true),
                state: shared?.state ?? row.state,
                showInWidgets: shared?.metadata.showInWidgets ?? row.isEnabled,
                useLast: shared?.metadata.useLast ?? false,
                remainingFraction: shared?.remainingFraction,
                limitingWindowID: shared?.limitingWindow?.id,
                observedAt: row.limits.compactMap(\.lastUpdatedAt).min() ?? row.report?.generatedAt,
                windows: row.limits.map { limit in
                    let id = AccountDisplayMetadata.safeID(row.provider, limit.id)
                    let window = shared?.windows.first { $0.id == id }
                    let measured = current && window?.isCurrent == true
                    return Window(
                        id: id,
                        label: ConnectorRedactor.safeErrorDescription(limit.label),
                        period: window?.period, remainingFraction: window?.remainingFraction,
                        unit: limit.unit, used: limit.used, limit: limit.limit,
                        naturalResetAt: limit.resetsAt, observedAt: limit.lastUpdatedAt,
                        burn: measured ? Burn(rates[row.id]?[limit.id]) : nil,
                        recentBurn: measured ? Burn(recentRates[row.id]?[limit.id]) : nil,
                        confidence: limit.confidence, presentationAssumption: limit.presentationAssumption,
                        isCurrent: window?.isCurrent ?? false
                    )
                },
                usageCredits: row.report?.usageCredits,
                cyberAccess: shared?.cyberAccess ?? row.report?.cyberAccess,
                bankedResets: BankedResets(state: shared?.bankedState ?? resetState, summary: summary),
                display: shared.map { Display(account: $0, isNext: nextIDs.contains($0.id), now: now) },
                sharedAccountIdentity: row.report?.sharedAccountIdentity,
                accountIdentityStatus: row.report?.accountIdentityStatus ?? .unverified,
                resetAssessment: shared.flatMap { assessments[$0.id] }
            )
        }
    }
}

public enum AgentAccountSnapshotReadError: Error {
    case unavailable, unsupportedSchema
}

public extension AgentAccountSnapshot {
    /// Decode configuration directly: AccountConfigurationStore.load may persist migrations.
    /// This reader must never alter the publisher's configuration or invent fallback accounts.
    static func read(rootDirectory: URL, now: Date = Date()) throws -> Self {
        do {
            let decoder = JSONDecoder.contextPanelISO8601
            let configuration = try decoder.decode(AccountConfigurationDocument.self,
                from: Data(contentsOf: rootDirectory.appending(path: "accounts.json")))
            let snapshotDirectory = rootDirectory.appending(path: "Snapshots")
            let shared = MacSharedAccountCache(cacheURL: rootDirectory.appending(path: MacSharedAccountCache.filename)).load(now: now)
            let stored: StoredUsageSnapshot
            if shared != nil && !FileManager.default.fileExists(atPath: snapshotDirectory.appending(path: "current-snapshot.json").path) {
                stored = StoredUsageSnapshot(savedAt: now, snapshot: UsageSnapshot(generatedAt: now, limits: []), reports: [])
            } else {
                stored = try decoder.decode(StoredUsageSnapshot.self,
                from: Data(contentsOf: snapshotDirectory.appending(path: "current-snapshot.json")))
            }
            guard configuration.schemaVersion == 1, stored.schemaVersion == 1 else {
                throw AgentAccountSnapshotReadError.unsupportedSchema
            }
            let history = JSONSnapshotStore(rootDirectory: snapshotDirectory).loadHistory(
                query: SnapshotStoreQuery(since: min(now, stored.snapshot.generatedAt).addingTimeInterval(-24 * 3_600), limit: 2_000)
            )
            return Self(configuration: configuration, stored: stored, history: history, now: now, sharedDocument: shared,
                        receipts: LaunchReceiptStore.load(rootDirectory: rootDirectory, now: now))
        } catch let error as AgentAccountSnapshotReadError {
            throw error
        } catch {
            throw AgentAccountSnapshotReadError.unavailable
        }
    }
}
