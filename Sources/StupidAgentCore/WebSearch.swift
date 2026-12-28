import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAgent
import PiAI
import PiTools

/// The user's Exa API key, for searches past Exa's free limit. It's an ordinary secret, so it's in Settings → Secrets
/// too and hidden from what the agent's requests and commands print.
public enum ExaKey {
    public static let secretName = "exa-search"
    static let host = "mcp.exa.ai"

    public static func save(_ key: String, in store: SecretStore) throws {
        try store.save(StoredSecret(name: secretName, value: key, hosts: [host]))
    }

    public static func isSaved(in store: SecretStore) throws -> Bool {
        try store.all().contains { $0.name == secretName }
    }

    /// The key to search with, nil without one. Throws when it may no longer be sent to Exa.
    static func load(from store: SecretStore) throws -> String? {
        guard try isSaved(in: store) else { return nil }
        return try store.secrets(named: [secretName], for: host).first?.value
    }
}

/// swift pi's `web_search`, sending the user's Exa key when there is one, and failing when Exa answers with a notice
/// instead of results.
func searchTool(
    provider: WebSearchProvider, secrets: SecretStore?, configuration: URLSessionConfiguration = .default
) -> AgentTool {
    var tool = webSearchTool(provider: provider)
    guard provider == .exa else { return tool }
    tool.execute = { id, arguments, onUpdate in
        // Read for each search, so a key added while a chat is open is used by its next one.
        let key = try secrets.flatMap(ExaKey.load)
        // swift pi's tool takes a session, not headers. This one only ever talks to Exa.
        let keyed = configuration.copy() as! URLSessionConfiguration
        if let key { keyed.httpAdditionalHeaders = ["x-api-key": key] }
        let session = URLSession(configuration: keyed)
        defer { session.finishTasksAndInvalidate() }
        let result = try await webSearchTool(provider: .exa, session: session).execute(id, arguments, onUpdate)
        if case let .text(reply)? = result.content.first, let problem = exaProblem(in: reply.text, hasKey: key != nil) {
            throw AssistantError(problem)
        }
        return result
    }
    return tool
}

/// What went wrong when Exa's reply isn't results. Exa reports its limit and errors as the text of a successful
/// response; results start with a page's title.
func exaProblem(in reply: String, hasKey: Bool) -> String? {
    let reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    if reply.hasPrefix("You've hit Exa's free MCP rate limit") {
        return """
        Exa's free search limit is reached, so searching again now won't work. Tell the user they can add a free Exa \
        API key (from https://dashboard.exa.ai/api-keys) or switch Web Search to Parallel, both in Settings → Tools.
        """
    }
    guard reply.hasPrefix("web_search_exa error") else { return nil }
    if hasKey, reply.hasPrefix("web_search_exa error (401)") {
        return "Exa refused the saved API key. Tell the user to replace it in Settings → Tools."
    }
    return reply
}
