import Foundation
import Testing
@testable import ContextPanelCore
@testable import ContextPanelApp

private let agentNow = Date(timeIntervalSince1970: 1_800_000_000)

private func agentConfiguration(_ id: String, provider: Provider = .openAI, enabled: Bool = true) -> LocalProviderAccountConfiguration {
    LocalProviderAccountConfiguration(id: id, provider: provider,
        connectorKind: provider == .openAI ? .codexRateLimits
            : provider == .anthropic ? .claudeOAuthUsage : .googleAntigravityQuota,
        displayName: "Local \(id)", isEnabled: enabled, authPath: "/private/never-read/\(id)")
}

private func agentLimit(_ id: String, used: Int, at: Date, provider: Provider = .openAI) -> UsageLimit {
    UsageLimit(provider: provider, accountID: id, configuredAccountID: id,
        accountName: "Ignored", label: "Weekly", windowLabel: "Weekly", unit: .percent,
        used: used, limit: 100, resetsAt: agentNow.addingTimeInterval(86_400), lastUpdatedAt: at)
}

@Test(arguments: [false, true], [11, 71])
func agentSnapshotNamesHeadlineWindowAndExportsIndependentWindowCapacity(shared: Bool, weeklyUsed: Int) throws {
    let account = agentConfiguration("d", provider: .anthropic)
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [account])
    let limits = [
        UsageLimit(provider: .anthropic, accountID: account.id, configuredAccountID: account.id,
            accountName: "Ignored", label: "Usage", windowLabel: MainLimitWindow.fiveHour.displayName,
            unit: .percent, used: 37, limit: 100, resetsAt: agentNow.addingTimeInterval(3_600), lastUpdatedAt: agentNow),
        agentLimit(account.id, used: weeklyUsed, at: agentNow, provider: .anthropic)
    ]
    let report = StoredProviderReport(provider: .anthropic, accountID: account.id, configuredAccountID: account.id,
        accountName: "Ignored", generatedAt: agentNow, status: .healthy, errorMessage: nil)
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow, limits: limits), reports: [report])
    let document = shared ? CompanionSyncDocument(snapshot: CompanionSnapshot(storedSnapshot: stored,
        configuration: [account], publisherID: "fixture")) : nil
    let snapshot = AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow,
        sharedDocument: document)
    let overview = AccountOverview(snapshot: stored.snapshot, reports: stored.reports,
        metadata: AccountDisplayMetadata.local(configuration: config.accounts, stored: stored, now: agentNow), now: agentNow)
    let headlineWindow = try #require(overview.accounts.first?.limitingWindow)
    let row = try #require(snapshot.accounts.first)
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
    let limiting = try #require(limits.min { ($0.remainingCapacityRatio ?? 1) < ($1.remainingCapacityRatio ?? 1) })
    #expect(object["limitingWindowLabel"] as? String == headlineWindow.label)
    #expect(row.remainingFraction == limiting.remainingCapacityRatio)
    let windows = try #require(object["windows"] as? [[String: Any]])
    for limit in limits {
        let period = try #require(MainLimitWindow.infer(from: limit)?.rawValue)
        let window = try #require(windows.first { $0["period"] as? String == period })
        #expect(window["remainingFraction"] as? Double == limit.remainingCapacityRatio)
    }
    let limitingWindow = try #require(windows.first { $0["id"] as? String == row.limitingWindowID })
    #expect(limitingWindow["remainingFraction"] as? Double == row.remainingFraction)
}

@Test(arguments: [(-1, 100), (0, 0)])
func agentSnapshotWindowCapacityMatchesHeadlineForDecodedQuantities(quantities: (used: Int, limit: Int)) throws {
    let account = agentConfiguration("a")
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [account])
    var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(
        agentLimit(account.id, used: 10, at: agentNow))) as? [String: Any])
    payload["used"] = quantities.used
    payload["limit"] = quantities.limit
    let limit = try JSONDecoder().decode(UsageLimit.self, from: JSONSerialization.data(withJSONObject: payload))
    let report = StoredProviderReport(provider: .openAI, accountID: account.id, configuredAccountID: account.id,
        accountName: "Ignored", generatedAt: agentNow, status: .healthy, errorMessage: nil)
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow, limits: [limit]), reports: [report])
    let snapshot = AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow)
    let row = try #require(snapshot.accounts.first)
    let fraction = try #require(row.windows.first?.remainingFraction)
    #expect(fraction == row.remainingFraction)
    #expect((0...1).contains(fraction))
    #expect(throws: Never.self) { _ = try JSONEncoder().encode(snapshot) }
}

@Test func agentSnapshotAppCommandEmitsTheSharedProjectionWithoutWriting() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [
        agentConfiguration("a"), agentConfiguration("b", provider: .anthropic)
    ])
    try AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json")).save(config)
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow,
        limits: [agentLimit("a", used: 20, at: agentNow)]))
    try JSONSnapshotStore(rootDirectory: root.appending(path: "Snapshots")).save(stored)
    let files = [root.appending(path: "accounts.json"), root.appending(path: "Snapshots/current-snapshot.json")]
    let original = try files.map { try Data(contentsOf: $0) }
    let arguments = ["--storage-root", root.path]
    let result = try #require(ContextPanelEntryPoint.accountSnapshotResult(
        arguments: ["--account-snapshot"] + arguments, now: agentNow))
    let developer = AgentAccountSnapshotCommand.run(arguments: arguments, now: agentNow)
    #expect(result.exitCode == 0)
    #expect(result.standardError.isEmpty)
    #expect(result.standardOutput == developer.standardOutput)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    var expected = try encoder.encode(AgentAccountSnapshot.read(rootDirectory: root, now: agentNow))
    expected.append(0x0A)
    #expect(result.standardOutput == expected)
    #expect(try files.map { try Data(contentsOf: $0) } == original)
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "file-bookmarks.json").path))

    try Data("private-secret malformed payload".utf8).write(to: files[1])
    let failed = try #require(ContextPanelEntryPoint.accountSnapshotResult(
        arguments: ["--account-snapshot"] + arguments, now: agentNow))
    #expect(failed.exitCode == 1)
    #expect(failed.standardOutput.isEmpty)
    #expect(!failed.standardError.isEmpty)
    #expect(!String(decoding: failed.standardError, as: UTF8.self).contains(root.path))
    #expect(!String(decoding: failed.standardError, as: UTF8.self).contains("private-secret"))
}

@Test func agentSnapshotAppCommandHelpAndArgumentErrorsDoNotReadStorage() throws {
    #expect(ContextPanelEntryPoint.accountSnapshotResult(arguments: []) == nil)
    #expect(ContextPanelEntryPoint.accountSnapshotResult(arguments: ["--unregister-refresh-agent"]) == nil)
    #expect(ContextPanelEntryPoint.accountSnapshotResult(arguments: ["--refresh-local-connectors"]) == nil)
    let help = try #require(ContextPanelEntryPoint.accountSnapshotResult(arguments: ["--account-snapshot", "--help"]))
    #expect(help.exitCode == 0)
    #expect(!help.standardOutput.isEmpty)
    #expect(help.standardError.isEmpty)
    let usage = String(decoding: help.standardOutput, as: UTF8.self)
    #expect(usage.contains("--account-snapshot"))
    for arguments in [["--storage-root"], ["--unknown", "private-secret"], ["--help", "--refresh-local-connectors"]] {
        let result = try #require(ContextPanelEntryPoint.accountSnapshotResult(arguments: ["--account-snapshot"] + arguments))
        #expect(result.exitCode == 64)
        #expect(result.standardOutput.isEmpty)
        #expect(!result.standardError.isEmpty)
        #expect(!String(decoding: result.standardError, as: UTF8.self).contains("private-secret"))
    }
}

@Test func agentSnapshotIncludesAllAccountsAndUsesIndependentBurnAndResetData() throws {
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [
        agentConfiguration("a"), agentConfiguration("b"), agentConfiguration("c"),
        agentConfiguration("d", provider: .anthropic), agentConfiguration("e", provider: .anthropic),
        agentConfiguration("f", provider: .google)
    ])
    let history = (0...2).map { index in
        let at = agentNow.addingTimeInterval(Double(index - 2) * 1_800)
        let limits = [
            agentLimit("a", used: 10 + index * 2, at: at),
            agentLimit("b", used: 10 + index * 20, at: at),
            agentLimit("d", used: 21, at: at, provider: .anthropic)
        ]
        return StoredUsageSnapshot(savedAt: at, snapshot: UsageSnapshot(generatedAt: at, limits: limits),
            reports: limits.map { limit in
                StoredProviderReport(provider: limit.provider, accountID: limit.accountID,
                    configuredAccountID: limit.configuredAccountID, accountName: "Ignored",
                    generatedAt: at, status: .healthy, errorMessage: nil)
            })
    }
    let stored = try #require(history.last)
    let export = AgentAccountSnapshot(configuration: config, stored: stored, history: history, now: agentNow)
    #expect(export.accounts.count == config.accounts.count)
    let a = try #require(export.accounts.first { $0.label == "Local a" })
    let b = try #require(export.accounts.first { $0.label == "Local b" })
    #expect(a.windows.first?.burn?.unitsPerHour == 4)
    #expect(b.windows.first?.burn?.unitsPerHour == 40)
    #expect(a.windows.first?.naturalResetAt == stored.snapshot.limits.first?.resetsAt)
    #expect(export.accounts.first { $0.label == "Local d" }?.state == .available)
    #expect(export.accounts.first { $0.label == "Local e" }?.state == .notConnected)
    #expect(export.accounts.first { $0.label == "Local f" }?.state == .unknown)
    #expect(export.accounts.allSatisfy { $0.bankedResets.summary == nil && $0.bankedResets.state != .available })
}

@Test(arguments: [-SnapshotFreshness.appMaximumAge - 1, 120])
func agentSnapshotDoesNotOfferBurnForOldOrFutureObservations(offset: TimeInterval) throws {
    let at = agentNow.addingTimeInterval(offset)
    let stored = StoredUsageSnapshot(savedAt: agentNow,
        snapshot: UsageSnapshot(generatedAt: agentNow, limits: [agentLimit("a", used: 30, at: at)]))
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [agentConfiguration("a")])
    let export = AgentAccountSnapshot(configuration: config, stored: stored, history: [stored], now: agentNow)
    let row = try #require(export.accounts.first)
    #expect(row.state == .stale)
    #expect(row.windows.first?.burn == nil)
    #expect(row.windows.first?.observedAt == at)
}

@Test func agentSnapshotKeepsBankedResetDatesSeparateFromNaturalResetsAndUnknownCoverage() throws {
    let reset = ProviderResetCreditSummary(availableCount: 2, observedAt: agentNow, coverage: .partial,
        knownExpiries: [agentNow.addingTimeInterval(3_600)])
    let report = StoredProviderReport(provider: .anthropic, accountID: "d", configuredAccountID: "d",
        accountName: "Ignored", generatedAt: agentNow, resetCredits: reset, status: .healthy, errorMessage: nil)
    let stored = StoredUsageSnapshot(savedAt: agentNow,
        snapshot: UsageSnapshot(generatedAt: agentNow, limits: [agentLimit("d", used: 21, at: agentNow, provider: .anthropic)]),
        reports: [report])
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [agentConfiguration("d", provider: .anthropic)])
    let row = try #require(AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow).accounts.first)
    #expect(row.bankedResets.state == .available)
    #expect(row.bankedResets.summary == reset)
    #expect(row.bankedResets.unknownExpiryCount == 1)
    #expect(row.windows.first?.naturalResetAt != reset.earliestKnownExpiry)
    let later = AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow.addingTimeInterval(3_601))
    #expect(later.accounts.first?.bankedResets.state == .stale)
    #expect(later.accounts.first?.bankedResets.summary?.availableCount == reset.availableCount - reset.knownExpiries.count)
    #expect(later.accounts.first?.bankedResets.summary?.knownExpiries.isEmpty == true)
    #expect(later.accounts.first?.windows.first?.used == row.windows.first?.used)
}

@Test func agentSnapshotJSONKeepsTypedEmailButExcludesRawDiagnosticsPathsAndProviderIdentity() throws {
    var account = agentConfiguration("person@example.invalid")
    account.displayName = "Local person@example.invalid /private/source auth"
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow, limits: []),
        reports: [StoredProviderReport(provider: .openAI, accountID: account.id, configuredAccountID: account.id,
            accountName: "credential-derived@example.invalid", generatedAt: agentNow, status: .failure,
            errorMessage: "Bearer private-secret; raw response")])
    let export = AgentAccountSnapshot(configuration: AccountConfigurationDocument(updatedAt: agentNow, accounts: [account]),
        stored: stored, history: [], now: agentNow)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(export)
    let json = try #require(String(data: data, encoding: .utf8))
    #expect(export.accounts.first?.label.contains("person@example.invalid") == true)
    #expect(export.accounts.first?.id.contains("person@example.invalid") == false)
    #expect(!json.contains("credential-derived@example.invalid"))
    #expect(!json.contains("/private/"))
    #expect(!json.contains("private-secret"))
    #expect(!json.contains("raw response"))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let rows = try #require(object["accounts"] as? [[String: Any]])
    #expect(rows.first?["usageCredits"] is NSNull)
    #expect(rows.first?["limitingWindowLabel"] is NSNull)
    let resets = try #require(rows.first?["bankedResets"] as? [String: Any])
    #expect(resets["summary"] is NSNull)
    #expect(resets["unknownExpiryCount"] is NSNull)
    #expect(export.accounts.first?.state == .unavailable)
}

@Test func agentSnapshotDoesNotTreatLegacyEarliestExpiryAsAllResetDates() {
    let legacy = ProviderResetCreditSummary(availableCount: 4, observedAt: agentNow,
        coverage: .complete, earliestKnownExpiry: agentNow.addingTimeInterval(86_400))
    let observation = AgentAccountSnapshot.BankedResets(state: .available, summary: legacy)
    #expect(observation.summary == legacy)
    #expect(observation.unknownExpiryCount == 3)
    let zero = ProviderResetCreditSummary(availableCount: 0, observedAt: agentNow, coverage: .countOnly)
    #expect(AgentAccountSnapshot.BankedResets(state: .available, summary: zero).unknownExpiryCount == 0)
}

@Test func agentSnapshotAccountObservationDoesNotAdvanceWhenSessionQuotaIsPolled() throws {
    let eventAt = agentNow.addingTimeInterval(-SnapshotFreshness.appMaximumAge * 0.8)
    var account = agentConfiguration("a")
    account.codexQuotaPath = "/not-read/account/sessions"
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [account])
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow,
        limits: [agentLimit("a", used: 30, at: eventAt)]),
        reports: [StoredProviderReport(provider: .openAI, accountID: "a", configuredAccountID: "a",
            accountName: "Ignored", generatedAt: agentNow, status: .healthy, errorMessage: nil)])
    let row = try #require(AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow).accounts.first)
    #expect(row.state == .available)
    #expect(row.observedAt == eventAt)
    #expect(row.observedAt != stored.reports.first?.generatedAt)
}

@Test func agentSnapshotRetainsConfigurationKeyWhenClaudeConnects() throws {
    let account = agentConfiguration("d", provider: .anthropic)
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [account])
    let empty = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow, limits: []))
    let before = try #require(AgentAccountSnapshot(configuration: config, stored: empty, history: [], now: agentNow).accounts.first)
    let logical = ConnectorRedactor.localAccountID(provider: .anthropic, stableID: account.id)
    let limit = UsageLimit(provider: .anthropic, accountID: logical, accountName: "Ignored", label: "Weekly",
        windowLabel: "Weekly", unit: .percent, used: 21, limit: 100, lastUpdatedAt: agentNow)
    let connected = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow, limits: [limit]),
        reports: [StoredProviderReport(provider: .anthropic, accountID: logical,
            accountName: "Ignored", generatedAt: agentNow, status: .healthy, errorMessage: nil)])
    let after = try #require(AgentAccountSnapshot(configuration: config, stored: connected, history: [], now: agentNow).accounts.first)
    #expect(before.state == .notConnected)
    #expect(after.state == .available)
    #expect(before.configurationID == after.configurationID)
}

@Test func agentSnapshotMatchesPanelScheduledResetPresentationWithExplicitAssumption() throws {
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [agentConfiguration("f", provider: .google)])
    let raw = UsageLimit(provider: .google, accountID: "f", configuredAccountID: "f", accountName: "Ignored",
        label: "Quota", windowLabel: "Weekly", unit: .percent, used: 100, limit: 100,
        resetsAt: agentNow.addingTimeInterval(-30), lastUpdatedAt: agentNow.addingTimeInterval(-60),
        freshnessMode: .eventDriven)
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow, limits: [raw]),
        reports: [StoredProviderReport(provider: .google, accountID: "f", configuredAccountID: "f",
            accountName: "Ignored", generatedAt: agentNow, status: .healthy, errorMessage: nil)])
    let presented = stored.snapshot.presented(at: agentNow)
    let panel = try #require(AccountCapacity.rows(configuration: config.accounts, snapshot: presented,
        reports: stored.reports, now: agentNow).first)
    let exported = try #require(AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow).accounts.first)
    #expect(exported.state == panel.state)
    #expect(exported.windows.first?.used == panel.limits.first?.used)
    #expect(exported.windows.first?.confidence == panel.limits.first?.confidence)
    #expect(exported.windows.first?.presentationAssumption == .scheduledReset)
    #expect(exported.windows.first?.naturalResetAt == panel.limits.first?.resetsAt)
}

@Test func agentSnapshotReaderFailsClosedAndDoesNotWriteOrReadAuthSources() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(throws: AgentAccountSnapshotReadError.self) { try AgentAccountSnapshot.read(rootDirectory: root, now: agentNow) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [agentConfiguration("a")])
    try AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json")).save(config)
    let stored = StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow,
        limits: [agentLimit("a", used: 20, at: agentNow)]))
    try JSONSnapshotStore(rootDirectory: root.appending(path: "Snapshots")).save(stored)
    let original = try Data(contentsOf: root.appending(path: "accounts.json"))
    let export = try AgentAccountSnapshot.read(rootDirectory: root, now: agentNow)
    #expect(export.accounts.first?.windows.first?.used == 20)
    #expect(try Data(contentsOf: root.appending(path: "accounts.json")) == original)
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "file-bookmarks.json").path))
    try Data("malformed".utf8).write(to: root.appending(path: "Snapshots/current-snapshot.json"))
    #expect(throws: AgentAccountSnapshotReadError.self) { try AgentAccountSnapshot.read(rootDirectory: root, now: agentNow) }
}

@Test func agentTypedLabelKeepsEmailButStillRedactsSecretsAndProviderWindowIdentity() throws {
    var account = agentConfiguration("a")
    account.displayName = "Typed@example.invalid"
    account.accountAliases = ["a": "Alias@example.invalid token=private-secret"]
    var limit = agentLimit("a", used: 20, at: agentNow)
    limit = UsageLimit(provider: limit.provider, accountID: limit.accountID, configuredAccountID: "a",
        accountName: "provider@example.invalid", label: "provider@example.invalid", unit: .percent,
        used: limit.used, limit: limit.limit, lastUpdatedAt: agentNow)
    let stored = StoredUsageSnapshot(savedAt: agentNow,
        snapshot: UsageSnapshot(generatedAt: agentNow, limits: [limit]))
    let row = try #require(AgentAccountSnapshot(configuration: AccountConfigurationDocument(updatedAt: agentNow, accounts: [account]),
        stored: stored, history: [], now: agentNow).accounts.first)
    #expect(row.label.contains("Alias@example.invalid"))
    #expect(!row.label.contains("private-secret"))
    #expect(row.windows.first?.label.contains("provider@example.invalid") == false)
    #expect(ConnectorRedactor.safeErrorDescription("Typed@example.invalid").contains("Typed@example.invalid") == false)
}

@Test func agentSnapshotDisplayUsesTheSameWordsAndNumbersAsTheApp() throws {
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [agentConfiguration("a"), agentConfiguration("b")])
    let history = (0...2).map { index in
        let at = agentNow.addingTimeInterval(Double(index - 2) * 1_800)
        let limits = [agentLimit("a", used: 70 + index * 5, at: at), agentLimit("b", used: 10, at: at)]
        return StoredUsageSnapshot(savedAt: at, snapshot: UsageSnapshot(generatedAt: at, limits: limits),
            reports: limits.map { StoredProviderReport(provider: $0.provider, accountID: $0.accountID,
                configuredAccountID: $0.configuredAccountID, accountName: "Ignored", generatedAt: at,
                status: .healthy, errorMessage: nil) })
    }
    let stored = try #require(history.last)
    let export = AgentAccountSnapshot(configuration: config, stored: stored, history: history, now: agentNow)
    let overview = AccountOverview(snapshot: stored.snapshot, reports: stored.reports,
        metadata: AccountDisplayMetadata.local(configuration: config.accounts, stored: stored, now: agentNow), now: agentNow,
        accountBurnRates: AccountBurnRateEstimator.observedBurnRates(current: stored.snapshot, history: history, now: agentNow))
    for account in overview.accounts {
        let display = try #require(export.accounts.first { $0.id == account.id }?.display)
        #expect(display.percentLeft == account.remainingText)
        #expect(display.state == account.stateText)
        #expect(display.pace == AccountNumbers.pace(account.paceRatio(now: agentNow)))
        #expect(display.runOut == account.earliestRunOut(now: agentNow).map { AccountTerms.runOut($0.date, now: agentNow) })
        let horizon = account.horizon(now: agentNow)
        #expect(display.outcome == AccountTerms.outcome(account, horizon, now: agentNow).title)
        #expect(display.outcomeShort == AccountTerms.outcomeShort(account, horizon, now: agentNow))
        #expect(display.runsOutAt == horizon.runOutAt && display.spareFraction == horizon.spare)
    }
    let sentence = AccountTerms.headline(overview.headline(now: agentNow))
    #expect(export.headline.lead == sentence.lead && export.headline.rest == sentence.rest)
    #expect(export.headline.runsOutBeforeResetAccountIDs == overview.runningShort(now: agentNow).map(\.account.id))
    let a = try #require(export.accounts.first { $0.label == "Local a" }?.display)
    #expect(a.percentLeft == "20%")
    #expect(a.runOut != nil)
    #expect(export.answers.closestAccountID == overview.closest?.id)
}

@Test func agentSnapshotExportsUsageCreditsForSharedRowsWithAndWithoutAccountIdentity() throws {
    let credits = ProviderUsageCreditSummary(hasCredits: true, unlimited: false, balance: 100)
    // Without an account identity, shared presentation still publishes the row; its credits come with it.
    let plain = agentConfiguration("plain")
    let plainStored = StoredUsageSnapshot(savedAt: agentNow,
        snapshot: UsageSnapshot(generatedAt: agentNow, limits: [agentLimit(plain.id, used: 20, at: agentNow)]),
        reports: [StoredProviderReport(provider: .openAI, accountID: plain.id, configuredAccountID: plain.id,
            accountName: "Ignored", generatedAt: agentNow, usageCredits: credits, status: .healthy, errorMessage: nil)])
    let document = CompanionSyncDocument(snapshot: CompanionSnapshot(storedSnapshot: plainStored,
        configuration: [plain], publisherID: "fixture"))
    let shared = AgentAccountSnapshot(configuration: AccountConfigurationDocument(updatedAt: agentNow, accounts: [plain]),
        stored: plainStored, history: [], now: agentNow, sharedDocument: document)
    #expect(shared.accounts.map(\.usageCredits) == [credits])

    let key = ProviderAccountIdentityKey.generate()
    let material = try #require(ProviderAccountIdentityMaterial(provider: .openAI, kind: .chatGPTAccountID, identifier: "account-a"))
    let identity = key.identity(for: material)
    let identified = agentConfiguration("identified")
    let identifiedStored = StoredUsageSnapshot(savedAt: agentNow,
        snapshot: UsageSnapshot(generatedAt: agentNow, limits: [UsageLimit(provider: .openAI, accountID: identity.accountID,
            configuredAccountID: identified.id, accountName: "Ignored", label: "Weekly", windowLabel: "Weekly", unit: .percent,
            used: 30, limit: 100, resetsAt: agentNow.addingTimeInterval(86_400), lastUpdatedAt: agentNow)]),
        reports: [StoredProviderReport(provider: .openAI, accountID: identity.accountID, configuredAccountID: identified.id,
            accountName: "Ignored", generatedAt: agentNow, usageCredits: credits, status: .healthy, errorMessage: nil,
            sharedAccountIdentity: identity)])
    let withIdentity = AgentAccountSnapshot(configuration: AccountConfigurationDocument(updatedAt: agentNow, accounts: [identified]),
        stored: identifiedStored, history: [], now: agentNow)
    #expect(withIdentity.accounts.map(\.usageCredits) == [credits])
}

// #1085: the recent two-hour pace beside the conservative burn, so a check sees an account that stopped moving.
@Test(arguments: [false, true])
func agentSnapshotExportsTheRecentPaceBesideTheConservativeBurn(shared: Bool) throws {
    let account = agentConfiguration("a")
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [account])
    func reading(minutesAgo: Int, used: Int) -> StoredUsageSnapshot {
        let at = agentNow.addingTimeInterval(TimeInterval(-minutesAgo * 60))
        return StoredUsageSnapshot(savedAt: at, snapshot: UsageSnapshot(generatedAt: at, limits: [agentLimit(account.id, used: used, at: at)]),
            reports: [StoredProviderReport(provider: .openAI, accountID: account.id, configuredAccountID: account.id,
                accountName: "Ignored", generatedAt: at, status: .healthy, errorMessage: nil)])
    }
    // A batch used 3 points an hour from 6 hours ago until 2 hours ago (to 45%), then the account stopped.
    // The conservative burn still averages 2 points an hour over 6 hours; the recent pace reads 0.
    let busy = stride(from: 360, to: 120, by: -5).map { reading(minutesAgo: $0, used: 33 + (360 - $0) / 20) }
    let idle = stride(from: 120, through: 0, by: -5).map { reading(minutesAgo: $0, used: 45) }
    func window(_ history: [StoredUsageSnapshot]) throws -> AgentAccountSnapshot.Window {
        let stored = try #require(history.last)
        let document = shared ? CompanionSyncDocument(snapshot: CompanionSnapshot(storedSnapshot: stored,
            configuration: [account], publisherID: "fixture")) : nil
        return try #require(AgentAccountSnapshot(configuration: config, stored: stored, history: history, now: agentNow,
            sharedDocument: document).accounts.first?.windows.first)
    }

    let stopped = try window(busy + idle)
    let burn = try #require(stopped.burn)
    let recent = try #require(stopped.recentBurn)
    #expect(abs(burn.unitsPerHour - 2) < 0.01)
    #expect(recent.unitsPerHour == 0)
    #expect(abs(recent.observedDurationHours - 2) < 0.01)
    #expect(recent.sampleCount == 25)
    let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(stopped)) as? [String: Any])
    #expect((json["recentBurn"] as? [String: Any])?["unitsPerHour"] as? Double == 0)

    // No readings in the last two hours: the conservative burn stands and the recent pace is unknown, not zero.
    let asleep = try window(busy + [reading(minutesAgo: 0, used: 45)])
    #expect(asleep.burn != nil)
    #expect(asleep.recentBurn == nil)
}

@Test(arguments: [false, true])
func codexAgentPromptAddsTheAppWarningToAccountNotesWithoutChangingSelection(shared: Bool) throws {
    let a = agentConfiguration("a")
    let b = agentConfiguration("b")
    let config = AccountConfigurationDocument(updatedAt: agentNow, accounts: [a, b])
    func reading(_ status: CodexAgentPromptStatus?, at observedAt: Date = agentNow) -> StoredUsageSnapshot {
        let report = StoredProviderReport(provider: .openAI, accountID: a.id, configuredAccountID: a.id,
            accountName: "Ignored", generatedAt: observedAt, codexAgentPromptStatus: status, status: .healthy, errorMessage: nil)
        return StoredUsageSnapshot(savedAt: agentNow, snapshot: UsageSnapshot(generatedAt: agentNow,
            limits: [agentLimit(a.id, used: 65, at: agentNow), agentLimit(b.id, used: 5, at: agentNow)]), reports: [report])
    }
    func ranking(_ stored: StoredUsageSnapshot) throws -> UseNextRanking {
        let document = shared ? CompanionSyncDocument(snapshot: CompanionSnapshot(storedSnapshot: stored,
            configuration: config.accounts, publisherID: "fixture")) : nil
        let result = AgentAccountSnapshot(configuration: config, stored: stored, history: [], now: agentNow, sharedDocument: document)
        return try #require(result.ranking.first { $0.provider == .openAI })
    }

    let model = try #require(CodexAgentPromptStatus.agentModels.first)
    let status = CodexAgentPromptStatus.changed(models: [model.name])
    let changed = reading(status)
    let overview = AccountOverview(snapshot: changed.snapshot, reports: changed.reports,
        metadata: AccountDisplayMetadata.local(configuration: config.accounts, stored: changed, now: agentNow), now: agentNow)
    let account = try #require(overview.accounts.first { $0.metadata.label == a.displayName })
    let warning = try #require(AccountTerms.codexAgentPromptWarning(account))
    let warned = try ranking(changed)
    let usual = try ranking(reading(.usual))
    let unknown = try ranking(reading(nil))
    let stale = try ranking(reading(status, at: agentNow.addingTimeInterval(-SnapshotFreshness.appMaximumAge - 1)))

    #expect(warned.useNextAccountID == warned.entries.first { $0.label == a.displayName }?.accountID)
    #expect(warned.useNextAccountID == usual.useNextAccountID)
    #expect(warned.launchOrder == usual.launchOrder)
    #expect(!overview.useNextRanking(provider: .openAI).entries.flatMap(\.notes).contains(warning))
    #expect(warned.entries.flatMap(\.notes).filter { $0 == warning } == [warning])
    #expect(usual == unknown)
    #expect(usual == stale)
    #expect(!usual.entries.flatMap(\.notes).contains(warning))
}
