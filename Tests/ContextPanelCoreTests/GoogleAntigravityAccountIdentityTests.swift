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
@Test func googleReportSharesTheStatusLineAccountAndKeepsItsLocalAccountID() async throws {
    let store = GoogleAntigravityAccountStore(store: MemoryCredentialStore())
    #expect(GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "Person@Example.invalid"), store: store, now: accountNow))
    let shared = try #require(await connector(store).refresh(now: accountNow).reports.first)
    let local = try #require(await connector(nil).refresh(now: accountNow).reports.first)

    #expect(shared.accountIdentityStatus == .verified)
    let identity = try #require(shared.sharedAccountIdentity)
    #expect(identity == accountKey.identity(for: try #require(.googleAccount(email: "person@example.invalid"))).bound(toLocalAccountID: local.accountID))
    #expect(shared.accountID == local.accountID)
    #expect(local.sharedAccountIdentity == nil)
    #expect(local.accountIdentityStatus == .notExposedByConnector)
}

// Breaks if a switched or abandoned account keeps sharing after its last reading goes stale.
@Test func googleStopsSharingAWeekAfterTheLastStatusLineReading() async throws {
    let store = GoogleAntigravityAccountStore(store: MemoryCredentialStore())
    GoogleAntigravityAccountBridge.ingest(data: statusLine(email: "person@example.invalid"), store: store, now: accountNow)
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
