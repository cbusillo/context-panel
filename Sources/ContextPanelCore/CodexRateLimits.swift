import Foundation

public enum CodexRateLimitReachedType: String, Codable, Equatable, Sendable {
    case rateLimitReached = "rate_limit_reached"
    case workspaceOwnerCreditsDepleted = "workspace_owner_credits_depleted"
    case workspaceMemberCreditsDepleted = "workspace_member_credits_depleted"
    case workspaceOwnerUsageLimitReached = "workspace_owner_usage_limit_reached"
    case workspaceMemberUsageLimitReached = "workspace_member_usage_limit_reached"
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let rawValue = try? container.decode(String.self) else {
            self = .unknown
            return
        }
        self = Self(rawValue: rawValue) ?? .unknown
    }
}

public struct CodexRateLimitWindow: Codable, Equatable, Sendable {
    public let usedPercent: Double
    public let windowMinutes: Int?
    public let resetsAt: Date?

    public init(usedPercent: Double, windowMinutes: Int?, resetsAt: Date?) {
        self.usedPercent = max(0, min(usedPercent, 100))
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
    }
}

public struct CodexCreditsSnapshot: Codable, Equatable, Sendable {
    public let hasCredits: Bool
    public let unlimited: Bool
    public let balance: String?

    public init(hasCredits: Bool, unlimited: Bool, balance: String?) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance
    }
}

public struct CodexRateLimitSnapshot: Equatable, Identifiable, Sendable {
    public let id: String
    public let limitName: String?
    public let planType: String
    public let primary: CodexRateLimitWindow?
    public let secondary: CodexRateLimitWindow?
    public let credits: CodexCreditsSnapshot?
    public let rateLimitReachedType: CodexRateLimitReachedType?
    /// Codex says usage is blocked now, whatever the window percentages show.
    public let usageBlocked: Bool

    public init(
        id: String,
        limitName: String?,
        planType: String,
        primary: CodexRateLimitWindow?,
        secondary: CodexRateLimitWindow?,
        credits: CodexCreditsSnapshot?,
        rateLimitReachedType: CodexRateLimitReachedType?,
        usageBlocked: Bool = false
    ) {
        self.id = id
        self.limitName = limitName
        self.planType = planType
        self.primary = primary
        self.secondary = secondary
        self.credits = credits
        self.rateLimitReachedType = rateLimitReachedType
        self.usageBlocked = usageBlocked
    }

    public var displayName: String {
        limitName ?? (id == "codex" ? "Codex" : id)
    }

    /// A used-up plan window that Codex still lets the account work past, because usage credits cover it.
    /// Nil whenever Codex says usage is blocked, so a blocked account is never credit-backed.
    public var creditBackedAccess: ProviderAccessState? {
        let saturated = [primary, secondary].compactMap { $0 }.filter { $0.usedPercent >= 100 }
        guard !saturated.isEmpty, !usageBlocked, let credits, credits.hasCredits || credits.unlimited else { return nil }
        let resets = saturated.compactMap(\.resetsAt)
        return ProviderAccessState(kind: .paidFallbackActive, resetsAt: resets.count == saturated.count ? resets.max() : nil)
    }
}

public struct CodexModelAvailability: Equatable, Sendable {
    private let normalizedIdentifiers: Set<String>
    private let standaloneGPTFamilies: Set<GPTFamily>

    public init(identifiers: some Sequence<String>) {
        let identifierValues = Array(identifiers)
        normalizedIdentifiers = Set(identifierValues.map(Self.normalize).filter { !$0.isEmpty })
        standaloneGPTFamilies = Set(identifierValues.compactMap(Self.standaloneGPTFamily))
    }

    public var isEmpty: Bool {
        normalizedIdentifiers.isEmpty
    }

    public func contains(identifier: String) -> Bool {
        normalizedIdentifiers.contains(Self.normalize(identifier))
    }

    public func contains(limitName: String) -> Bool {
        contains(identifier: limitName)
    }

    fileprivate func containsAdditionalLimit(limitName: String, meteredFeature: String) -> Bool {
        if contains(identifier: limitName) || contains(identifier: meteredFeature) {
            return true
        }
        guard let family = Self.codexGPTFamily(limitName: limitName, meteredFeature: meteredFeature)
        else { return false }
        return standaloneGPTFamilies.contains(family)
    }

    fileprivate static func isModelSpecificLimitName(_ value: String) -> Bool {
        let normalized = normalize(value)
        return normalized.contains("gpt")
            || normalized.contains("codex")
            || normalized.range(of: #"^o[0-9]"#, options: .regularExpression) != nil
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func codexGPTFamily(limitName: String, meteredFeature: String) -> GPTFamily? {
        if let family = explicitlyCodexGPTFamily(in: limitName) {
            return family
        }
        if let family = explicitlyCodexGPTFamily(in: meteredFeature) {
            return family
        }
        let featureTokens = tokens(in: meteredFeature)
        guard featureTokens.first == "codex" else { return nil }
        return leadingGPTFamily(in: limitName)
    }

    private static func explicitlyCodexGPTFamily(in value: String) -> GPTFamily? {
        let components = tokens(in: value)
        guard components.count >= 4,
              components[3] == "codex"
        else { return nil }
        return gptFamily(from: Array(components.prefix(3)))
    }

    private static func standaloneGPTFamily(_ value: String) -> GPTFamily? {
        let components = tokens(in: value)
        guard components.count == 3 else { return nil }
        return gptFamily(from: components)
    }

    private static func leadingGPTFamily(in value: String) -> GPTFamily? {
        let components = tokens(in: value)
        guard components.count >= 3 else { return nil }
        return gptFamily(from: Array(components.prefix(3)))
    }

    private static func gptFamily(from components: [String]) -> GPTFamily? {
        guard components.count == 3,
              components[0] == "gpt",
              isASCIIDigits(components[1]),
              isASCIIDigits(components[2])
        else { return nil }
        return GPTFamily(major: components[1], minor: components[2])
    }

    private static func isASCIIDigits(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { character in
            character >= "0" && character <= "9"
        }
    }

    private static func tokens(in value: String) -> [String] {
        value.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private struct GPTFamily: Hashable {
        let major: String
        let minor: String
    }
}

public struct CodexAuthTokens: Codable, Equatable, Sendable {
    public let accessToken: String
    public let accountID: String?
    public let idToken: String?
    public let refreshToken: String?

    public init(accessToken: String, accountID: String?, idToken: String?, refreshToken: String? = nil) {
        self.accessToken = accessToken
        self.accountID = accountID
        self.idToken = idToken
        self.refreshToken = refreshToken
    }
}

private struct CodexAuthRecord: Equatable, Sendable {
    let tokens: CodexAuthTokens
    let accountName: String
    let stableID: String?
    let planType: String?
}

public enum CodexAuthFileParser {
    static let needsChatGPTSignIn = "Open Codex and sign in with your ChatGPT account."

    public static func tokens(from data: Data) throws -> CodexAuthTokens {
        let payload = try JSONDecoder().decode(CodexAuthFilePayload.self, from: data)
        guard let tokens = payload.tokens, !tokens.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConnectorError.invalidAuth(needsChatGPTSignIn)
        }
        return CodexAuthTokens(
            accessToken: tokens.accessToken,
            accountID: tokens.accountID,
            idToken: tokens.idToken,
            refreshToken: tokens.refreshToken
        )
    }

    fileprivate static func authRecords(from data: Data, accountName: String) throws -> [CodexAuthRecord] {
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           object.keys.contains("accounts") {
            // A catalog is authoritative, even when malformed. Never fall back
            // to an unrelated top-level token after an invalid catalog.
            guard let accountList = try? JSONDecoder().decode(CodexAuthAccountsFilePayload.self, from: data) else {
                throw ConnectorError.invalidAuth("Context Panel couldn't read your Codex sign-ins. Open Codex and sign in again.")
            }
            // CLI selection is not dashboard membership. Monitor every readable
            // ChatGPT account, even when active_account_id is absent or invalid.
            let chatGPTAccounts = accountList.accounts.filter { account in
                (account.mode == nil || account.mode == "chatgpt")
                    && !account.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && account.tokens?.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            let records = chatGPTAccounts.compactMap { account -> CodexAuthRecord? in
                guard let tokens = account.tokens else { return nil }
                let tokenIdentity = CodexTokenIdentity.extract(fromIDToken: tokens.idToken)
                let name = Self.accountDisplayName(
                    configuredName: accountName,
                    tokenIdentity: tokenIdentity,
                    fallbackSuffix: chatGPTAccounts.count == 1 ? nil : String(ConnectorRedactor.localAccountID(provider: .openAI, stableID: account.id).suffix(6))
                )
                return CodexAuthRecord(
                    tokens: CodexAuthTokens(
                        accessToken: tokens.accessToken,
                        accountID: tokens.accountID,
                        idToken: tokens.idToken,
                        refreshToken: tokens.refreshToken
                    ),
                    accountName: name,
                    stableID: account.id,
                    planType: tokenIdentity.planType
                )
            }
            if !records.isEmpty {
                return records
            }
            throw ConnectorError.invalidAuth("The configured Codex client's account catalog has no readable ChatGPT accounts.")
        }

        let authTokens = try tokens(from: data)
        let tokenIdentity = CodexTokenIdentity.extract(fromIDToken: authTokens.idToken)
        return [CodexAuthRecord(
            tokens: authTokens,
            accountName: Self.accountDisplayName(
                configuredName: accountName,
                tokenIdentity: tokenIdentity,
                fallbackSuffix: nil
            ),
            stableID: nil,
            planType: tokenIdentity.planType
        )]
    }

    private static func accountDisplayName(
        configuredName: String,
        tokenIdentity: CodexTokenIdentity,
        fallbackSuffix: String?
    ) -> String {
        let baseName = fallbackSuffix.map { "\(configuredName) \($0)" } ?? configuredName
        guard let planType = tokenIdentity.planType?.trimmingCharacters(in: .whitespacesAndNewlines), !planType.isEmpty else {
            return baseName
        }
        return "\(baseName) · \(planType)"
    }
}

public enum CodexAccountIDExtractor {
    public static func accountID(fromIDToken token: String?) -> String? {
        CodexTokenIdentity.extract(fromIDToken: token).chatGPTAccountID
    }
}

public struct CodexTokenIdentity: Equatable, Sendable {
    public let chatGPTAccountID: String?
    public let email: String?
    public let name: String?
    public let planType: String?
    public let userID: String?

    public init(chatGPTAccountID: String?, email: String?, name: String?, planType: String?, userID: String? = nil) {
        self.chatGPTAccountID = chatGPTAccountID
        self.email = email
        self.name = name
        self.planType = planType
        self.userID = userID
    }

    public static func extract(fromIDToken token: String?) -> CodexTokenIdentity {
        let empty = CodexTokenIdentity(chatGPTAccountID: nil, email: nil, name: nil, planType: nil)
        guard
            let object = jwtPayload(token),
            let auth = object["https://api.openai.com/auth"] as? [String: Any]
        else {
            return empty
        }
        return CodexTokenIdentity(
            chatGPTAccountID: auth["chatgpt_account_id"] as? String,
            email: object["email"] as? String,
            name: object["name"] as? String,
            planType: auth["chatgpt_plan_type"] as? String,
            userID: auth["chatgpt_user_id"] as? String
        )
    }

    /// The token's own `exp` claim, read locally so recovery copy can say "expired"; never logged.
    static func expiry(ofToken token: String?) -> Date? {
        guard let exp = jwtPayload(token)?["exp"] as? NSNumber else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    private static func jwtPayload(_ token: String?) -> [String: Any]? {
        guard let token else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 {
            payload.append("=")
        }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

public struct CodexAccountConfiguration: Equatable, Sendable {
    public let configuredAccountID: String?
    public let authPath: String
    public let accountAliases: [String: String]
    public let accountName: String
    public let endpoint: URL
    public let modelAvailabilityEndpoint: URL?
    public let cyberAccessEndpoint: URL?

    public init(
        configuredAccountID: String? = nil,
        authPath: String,
        accountName: String? = nil,
        endpoint: URL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!,
        modelAvailabilityEndpoint: URL? = nil,
        cyberAccessEndpoint: URL? = nil,
        accountAliases: [String: String] = [:]
    ) {
        self.configuredAccountID = configuredAccountID
        self.authPath = authPath
        self.accountAliases = accountAliases
        self.accountName = accountName ?? ConnectorRedactor.redactedPath(authPath)
        self.endpoint = endpoint
        self.modelAvailabilityEndpoint = modelAvailabilityEndpoint ?? Self.defaultModelAvailabilityEndpoint(for: endpoint)
        self.cyberAccessEndpoint = cyberAccessEndpoint
    }

    /// Codex hides models newer than the client; a high client version lists every model.
    public static let codexModelsEndpoint = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=999.0.0")!

    private static func defaultModelAvailabilityEndpoint(for endpoint: URL) -> URL? {
        guard endpoint.host == "chatgpt.com" else { return nil }
        return URL(string: "https://chatgpt.com/backend-api/models")
    }
}

/// Reuses one app import per refresh and remembers failed retries between refreshes.
public actor CodexSignInRecovery {
    private let requestImport: @Sendable () async -> Void
    private var failedAccounts: Set<String> = []
    private var lastImportRefresh: Date?

    public init(requestImport: @escaping @Sendable () async -> Void) {
        self.requestImport = requestImport
    }

    func requestRetry(for accountID: String, refreshStartedAt: Date) async throws -> Bool {
        try Task.checkCancellation()
        guard !failedAccounts.contains(accountID) else { return false }
        if lastImportRefresh != refreshStartedAt {
            await requestImport()
            try Task.checkCancellation()
            lastImportRefresh = refreshStartedAt
        }
        return true
    }

    func didFailRetry(for accountID: String) {
        failedAccounts.insert(accountID)
    }

    func didReadUsage(for accountID: String) {
        failedAccounts.remove(accountID)
    }
}

private struct CodexUsageSignInError: LocalizedError {
    let expired: Bool
    let errorDescription: String?
}

public struct CodexRateLimitConnector: ProviderConnector {
    public let provider: Provider = .openAI

    private let accounts: [CodexAccountConfiguration]
    private let httpClient: any ConnectorHTTPClient
    private let fileLoader: @Sendable (String) throws -> Data
    private let identityResolver: ProviderAccountIdentityResolver?
    private let signInRecovery: CodexSignInRecovery?

    public init(
        accounts: [CodexAccountConfiguration],
        httpClient: any ConnectorHTTPClient = URLSessionConnectorHTTPClient(),
        identityResolver: ProviderAccountIdentityResolver? = nil,
        signInRecovery: CodexSignInRecovery? = nil,
        fileLoader: @escaping @Sendable (String) throws -> Data = { path in
            try Data(contentsOf: URL(fileURLWithPath: NSString(string: path).expandingTildeInPath))
        }
    ) {
        self.accounts = accounts
        self.httpClient = httpClient
        self.fileLoader = fileLoader
        self.identityResolver = identityResolver
        self.signInRecovery = signInRecovery
    }

    public func refresh(now: Date) async -> ConnectorRefreshResult {
        var reports: [ProviderConnectorReport] = []
        reports.reserveCapacity(accounts.count)
        for account in accounts {
            reports.append(contentsOf: await refresh(account: account, now: now))
        }
        return ConnectorRefreshResult(generatedAt: now, reports: reports)
    }

    private func refresh(account: CodexAccountConfiguration, now: Date) async -> [ProviderConnectorReport] {
        do {
            let records = try CodexAuthFileParser.authRecords(
                from: try fileLoader(account.authPath),
                accountName: account.accountName
            )
            var reports: [ProviderConnectorReport] = []
            reports.reserveCapacity(records.count)
            for record in records {
                reports.append(try await refresh(authRecord: record, account: account, now: now))
            }
            return reports
        } catch {
            let localAccountID = ConnectorRedactor.localAccountID(provider: provider, path: account.authPath)
            return [ProviderConnectorReport(
                provider: provider,
                accountID: localAccountID,
                configuredAccountID: account.configuredAccountID,
                accountName: account.accountName,
                generatedAt: now,
                limits: [],
                status: .failure,
                errorMessage: error.localizedDescription
            )]
        }
    }

    private func refresh(
        authRecord: CodexAuthRecord,
        account: CodexAccountConfiguration,
        now: Date
    ) async throws -> ProviderConnectorReport {
        let auth = authRecord.tokens
        let providerAccountID = canonicalProviderAccountID(from: auth)
        let legacyLocalAccountID = providerAccountID.map {
            ConnectorRedactor.localAccountID(provider: provider, stableID: "chatgpt:\($0)")
        } ?? authRecord.stableID.map {
            ConnectorRedactor.localAccountID(provider: provider, stableID: "local:\($0)")
        } ?? ConnectorRedactor.localAccountID(provider: provider, path: account.authPath)

        let material = identityMaterial(auth: auth)
        let localAccountID = identityResolver == nil ? legacyLocalAccountID : material?.localHistoryID(configurationID: account.configuredAccountID ?? account.authPath) ?? CodexUnverifiedAccountIdentity.localID(configurationID: account.configuredAccountID ?? account.authPath, legacyAccountID: legacyLocalAccountID)
        let localName = account.accountAliases[localAccountID] ?? account.accountAliases[legacyLocalAccountID] ?? authRecord.accountName
        var observedResetCredits: ProviderResetCreditSummary?
        let identity = if let material, let identityResolver { await identityResolver.resolve(material)?.bound(toLocalAccountID: localAccountID) } else { nil as SharedProviderAccountIdentity? }
        do {
            let (data, auth) = try await fetchUsage(
                account: account, record: authRecord, localAccountID: localAccountID, homeName: localName, now: now
            )
            observedResetCredits = await resetCredits(
                for: account,
                auth: auth,
                usageData: data,
                observedAt: now
            )
            let availability = await modelAvailability(for: account, auth: auth, usageData: data)
            let models = await codexModels(for: account, auth: auth)
            let snapshots = try CodexUsagePayloadParser.snapshots(from: data, modelAvailability: availability)
            let observedAccountID = localAccountID
            let limits = snapshots.flatMap { snapshot in
                codexUsageLimits(
                    from: snapshot,
                    accountID: observedAccountID,
                    configuredAccountID: account.configuredAccountID,
                    accountName: localName,
                    observedAt: now
                )
            }
            return ProviderConnectorReport(
                provider: provider,
                accountID: observedAccountID,
                configuredAccountID: account.configuredAccountID,
                accountName: localName,
                generatedAt: now,
                limits: limits,
                resetCredits: observedResetCredits,
                usageCredits: snapshots.first?.credits.map {
                    ProviderUsageCreditSummary(hasCredits: $0.hasCredits, unlimited: $0.unlimited, balance: $0.balance.flatMap(Double.init))
                },
                cyberAccess: models.flatMap(CodexCyberAccessParser.cyberAccess(from:)),
                codexAgentPromptStatus: models.flatMap(CodexAgentPromptStatus.read(from:)),
                accessState: snapshots.first?.creditBackedAccess ?? .unknown,
                legacyAccountID: legacyLocalAccountID,
                sharedAccountIdentity: identity,
                accountIdentityStatus: identityResolver == nil ? .resolutionNotEnabled : (material == nil ? .providerIdentityUnavailable : .waitingForSharedKey)
            )
        } catch {
            let accessState: ProviderAccessState
            if let signInError = error as? CodexUsageSignInError {
                accessState = ProviderAccessState(kind: signInError.expired ? .signInExpired : .signInRejected)
            } else {
                accessState = .unknown
            }
            return ProviderConnectorReport(
                provider: provider,
                accountID: localAccountID,
                configuredAccountID: account.configuredAccountID,
                accountName: localName,
                generatedAt: now,
                limits: [],
                resetCredits: observedResetCredits?.presented(at: now),
                status: .failure,
                accessState: accessState,
                errorMessage: error.localizedDescription,
                legacyAccountID: legacyLocalAccountID,
                sharedAccountIdentity: identity,
                accountIdentityStatus: identityResolver == nil ? .resolutionNotEnabled : (material == nil ? .providerIdentityUnavailable : .waitingForSharedKey)
            )
        }
    }

    private func identityMaterial(auth: CodexAuthTokens) -> ProviderAccountIdentityMaterial? {
        let idClaims = CodexTokenIdentity.extract(fromIDToken: auth.idToken)
        let accessClaims = CodexTokenIdentity.extract(fromIDToken: auth.accessToken)
        if let a = idClaims.userID, let b = accessClaims.userID, a != b { return nil }
        guard let providerID = canonicalProviderAccountID(from: auth),
              let userID = idClaims.userID ?? accessClaims.userID, !userID.isEmpty,
              accessClaims.chatGPTAccountID == nil || accessClaims.chatGPTAccountID == providerID else { return nil }
        // Plan and optional-claim availability never select a second namespace.
        // Account-only tokens remain readable locally until the stable seat is established.
        return ProviderAccountIdentityMaterial(provider: .openAI, kind: .chatGPTAccountID,
            identifier: providerID, scope: "seat:" + userID)
    }

    private func resetCredits(
        for account: CodexAccountConfiguration,
        auth: CodexAuthTokens,
        usageData: Data,
        observedAt: Date
    ) async -> ProviderResetCreditSummary? {
        guard let availableCount = CodexUsagePayloadParser.resetCreditAvailableCount(from: usageData) else {
            return nil
        }
        let countOnly = ProviderResetCreditSummary(
            availableCount: availableCount,
            observedAt: observedAt,
            coverage: .countOnly
        )
        guard availableCount > 0, let endpoint = resetCreditDetailsEndpoint(for: account.endpoint) else {
            return countOnly
        }
        do {
            let data = try await fetchResetCreditDetails(endpoint: endpoint, auth: auth)
            return try CodexResetCreditDetailsParser.summary(
                from: data,
                observedAt: observedAt
            )
        } catch {
            return countOnly
        }
    }

    private func resetCreditDetailsEndpoint(for usageEndpoint: URL) -> URL? {
        switch usageEndpoint.path {
        case "/backend-api/wham/usage", "/api/codex/usage":
            return usageEndpoint.deletingLastPathComponent().appendingPathComponent("rate-limit-reset-credits")
        default:
            return nil
        }
    }

    private func modelAvailability(
        for account: CodexAccountConfiguration,
        auth: CodexAuthTokens,
        usageData: Data
    ) async -> CodexModelAvailability? {
        guard CodexUsagePayloadParser.hasAdditionalRateLimits(in: usageData), let endpoint = account.modelAvailabilityEndpoint else {
            return nil
        }
        do {
            let availability = try await fetchModelAvailability(endpoint: endpoint, auth: auth)
            return availability.isEmpty ? nil : availability
        } catch {
            return nil
        }
    }

    private func fetchUsage(
        account: CodexAccountConfiguration, record: CodexAuthRecord,
        localAccountID: String, homeName: String, now: Date
    ) async throws -> (Data, CodexAuthTokens) {
        var auth = record.tokens
        let sourceID = account.configuredAccountID ?? account.authPath
        let recoveryID = "\(sourceID):\(localAccountID)"
        var response = try await usageResponse(endpoint: account.endpoint, auth: auth)
        if isRejectedSignIn(response), isExpired(auth, now: now),
           let signInRecovery, try await signInRecovery.requestRetry(for: recoveryID, refreshStartedAt: now) {
            // The app has had time to import. Read only the same login, even if the
            // user's selected Codex login or the order of the catalog has changed.
            let records = try? CodexAuthFileParser.authRecords(
                from: fileLoader(account.authPath), accountName: account.accountName
            )
            let seat = identityMaterial(auth: record.tokens)?.localHistoryID(configurationID: sourceID)
            auth = records?.first(where: {
                $0.stableID == record.stableID
                    && canonicalProviderAccountID(from: $0.tokens) == canonicalProviderAccountID(from: record.tokens)
                    && identityMaterial(auth: $0.tokens)?.localHistoryID(configurationID: sourceID) == seat
            })?.tokens ?? auth
            do {
                response = try await usageResponse(endpoint: account.endpoint, auth: auth)
            } catch {
                try Task.checkCancellation()
                await signInRecovery.didFailRetry(for: recoveryID)
                if isExpired(auth, now: now) {
                    throw codexUsageAuthorizationError(auth: auth, homeName: homeName, now: now)
                }
                throw error
            }
            if !(200..<300).contains(response.statusCode) {
                await signInRecovery.didFailRetry(for: recoveryID)
            }
        }
        guard (200..<300).contains(response.statusCode) else {
            if isRejectedSignIn(response) {
                throw codexUsageAuthorizationError(auth: auth, homeName: homeName, now: now)
            }
            throw ConnectorError.httpFailure(operation: "Codex usage endpoint", statusCode: response.statusCode)
        }
        await signInRecovery?.didReadUsage(for: recoveryID)
        return (response.data, auth)
    }

    private func usageResponse(endpoint: URL, auth: CodexAuthTokens) async throws -> ConnectorHTTPResponse {
        try await httpClient.data(for: ConnectorHTTPRequest(url: endpoint, method: "GET", headers: authorizedHeaders(auth: auth)))
    }

    private func isRejectedSignIn(_ response: ConnectorHTTPResponse) -> Bool {
        response.statusCode == 401 || response.statusCode == 403
    }

    private func isExpired(_ auth: CodexAuthTokens, now: Date) -> Bool {
        CodexTokenIdentity.expiry(ofToken: auth.accessToken).map { $0 <= now } ?? false
    }

    private func codexUsageAuthorizationError(auth: CodexAuthTokens, homeName: String, now: Date) -> CodexUsageSignInError {
        if isExpired(auth, now: now) {
            return CodexUsageSignInError(expired: true, errorDescription: "Codex rejected an expired sign-in.")
        }
        let name = ConnectorRedactor.safeErrorDescription(homeName)
        let account = !name.isEmpty && name == homeName ? "“\(name)”" : "this account"
        let message = "Codex rejected the sign-in for \(account). Open Codex with that account and check that you're signed in."
        return CodexUsageSignInError(expired: false, errorDescription: message)
    }

    private func fetchModelAvailability(endpoint: URL, auth: CodexAuthTokens) async throws -> CodexModelAvailability {
        let response = try await httpClient.data(for: ConnectorHTTPRequest(url: endpoint, method: "GET", headers: authorizedHeaders(auth: auth)))
        guard (200..<300).contains(response.statusCode) else {
            throw ConnectorError.httpFailure(operation: "ChatGPT models endpoint", statusCode: response.statusCode)
        }
        return try CodexModelAvailabilityParser.availability(from: response.data)
    }

    private func codexModels(for account: CodexAccountConfiguration, auth: CodexAuthTokens) async -> Data? {
        guard let endpoint = account.cyberAccessEndpoint else { return nil }
        var headers = authorizedHeaders(auth: auth)
        headers["Cache-Control"] = "no-cache"
        guard let response = try? await httpClient.data(for: ConnectorHTTPRequest(url: endpoint, method: "GET", headers: headers)),
              (200..<300).contains(response.statusCode) else { return nil }
        return response.data
    }

    private func fetchResetCreditDetails(endpoint: URL, auth: CodexAuthTokens) async throws -> Data {
        let response = try await httpClient.data(for: ConnectorHTTPRequest(
            url: endpoint,
            method: "GET",
            headers: authorizedHeaders(auth: auth)
        ))
        guard (200..<300).contains(response.statusCode) else {
            throw ConnectorError.httpFailure(operation: "Codex reset-credit details endpoint", statusCode: response.statusCode)
        }
        return response.data
    }

    private func authorizedHeaders(auth: CodexAuthTokens) -> [String: String] {
        var headers = [
            "Authorization": "Bearer \(auth.accessToken)",
            "User-Agent": "context-panel",
            "Accept": "application/json",
        ]
        if let accountID = canonicalProviderAccountID(from: auth) {
            headers["ChatGPT-Account-Id"] = accountID
        }
        return headers
    }
}

private func canonicalProviderAccountID(from auth: CodexAuthTokens) -> String? {
    CodexAccountIDExtractor.accountID(fromIDToken: auth.idToken) ?? auth.accountID
        ?? CodexAccountIDExtractor.accountID(fromIDToken: auth.accessToken)
}

public func codexUsageLimits(
    from snapshot: CodexRateLimitSnapshot,
    accountID: String,
    configuredAccountID: String? = nil,
    accountName: String,
    observedAt: Date,
    statusOverride: UsageStatus? = nil
) -> [UsageLimit] {
    var limits: [UsageLimit] = []
    if let primary = snapshot.primary {
        limits.append(codexUsageLimit(
            snapshot: snapshot,
            window: primary,
            accountID: accountID,
            configuredAccountID: configuredAccountID,
            accountName: accountName,
            observedAt: observedAt,
            statusOverride: statusOverride
        ))
    }
    if let secondary = snapshot.secondary {
        limits.append(codexUsageLimit(
            snapshot: snapshot,
            window: secondary,
            accountID: accountID,
            configuredAccountID: configuredAccountID,
            accountName: accountName,
            observedAt: observedAt,
            statusOverride: statusOverride
        ))
    }
    return limits
}

public enum CodexUsagePayloadParser {
    public static func snapshots(from data: Data) throws -> [CodexRateLimitSnapshot] {
        try snapshots(from: data, modelAvailability: nil)
    }

    public static func snapshots(from data: Data, modelAvailability: CodexModelAvailability?) throws -> [CodexRateLimitSnapshot] {
        let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        return snapshots(from: payload, modelAvailability: modelAvailability)
    }

    public static func hasAdditionalRateLimits(in data: Data) -> Bool {
        guard let payload = try? JSONDecoder().decode(CodexUsagePayload.self, from: data) else { return false }
        return !payload.additionalRateLimits.isEmpty
    }

    static func resetCreditAvailableCount(from data: Data) -> Int? {
        guard let payload = try? JSONDecoder().decode(CodexResetCreditCountEnvelope.self, from: data) else { return nil }
        return payload.summary.map { max(0, $0.availableCount) }
    }

    private static func snapshots(from payload: CodexUsagePayload, modelAvailability: CodexModelAvailability?) -> [CodexRateLimitSnapshot] {
        let credits = payload.credits?.normalizedCredits
        let reachedType = payload.rateLimitReachedType?.normalizedKind
        // The Codex client's own rule: a recognized reached type or a reached spend control
        // stops usage, and included usage that is not allowed stops it unless credits cover it.
        // The block is account-wide, so model-specific limits share it.
        let usageBlocked = (reachedType.map { $0 != .unknown } ?? false)
            || payload.spendControl?.reached == true
            || (payload.rateLimit?.allowed == false && !(credits.map { $0.hasCredits || $0.unlimited } ?? false))
        var snapshots = [
            CodexRateLimitSnapshot(
                id: "codex",
                limitName: nil,
                planType: payload.planType,
                primary: payload.rateLimit?.primaryWindow?.normalizedWindow,
                secondary: payload.rateLimit?.secondaryWindow?.normalizedWindow,
                credits: credits,
                rateLimitReachedType: reachedType,
                usageBlocked: usageBlocked
            )
        ]

        let additionalRateLimits = payload.additionalRateLimits.filter { additional in
            guard let modelAvailability else { return true }
            guard CodexModelAvailability.isModelSpecificLimitName(additional.limitName)
                || CodexModelAvailability.isModelSpecificLimitName(additional.meteredFeature)
            else { return true }
            return modelAvailability.containsAdditionalLimit(
                limitName: additional.limitName,
                meteredFeature: additional.meteredFeature
            )
        }

        snapshots.append(contentsOf: additionalRateLimits.map { additional in
            CodexRateLimitSnapshot(
                id: additional.meteredFeature,
                limitName: additional.limitName,
                planType: payload.planType,
                primary: additional.rateLimit?.primaryWindow?.normalizedWindow,
                secondary: additional.rateLimit?.secondaryWindow?.normalizedWindow,
                credits: nil,
                rateLimitReachedType: nil,
                usageBlocked: usageBlocked
            )
        })

        return snapshots
    }
}

public enum CodexModelAvailabilityParser {
    public static func availability(from data: Data) throws -> CodexModelAvailability {
        let payload = try JSONDecoder().decode(CodexModelsPayload.self, from: data)
        return CodexModelAvailability(identifiers: payload.models.flatMap(\.identifiers))
    }
}

enum CodexResetCreditDetailsParser {
    static func summary(
        from data: Data,
        observedAt: Date
    ) throws -> ProviderResetCreditSummary {
        let payload = try JSONDecoder().decode(CodexResetCreditDetailsPayload.self, from: data)
        let availableCount = max(0, payload.availableCount)
        let expiries = payload.credits.compactMap { $0.trustworthyExpiry(observedAt: observedAt) }
        let coverage: ProviderResetCreditCoverage
        if expiries.isEmpty || expiries.count > availableCount {
            coverage = .countOnly
        } else if expiries.count == availableCount {
            coverage = .complete
        } else {
            coverage = .partial
        }
        return ProviderResetCreditSummary(
            availableCount: availableCount,
            observedAt: observedAt,
            coverage: coverage,
            earliestKnownExpiry: coverage == .countOnly ? nil : expiries.min(),
            knownExpiries: coverage == .countOnly ? [] : expiries
        )
    }
}

private struct CodexUsagePayload: Decodable {
    let planType: String
    let rateLimit: CodexRateLimitDetails?
    let credits: CodexCreditsDetails?
    let additionalRateLimits: [CodexAdditionalRateLimitDetails]
    let rateLimitReachedType: CodexReachedType?
    let spendControl: CodexSpendControlDetails?

    enum CodingKeys: String, CodingKey {
        case planType = "plan_type"
        case rateLimit = "rate_limit"
        case credits
        case additionalRateLimits = "additional_rate_limits"
        case rateLimitReachedType = "rate_limit_reached_type"
        case spendControl = "spend_control"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planType = try container.decodeIfPresent(String.self, forKey: .planType) ?? "unknown"
        rateLimit = try container.decodeIfPresent(CodexRateLimitDetails.self, forKey: .rateLimit)
        credits = try container.decodeIfPresent(CodexCreditsDetails.self, forKey: .credits)
        additionalRateLimits = try container.decodeIfPresent([CodexAdditionalRateLimitDetails].self, forKey: .additionalRateLimits) ?? []
        rateLimitReachedType = try container.decodeIfPresent(CodexReachedType.self, forKey: .rateLimitReachedType)
        spendControl = try? container.decodeIfPresent(CodexSpendControlDetails.self, forKey: .spendControl)
    }
}

private struct CodexSpendControlDetails: Decodable {
    let reached: Bool
}

private struct CodexResetCreditCountEnvelope: Decodable {
    let summary: CodexResetCreditCountDetails?

    enum CodingKeys: String, CodingKey {
        case summary = "rate_limit_reset_credits"
    }
}

private struct CodexResetCreditCountDetails: Decodable {
    let availableCount: Int

    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count"
    }
}

private struct CodexResetCreditDetailsPayload: Decodable {
    let credits: [CodexResetCreditDetail]
    let availableCount: Int

    enum CodingKeys: String, CodingKey {
        case credits
        case availableCount = "available_count"
    }
}

private struct CodexResetCreditDetail: Decodable {
    let id: String
    let resetType: String
    let status: String
    let grantedAt: String
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case resetType = "reset_type"
        case status
        case grantedAt = "granted_at"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        resetType = try container.decode(String.self, forKey: .resetType)
        status = try container.decode(String.self, forKey: .status)
        grantedAt = try container.decode(String.self, forKey: .grantedAt)
        guard ContextPanelDateFormatting.date(from: grantedAt) != nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .grantedAt,
                in: container,
                debugDescription: "Expected an RFC 3339 reset-credit grant timestamp."
            )
        }
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
    }

    func trustworthyExpiry(observedAt: Date) -> Date? {
        guard resetType == "codex_rate_limits",
              status == "available",
              let expiresAt,
              let expiry = ContextPanelDateFormatting.date(from: expiresAt),
              expiry > observedAt
        else {
            return nil
        }
        return expiry
    }
}

private struct CodexAuthFilePayload: Decodable {
    let tokens: CodexAuthTokenPayload?
}

private struct CodexAuthAccountsFilePayload: Decodable {
    let accounts: [CodexAuthListedAccountPayload]

    private enum CodingKeys: String, CodingKey {
        case accounts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A malformed or unsupported row must not hide valid sibling accounts.
        let entries = try container.decode([Entry].self, forKey: .accounts)
        accounts = entries.compactMap(\.account)
    }

    private struct Entry: Decodable {
        let account: CodexAuthListedAccountPayload?

        init(from decoder: Decoder) throws {
            account = try? CodexAuthListedAccountPayload(from: decoder)
        }
    }
}

private struct CodexAuthListedAccountPayload: Decodable {
    let id: String
    let mode: String?
    let label: String?
    let tokens: CodexAuthTokenPayload?
}

private struct CodexAuthTokenPayload: Decodable {
    let accessToken: String
    let accountID: String?
    let idToken: String?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case accountID = "account_id"
        case idToken = "id_token"
        case refreshToken = "refresh_token"
    }
}

private struct CodexRateLimitDetails: Decodable {
    let allowed: Bool?
    let primaryWindow: CodexWindowSnapshot?
    let secondaryWindow: CodexWindowSnapshot?

    enum CodingKeys: String, CodingKey {
        case allowed
        case primaryWindow = "primary_window"
        case secondaryWindow = "secondary_window"
    }
}

private struct CodexWindowSnapshot: Decodable {
    let usedPercent: Double
    let limitWindowSeconds: Int?
    let resetAt: Int?

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case limitWindowSeconds = "limit_window_seconds"
        case resetAt = "reset_at"
    }

    var normalizedWindow: CodexRateLimitWindow {
        CodexRateLimitWindow(
            usedPercent: usedPercent,
            windowMinutes: limitWindowSeconds.map { max(($0 + 59) / 60, 0) },
            resetsAt: resetAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        )
    }
}

private struct CodexCreditsDetails: Decodable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?

    enum CodingKeys: String, CodingKey {
        case hasCredits = "has_credits"
        case unlimited
        case balance
    }

    var normalizedCredits: CodexCreditsSnapshot {
        CodexCreditsSnapshot(hasCredits: hasCredits, unlimited: unlimited, balance: balance)
    }
}

private struct CodexAdditionalRateLimitDetails: Decodable {
    let limitName: String
    let meteredFeature: String
    let rateLimit: CodexRateLimitDetails?

    enum CodingKeys: String, CodingKey {
        case limitName = "limit_name"
        case meteredFeature = "metered_feature"
        case rateLimit = "rate_limit"
    }
}

private struct CodexReachedType: Decodable {
    let kind: CodexRateLimitReachedType

    enum CodingKeys: String, CodingKey {
        case kind = "type"
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            kind = .unknown
            return
        }
        kind = (try? container.decodeIfPresent(CodexRateLimitReachedType.self, forKey: .kind)) ?? .unknown
    }

    var normalizedKind: CodexRateLimitReachedType {
        kind
    }
}

private struct CodexModelsPayload: Decodable {
    let models: [CodexAvailableModelDetails]

    enum CodingKeys: String, CodingKey {
        case models
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        models = try container.decodeIfPresent([CodexAvailableModelDetails].self, forKey: .models) ?? []
    }
}

private struct CodexAvailableModelDetails: Decodable {
    let slug: String?
    let id: String?
    let title: String?
    let name: String?
    let displayName: String?

    enum CodingKeys: String, CodingKey {
        case slug
        case id
        case title
        case name
        case displayName = "display_name"
    }

    var identifiers: [String] {
        [slug, id, title, name, displayName].compactMap { value in
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
    }
}

private func codexUsageLimit(
    snapshot: CodexRateLimitSnapshot,
    window: CodexRateLimitWindow,
    accountID: String,
    configuredAccountID: String?,
    accountName: String,
    observedAt: Date,
    statusOverride: UsageStatus?
) -> UsageLimit {
    let windowLabel = window.windowMinutes.map(codexWindowLabel(minutes:)) ?? "Rolling"
    return UsageLimit(
        provider: .openAI,
        accountID: accountID,
        configuredAccountID: configuredAccountID,
        accountName: accountName,
        label: "\(snapshot.displayName) \(windowLabel)",
        windowLabel: windowLabel,
        modelLabel: snapshot.displayName,
        unit: .percent,
        used: Int(window.usedPercent.rounded()),
        limit: 100,
        resetsAt: window.resetsAt,
        lastUpdatedAt: observedAt,
        confidence: .observed,
        statusOverride: statusOverride ?? (snapshot.usageBlocked ? .limited : nil),
        note: "plan: \(snapshot.planType)"
    )
}

enum CodexResetPlan: String {
    case go, plus, business, pro

    static let monthlyWindowLabels = Set((28...31).map { codexWindowLabel(minutes: $0 * 1_440) } + ["monthly"])

    init?(label: String?) {
        let normalized = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: " ")
        switch normalized {
        case "go": self = .go
        case "plus": self = .plus
        case "team", "business", "business standard": self = .business
        case "pro", "prolite", "promax", "pro 100", "pro 200", "pro 500": self = .pro
        default: return nil
        }
    }
}

private func codexWindowLabel(minutes: Int) -> String {
    switch minutes {
    case 0..<60:
        return "\(minutes)m"
    case 60:
        return "Hourly"
    case 300:
        return "5-hour"
    case 1_440:
        return "Daily"
    case 7_200:
        return "5-day"
    case 10_080:
        return "Weekly"
    default:
        if minutes.isMultiple(of: 10_080) {
            return "\(minutes / 10_080)-week"
        }
        if minutes.isMultiple(of: 1_440) {
            return "\(minutes / 1_440)-day"
        }
        if minutes.isMultiple(of: 60) {
            return "\(minutes / 60)-hour"
        }
        return "\(minutes)m"
    }
}

/// Missing seat claims identify only a local source, never a provider account.
public enum CodexUnverifiedAccountIdentity {
    public static func localID(configurationID: String, legacyAccountID: String) -> String {
        "openai-unverified-source:" + ConnectorRedactor.localAccountID(provider: .openAI,
            stableID: "source:" + configurationID + ":legacy:" + legacyAccountID)
    }
}
