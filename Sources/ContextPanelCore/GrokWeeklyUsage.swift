import Foundation

public struct GrokBuildCredential: Codable, Sendable {
    let key: String
    public let expiresAt: Date

    public init?(key: String, expiresAt: Date) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 8192,
              trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.key = trimmed
        self.expiresAt = expiresAt
    }
}

public struct GrokWeeklyUsageConnector: ProviderConnector {
    public let provider: Provider = .grok
    private let account: LocalProviderAccountConfiguration
    private let credentialStore: any ProviderCredentialLoading
    private let http: any ConnectorHTTPClient

    public init(account: LocalProviderAccountConfiguration, credentialStore: any ProviderCredentialLoading,
                http: any ConnectorHTTPClient = URLSessionConnectorHTTPClient()) {
        self.account = account
        self.credentialStore = credentialStore
        self.http = http
    }

    public func refresh(now: Date) async -> ConnectorRefreshResult {
        let accountID = ConnectorRedactor.localAccountID(provider: provider, stableID: account.id)
        let name = account.displayName.isEmpty ? "Grok Premium" : account.displayName
        var expiry: Date?
        func result(limits: [UsageLimit] = [], credits: ProviderUsageCreditSummary? = nil,
                    status: UsageStatus = .failure, access: ProviderAccessState = .unknown,
                    message: String? = nil) -> ConnectorRefreshResult {
            ConnectorRefreshResult(generatedAt: now, reports: [
                ProviderConnectorReport(provider: provider, accountID: accountID, configuredAccountID: account.id,
                    accountName: name, generatedAt: now, limits: limits, usageCredits: credits,
                    credentialExpiresAt: expiry, status: status, accessState: access, errorMessage: message)
            ])
        }

        do {
            guard let data = try credentialStore.load(accountID: account.id) else {
                return result(message: "Add a Grok Build key in Settings.")
            }
            let credential = try JSONDecoder().decode(GrokBuildCredential.self, from: data)
            expiry = credential.expiresAt

            let exchange = try await post("/auth/exchange_user_api_key", bearer: credential.key)
            if exchange.statusCode == 401 || exchange.statusCode == 403 {
                return result(access: ProviderAccessState(kind: .signInRejected), message: AccountTerms.replaceGrokKey)
            }
            let session = try decode(Session.self, response: exchange)
            let path = "/aiserver.v1.DashboardService/GetSandUsageStatus"
            let usage = try decode(WeeklyUsage.self, response: try await post(path, bearer: session.accessToken, connect: true))
            let reset = try (try? Date(usage.nextResetTimestampUtc, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? Date(usage.nextResetTimestampUtc, strategy: .iso8601)
            guard reset > now, usage.usagePercent.isFinite, usage.usagePercent >= 0,
                  usage.hasNonZeroIncludedLimit else {
                return result(message: "Grok did not return a current weekly pool.")
            }

            let includedExhausted = usage.usagePercent >= 100 || !usage.hasAvailableUsage || usage.wouldRefuseSend
            let used = Int(min(usage.usagePercent.rounded(), includedExhausted ? 100 : 99))
            let limit = UsageLimit(provider: provider, accountID: accountID, configuredAccountID: account.id,
                accountName: name, label: "Grok weekly pool", windowLabel: "Weekly", unit: .percent,
                used: used, limit: 100, resetsAt: reset,
                lastUpdatedAt: now, confidence: .observed, statusOverride: includedExhausted ? .limited : nil)
            let balance = usage.prepaidAvailableCents.map { Double($0) / 100 }
            let credits = balance.map { ProviderUsageCreditSummary(hasCredits: $0 > 0, unlimited: false, balance: $0) }
            let access: ProviderAccessState.Kind
            if !usage.hasAvailableUsage || usage.wouldRefuseSend {
                access = .blockedUntilReset
            } else if includedExhausted {
                access = .paidFallbackActive
            } else {
                access = .available
            }
            return result(limits: [limit], credits: credits, status: limit.status,
                          access: ProviderAccessState(kind: access, resetsAt: reset))
        } catch {
            return result(message: "Grok usage could not be updated.")
        }
    }

    private func post(_ path: String, bearer: String, connect: Bool = false) async throws -> ConnectorHTTPResponse {
        var headers = ["Authorization": "Bearer " + bearer, "Content-Type": "application/json"]
        if connect { headers["Connect-Protocol-Version"] = "1" }
        let url = URL(string: "https://api2.cursor.sh" + path)!
        return try await http.data(for: ConnectorHTTPRequest(url: url, method: "POST", headers: headers, body: Data("{}".utf8)))
    }

    private func decode<T: Decodable>(_ type: T.Type, response: ConnectorHTTPResponse) throws -> T {
        guard response.statusCode == 200 else {
            throw ConnectorError.redactedHTTPFailure(operation: "Grok usage", statusCode: response.statusCode)
        }
        return try JSONDecoder().decode(type, from: response.data)
    }

    private struct Session: Decodable {
        let accessToken: String
    }

    private struct WeeklyUsage: Decodable {
        let usagePercent: Double
        let nextResetTimestampUtc: String
        let hasAvailableUsage: Bool
        let hasNonZeroIncludedLimit: Bool
        let wouldRefuseSend: Bool
        let prepaidAvailableCents: Int?

        enum CodingKeys: String, CodingKey {
            case usagePercent, nextResetTimestampUtc, hasAvailableUsage, hasNonZeroIncludedLimit, wouldRefuseSend
            case prepaidAvailableCents
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            usagePercent = try fields.decode(Double.self, forKey: .usagePercent)
            nextResetTimestampUtc = try fields.decode(String.self, forKey: .nextResetTimestampUtc)
            hasAvailableUsage = try fields.decode(Bool.self, forKey: .hasAvailableUsage)
            hasNonZeroIncludedLimit = try fields.decode(Bool.self, forKey: .hasNonZeroIncludedLimit)
            wouldRefuseSend = try fields.decode(Bool.self, forKey: .wouldRefuseSend)
            let cents = (try? fields.decode(Int.self, forKey: .prepaidAvailableCents))
                ?? (try? fields.decode(String.self, forKey: .prepaidAvailableCents)).flatMap(Int.init)
            prepaidAvailableCents = cents.flatMap { $0 >= 0 ? $0 : nil }
        }
    }
}
