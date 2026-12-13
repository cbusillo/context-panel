import Foundation

public enum WidgetSnapshotState: String, Codable, Equatable, Sendable {
    case ready
    case setupNeeded
    case stale
    case failure
}

public enum PromptCacheWidgetState: String, Codable, Equatable, Sendable {
    case unavailable
    case needsAuthorization
    case available
    case stale
}

public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public let state: WidgetSnapshotState
    public let generatedAt: Date
    public let limits: [UsageLimit]
    public let reports: [StoredProviderReport]
    public let promptCacheObservations: [PromptCacheObservation]
    public let promptCacheWidgetState: PromptCacheWidgetState
    public let observedBurnRates: [String: ObservedBurnRate]
    public let fastModeForecastSettings: FastModeForecastSettings
    public let status: UsageStatus
    public let message: String
    public let refreshAttentionSummary: RefreshAttentionSummary?
    public let syncErrorMessage: String?
    public let accountDisplayMetadata: [AccountDisplayMetadata]?
    /// Per-account, per-window burn keyed by provider account ID then limit ID. Optional so older payloads decode.
    public let accountBurnRates: [String: [String: ObservedBurnRate]]?
    public let launchEvidence: UseNextEvidence?

    public init(
        state: WidgetSnapshotState,
        generatedAt: Date,
        limits: [UsageLimit],
        reports: [StoredProviderReport] = [],
        promptCacheObservations: [PromptCacheObservation] = [],
        promptCacheWidgetState: PromptCacheWidgetState = .unavailable,
        observedBurnRates: [String: ObservedBurnRate] = [:],
        fastModeForecastSettings: FastModeForecastSettings = .defaultSettings,
        status: UsageStatus,
        message: String,
        refreshAttentionSummary: RefreshAttentionSummary? = nil,
        syncErrorMessage: String? = nil,
        accountDisplayMetadata: [AccountDisplayMetadata]? = nil,
        accountBurnRates: [String: [String: ObservedBurnRate]]? = nil,
        launchEvidence: UseNextEvidence? = nil
    ) {
        self.state = state
        self.generatedAt = generatedAt
        self.limits = limits
        self.reports = reports
        self.promptCacheObservations = promptCacheObservations
        self.promptCacheWidgetState = promptCacheWidgetState
        self.observedBurnRates = observedBurnRates
        self.fastModeForecastSettings = fastModeForecastSettings
        self.status = status
        self.message = message
        self.refreshAttentionSummary = refreshAttentionSummary
        self.syncErrorMessage = syncErrorMessage.map(ConnectorRedactor.safeErrorDescription)
        self.accountDisplayMetadata = accountDisplayMetadata
        self.accountBurnRates = accountBurnRates
        self.launchEvidence = launchEvidence
    }

    /// `agentsOnly` leaves out accounts set to For agents: Never, as if they didn't exist (#1234).
    public func accountOverview(now: Date, widgetsOnly: Bool = false, agentsOnly: Bool = false,
                                maximumAge: TimeInterval = SnapshotFreshness.widgetMaximumAge) -> AccountOverview {
        AccountOverview(snapshot: usageSnapshot, reports: reports,
                        metadata: agentsOnly ? accountDisplayMetadata?.filter { $0.agentUse != .never } : accountDisplayMetadata,
                        now: now, maximumAge: maximumAge, widgetsOnly: widgetsOnly,
                        isSavedSnapshot: state == .failure || syncErrorMessage != nil,
                        accountBurnRates: accountBurnRates ?? [:], launchEvidence: launchEvidence ?? UseNextEvidence())
    }

    public var usageSnapshot: UsageSnapshot {
        UsageSnapshot(generatedAt: generatedAt, limits: limits)
    }

    /// Provider reading dates, excluding synthetic timestamps for missing saved data.
    public var lastReadingAt: Date? {
        (limits.compactMap(\.lastUpdatedAt) + reports.filter { $0.status.isCompanionObservationStatus }.map(\.generatedAt)).max()
    }

    public var providerAccessAlerts: [ProviderAccessAlert] {
        reports.providerAccessAlerts
    }

    public var primaryProviderAccessAlert: ProviderAccessAlert? {
        reports.primaryProviderAccessAlert
    }

    public var mostConstrainedLimits: [UsageLimit] {
        usageSnapshot.mostConstrainedLimits
    }

    public var nextOpenAIAccountToUse: AccountResetRecommendation? {
        usageSnapshot.nextAccountToUse(provider: .openAI, window: .weekly)
            ?? usageSnapshot.nextAccountToUse(provider: .openAI, window: .fiveHour)
            ?? usageSnapshot.nextAccountToUse(provider: .openAI)
    }

    public func nextResetCreditSurfaceTransitionDate(
        now: Date = Date(),
        maximumAge: TimeInterval = SnapshotFreshness.widgetMaximumAge
    ) -> Date? {
        resetCreditSurfaceTransitionDates(now: now, maximumAge: maximumAge).first
    }

    public func resetCreditSurfaceTransitionDates(
        now: Date = Date(),
        maximumAge: TimeInterval = SnapshotFreshness.widgetMaximumAge
    ) -> [Date] {
        guard state == .ready, syncErrorMessage == nil else { return [] }
        let inventoryTransitions = reports.resetCreditTransitionDates(after: now)
            + reports.compactMap { $0.resetCredits?.observedAt.addingTimeInterval(maximumAge + 1) }.filter { $0 > now }
        let adviceTransitions = accountOverview(now: now, maximumAge: maximumAge).accounts.flatMap { account -> [Date] in
            guard let assessment = account.resetAssessment else { return [] }
            return [assessment.warnFrom, assessment.lastChanceAt, assessment.nextValueTransitionDate(for: account, now: now)]
                .compactMap { $0 }.filter { $0 > now }
        }
        return Array(Set(inventoryTransitions + adviceTransitions)).sorted()
    }

    /// Reset expiry reminders and recommendations sent through the limit-warning notifications.
    public func resetNotices(now: Date) -> [ResetAssessment] {
        guard state == .ready, syncErrorMessage == nil else { return [] }
        return accountOverview(now: now, maximumAge: SnapshotFreshness.appMaximumAge).accounts.compactMap(\.resetAssessment)
            .filter { $0.noticeLine != nil }
    }

    public var aggregateCapacityRatio: Double {
        usageSnapshot.aggregateCapacityRatio
    }

    public var providerSummaries: [ProviderSummary] {
        Provider.allCases.map { provider in
            let providerLimits = limits.filter { $0.provider == provider }
            let mainSummaries = usageSnapshot.mainLimitSummaries.filter { $0.provider == provider }
            let nonMainStatuses = providerLimits.filter { !$0.isMainLimit }.map(\.status)
            let statuses = provider == .anthropic && !mainSummaries.isEmpty
                ? mainSummaries.map(\.status)
                : mainSummaries.map(\.status) + nonMainStatuses
            let accessStatuses = reports
                .filter { $0.provider == provider }
                .compactMap(\.accessState.statusContribution)
            let tightestLimit = UsageSnapshot(generatedAt: generatedAt, limits: providerLimits).mostConstrainedLimits.first
            return ProviderSummary(
                provider: provider,
                limitCount: providerLimits.count,
                status: (statuses + accessStatuses).contextPanelWorstStatus,
                capacityRatio: capacityRatio(for: providerLimits),
                tightestLimit: tightestLimit
            )
        }
    }

    public static func fromStore(
        _ result: SnapshotStoreLoadResult,
        now: Date = Date(),
        history: [StoredUsageSnapshot] = [],
        fastModeForecastSettings: FastModeForecastSettings = .defaultSettings,
        promptCacheWidgetState: PromptCacheWidgetState? = nil,
        stalenessPolicy: SnapshotStoreStalenessPolicy = SnapshotStoreStalenessPolicy(maximumAge: SnapshotFreshness.widgetMaximumAge),
        configuration: [LocalProviderAccountConfiguration]? = nil,
        sharedDocument: CompanionSyncDocument? = nil,
        publisherID: String? = nil, accountIntentDocument: AccountConfigurationDocument? = nil,
        receipts: [LaunchReceipt] = []
    ) -> WidgetSnapshot {
        if let sharedDocument, result.snapshot == nil {
            return MacSharedAccountPresentation.make(stored: StoredUsageSnapshot(savedAt: now, snapshot: UsageSnapshot(generatedAt: now, limits: []), reports: []),
                configuration: configuration ?? [], publisherID: publisherID, remote: sharedDocument, accountIntentDocument: accountIntentDocument,
                now: now, stalenessPolicy: stalenessPolicy, forecast: fastModeForecastSettings,
                launchEvidence: UseNextEvidence(receipts: receipts))
        }
        if let stored = result.snapshot, sharedDocument != nil || stored.reports.contains(where: { $0.sharedAccountIdentity != nil }) {
            let rates = AccountBurnRateEstimator.observedBurnRates(current: stored.snapshot, history: history, now: now)
            return MacSharedAccountPresentation.make(stored: stored, configuration: configuration ?? [],
                publisherID: publisherID, remote: sharedDocument, accountIntentDocument: accountIntentDocument, now: now, rates: rates,
                observedBurnRates: MainLimitBurnRateEstimator.observedBurnRates(current: stored.snapshot, history: history, now: now),
                stalenessPolicy: stalenessPolicy, forecast: fastModeForecastSettings,
                launchEvidence: UseNextEvidence.make(stored: stored, history: history, configuration: configuration ?? [],
                    publisherID: publisherID, receipts: receipts, shared: true,
                    enteredCreditExpiries: accountIntentDocument?.enteredUsageCreditExpiries ?? [:]))
        }
        guard let stored = result.snapshot else {
            return WidgetSnapshot(
                state: result.status == .failure ? .failure : .setupNeeded,
                generatedAt: now,
                limits: [],
                fastModeForecastSettings: fastModeForecastSettings,
                status: result.status,
                message: result.errorMessage ?? "Set up Context Panel in the app.",
                accountDisplayMetadata: configuration.map {
                    AccountDisplayMetadata.local(configuration: $0,
                        stored: StoredUsageSnapshot(savedAt: now, snapshot: UsageSnapshot(generatedAt: now, limits: [])), now: now)
                }
            )
        }

        let refreshAttentionSummary = stalenessPolicy.refreshAttentionSummary(for: stored, now: now)
        let state: WidgetSnapshotState = if result.status == .failure, result.errorMessage != nil {
            .failure
        } else if refreshAttentionSummary?.isSnapshotAgeStale == true {
            .stale
        } else {
            .ready
        }
        let presentationSnapshot = stored.snapshot.presented(at: now)
        let presentationReports = stored.reports.providerAccessPresentationReports(
            snapshotIsStale: state != .ready,
            expiredResetLimits: refreshAttentionSummary?.expiredResetLimits ?? []
        )
        let status = widgetStatus(
            for: presentationSnapshot,
            reports: presentationReports,
            fallback: snapshotWideStatus(for: state, snapshot: presentationSnapshot)
        )

        let recentPromptCacheObservations = PromptCacheTelemetryReader.filteredRecentObservations(
            stored.promptCacheObservations,
            now: now
        )
        let resolvedPromptCacheState = promptCacheWidgetState ?? Self.promptCacheWidgetState(
            observations: recentPromptCacheObservations
        )

        return WidgetSnapshot(
            state: state,
            generatedAt: stored.snapshot.generatedAt,
            limits: presentationSnapshot.limits,
            reports: presentationReports,
            promptCacheObservations: recentPromptCacheObservations,
            promptCacheWidgetState: resolvedPromptCacheState,
            observedBurnRates: MainLimitBurnRateEstimator.observedBurnRates(
                current: stored.snapshot,
                history: history,
                now: now
            ),
            fastModeForecastSettings: fastModeForecastSettings,
            status: status,
            message: message(state: state, stored: stored, refreshAttentionSummary: refreshAttentionSummary),
            refreshAttentionSummary: refreshAttentionSummary,
            accountDisplayMetadata: configuration.map { AccountDisplayMetadata.local(configuration: $0, stored: stored, now: now) },
            accountBurnRates: AccountBurnRateEstimator.observedBurnRates(current: stored.snapshot, history: history, now: now),
            launchEvidence: UseNextEvidence.make(stored: stored, history: history, configuration: configuration ?? [],
                publisherID: publisherID, receipts: receipts, shared: false,
                enteredCreditExpiries: accountIntentDocument?.enteredUsageCreditExpiries ?? [:])
        )
    }

    public static func fromCompanionSync(
        _ result: CompanionSyncLoadResult,
        now: Date = Date(),
        stalenessPolicy: SnapshotStoreStalenessPolicy = SnapshotStoreStalenessPolicy(maximumAge: SnapshotFreshness.widgetMaximumAge)
    ) -> WidgetSnapshot {
        guard let document = result.document?.retiringUnprovenMemberships() else {
            return WidgetSnapshot(
                state: result.status == .failure ? .failure : .setupNeeded,
                generatedAt: now,
                limits: [],
                fastModeForecastSettings: .defaultSettings,
                status: result.status,
                message: result.errorMessage == nil
                    ? "Open Context Panel on your Mac to share usage."
                    : "Could not load usage from your Mac.",
                syncErrorMessage: result.errorMessage
            )
        }

        let companion = document.snapshot
        let companionUsage = CompanionUsagePresentation(
            snapshot: companion,
            now: now,
            stalenessPolicy: stalenessPolicy
        )
        let limits = companionUsage.limits
        let reports = companionUsage.reports
        let promptCacheObservations = PromptCacheTelemetryReader.filteredRecentObservations(
            companion.promptCacheSummaries.map(\.promptCacheObservation),
            now: now
        )
        let stored = StoredUsageSnapshot(
            savedAt: companion.publishedAt,
            snapshot: UsageSnapshot(generatedAt: companion.generatedAt, limits: limits),
            reports: reports,
            promptCacheObservations: promptCacheObservations
        )
        let isSetupOnly = companion.generatedAt == .distantPast && limits.isEmpty && reports.isEmpty
        let rawRefreshAttentionSummary = isSetupOnly ? nil : stalenessPolicy.refreshAttentionSummary(for: stored, now: now)
        let refreshAttentionSummary = companionRefreshAttentionSummary(from: rawRefreshAttentionSummary)
        let companionStatus = document.companionStatus(now: now, stalenessPolicy: stalenessPolicy)
        let usesStaleSavedCache = result.status == .stale
            && (result.transportMetadata?.source == .localCache
                || result.transportMetadata?.source == .appGroup)
        let hasCurrentCapacity = limits.contains {
            $0.isAccountCapacityLimit && [.healthy, .close, .limited].contains($0.status)
        }
        let state: WidgetSnapshotState = if isSetupOnly {
            .setupNeeded
        } else if usesStaleSavedCache
            || !hasCurrentCapacity && (companionStatus == .stale
                || rawRefreshAttentionSummary?.isSnapshotAgeStale == true
                || limits.contains(where: { $0.status == .stale })) {
            .stale
        } else {
            .ready
        }
        let providerAccessSnapshotIsStale = usesStaleSavedCache
        let presentationReports = reports.providerAccessPresentationReports(
            snapshotIsStale: providerAccessSnapshotIsStale,
            expiredResetLimits: rawRefreshAttentionSummary?.expiredResetLimits ?? []
        )
        let presentationSnapshot = stored.snapshot.presented(at: now)
        let status = widgetStatus(
            for: presentationSnapshot,
            reports: presentationReports,
            fallback: snapshotWideStatus(for: state, snapshot: presentationSnapshot),
            prefersCurrentOverStale: state == .ready
        )
        let hasProviderRefreshAttention = refreshAttentionSummary.map {
            !$0.providers.isEmpty && !$0.isSnapshotAgeStale
        } ?? false
        let syncDeliveryDelayed = result.transportMetadata?.deliveryStatus == .delayed
            && state == .ready
            && !hasProviderRefreshAttention
        let promptCacheState: PromptCacheWidgetState = promptCacheObservations.isEmpty
            ? .unavailable
            : .available

        return WidgetSnapshot(
            state: state,
            generatedAt: companion.generatedAt,
            limits: presentationSnapshot.limits.map { limit in
                usesStaleSavedCache && limit.status.canAgeToStale ? limit.replacingStatusOverride(with: .stale) : limit
            },
            reports: presentationReports,
            promptCacheObservations: promptCacheObservations,
            promptCacheWidgetState: promptCacheState,
            observedBurnRates: compatibleObservedBurnRates(
                document.observedBurnRates,
                sourceLimits: companion.limits.map(\.usageLimit),
                presentedLimits: limits,
                generatedAt: companion.generatedAt
            ),
            fastModeForecastSettings: document.fastModeForecastSettings,
            status: status,
            message: result.errorMessage == nil
                ? companionMessage(
                    state: state,
                    stored: stored,
                    refreshAttentionSummary: syncDeliveryDelayed ? nil : refreshAttentionSummary
                )
                : "Showing saved usage because the latest update failed.",
            refreshAttentionSummary: syncDeliveryDelayed ? nil : refreshAttentionSummary,
            syncErrorMessage: result.errorMessage,
            accountDisplayMetadata: document.accountDisplayMetadata,
            accountBurnRates: document.accountBurnRates, launchEvidence: document.launchEvidence
        )
    }

    public var hasProviderReconnectIssue: Bool {
        reports.reconnectBlockingFailures(coveredBy: limits).isEmpty == false
    }

    public var needsProviderConnection: Bool {
        usageSnapshot.mainLimitSummaries.isEmpty && reports.contains { $0.status == .failure }
    }

    public var promptCacheSummary: PromptCacheSummary {
        PromptCacheSummary(observations: promptCacheObservations)
    }

    public static func promptCacheWidgetState(
        accountStore: AccountConfigurationStore,
        bookmarkStore: SecureFileBookmarkStore,
        now: Date = Date()
    ) -> PromptCacheWidgetState? {
        let accounts = accountStore.load(now: now).document.accounts
        return promptCacheWidgetState(configuration: accounts, bookmarkStore: bookmarkStore)
    }

    public static func promptCacheWidgetState(
        configuration accounts: [LocalProviderAccountConfiguration],
        bookmarkStore: SecureFileBookmarkStore
    ) -> PromptCacheWidgetState? {
        let usagePaths = accounts.compactMap { account -> String? in
            guard account.isEnabled, account.connectorKind == .codexRateLimits else { return nil }
            return promptCacheTelemetryDirectoryPath(for: account)
        }
        guard !usagePaths.isEmpty else { return nil }
        let hasMissingBookmark = usagePaths.contains { path in
            !bookmarkStore.hasCurrentBookmark(for: path)
        }
        return hasMissingBookmark ? .needsAuthorization : nil
    }

    private static func message(
        state: WidgetSnapshotState,
        stored: StoredUsageSnapshot,
        refreshAttentionSummary: RefreshAttentionSummary?
    ) -> String {
        switch state {
        case .ready:
            if stored.snapshot.mainLimitSummaries.isEmpty, stored.reports.contains(where: { $0.status == .failure }) {
                return "Connect an account to show limits."
            }
            if let refreshNeededDetail = refreshAttentionSummary?.refreshNeededDetail {
                return refreshNeededDetail
            }
            return "Usage data is current."
        case .setupNeeded:
            return "Set up Context Panel in the app."
        case .stale:
            if let refreshNeededDetail = refreshAttentionSummary?.refreshNeededDetail {
                return refreshNeededDetail
            }
            return "Refresh Context Panel to update data."
        case .failure:
            return "Reconnect account to update data."
        }
    }

    private static func companionMessage(
        state: WidgetSnapshotState,
        stored: StoredUsageSnapshot,
        refreshAttentionSummary: RefreshAttentionSummary?
    ) -> String {
        if state == .stale, refreshAttentionSummary == nil {
            return "Showing saved usage from your Mac."
        }
        return message(
            state: state,
            stored: stored,
            refreshAttentionSummary: refreshAttentionSummary
        )
    }

    private static func companionRefreshAttentionSummary(
        from summary: RefreshAttentionSummary?
    ) -> RefreshAttentionSummary? {
        guard let summary, !summary.reports.isEmpty else { return nil }
        let providerSet = Set(summary.reports.map(\.provider))
        return RefreshAttentionSummary(
            providers: Provider.allCases.filter { providerSet.contains($0) },
            reports: summary.reports,
            expiredResetLimits: [],
            isSnapshotAgeStale: false
        )
    }

    private static func snapshotWideStatus(
        for state: WidgetSnapshotState,
        snapshot: UsageSnapshot
    ) -> UsageStatus {
        switch state {
        case .failure:
            .failure
        case .stale:
            .stale
        case .ready, .setupNeeded:
            snapshot.aggregateStatus
        }
    }

    private static func widgetStatus(
        for snapshot: UsageSnapshot,
        reports: [StoredProviderReport],
        fallback: UsageStatus,
        prefersCurrentOverStale: Bool = false
    ) -> UsageStatus {
        switch fallback {
        case .failure:
            return fallback
        case .stale where !prefersCurrentOverStale:
            return fallback
        case .healthy, .close, .limited, .unknown, .loading:
            break
        case .stale:
            break
        }

        let statusSnapshot: UsageSnapshot
        if prefersCurrentOverStale {
            let currentLimits = snapshot.limits.filter { $0.status != .stale }
            statusSnapshot = currentLimits.isEmpty
                ? snapshot
                : UsageSnapshot(generatedAt: snapshot.generatedAt, limits: currentLimits)
        } else {
            statusSnapshot = snapshot
        }
        let summaries = statusSnapshot.mainLimitSummaries
        let nonMainStatuses = statusSnapshot.limits.compactMap { limit -> UsageStatus? in
            guard !limit.isMainLimit else { return nil }
            if limit.provider == .anthropic,
               limit.isAnthropicStatuslinePlaceholder
            {
                return nil
            }
            return limit.status
        }
        let accessStatuses = reports.compactMap(\.accessState.statusContribution)
        let statuses = summaries.map(\.status) + nonMainStatuses + accessStatuses
        guard !statuses.isEmpty else { return fallback }
        return statuses.contextPanelWorstStatus
    }

    private static func promptCacheWidgetState(
        observations: [PromptCacheObservation]
    ) -> PromptCacheWidgetState {
        if !PromptCacheSummary(observations: observations).isAvailable {
            return .unavailable
        }
        return .available
    }

    private static func promptCacheTelemetryDirectoryPath(for account: LocalProviderAccountConfiguration) -> String? {
        guard let usageDirectory = account.promptCacheDirectory else { return nil }
        return ContextPanelLocations.normalizedPath(usageDirectory.path)
    }

    private static func compatibleObservedBurnRates(
        _ observedBurnRates: [String: ObservedBurnRate],
        sourceLimits: [UsageLimit],
        presentedLimits: [UsageLimit],
        generatedAt: Date
    ) -> [String: ObservedBurnRate] {
        let sourceSnapshot = UsageSnapshot(generatedAt: generatedAt, limits: sourceLimits)
        let presentedSnapshot = UsageSnapshot(generatedAt: generatedAt, limits: presentedLimits)
        return observedBurnRates.filter { rateID, _ in
            let sourcePool = burnRatePool(for: rateID, in: sourceSnapshot)
            return !sourcePool.isEmpty && sourcePool == burnRatePool(for: rateID, in: presentedSnapshot)
        }
    }

    private static func burnRatePool(for rateID: String, in snapshot: UsageSnapshot) -> Set<String> {
        guard let summary = snapshot.mainLimitSummaries.first(where: { $0.id == rateID }) else {
            return []
        }
        return Set(summary.liveLimits.map(\.id))
    }

    private func capacityRatio(for limits: [UsageLimit]) -> Double {
        let ratios = limits.compactMap(\.usageRatio)
        guard !ratios.isEmpty else { return 0 }
        return max(1 - (ratios.max() ?? 0), 0)
    }
}

private struct CompanionUsagePresentation {
    let limits: [UsageLimit]
    let reports: [StoredProviderReport]

    init(
        snapshot: CompanionSnapshot,
        now: Date,
        stalenessPolicy: SnapshotStoreStalenessPolicy
    ) {
        var accountStates: [CompanionUsageAccountKey: CompanionUsageAccountState] = [:]
        let providersWithLimits = Set(snapshot.limits.map(\.provider))
        for limit in snapshot.limits {
            let key = CompanionUsageAccountKey(limit: limit)
            var state = accountStates[key, default: CompanionUsageAccountState()]
            state.hasLimits = true
            state.hasAgeSensitiveLimits = state.hasAgeSensitiveLimits || !limit.usageLimit.usesEventDrivenFreshness
            state.observe(limit.lastUpdatedAt)
            accountStates[key] = state
        }
        for status in snapshot.providerStatuses {
            let key = CompanionUsageAccountKey(status: status)
            var state = accountStates[key, default: CompanionUsageAccountState()]
            if !state.hasLimits || status.status.isCompanionObservationStatus {
                state.observe(status.generatedAt)
            }
            accountStates[key] = state
        }

        let resetDueLimits = snapshot.limits.compactMap { companionLimit -> UsageLimit? in
            let limit = companionLimit.usageLimit
            return stalenessPolicy.presentationResetRefreshIsDue(for: limit, now: now) ? limit : nil
        }
        let ageStaleAccounts: Set<CompanionUsageAccountKey> = Set(accountStates.compactMap { key, state in
            let isAgeSensitive = !state.hasLimits || state.hasAgeSensitiveLimits
            guard isAgeSensitive else { return nil }
            guard let observedAt = state.observedAt else { return key }
            return now.timeIntervalSince(observedAt) > stalenessPolicy.maximumAge ? key : nil
        })
        limits = snapshot.limits.map { companionLimit in
            let limit = companionLimit.usageLimit
            guard limit.status.canAgeToStale else { return limit }
            let fallback = accountStates[CompanionUsageAccountKey(limit: companionLimit)]?.observedAt
            if !limit.usesEventDrivenFreshness, limit.lastUpdatedAt == nil, fallback == nil {
                return limit.replacingStatusOverride(with: .stale)
            }
            let status = limit.presented(at: now).presentationStatus(at: now, maximumAge: stalenessPolicy.maximumAge,
                fallbackObservedAt: fallback)
            return status == limit.status ? limit : limit.replacingStatusOverride(with: status)
        }
        reports = snapshot.providerStatuses.compactMap { companionStatus -> StoredProviderReport? in
            let report = companionStatus.storedProviderReport
            let key = CompanionUsageAccountKey(status: companionStatus)
            let accountState = accountStates[key, default: CompanionUsageAccountState()]
            if accountState.hasLimits, !companionStatus.status.isCompanionObservationStatus {
                return nil
            }
            if !accountState.hasLimits,
               !companionStatus.status.isCompanionObservationStatus,
               providersWithLimits.contains(companionStatus.provider) {
                return nil
            }
            if accountState.hasLimits {
                return [report].providerAccessPresentationReports(
                    snapshotIsStale: ageStaleAccounts.contains(key),
                    expiredResetLimits: resetDueLimits
                ).first
            }
            guard ageStaleAccounts.contains(key), report.status.canAgeToStale else { return report }
            return report.replacingStatus(with: .stale)
        }
    }
}

private struct CompanionUsageAccountState {
    var observedAt: Date?
    var hasLimits = false
    var hasAgeSensitiveLimits = false

    mutating func observe(_ date: Date?) {
        guard let date else { return }
        observedAt = observedAt.map { max($0, date) } ?? date
    }
}

private struct CompanionUsageAccountKey: Hashable {
    let provider: Provider
    let companionAccountID: String

    init(limit: CompanionLimit) {
        provider = limit.provider
        companionAccountID = limit.companionAccountID
    }

    init(status: CompanionProviderStatus) {
        provider = status.provider
        companionAccountID = status.companionAccountID
    }
}

private extension UsageLimit {
    func replacingStatusOverride(with status: UsageStatus) -> UsageLimit {
        UsageLimit(
            id: id,
            provider: provider,
            accountID: accountID,
            configuredAccountID: configuredAccountID,
            accountName: accountName,
            label: label,
            windowLabel: windowLabel,
            modelLabel: modelLabel,
            unit: unit,
            used: used,
            limit: limit,
            resetsAt: resetsAt,
            lastUpdatedAt: lastUpdatedAt,
            confidence: confidence,
            freshnessMode: freshnessMode,
            presentationAssumption: presentationAssumption,
            statusOverride: status,
            note: note
        )
    }

    var isAnthropicStatuslinePlaceholder: Bool {
        provider == .anthropic
            && label.localizedCaseInsensitiveContains("status")
            && unit == .unknown
            && used == nil
            && limit == nil
            && resetsAt == nil
    }
}

private extension StoredProviderReport {
    func replacingStatus(with status: UsageStatus) -> StoredProviderReport {
        StoredProviderReport(
            provider: provider,
            accountID: accountID,
            configuredAccountID: configuredAccountID,
            accountName: accountName,
            generatedAt: generatedAt,
            resetCredits: resetCredits,
            cyberAccess: cyberAccess,
            codexAgentPromptStatus: codexAgentPromptStatus,
            status: status,
            accessState: accessState,
            errorMessage: errorMessage
        )
    }
}

private extension UsageStatus {
    var canAgeToStale: Bool {
        switch self {
        case .healthy, .close, .limited, .loading:
            true
        case .failure, .stale, .unknown:
            false
        }
    }
}

public struct ProviderSummary: Codable, Equatable, Sendable {
    public let provider: Provider
    public let limitCount: Int
    public let status: UsageStatus
    public let capacityRatio: Double
    public let tightestLimit: UsageLimit?

    public init(
        provider: Provider,
        limitCount: Int,
        status: UsageStatus,
        capacityRatio: Double,
        tightestLimit: UsageLimit? = nil
    ) {
        self.provider = provider
        self.limitCount = limitCount
        self.status = status
        self.capacityRatio = capacityRatio
        self.tightestLimit = tightestLimit
    }
}

extension Array where Element == UsageStatus {
    public var contextPanelWorstStatus: UsageStatus {
        if contains(.limited) { return .limited }
        if contains(.failure) { return .failure }
        if contains(.close) { return .close }
        if contains(.stale) { return .stale }
        if contains(.unknown) { return .unknown }
        if contains(.loading) { return .loading }
        return .healthy
    }
}
