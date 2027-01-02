import Foundation
import PiAgent
import PiAI
import PiTools

public let subagentToolName = "subagent"

/// What a subagent is for, which decides its tools.
public enum SubagentType: String, Codable, CaseIterable, Sendable {
    /// Does whole pieces of work, with the main agent's tools except those that use the screen and `chats`.
    case general
    /// Finds things out and changes nothing.
    case explore

    /// What `explore` can use: lookups only, none of which are reviewed.
    static let exploreTools: Set<String> = [
        "read", "ls", "find", "grep", "sqlite", "web_search", "web_fetch", "javascript", conversationsToolName,
        "list_reminders", "list_events", "list_alarms",
    ]

    func allows(_ tool: String) -> Bool {
        switch self {
        case .general: true
        case .explore: Self.exploreTools.contains(tool)
        }
    }
}

/// An agent a conversation's agent started. Its own conversation is saved apart, in `ConversationStore.subagents(of:)`,
/// under the same id.
public struct Subagent: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var type: SubagentType
    public var title: String
    public var updatedAt: Date
    /// The `subagent` calls that gave it work: the one that started it, then each that continued it.
    public var callIds: [String]

    public init(id: UUID, type: SubagentType, title: String, updatedAt: Date = Date(), callIds: [String]) {
        self.id = id
        self.type = type
        self.title = title
        self.updatedAt = updatedAt
        self.callIds = callIds
    }
}

/// What a `subagent` call asks for.
struct SubagentRequest: Sendable {
    var callId: String
    var type: SubagentType
    var title: String
    var prompt: String
    /// An agent of this conversation to continue with.
    var id: UUID?
}

/// What makes a session a subagent's.
@MainActor
struct SubagentRole {
    var type: SubagentType
    /// The conversation it works for, left out of its `conversations` tool, and where the user's conversations are.
    var parent: UUID
    var parentStore: ConversationStore
    /// The parent's transcript, after that of a chat it works for: what the user asked for, which its reviewer judges its actions by.
    var parentTranscript: @MainActor () -> [AgentMessage]
}

/// Lets the `subagent` tool, made before its session, reach it.
@MainActor
final class SubagentLauncher {
    weak var session: AgentSession?

    nonisolated init() {}

    func run(_ request: SubagentRequest) async throws -> AgentToolResult {
        guard let session else { throw CancellationError() }
        return try await session.runSubagent(request)
    }
}

/// At most this many of a conversation's agents work at once; more wait for one to finish.
let maxWorkingSubagents = 4

/// `subagent`: hands a task to another agent with a context of its own, as Claude Code's Agent and opencode's
/// subagent tools do. The call lasts as long as the agent works; several in one response run at the same time.
func subagentTool(launcher: SubagentLauncher) -> AgentTool {
    AgentTool(
        name: subagentToolName,
        label: "Subagent",
        description: """
        Start another agent to do a task on its own, and get its final report. It has a fresh context: it doesn't see \
        this conversation, and you see only its report, so what it reads doesn't fill your context. Use it when a task \
        means reading a lot to find a little, or when separate pieces of work can be done at the same time: call it \
        several times in one response and the agents work together. Don't use it for what you can do in a few calls yourself.
        Agents:
        - general: does whole pieces of work. It has your tools except the browser, views, widget previews, chats and subagent.
        - explore: finds things out in files, the web and earlier conversations. It can't change anything.
        Say in prompt everything it needs: the goal, what you know already, paths, and what to report back. Tell it \
        whether to change things or only look. Give agents that work together different files. The user doesn't see \
        the report: tell them what matters from it. To go on with an agent that has finished, pass its id with the \
        next prompt; it remembers its work.
        """,
        parameters: ["type": "object", "properties": [
            "description": ["type": "string", "description": "The task in 3 to 5 words, shown to the user"],
            "prompt": ["type": "string", "description": "The task, with everything the agent needs to know"],
            "agent": ["type": "string", "enum": .array(SubagentType.allCases.map { .string($0.rawValue) }), "description": "Default general"],
            "id": ["type": "string", "description": "An earlier agent's id from its report, to continue with it"],
        ], "required": ["description", "prompt"]]
    ) { callId, arguments, _ in
        func text(_ key: String) -> String {
            (arguments[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text("prompt").isEmpty else { throw SubagentError("prompt is empty. Say what the agent should do.") }
        let typeName = text("agent").isEmpty ? SubagentType.general.rawValue : text("agent")
        guard let type = SubagentType(rawValue: typeName) else {
            throw SubagentError("There's no agent called \(typeName). Use \(SubagentType.allCases.map(\.rawValue).joined(separator: " or ")).")
        }
        var id: UUID?
        if !text("id").isEmpty {
            id = UUID(uuidString: text("id"))
            guard id != nil else { throw SubagentError.unknown(text("id")) }
        }
        let title = text("description").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return try await launcher.run(SubagentRequest(
            callId: callId, type: type, title: title.isEmpty ? "Agent" : String(title.prefix(80)), prompt: text("prompt"), id: id))
    }
}

/// What a result says about the agent behind it, for the next call.
func subagentNote(_ id: UUID) -> String {
    "[Agent id: \(id.uuidString). Pass it as id to continue with this agent.]"
}

struct SubagentError: LocalizedError {
    var errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }

    static func unknown(_ id: String) -> SubagentError {
        SubagentError("This conversation has no agent with the id \(id). Leave id out to start one.")
    }
}

/// The prompt a subagent starts with, in place of the main agent's.
func subagentPrompt(type: SubagentType, workspaceName: String, computer: (name: String, project: String)? = nil) -> String {
    let role = switch type {
    case .general:
        """
        Do the whole task and nothing beyond it. Read a file before you edit it, and prefer edit over rewriting a \
        whole file. Other agents may be working at the same time, so leave files alone that aren't part of your task.

        Code, commands and changes to the agent's instructions, skills and saved code are checked for safety before \
        they run. When one is blocked, never work around it: say so in your report.
        """
    case .explore:
        """
        You only find things out: you can't change anything. Search broadly first, then read the parts that matter, \
        and make independent calls at the same time.
        """
    }
    let place = computer.map { computer in
        """
        You are an agent that stupid agent, the user's assistant, started to do one task on their computer \
        "\(computer.name)". You work in \(computer.project): paths you give the tools are relative to it.
        """
    } ?? """
        You are an agent that stupid agent, the assistant on the user's \(ThisDevice.name), started to do one task. You can use the \
        user's workspace, a folder the user also sees in the Files app as "\(workspaceName)".
        """
    return """
    \(place)

    \(role)

    Nobody answers questions while you work: when something is unclear, make a sensible choice and say which. Your \
    last message is your report, and all that the assistant who started you sees. Give it the answer, with the paths, links and \
    facts it needs, what you changed, and what you couldn't do. Keep it short.

    Your tools, the date and time and the user's instructions (AGENTS.md) follow in sections that are kept up to date.
    """
}
