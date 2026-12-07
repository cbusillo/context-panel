import Foundation

/// Codex lists each model's access programs; any program beyond `standard`, such as `daybreak_blue`, is cyber access.
public enum CodexCyberAccessParser {
    public static func cyberAccess(from data: Data) -> Bool? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data), !payload.models.isEmpty else { return nil }
        return payload.models.contains { $0.programs?.cyber?.contains { $0 != "standard" } == true }
    }

    private struct Payload: Decodable { let models: [Model] }
    private struct Model: Decodable {
        let programs: Programs?
        enum CodingKeys: String, CodingKey { case programs = "available_access_programs" }
    }
    private struct Programs: Decodable { let cyber: [String]? }
}

/// Codex starts each session with the agent prompt the provider lists for the model (#1223).
/// Workers whose default model starts "You are ChatGPT" refused ordinary briefs; "You are Codex" did not.
/// Nil when the list names no default model with a prompt; Codex then uses its own built-in prompt.
public enum CodexAgentPromptParser {
    public static func chatGPTAgentPrompt(from data: Data) -> Bool? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let model = payload.models.filter({ ($0.visibility ?? "list") == "list" }).min(by: { ($0.priority ?? .max) < ($1.priority ?? .max) }),
              let prompt = model.messages?.template?.drop(while: \.isWhitespace), !prompt.isEmpty else { return nil }
        return prompt.hasPrefix("You are ChatGPT")
    }

    private struct Payload: Decodable { let models: [Model] }
    private struct Model: Decodable {
        let priority: Int?
        let visibility: String?
        let messages: Messages?
        enum CodingKeys: String, CodingKey { case priority, visibility, messages = "model_messages" }
    }
    private struct Messages: Decodable {
        let template: String?
        enum CodingKeys: String, CodingKey { case template = "instructions_template" }
    }
}

/// Mythos models are listed only for organizations verified through Anthropic's programs, including cyber verification.
// https://platform.claude.com/docs/en/models/mythos-5-2/overview
public enum ClaudeCyberAccessParser {
    public static func cyberAccess(from data: Data) -> Bool? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data), !payload.data.isEmpty else { return nil }
        return payload.data.contains { $0.id.hasPrefix("claude-mythos") }
    }

    private struct Payload: Decodable { let data: [Model] }
    private struct Model: Decodable { let id: String }
}
