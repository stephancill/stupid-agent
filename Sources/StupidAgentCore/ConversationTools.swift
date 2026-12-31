import Foundation
import PiAgent
import PiAI
import PiTools

public let conversationsToolName = "conversations"

/// `conversations`: the user's earlier conversations, read-only. What was said is in the saved transcripts, so the
/// agent can find "that recipe from last week" without the user repeating it and without every conversation being
/// turned into memories.
///
/// Only what the user and the agent said is searched and shown: tool results (web pages, file contents) stay out, so
/// an old page can't come back as instructions.
public func conversationsTool(store: ConversationStore, current: UUID) -> AgentTool {
    AgentTool(
        name: conversationsToolName,
        label: "Search Conversations",
        description: """
        Search and read the user's earlier conversations with you. Without arguments it lists the most recent ones. \
        query finds conversations where a message has all of its words, with the matching passages. id (from a \
        listing) reads one conversation: what the user and you said, without tool output; add query to see only the \
        matching passages of a long one. This conversation isn't included.
        """,
        parameters: ["type": "object", "properties": [
            "query": ["type": "string", "description": "Words to look for"],
            "id": ["type": "string", "description": "A conversation's id, to read it"],
        ]]
    ) { _, arguments, _ in
        let query = (arguments["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let summaries = store.list().filter { $0.id != current }
        let dates = Date.FormatStyle(date: .abbreviated, time: .shortened)

        if let raw = arguments["id"]?.stringValue, !raw.isEmpty {
            guard let id = UUID(uuidString: raw), id != current, summaries.contains(where: { $0.id == id }) else {
                throw WorkspaceError("There's no earlier conversation with the id \(raw). List them first.")
            }
            let conversation = try store.load(id)
            let turns = spokenTurns(conversation.messages)
            let shown = words.isEmpty ? turns : turns.filter { matches($0.text, words: words) }
            var text = "\(conversation.title) (\(conversation.updatedAt.formatted(dates)))\n\n"
            text += shown.isEmpty
                ? "(nothing \(words.isEmpty ? "was said" : "matches \(query)"))"
                : shown.map { "[\($0.speaker)]: \(words.isEmpty ? $0.text : passage(in: $0.text, words: words, radius: 400))" }.joined(separator: "\n\n")
            let (output, truncated) = truncateForModel(text)
            return AgentToolResult(text: truncated ? output + "\n\n[The conversation was cut here. Pass query to see the passages you need.]" : output)
        }

        if words.isEmpty {
            guard !summaries.isEmpty else { return AgentToolResult(text: "There are no earlier conversations.") }
            let lines = summaries.prefix(20).map { summary in
                "- \(summary.id.uuidString): \(summary.title) (\(summary.updatedAt.formatted(dates)))" + (summary.preview.map { "\n  \($0)" } ?? "")
            }
            let more = summaries.count > 20 ? "\n\n[\(summaries.count - 20) older conversations aren't listed. Search for them with query.]" : ""
            return AgentToolResult(text: lines.joined(separator: "\n") + more)
        }

        var found: [String] = []
        var total = 0
        for summary in summaries {
            guard let conversation = try? store.load(summary.id) else { continue }
            let hits = spokenTurns(conversation.messages).filter { matches($0.text, words: words) }
            guard !hits.isEmpty || matches(summary.title, words: words) else { continue }
            total += 1
            guard found.count < 10 else { continue }
            let passages = hits.prefix(3).map { "  [\($0.speaker)]: \(passage(in: $0.text, words: words, radius: 150))" }
            let more = hits.count > 3 ? ["  [\(hits.count - 3) more matching messages]"] : []
            found.append((["- \(summary.id.uuidString): \(summary.title) (\(summary.updatedAt.formatted(dates)))"] + passages + more).joined(separator: "\n"))
        }
        guard !found.isEmpty else { return AgentToolResult(text: "No earlier conversation has \(query).") }
        let more = total > found.count ? "\n\n[\(total - found.count) more conversations match. Narrow the query.]" : ""
        return AgentToolResult(text: found.joined(separator: "\n") + more + "\n\nRead one with its id.")
    }
}

/// What the user and the agent said, in order, without tool calls, their results or thinking. A message another chat's
/// agent sent is that chat's.
func spokenTurns(_ messages: [AgentMessage], agent: String = "You") -> [(speaker: String, text: String)] {
    messages.compactMap { message in
        switch message {
        case let .llm(.user(user)):
            let sent = SentMessage(user.content)
            let files = sent.files.isEmpty ? "" : "(files: " + sent.files.joined(separator: ", ") + ")"
            let text = [sent.text, files].filter { !$0.isEmpty }.joined(separator: " ")
            return text.isEmpty ? nil : (sent.sender.map { "Chat \u{201C}\($0.title)\u{201D}" } ?? "User", text)
        case let .llm(.assistant(assistant)):
            let text = assistant.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (agent, text)
        default:
            return nil
        }
    }
}

private func matches(_ text: String, words: [String]) -> Bool {
    let lowered = text.lowercased()
    return words.allSatisfy(lowered.contains)
}

/// The text around the first matching word, on one line; the whole text when it's short.
private func passage(in text: String, words: [String], radius: Int) -> String {
    let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
    guard line.count > radius * 2 else { return line }
    let lowered = line.lowercased()
    guard let word = words.first(where: lowered.contains), let range = lowered.range(of: word) else {
        return String(line.prefix(radius * 2)) + "…"
    }
    // Offsets, since lowercasing can change a string's indices.
    let position = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
    let start = max(0, min(position, line.count) - radius)
    let end = min(line.count, start + radius * 2)
    let slice = line.dropFirst(start).prefix(end - start)
    return (start > 0 ? "…" : "") + slice + (end < line.count ? "…" : "")
}
