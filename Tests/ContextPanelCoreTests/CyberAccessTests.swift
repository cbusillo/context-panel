import Foundation
import Testing
@testable import ContextPanelCore

private func json(_ text: String) -> Data { Data(text.utf8) }

@Test func codexCyberAccessComesFromAnyProgramBeyondStandard() {
    let daybreak = json(#"{"models":[{"slug":"a","available_access_programs":{"cyber":["standard"]}},{"slug":"b","available_access_programs":{"cyber":["standard","daybreak_blue"]}}]}"#)
    let standard = json(#"{"models":[{"slug":"a","available_access_programs":{"cyber":["standard"],"daybreak_availability":"enrollment_required"}}]}"#)
    #expect(CodexCyberAccessParser.cyberAccess(from: daybreak) == true)
    #expect(CodexCyberAccessParser.cyberAccess(from: standard) == false)
    #expect(CodexCyberAccessParser.cyberAccess(from: json(#"{"models":[]}"#)) == nil)
    #expect(CodexCyberAccessParser.cyberAccess(from: json("not json")) == nil)
}

@Test func claudeCyberAccessComesFromAListedMythosModel() {
    #expect(ClaudeCyberAccessParser.cyberAccess(from: json(#"{"data":[{"id":"claude-opus-5-5"},{"id":"claude-mythos-5-2"}]}"#)) == true)
    #expect(ClaudeCyberAccessParser.cyberAccess(from: json(#"{"data":[{"id":"claude-opus-5-5"}]}"#)) == false)
    #expect(ClaudeCyberAccessParser.cyberAccess(from: json(#"{"data":[]}"#)) == nil)
}

private final class PathRoutingHTTPClient: ConnectorHTTPClient, @unchecked Sendable {
    let routes: [String: String]
    private(set) var requests: [ConnectorHTTPRequest] = []
    init(_ routes: [String: String]) { self.routes = routes }
    func data(for request: ConnectorHTTPRequest) async throws -> ConnectorHTTPResponse {
        requests.append(request)
        return routes[request.url.path].map { ConnectorHTTPResponse(statusCode: 200, data: Data($0.utf8)) }
            ?? ConnectorHTTPResponse(statusCode: 404, data: Data())
    }
}

@Test func codexRefreshRecordsCyberAccessFromCodexModels() async throws {
    let auth = Data(#"{"tokens":{"access_token":"token-secret","account_id":"account-a"}}"#.utf8)
    let http = PathRoutingHTTPClient([
        "/backend-api/wham/usage": #"{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":604800,"reset_at":1800300000}}}"#,
        "/backend-api/codex/models": #"{"models":[{"slug":"gpt-daybreak-blue-latest","available_access_programs":{"cyber":["daybreak_blue"]}}]}"#,
    ])
    let connector = CodexRateLimitConnector(
        accounts: [CodexAccountConfiguration(authPath: "/tmp/openai.json", accountName: "OpenAI",
                                             cyberAccessEndpoint: CodexAccountConfiguration.codexModelsEndpoint)],
        httpClient: http, fileLoader: { _ in auth })

    let result = await connector.refresh(now: Date(timeIntervalSince1970: 1_800_000_000))

    #expect(result.reports.map(\.cyberAccess) == [true])
    #expect(http.requests.first { $0.url.path == "/backend-api/codex/models" }?.headers["Authorization"] == "Bearer token-secret")
}

@Test func claudeRefreshRecordsCyberAccessFromModelList() async throws {
    let credentials = Data(#"{"accessToken":"access-secret","refreshToken":"refresh-secret","expiresAt":"2099-01-01T00:00:00Z","scopes":["user:profile","user:inference"]}"#.utf8)
    let http = PathRoutingHTTPClient([
        "/api/oauth/usage": #"{"seven_day":{"utilization":12.0,"resets_at":"2026-05-17T03:00:00+00:00"}}"#,
        "/v1/models": #"{"data":[{"id":"claude-opus-5-5"},{"id":"claude-mythos-5-2"}]}"#,
    ])
    let connector = ClaudeOAuthUsageConnector(
        resetReadCooldown: ClaudeResetCreditReadCooldown(),
        accounts: [ClaudeOAuthAccountConfiguration(accountID: "claude-oauth-default", accountName: "Claude",
                                                   cyberAccessEndpoint: ClaudeOAuthMetadata.modelsEndpoint)],
        httpClient: http, credentialStore: CyberStubCredentialStore(["claude-oauth-default": credentials]))

    let result = await connector.refresh(now: Date(timeIntervalSince1970: 0))

    #expect(result.reports.map(\.cyberAccess) == [true])
    #expect(http.requests.first { $0.url.path == "/v1/models" }?.headers["Authorization"] == "Bearer access-secret")
}

private final class CyberStubCredentialStore: ProviderCredentialStoring, @unchecked Sendable {
    private var storage: [String: Data]
    init(_ storage: [String: Data]) { self.storage = storage }
    func load(accountID: String) throws -> Data? { storage[accountID] }
    func save(_ data: Data, accountID: String) throws { storage[accountID] = data }
}

@Test func aReadingWithoutCyberAccessKeepsTheLastAnswer() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JSONSnapshotStore(rootDirectory: root)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let reading = { (cyberAccess: Bool?, at: Date) in
        ConnectorRefreshResult(generatedAt: at, reports: [ProviderConnectorReport(provider: .anthropic, accountID: "a",
            accountName: "A", generatedAt: at, limits: [UsageLimit(provider: .anthropic, accountID: "a", accountName: "A",
                label: "Weekly", windowLabel: "Weekly", unit: .percent, used: 10, limit: 100,
                resetsAt: at.addingTimeInterval(3_600), lastUpdatedAt: at)], cyberAccess: cyberAccess)])
    }
    try store.saveMerged(refreshResult: reading(true, now), savedAt: now)
    try store.saveMerged(refreshResult: reading(nil, now.addingTimeInterval(60)), savedAt: now.addingTimeInterval(60))
    #expect(try store.loadCurrent().snapshot?.reports.map(\.cyberAccess) == [true])
    try store.saveMerged(refreshResult: reading(false, now.addingTimeInterval(120)), savedAt: now.addingTimeInterval(120))
    #expect(try store.loadCurrent().snapshot?.reports.map(\.cyberAccess) == [false])
}

// Trimmed to the opening sentence of the December 6 developer message.
private let changedSolPrompt = "You are ChatGPT, an agent based on GPT-6.2."

private func solCatalog(prompt: String?) -> String {
    let template: [String: String] = prompt.map { ["instructions_template": $0] } ?? [:]
    let models: [[String: Any]] = [
        ["slug": "gpt-6.2-sol", "visibility": "list", "model_messages": template],
        ["slug": "gpt-6.3-astra", "visibility": "hide", "model_messages": ["instructions_template": changedSolPrompt]],
    ]
    let data = try! JSONSerialization.data(withJSONObject: ["models": models])
    return String(decoding: data, as: UTF8.self)
}

@Test func codexAgentPromptRefreshReplacesWarningAndDoesNotKeepItWhenTheModelsReadFails() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JSONSnapshotStore(rootDirectory: root)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let auth = json(#"{"tokens":{"access_token":"fixture-token","account_id":"fixture-account"}}"#)
    // Match the opener and scalar count of the December 12 Sol catalog without retaining the whole prompt.
    let sol = try #require(CodexAgentPromptStatus.agentModels.first { $0.slug == "gpt-6.2-sol" })
    let usualOpener = "You are Codex"
    let usualPrompt = usualOpener + String(repeating: "x", count: sol.usualLength - usualOpener.count)
    let sameLengthChangedPrompt = changedSolPrompt + String(repeating: "x", count: sol.usualLength - changedSolPrompt.count)

    let cases: [(String?, CodexAgentPromptStatus?)] = [
        (solCatalog(prompt: changedSolPrompt), .changed(models: [sol.name])),
        (nil, nil),
        (solCatalog(prompt: sameLengthChangedPrompt), .changed(models: [sol.name])),
        (solCatalog(prompt: usualPrompt + "x"), .changed(models: [sol.name])),
        (solCatalog(prompt: usualPrompt), .usual),
        (solCatalog(prompt: nil), nil),
        ("{", nil),
    ]
    for (index, pair) in cases.enumerated() {
        let (catalog, expected) = pair
        let at = now.addingTimeInterval(Double(index))
        var routes = [
            "/backend-api/wham/usage": #"{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":604800,"reset_at":1800300000}}}"#,
        ]
        routes["/backend-api/codex/models"] = catalog
        let http = PathRoutingHTTPClient(routes)
        let connector = CodexRateLimitConnector(
            accounts: [CodexAccountConfiguration(authPath: "/tmp/fixture.json", accountName: "Fixture",
                                                 cyberAccessEndpoint: CodexAccountConfiguration.codexModelsEndpoint)],
            httpClient: http, fileLoader: { _ in auth })
        let result = await connector.refresh(now: at)
        try store.saveMerged(refreshResult: ConnectorRefreshResult(generatedAt: at, reports: result.reports), savedAt: at)
        let report = try #require(store.loadCurrent().snapshot?.reports.first)
        #expect(report.codexAgentPromptStatus == expected)
        #expect(http.requests.filter { $0.url.path == "/backend-api/codex/models" }.count == 1)
    }
}
