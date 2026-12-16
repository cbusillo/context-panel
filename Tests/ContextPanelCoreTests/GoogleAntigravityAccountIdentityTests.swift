import Foundation
import Testing
@testable import ContextPanelCore

private let accountNow = Date(timeIntervalSince1970: 1_800_000_000)
private let accountKey = ProviderAccountIdentityKey(keyID: UUID(), secret: Data(repeating: 23, count: 32))!

private final class MemoryCredentialStore: ProviderCredentialStoring, @unchecked Sendable {
    var storage: [String: Data] = [:]
    var saves = 0
    func load(accountID: String) throws -> Data? { storage[accountID] }
    func save(_ data: Data, accountID: String) throws { storage[accountID] = data; saves += 1 }
}

private struct FixedSnapshotLoader: GoogleAntigravityQuotaSnapshotLoading {
    func load() throws -> GoogleAntigravityUsageSnapshot? {
        GoogleAntigravityUsageSnapshot(observedAt: accountNow, buckets: [
            GoogleAntigravityUsageBucket(id: "gemini-weekly", remainingFraction: 0.5, resetsAt: accountNow.addingTimeInterval(86_400)),
        ])
    }
}

private func statusLine(email: String?) -> Data {
    var payload: [String: Any] = ["cwd": "/tmp", "quota": ["gemini-weekly": ["remaining_fraction": 0.5]]]
    if let email { payload["email"] = email }
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func connector(_ store: GoogleAntigravityAccountStore?, resolves: Bool = true) -> GoogleAntigravityQuotaConnector {
    GoogleAntigravityQuotaConnector(
        accounts: [GoogleAntigravityAccountConfiguration(accountID: "google-antigravity-default")],
        snapshotLoader: FixedSnapshotLoader(),
        identityResolver: resolves ? ProviderAccountIdentityResolver { accountKey.identity(for: $0) } : nil,
        accountStore: store
    )
}

// Breaks if Google never gets a shared identity, which keeps it off every other device (#1269).
@Test func googleReportSharesTheStatusLineAccountUnderItsOwnHistory() async throws {
    let store = GoogleAntigravityAccountStore(store: MemoryCredentialStore())
    #expect(GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "Person@Example.invalid"),
        store: store, now: accountNow.addingTimeInterval(-60)))
    let shared = try #require(await connector(store).refresh(now: accountNow).reports.first)
    let local = try #require(await connector(nil).refresh(now: accountNow).reports.first)

    let material = try #require(ProviderAccountIdentityMaterial.googleAccount(email: "person@example.invalid"))
    #expect(shared.accountIdentityStatus == .verified)
    #expect(shared.accountID == material.localHistoryID(configurationID: "google-antigravity-default"))
    #expect(shared.sharedAccountIdentity == accountKey.identity(for: material).bound(toLocalAccountID: shared.accountID))
    #expect(shared.legacyAccountID == local.accountID)
    #expect(shared.limits.allSatisfy { $0.accountID == shared.accountID })
    #expect(local.sharedAccountIdentity == nil)
    #expect(local.accountIdentityStatus == .notExposedByConnector)
}

// Breaks if a newly signed-in account claims the quota the previous account left behind.
@Test func googleNeverSharesQuotaObservedBeforeTheAccountWasFirstSeen() async throws {
    let store = GoogleAntigravityAccountStore(store: MemoryCredentialStore())
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "first@example.invalid"), store: store, now: accountNow.addingTimeInterval(-600))
    let first = try #require(await connector(store).refresh(now: accountNow).reports.first)
    // The quota fixture was observed at accountNow; a switch after that must not inherit it.
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "second@example.invalid"), store: store, now: accountNow.addingTimeInterval(30))
    let switched = try #require(await connector(store).refresh(now: accountNow.addingTimeInterval(60)).reports.first)
    let unverified = try #require(await connector(nil).refresh(now: accountNow).reports.first)

    #expect(first.accountIdentityStatus == .verified)
    #expect(switched.sharedAccountIdentity == nil)
    #expect(switched.accountID == unverified.accountID)
    // A switch in the same second as the reading still counts: times keep full precision.
    let sameSecond = GoogleAntigravityAccountStore(store: MemoryCredentialStore())
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "second@example.invalid"), store: sameSecond, now: accountNow.addingTimeInterval(0.2))
    #expect(sameSecond.material(now: accountNow.addingTimeInterval(1), quotaObservedAt: accountNow) == nil)
    #expect(sameSecond.material(now: accountNow.addingTimeInterval(1), quotaObservedAt: accountNow.addingTimeInterval(0.4)) != nil)
    // Seeing the same account again keeps its first sighting, so the earlier quota stays unclaimed.
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "second@example.invalid"), store: store, now: accountNow.addingTimeInterval(5_000))
    #expect(try #require(await connector(store).refresh(now: accountNow.addingTimeInterval(5_000)).reports.first).sharedAccountIdentity == nil)
}

// Breaks if a switched or abandoned account keeps sharing after its last reading goes stale.
@Test func googleStopsSharingAWeekAfterTheLastStatusLineReading() async throws {
    let store = GoogleAntigravityAccountStore(store: MemoryCredentialStore())
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "person@example.invalid"), store: store, now: accountNow.addingTimeInterval(-60))
    let later = accountNow.addingTimeInterval(GoogleAntigravityAccountStore.freshness + 60)
    let report = try #require(await connector(store).refresh(now: later).reports.first)
    #expect(report.sharedAccountIdentity == nil)
    #expect(report.accountIdentityStatus == .providerIdentityUnavailable)
    #expect(try #require(await connector(store, resolves: false).refresh(now: accountNow).reports.first).accountIdentityStatus == .resolutionNotEnabled)
}

// Breaks if the status line, which runs on every agent state change, writes the Keychain each time.
@Test func statusLineWritesTheAccountOnlyWhenItChangesOrHourly() {
    let keychain = MemoryCredentialStore()
    let store = GoogleAntigravityAccountStore(store: keychain)
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "person@example.invalid"), store: store, now: accountNow)
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "PERSON@example.invalid"), store: store, now: accountNow.addingTimeInterval(60))
    #expect(keychain.saves == 1)
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "other@example.invalid"), store: store, now: accountNow.addingTimeInterval(120))
    #expect(keychain.saves == 2)
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "other@example.invalid"), store: store, now: accountNow.addingTimeInterval(4_000))
    #expect(keychain.saves == 3)
    #expect(!GoogleAntigravityAccountBridge.ingest(data: statusLine(email: nil), store: store, now: accountNow))
    #expect(!GoogleAntigravityAccountBridge.ingest(data: Data("not json".utf8), store: store, now: accountNow))
    #expect(keychain.saves == 3)
}
