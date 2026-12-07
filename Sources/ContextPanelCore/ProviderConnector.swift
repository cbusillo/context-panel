import Foundation

public enum ConnectorError: LocalizedError, Equatable, Sendable {
    case missingAuth(String)
    case invalidAuth(String)
    case httpFailure(operation: String, statusCode: Int)
    case redactedHTTPFailure(operation: String, statusCode: Int)
    case nonHTTPResponse(String)
    case processFailure(operation: String, exitCode: Int32)
    case decodingFailure(String)
    case foregroundRefreshRequired(String)

    public var errorDescription: String? {
        switch self {
        case let .missingAuth(message),
             let .invalidAuth(message),
             let .nonHTTPResponse(message),
             let .decodingFailure(message),
             let .foregroundRefreshRequired(message):
            return message
        case let .httpFailure(operation, statusCode):
            if statusCode == 401 || statusCode == 403 {
                return "\(operation) was not authorized. Reauthorize this account and try again."
            }
            if statusCode == 429 {
                return "\(operation) is rate limited. Try again after the provider reset window."
            }
            return "\(operation) returned HTTP \(statusCode); raw body redacted"
        case let .redactedHTTPFailure(operation, statusCode):
            return "\(operation) returned HTTP \(statusCode); raw body redacted"
        case let .processFailure(operation, exitCode):
            return "\(operation) failed with exit code \(exitCode); stderr redacted"
        }
    }
}

public enum ProviderResetCreditCoverage: String, Codable, Equatable, Sendable {
    case countOnly
    case partial
    case complete

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = (try? container.decode(String.self))
            .flatMap(Self.init(rawValue:)) ?? .countOnly
    }

    fileprivate var selectionRank: Int {
        switch self {
        case .countOnly: 0
        case .partial: 1
        case .complete: 2
        }
    }
}

public struct ProviderResetCreditSummary: Codable, Equatable, Sendable {
    public let availableCount: Int
    public let observedAt: Date
    public let coverage: ProviderResetCreditCoverage
    public let earliestKnownExpiry: Date?
    public let knownExpiries: [Date]
    /// Claude resets are full weekly refills; this counts grants of any other kind, flagged rather than valued.
    public let unrecognizedKindCount: Int
    public let excludedOfferCount: Int
    /// Claude inventories before this marker mixed general resets with offers and model grants.
    public let generalWeeklyOnly: Bool

    enum CodingKeys: String, CodingKey {
        case availableCount, observedAt, coverage, earliestKnownExpiry, knownExpiries, unrecognizedKindCount, excludedOfferCount, generalWeeklyOnly
    }

    public init(
        availableCount: Int,
        observedAt: Date,
        coverage: ProviderResetCreditCoverage,
        earliestKnownExpiry: Date? = nil,
        knownExpiries: [Date] = [],
        unrecognizedKindCount: Int = 0, excludedOfferCount: Int = 0, generalWeeklyOnly: Bool = false
    ) {
        let normalizedCount = max(0, availableCount)
        self.availableCount = normalizedCount
        self.unrecognizedKindCount = max(0, unrecognizedKindCount)
        self.excludedOfferCount = max(0, excludedOfferCount)
        self.generalWeeklyOnly = generalWeeklyOnly
        self.observedAt = observedAt
        let dates = Array(knownExpiries.sorted().prefix(normalizedCount))
        let earliest = dates.first ?? earliestKnownExpiry
        self.knownExpiries = coverage == .countOnly || normalizedCount == 0 ? [] : dates
        if normalizedCount == 0 || earliest == nil {
            self.coverage = .countOnly
            self.earliestKnownExpiry = nil
        } else {
            self.coverage = coverage
            self.earliestKnownExpiry = coverage == .countOnly ? nil : earliest
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            availableCount: try container.decode(Int.self, forKey: .availableCount),
            observedAt: try container.decode(Date.self, forKey: .observedAt),
            coverage: try container.decode(ProviderResetCreditCoverage.self, forKey: .coverage),
            earliestKnownExpiry: try container.decodeIfPresent(Date.self, forKey: .earliestKnownExpiry),
            knownExpiries: try container.decodeIfPresent([Date].self, forKey: .knownExpiries) ?? [],
            unrecognizedKindCount: try container.decodeIfPresent(Int.self, forKey: .unrecognizedKindCount) ?? 0,
            excludedOfferCount: try container.decodeIfPresent(Int.self, forKey: .excludedOfferCount) ?? 0,
            generalWeeklyOnly: try container.decodeIfPresent(Bool.self, forKey: .generalWeeklyOnly) ?? false
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(availableCount, forKey: .availableCount)
        try container.encode(observedAt, forKey: .observedAt)
        try container.encode(coverage, forKey: .coverage)
        try container.encodeIfPresent(earliestKnownExpiry, forKey: .earliestKnownExpiry)
        try container.encode(knownExpiries, forKey: .knownExpiries)
        // Absent unless a grant of another kind appears, so ordinary payloads are unchanged.
        if unrecognizedKindCount > 0 { try container.encode(unrecognizedKindCount, forKey: .unrecognizedKindCount) }
        if excludedOfferCount > 0 { try container.encode(excludedOfferCount, forKey: .excludedOfferCount) }
        if generalWeeklyOnly { try container.encode(true, forKey: .generalWeeklyOnly) }
    }

    static func preferred(_ lhs: Self?, _ rhs: Self?) -> Self? {
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        if lhs.observedAt != rhs.observedAt {
            return lhs.observedAt > rhs.observedAt ? lhs : rhs
        }
        if lhs.availableCount != rhs.availableCount {
            return lhs.availableCount < rhs.availableCount ? lhs : rhs
        }
        if lhs.coverage != rhs.coverage {
            return lhs.coverage.selectionRank > rhs.coverage.selectionRank ? lhs : rhs
        }
        return (lhs.earliestKnownExpiry ?? .distantFuture) <= (rhs.earliestKnownExpiry ?? .distantFuture) ? lhs : rhs
    }

    /// An expired entitlement disappears; this never redeems a reset or changes utilization.
    public func presented(at now: Date) -> Self {
        let dates = knownExpiries.isEmpty ? earliestKnownExpiry.map { [$0] } ?? [] : knownExpiries
        let expired = dates.filter { $0 <= now }
        guard !expired.isEmpty else { return self }
        let future = dates.filter { $0 > now }
        let remaining = max(0, availableCount - expired.count)
        let coverage: ProviderResetCreditCoverage = future.count == remaining ? .complete : (future.isEmpty ? .countOnly : .partial)
        return Self(availableCount: remaining, observedAt: observedAt, coverage: coverage, knownExpiries: future,
                    unrecognizedKindCount: unrecognizedKindCount, excludedOfferCount: excludedOfferCount, generalWeeklyOnly: generalWeeklyOnly)
    }

    public func expiries(after now: Date) -> [Date] {
        let dates = knownExpiries.isEmpty ? earliestKnownExpiry.map { [$0] } ?? [] : knownExpiries
        return dates.filter { $0 > now }.sorted()
    }

    /// From this reading to `new` at `now`: how many resets left by expiring, and whether any left another way (applied).
    /// A count that rose, or fell only by resets whose expiry passed, spent nothing.
    public func change(to new: Self, at now: Date) -> (expired: Int, spent: Bool) {
        let carried = presented(at: now)
        let expired = min(availableCount - carried.availableCount, max(0, availableCount - new.availableCount))
        return (expired, new.availableCount < carried.availableCount)
    }
}

public extension Collection where Element == StoredProviderReport {
    func resetCreditTransitionDates(after now: Date) -> [Date] {
        Array(Set(flatMap { report -> [Date] in
            guard let summary = report.resetCredits else { return [] }
            return summary.knownExpiries.isEmpty
                ? summary.earliestKnownExpiry.map { [$0] } ?? [] : summary.knownExpiries
        }.filter { $0 > now })).sorted()
    }
}

/// Only normalized credit quantities cross the adapter boundary.
public struct ProviderUsageCreditSummary: Codable, Equatable, Sendable {
    public let hasCredits: Bool
    public let unlimited: Bool
    public let balance: Double?
    /// When the balance expires, as the provider reports it. OpenAI reports none, so a date entered in Settings stands in (#1099).
    public let expiresAt: Date?

    public init(hasCredits: Bool, unlimited: Bool, balance: Double?, expiresAt: Date? = nil) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.expiresAt = expiresAt
    }
}

public struct ProviderConnectorReport: Equatable, Sendable {
    public let provider: Provider
    public let accountID: String
    public let configuredAccountID: String?
    public let accountName: String
    public let generatedAt: Date
    public let limits: [UsageLimit]
    public let resetCredits: ProviderResetCreditSummary?
    public let usageCredits: ProviderUsageCreditSummary?
    /// Whether the provider lists a cyber access program for this login; nil when the read failed or said nothing.
    public let cyberAccess: Bool?
    /// Whether Codex starts this login's default model with the ChatGPT agent prompt (#1223); nil when unknown.
    public let chatGPTAgentPrompt: Bool?
    public let status: UsageStatus
    public let accessState: ProviderAccessState
    public let errorMessage: String?
    public let legacyAccountID: String?
    public let sharedAccountIdentity: SharedProviderAccountIdentity?
    public let accountIdentityStatus: ProviderAccountIdentityStatus

    public init(
        provider: Provider,
        accountID: String,
        configuredAccountID: String? = nil,
        accountName: String,
        generatedAt: Date,
        limits: [UsageLimit],
        resetCredits: ProviderResetCreditSummary? = nil,
        usageCredits: ProviderUsageCreditSummary? = nil,
        cyberAccess: Bool? = nil,
        chatGPTAgentPrompt: Bool? = nil,
        status: UsageStatus? = nil,
        accessState: ProviderAccessState = .unknown,
        errorMessage: String? = nil,
        legacyAccountID: String? = nil,
        sharedAccountIdentity: SharedProviderAccountIdentity? = nil,
        accountIdentityStatus: ProviderAccountIdentityStatus = .unverified
    ) {
        self.provider = provider
        self.accountID = accountID
        self.configuredAccountID = configuredAccountID
        self.accountName = accountName
        self.generatedAt = generatedAt
        self.limits = limits
        self.resetCredits = resetCredits
        self.usageCredits = usageCredits
        self.cyberAccess = cyberAccess
        self.chatGPTAgentPrompt = chatGPTAgentPrompt
        self.status = status ?? UsageSnapshot(generatedAt: generatedAt, limits: limits).aggregateStatus
        self.accessState = accessState.retainingCurrentProviderObservation(for: self.status)
        self.errorMessage = errorMessage.map(ConnectorRedactor.safeErrorDescription)
        self.legacyAccountID = legacyAccountID
        self.sharedAccountIdentity = sharedAccountIdentity?.matches(provider: provider, accountID: accountID) == true ? sharedAccountIdentity : nil
        self.accountIdentityStatus = SharedProviderAccountIdentity.status(accountIdentityStatus, identity: self.sharedAccountIdentity)
    }
}

public struct ConnectorRefreshResult: Equatable, Sendable {
    public let generatedAt: Date
    public let reports: [ProviderConnectorReport]
    /// Per-source outcomes before logical-account deduplication, for callers that
    /// must establish whether every configured source completed successfully.
    public let sourceReports: [ProviderConnectorReport]
    public let promptCacheObservations: [PromptCacheObservation]

    public init(
        generatedAt: Date,
        reports: [ProviderConnectorReport],
        promptCacheObservations: [PromptCacheObservation] = [],
        sourceReports: [ProviderConnectorReport]? = nil
    ) {
        self.generatedAt = generatedAt
        self.reports = reports
        self.sourceReports = sourceReports ?? reports
        self.promptCacheObservations = promptCacheObservations
    }

    public var snapshot: UsageSnapshot {
        UsageSnapshot(generatedAt: generatedAt, limits: reports.flatMap(\.limits))
    }
}

public protocol ProviderConnector: Sendable {
    var provider: Provider { get }

    func refresh(now: Date) async -> ConnectorRefreshResult
}

public struct FailingProviderConnector: ProviderConnector {
    public let provider: Provider
    private let accountID: String
    private let accountName: String
    private let message: String
    private let status: UsageStatus

    public init(provider: Provider, accountID: String, accountName: String, message: String, status: UsageStatus = .failure) {
        self.provider = provider
        self.accountID = accountID
        self.accountName = accountName
        self.message = message
        self.status = status
    }

    public func refresh(now: Date) async -> ConnectorRefreshResult {
        ConnectorRefreshResult(generatedAt: now, reports: [
            ProviderConnectorReport(
                provider: provider,
                accountID: accountID,
                accountName: accountName,
                generatedAt: now,
                limits: [],
                status: status,
                errorMessage: message
            ),
        ])
    }
}

public struct ProviderConnectorRuntime: Sendable {
    private let connectors: [any ProviderConnector]

    public init(connectors: [any ProviderConnector]) {
        self.connectors = connectors
    }

    public func refreshAll(now: Date = Date()) async -> ConnectorRefreshResult {
        var reports: [ProviderConnectorReport] = []
        var promptCacheObservations: [PromptCacheObservation] = []
        for connector in connectors {
            let result = await connector.refresh(now: now)
            reports.append(contentsOf: result.reports)
            promptCacheObservations.append(contentsOf: result.promptCacheObservations)
        }
        return ConnectorRefreshResult(
            generatedAt: now,
            reports: Self.deduplicatedReports(reports),
            promptCacheObservations: Self.deduplicatedPromptCacheObservations(promptCacheObservations),
            sourceReports: reports
        )
    }

    private static func deduplicatedReports(_ reports: [ProviderConnectorReport]) -> [ProviderConnectorReport] {
        var indexesByAccount: [ConnectorProviderAccountKey: Int] = [:]
        var deduplicated: [ProviderConnectorReport] = []
        deduplicated.reserveCapacity(reports.count)

        for report in reports {
            let key = ConnectorProviderAccountKey(provider: report.provider, accountID: report.accountID)
            if let existingIndex = indexesByAccount[key] {
                let existing = deduplicated[existingIndex]
                let configuredAccountID = existing.configuredAccountID ?? report.configuredAccountID
                var merged = existing
                if existing.limits.isEmpty, !report.limits.isEmpty {
                    merged = report.replacingMissingConfiguredAccountID(
                        with: configuredAccountID,
                        accountName: mergedAccountName(existing: existing, report: report, prefersReportOnTie: true)
                    )
                } else if existing.configuredAccountID == nil || existing.limits.contains(where: { $0.configuredAccountID == nil }) {
                    merged = existing.replacingMissingConfiguredAccountID(
                        with: configuredAccountID,
                        accountName: mergedAccountName(
                            existing: existing,
                            report: report,
                            prefersReportOnTie: existing.limits.isEmpty
                        )
                    )
                }
                deduplicated[existingIndex] = merged.replacingCredits(
                    reset: ProviderResetCreditSummary.preferred(existing.resetCredits, report.resetCredits),
                    usage: merged.usageCredits ?? existing.usageCredits ?? report.usageCredits,
                    cyberAccess: merged.cyberAccess ?? existing.cyberAccess ?? report.cyberAccess,
                    chatGPTAgentPrompt: merged.chatGPTAgentPrompt ?? existing.chatGPTAgentPrompt ?? report.chatGPTAgentPrompt
                )
            } else {
                indexesByAccount[key] = deduplicated.count
                deduplicated.append(report)
            }
        }

        return deduplicated
    }

    private static func deduplicatedPromptCacheObservations(
        _ observations: [PromptCacheObservation]
    ) -> [PromptCacheObservation] {
        var seen = Set<String>()
        return observations.filter { observation in
            seen.insert(observation.id).inserted
        }
    }

    private static func mergedAccountName(
        existing: ProviderConnectorReport,
        report: ProviderConnectorReport,
        prefersReportOnTie: Bool = false
    ) -> String? {
        guard existing.accountName.caseInsensitiveCompare(report.accountName) != .orderedSame else { return nil }
        let reportSpecificity = accountNameSpecificity(report.accountName)
        let existingSpecificity = accountNameSpecificity(existing.accountName)
        if reportSpecificity > existingSpecificity || (prefersReportOnTie && reportSpecificity == existingSpecificity) {
            return report.accountName
        }
        if existingSpecificity > reportSpecificity {
            return existing.accountName
        }
        return nil
    }

    private static func accountNameSpecificity(_ accountName: String) -> Int {
        var score = accountName.isEmpty ? 0 : 1
        if accountName.contains("@") { score += 2 }
        if accountName.contains(" · ") { score += 1 }
        return score
    }
}

private extension ProviderConnectorReport {
    func replacingMissingConfiguredAccountID(with fallback: String?, accountName replacementAccountName: String? = nil) -> ProviderConnectorReport {
        guard let fallback else { return self }
        return ProviderConnectorReport(
            provider: provider,
            accountID: accountID,
            configuredAccountID: fallback,
            accountName: replacementAccountName ?? accountName,
            generatedAt: generatedAt,
            limits: limits.map { $0.replacingMissingConfiguredAccountID(with: fallback, accountName: replacementAccountName) },
            resetCredits: resetCredits,
            usageCredits: usageCredits,
            cyberAccess: cyberAccess,
            chatGPTAgentPrompt: chatGPTAgentPrompt,
            status: status,
            accessState: accessState,
            errorMessage: errorMessage,
            legacyAccountID: legacyAccountID,
            sharedAccountIdentity: sharedAccountIdentity,
            accountIdentityStatus: accountIdentityStatus
        )
    }

    func replacingCredits(reset: ProviderResetCreditSummary?, usage: ProviderUsageCreditSummary?, cyberAccess cyber: Bool?,
                          chatGPTAgentPrompt prompt: Bool?) -> ProviderConnectorReport {
        guard resetCredits != reset || usageCredits != usage || cyberAccess != cyber || chatGPTAgentPrompt != prompt else { return self }
        return ProviderConnectorReport(
            provider: provider,
            accountID: accountID,
            configuredAccountID: configuredAccountID,
            accountName: accountName,
            generatedAt: generatedAt,
            limits: limits,
            resetCredits: reset,
            usageCredits: usage,
            cyberAccess: cyber,
            chatGPTAgentPrompt: prompt,
            status: status,
            accessState: accessState,
            errorMessage: errorMessage,
            legacyAccountID: legacyAccountID,
            sharedAccountIdentity: sharedAccountIdentity,
            accountIdentityStatus: accountIdentityStatus
        )
    }
}

extension UsageLimit {
    func replacingMissingConfiguredAccountID(with fallback: String, accountName replacementAccountName: String? = nil) -> UsageLimit {
        guard configuredAccountID != fallback || replacementAccountName != nil else { return self }
        return UsageLimit(
            id: id,
            provider: provider,
            accountID: accountID,
            configuredAccountID: fallback,
            accountName: replacementAccountName ?? accountName,
            label: label,
            windowLabel: windowLabel,
            modelLabel: modelLabel,
            unit: unit,
            used: used,
            limit: limit,
            resetsAt: resetsAt,
            lastUpdatedAt: lastUpdatedAt,
            confidence: confidence,
            statusOverride: statusOverride,
            note: note
        )
    }
}

private struct ConnectorProviderAccountKey: Hashable {
    let provider: Provider
    let accountID: String
}

public struct ConnectorHTTPRequest: Sendable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let body: Data?
    public let timeoutInterval: TimeInterval?

    public init(url: URL, method: String, headers: [String: String] = [:], body: Data? = nil, timeoutInterval: TimeInterval? = nil) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeoutInterval = timeoutInterval
    }
}

public struct ConnectorHTTPResponse: Sendable {
    public let statusCode: Int
    public let data: Data

    public init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

public protocol ConnectorHTTPClient: Sendable {
    func data(for request: ConnectorHTTPRequest) async throws -> ConnectorHTTPResponse
}

public struct URLSessionConnectorHTTPClient: ConnectorHTTPClient {
    private let timeoutInterval: TimeInterval

    public init(timeoutInterval: TimeInterval = 20) {
        self.timeoutInterval = timeoutInterval
    }

    public func data(for request: ConnectorHTTPRequest) async throws -> ConnectorHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeoutInterval ?? timeoutInterval
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw ConnectorError.nonHTTPResponse("provider request returned a non-HTTP response")
        }
        return ConnectorHTTPResponse(statusCode: http.statusCode, data: data)
    }
}

public enum ConnectorRedactor {
    public static func redact(_ value: String) -> String {
        EvidenceRedactor.redact(value)
    }

    public static func safeErrorDescription(_ error: Error) -> String {
        safeErrorDescription(error.localizedDescription)
    }

    public static func safeErrorDescription(_ value: String) -> String {
        safeErrorDescription(value, preservingTypedEmail: false)
    }

    public static func safeErrorDescription(_ value: String, preservingTypedEmail: Bool) -> String {
        EvidenceRedactor.redact(value, preservingTypedEmail: preservingTypedEmail)
            .replacingOccurrences(
                of: #"https?://[^\s]+"#,
                with: "[url redacted]",
                options: [.regularExpression, .caseInsensitive]
            )
            .replacingOccurrences(
                of: #"(?<![:/])/(?:[^/\s]+/)*[^/\s]+"#,
                with: "[local path]",
                options: .regularExpression
            )
    }

    public static func redactedPath(_ path: String) -> String {
        let expanded = NSString(string: path).expandingTildeInPath
        let home = ContextPanelLocations.realUserHomeDirectory().path
        if expanded.hasPrefix(home) {
            return "~" + expanded.dropFirst(home.count)
        }
        return URL(fileURLWithPath: expanded).lastPathComponent
    }

    public static func localAccountID(provider: Provider, path: String) -> String {
        "\(provider.rawValue)-\(fnv1a(path))"
    }

    public static func localAccountID(provider: Provider, stableID: String) -> String {
        "\(provider.rawValue)-\(fnv1a(stableID))"
    }

    private static func fnv1a(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
