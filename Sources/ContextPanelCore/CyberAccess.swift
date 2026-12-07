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
