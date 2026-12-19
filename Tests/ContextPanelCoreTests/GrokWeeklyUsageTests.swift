import Foundation
import Testing
@testable import ContextPanelCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let expiry = now.addingTimeInterval(14 * 86_400)
private let account = LocalProviderAccountConfiguration(
    id: "test-grok", provider: .grok, connectorKind: .grokWeeklyUsage, displayName: "Grok Premium"
)

@Test func grokWeeklyUsageKeepsPrepaidCreditsOutsideThePool() async throws {
    let http = GrokTestHTTP(usage: """
        {"usagePercent":1.06,"nextResetTimestampUtc":"2027-01-21T08:00:00.736Z",
         "hasAvailableUsage":true,"hasNonZeroIncludedLimit":true,"wouldRefuseSend":false,"prepaidAvailableCents":"1250"}
        """)
    let result = await grokConnector(http).refresh(now: now)
    let limit = try #require(result.snapshot.limits.only)
    let report = try #require(result.reports.only)
    #expect(limit.mainLimitWindow == .weekly)
    #expect(limit.usageRatio == 0.01)
    let reset = try #require(limit.resetsAt)
    #expect(abs(reset.timeIntervalSince1970 - 1_800_518_400.736) < 0.000_001)
    #expect(report.usageCredits?.balance == 12.50)
    #expect(report.accessState.kind == .available)
    let requests = await http.requests
    #expect(requests.map(\.url.path) == [
        "/auth/exchange_user_api_key",
        "/aiserver.v1.DashboardService/GetSandUsageStatus",
    ])
    #expect(requests.map { $0.headers["Authorization"] } == ["Bearer fixture-key", "Bearer fixture-session"])
    #expect(requests.last?.headers["Connect-Protocol-Version"] == "1")

    let persisted = try JSONDecoder().decode(StoredProviderReport.self, from: JSONEncoder().encode(StoredProviderReport(report: report)))
    let snapshot = WidgetSnapshot(state: .ready, generatedAt: now, limits: [limit], reports: [persisted], status: .healthy, message: "")
    let widgetAccount = try #require(snapshot.accountOverview(now: now, widgetsOnly: true).widgetPicks.only?.account)
    #expect(widgetAccount.longWindow?.remainingFraction == 0.99)
    #expect(widgetAccount.grokExtraUsageCredits == 12.50)
    #expect(widgetAccount.grokKeyNotice(now: now.addingTimeInterval(-1)) == nil)
    #expect(widgetAccount.grokKeyNotice(now: now)?.contains(expiry.formatted(date: .abbreviated, time: .omitted)) == true)
}

@Test func grokWeeklyUsageKeepsARejectedExchangeVisibleInTheWidget() async throws {
    let http = GrokTestHTTP(exchangeStatus: 401)
    let result = await grokConnector(http).refresh(now: now)
    let report = try #require(result.reports.only)
    #expect(await http.requests.count == 1)
    #expect(report.limits.isEmpty)
    #expect(report.accessState.kind == .signInRejected)
    let snapshot = WidgetSnapshot(state: .ready, generatedAt: now, limits: [], reports: [StoredProviderReport(report: report)],
                                  status: .failure, message: "")
    let widgetAccount = try #require(snapshot.accountOverview(now: now, widgetsOnly: true).widgetPicks.only?.account)
    #expect(widgetAccount.state == .unavailable)
    #expect(widgetAccount.stateText == AccountTerms.replaceGrokKey)
}

@Test func grokWeeklyUsagePreservesTheProviderBlockWithUnusedPercentage() async throws {
    let http = GrokTestHTTP(usage: """
        {"usagePercent":91,"nextResetTimestampUtc":"2027-01-21T08:00:00Z",
         "hasAvailableUsage":false,"hasNonZeroIncludedLimit":true,"wouldRefuseSend":true,"prepaidAvailableCents":0}
        """)
    let result = await grokConnector(http).refresh(now: now)
    let report = try #require(result.reports.only)
    #expect(report.limits.only?.usageRatio == 0.91)
    #expect(report.status == .limited)
    #expect(report.accessState.kind == .blockedUntilReset)
}

@Test func grokWeeklyUsageDoesNotMistakeAnUpstreamFailureForKeyRejection() async throws {
    for http in [GrokTestHTTP(exchangeStatus: 429), GrokTestHTTP(usage: "{}")] {
        let result = await grokConnector(http).refresh(now: now)
        let report = try #require(result.reports.only)
        #expect(report.status == .failure)
        #expect(report.accessState.kind == .unknown)
        #expect(report.credentialExpiresAt == expiry)
    }
}

@Test func grokWeeklyUsagePublishesWhileTheLegacyReaderKeepsUpdating() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json"))
    try config.save(AccountConfigurationDocument(updatedAt: now, accounts: [account]))
    let sync = CompanionSyncStore(documentURL: root.appending(path: "companion.json"))
    let remote = CompanionRemoteSyncStore(saveDocument: { document in
        struct LegacyUsage: Decodable {
            let snapshot: StrictLegacyCompanionDocument.Snapshot
        }
        guard let payload = try? CompanionSyncPayloadCodec.encode(document),
              let legacy = try? JSONDecoder.contextPanelISO8601.decode(LegacyUsage.self, from: payload),
              let current = try? CompanionSyncPayloadCodec.decode(payload) else {
            Issue.record("The outgoing usage could not be read by both companions.")
            return CompanionRemoteSyncOutcome(succeeded: false)
        }
        #expect(legacy.snapshot.limits.map(\.provider) == [.openAI])
        #expect(legacy.snapshot.limits.map(\.used) == [34])
        #expect(legacy.snapshot.publishedAt == now)
        #expect(Set(current.snapshot.limits.map(\.provider)) == [.openAI, .grok])
        return CompanionRemoteSyncOutcome(succeeded: true)
    }, loadDocument: { _ in
        CompanionRemoteSyncLoadResult(result: CompanionSyncLoadResult(document: nil, status: .unknown),
            outcome: CompanionRemoteSyncOutcome(succeeded: true, missingRecord: true))
    })
    let publisher = CompanionSyncPublisher(stores: CompanionSyncStoreSet(stores: [sync]), remoteStore: remote,
        widgetPreferencesStore: WidgetDisplayPreferencesStore(preferencesURL: root.appending(path: "widget.json")),
        fastModeForecastSettingsStore: FastModeForecastSettingsStore(settingsURL: root.appending(path: "forecast.json")),
        accountConfigurationURL: config.configurationURL)
    let result = await grokConnector(GrokTestHTTP(usage: """
        {"usagePercent":25,"nextResetTimestampUtc":"2027-01-21T08:00:00Z",
         "hasAvailableUsage":true,"hasNonZeroIncludedLimit":true,"wouldRefuseSend":false,"prepaidAvailableCents":"500"}
        """)).refresh(now: now)
    let openAI = UsageLimit(provider: .openAI, accountID: "openai-fixture", accountName: "OpenAI",
        label: "Weekly", windowLabel: "Weekly", unit: .percent, used: 34, limit: 100,
        resetsAt: now.addingTimeInterval(3_600), lastUpdatedAt: now, confidence: .observed)
    let snapshot = UsageSnapshot(generatedAt: now, limits: result.snapshot.limits + [openAI])
    let stored = StoredUsageSnapshot(savedAt: now, snapshot: snapshot, reports: result.reports.map(StoredProviderReport.init))
    let shared = publisher.presentationDocument(storedSnapshot: stored, now: now)
    let mac = WidgetSnapshot.fromCompanionSync(CompanionSyncLoadResult(document: shared, status: .healthy), now: now)
    let row = try #require(mac.accountOverview(now: now).accounts.first { $0.metadata.provider == .grok })
    let raw = try #require(stored.reports.only)
    #expect(row.id == AccountDisplayMetadata.safeID(.grok, raw.accountID))
    #expect(row.remainingFraction == 0.75)
    #expect(row.grokKeyExpiresAt == expiry)
    #expect(row.grokExtraUsageCredits == 5)
    let pool = try #require(stored.snapshot.mainLimitSummaries.first { $0.provider == .grok })
    let rate = ObservedBurnRate(limitID: pool.id, unitsPerHour: 2, observedDurationHours: 2, sampleCount: 1)
    let publication = await publisher.publishAll(storedSnapshot: stored, publishedAt: now, observedBurnRates: [pool.id: rate])
    #expect(publication.storeOutcomes.contains { $0.storeRole == remote.storeRole && $0.succeeded })
    let exported = try #require(sync.load(policy: .appDefault(maximumAge: SnapshotFreshness.appMaximumAge), now: now).document)
    #expect(exported.snapshot.providerStatuses.contains { $0.provider == .grok })
    #expect(exported.accountDisplayMetadata?.contains { $0.id == row.id } == true)
    #expect(exported.observedBurnRates[pool.id] == rate)
}

@Test func removingGrokKeepsMembershipIfKeychainRejectsDeletion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json"))
    let lock = SnapshotRefreshLock(lockURL: root.appending(path: "refresh.lock"))
    try store.save(AccountConfigurationDocument(updatedAt: now, accounts: [account]))

    await #expect(throws: CocoaError.self) {
        _ = try await store.removeAccount(id: account.id, lock: lock, now: now) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
    }
    #expect(store.load(now: now).document.accounts == [account])

    let result = try await store.removeAccount(id: account.id, lock: lock, now: now) { id in
        #expect(id == account.id)
    }
    #expect(result?.accounts.isEmpty == true)
    #expect(result?.globalRemovedDisplayIDs.isEmpty == true)
    #expect(result?.removedDisplayDates?.isEmpty != false)
}

private func grokConnector(_ http: GrokTestHTTP) -> GrokWeeklyUsageConnector {
    GrokWeeklyUsageConnector(account: account, credentialStore: GrokTestCredentialStore(), http: http)
}

private struct GrokTestCredentialStore: ProviderCredentialLoading {
    func load(accountID: String) throws -> Data? {
        try JSONEncoder().encode(GrokBuildCredential(key: "fixture-key", expiresAt: expiry))
    }
}

private actor GrokTestHTTP: ConnectorHTTPClient {
    let exchangeStatus: Int
    let usage: String
    private(set) var requests: [ConnectorHTTPRequest] = []

    init(exchangeStatus: Int = 200, usage: String = "{}") {
        self.exchangeStatus = exchangeStatus
        self.usage = usage
    }

    func data(for request: ConnectorHTTPRequest) async throws -> ConnectorHTTPResponse {
        requests.append(request)
        if requests.count == 1 {
            return ConnectorHTTPResponse(statusCode: exchangeStatus, data: Data(#"{"accessToken":"fixture-session"}"#.utf8))
        }
        return ConnectorHTTPResponse(statusCode: 200, data: Data(usage.utf8))
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
