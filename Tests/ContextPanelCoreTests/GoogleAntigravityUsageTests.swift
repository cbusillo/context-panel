import Foundation
import Testing

@testable import ContextPanelCore

@Test @MainActor func googleAntigravityUsagePublishesImmediatelyWithoutRefreshingOtherProviders() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let primary = JSONSnapshotStore(rootDirectory: root.appending(path: "snapshots"))
    let accountStore = AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json"))
    let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration = AccountConfigurationDocument(updatedAt: observedAt, accounts: [
        LocalProviderAccountConfiguration(id: "google", provider: .google, connectorKind: .googleAntigravityQuota, displayName: "Google"),
        LocalProviderAccountConfiguration(id: "duplicate", provider: .google, connectorKind: .googleAntigravityQuota, displayName: "Duplicate"),
        LocalProviderAccountConfiguration(id: "paused", provider: .google, connectorKind: .googleAntigravityQuota, displayName: "Paused", isEnabled: false),
        LocalProviderAccountConfiguration(id: "openai", provider: .openAI, connectorKind: .codexRateLimits, displayName: "OpenAI"),
    ])
    try accountStore.save(configuration)
    let siblingLimit = UsageLimit(id: "openai-limit", provider: .openAI, accountID: "openai", configuredAccountID: "openai",
        accountName: "OpenAI", label: "Weekly", unit: .percent, used: 25, limit: 100, lastUpdatedAt: observedAt.addingTimeInterval(-3_600))
    let sibling = ProviderConnectorReport(provider: .openAI, accountID: "openai", configuredAccountID: "openai",
        accountName: "OpenAI", generatedAt: observedAt.addingTimeInterval(-3_600), limits: [siblingLimit])
    try primary.save(StoredUsageSnapshot(savedAt: observedAt.addingTimeInterval(-3_600),
        refreshResult: ConnectorRefreshResult(generatedAt: observedAt.addingTimeInterval(-3_600), reports: [sibling])))
    let service = SnapshotRefreshService(accountStore: accountStore, stores: SnapshotRefreshStores(primary: primary),
        connectorFactory: { _ in
            Issue.record("Hook ingestion must not refresh other providers")
            return []
        }, promptCacheTelemetryReader: { _ in [] })
    let runner = SnapshotRefreshRunner(service: service, resetExpiryRefreshStore: nil,
        lock: SnapshotRefreshLock(lockURL: root.appending(path: "refresh.lock")))
    let bridge = GoogleAntigravityUsageSnapshotStore(snapshotURL: root.appending(path: "bridge/quota.json"))
    let payload = Data(#"""
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
      {"id":"gemini-weekly","remaining_fraction":0.8,"reset_time":"2027-01-16T09:00:00Z"}
    ]}]}}}
    """#.utf8)
    let result = try GoogleAntigravityUsageBridge.ingest(data: payload, observedAt: observedAt, store: bridge)
    guard case .saved = result else {
        Issue.record("Expected a saved Google observation")
        return
    }

    try await GoogleAntigravityUsageBridge.publish(store: bridge, configuration: configuration, runner: runner, now: { observedAt })

    let saved = try #require(primary.loadCurrent().snapshot)
    let google = try #require(saved.snapshot.limits.first { $0.provider == .google })
    #expect(primary.loadCurrent(policy: SnapshotStoreStalenessPolicy(maximumAge: 300), now: observedAt).status == .stale)
    #expect(google.lastUpdatedAt == observedAt)
    #expect(google.used == 20)
    #expect(google.configuredAccountID == "google")
    #expect(saved.snapshot.limits.filter { $0.provider == .google }.count == 1)
    #expect(saved.snapshot.limits.first { $0.provider == .openAI } == siblingLimit)

    let newerAt = observedAt.addingTimeInterval(20)
    _ = try GoogleAntigravityUsageBridge.ingest(data: payload, observedAt: newerAt, store: bridge)
    try await GoogleAntigravityUsageBridge.publish(store: bridge, configuration: configuration, runner: runner, now: { newerAt })
    try await GoogleAntigravityUsageBridge.publish(store: bridge, configuration: configuration, runner: runner, now: { newerAt.addingTimeInterval(1) })
    #expect(primary.loadCurrent().snapshot?.snapshot.limits.first { $0.provider == .google }?.lastUpdatedAt == newerAt)

    let lock = try #require(runner.lock)
    let acquired = try lock.tryHold()
    let hold = try #require(acquired)
    let latestAt = newerAt.addingTimeInterval(20)
    let writer = Task {
        defer { hold.release() }
        try await Task.sleep(for: .milliseconds(50))
        _ = try GoogleAntigravityUsageBridge.ingest(data: payload, observedAt: latestAt, store: bridge)
    }
    try await GoogleAntigravityUsageBridge.publish(store: bridge, configuration: configuration, runner: runner,
        now: { latestAt.addingTimeInterval(1) })
    try await writer.value
    #expect(primary.loadCurrent().snapshot?.snapshot.limits.first { $0.provider == .google }?.lastUpdatedAt == latestAt)
}

private final class GooglePublishKeychain: ProviderCredentialStoring, @unchecked Sendable {
    var storage: [String: Data] = [:]
    func load(accountID: String) throws -> Data? { storage[accountID] }
    func save(_ data: Data, accountID: String) throws { storage[accountID] = data }
}

// Breaks if the Stop hook's immediate publication drops Google's shared identity, which made Google
// flip between shared and local depending on which refresh ran last (#1269).
@Test @MainActor func googleStopHookPublicationSharesTheStatusLineAccount() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let primary = JSONSnapshotStore(rootDirectory: root.appending(path: "snapshots"))
    let accountStore = AccountConfigurationStore(configurationURL: root.appending(path: "accounts.json"))
    let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration = AccountConfigurationDocument(updatedAt: observedAt, accounts: [
        LocalProviderAccountConfiguration(id: "google", provider: .google, connectorKind: .googleAntigravityQuota, displayName: "Google"),
    ])
    try accountStore.save(configuration)
    let key = ProviderAccountIdentityKey(keyID: UUID(), secret: Data(repeating: 29, count: 32))!
    let remote = CompanionRemoteSyncStore(
        saveDocument: { _ in CompanionRemoteSyncOutcome(succeeded: true) },
        loadDocument: { _ in CompanionRemoteSyncLoadResult(result: CompanionSyncLoadResult(document: nil, status: .unknown),
            outcome: CompanionRemoteSyncOutcome(succeeded: false)) },
        resolveUserScope: { nil }, accountIdentityResolver: ProviderAccountIdentityResolver { key.identity(for: $0) })
    let publisher = CompanionSyncPublisher(stores: CompanionSyncStoreSet(stores: [CompanionSyncStore(documentURL: root.appending(path: "companion.json"))]),
        remoteStore: remote,
        widgetPreferencesStore: WidgetDisplayPreferencesStore(preferencesURL: root.appending(path: "preferences.json")),
        fastModeForecastSettingsStore: FastModeForecastSettingsStore(settingsURL: root.appending(path: "forecast.json")))
    let service = SnapshotRefreshService(accountStore: accountStore, stores: SnapshotRefreshStores(primary: primary),
        companionSyncPublisher: publisher, promptCacheTelemetryReader: { _ in [] })
    let runner = SnapshotRefreshRunner(service: service, resetExpiryRefreshStore: nil,
        lock: SnapshotRefreshLock(lockURL: root.appending(path: "refresh.lock")))
    let accounts = GoogleAntigravityAccountStore(store: GooglePublishKeychain())
    accounts.record(email: "person@example.invalid", now: observedAt.addingTimeInterval(-60))
    let bridge = GoogleAntigravityUsageSnapshotStore(snapshotURL: root.appending(path: "bridge/quota.json"))
    _ = try GoogleAntigravityUsageBridge.ingest(data: Data(#"""
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
      {"id":"gemini-weekly","remaining_fraction":0.8,"reset_time":"2027-01-16T09:00:00Z"}
    ]}]}}}
    """#.utf8), observedAt: observedAt, store: bridge)

    try await GoogleAntigravityUsageBridge.publish(store: bridge, configuration: configuration, runner: runner,
        accountStore: accounts, now: { observedAt })

    let report = try #require(primary.loadCurrent().snapshot?.reports.first { $0.provider == .google })
    #expect(report.accountIdentityStatus == .verified)
    #expect(report.sharedAccountIdentity != nil)
}
