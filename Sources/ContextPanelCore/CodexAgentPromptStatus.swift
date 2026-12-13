import Foundation

/// An account's current Codex prompt check. Only model names leave the parser.
public enum CodexAgentPromptStatus: Codable, Equatable, Sendable {
    case usual
    case changed(models: [String])

    // Models used for agent work (#1223, #1250). Lengths are Unicode scalar counts
    // from the normal December 12 catalog. Model entries can change independently.
    private static let agentModels = [
        (slug: "gpt-6.2-sol", name: "Sol 6.2", usualLength: 27_750),
        (slug: "gpt-6.2-astra", name: "Astra 6.2", usualLength: 27_309),
        (slug: "gpt-6.3-astra", name: "Astra 6.3", usualLength: 18_141),
    ]

    static func read(from data: Data) -> Self? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        let listed = payload.models.filter { ($0.visibility ?? "list") == "list" }
        var checked = 0
        var changed: [String] = []
        for (slug, name, usualLength) in agentModels {
            let matches = listed.filter { $0.slug == slug }
            guard matches.count <= 1 else { return nil }
            guard let model = matches.first else { continue }
            guard let prompt = model.messages?.template, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            checked += 1
            if !prompt.hasPrefix("You are Codex") || prompt.unicodeScalars.count != usualLength {
                changed.append(name)
            }
        }
        guard checked > 0 else { return nil }
        return changed.isEmpty ? .usual : .changed(models: changed)
    }

    private struct Payload: Decodable { let models: [Model] }
    private struct Model: Decodable {
        let slug: String?
        let visibility: String?
        let messages: Messages?

        enum CodingKeys: String, CodingKey {
            case slug, visibility
            case messages = "model_messages"
        }
    }
    private struct Messages: Decodable {
        let template: String?

        enum CodingKeys: String, CodingKey { case template = "instructions_template" }
    }
}
