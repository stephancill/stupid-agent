import Foundation
import PiAgent
import PiAI
import PiTools

/// A computer the user connected in Settings → Connections, as the `computers` tool sees it.
public struct ConnectedComputer: Sendable {
    public var connection: ProjectsConnection
    /// Nil while it's signed out.
    public var client: ProjectsClient?

    public init(connection: ProjectsConnection, client: ProjectsClient?) {
        self.connection = connection
        self.client = client
    }
}

/// The user's connected computers. The app implements it with its `ProjectsStore`; tests use a fixed list.
public protocol ComputerDirectory: Sendable {
    @MainActor var computers: [ConnectedComputer] { get }
}

public let computersToolName = "computers"

/// The actions that make an agent on a computer do something, which go through action review.
let computerActionsReviewed: Set<String> = ["start", "send", "answer", "stop"]

/// `computers`: starts and works with Claude Code, OpenCode and Hermes sessions on the user's computers running stupid
/// projects, the same chats the app's chat list shows.
public func computersTool(directory: any ComputerDirectory) -> AgentTool {
    AgentTool(
        name: computersToolName,
        label: "Computers",
        description: """
        Start and work with coding agents (Claude Code, OpenCode) and Hermes on the user's computers, the ones \
        connected in Settings → Connections. Sessions you start show in the user's chat list. Actions:
        - list: the computers, whether each is online, its agents and its recent projects (with their paths).
        - sessions: a computer's sessions, newest first; project (a path) for one project's; cursor for the next page.
        - read: a session's messages, newest page; cursor for earlier ones. Also what it's doing now and any \
        permission request it's waiting on.
        - start: a new session with agent and message, working in project (an existing project's path), new_project \
        (a folder name to create) or neither (a scratch folder). Hermes has no projects.
        - send: a message to session id.
        - wait: wait for session id to finish its turn.
        - answer: answer the permission request a session waits on, with request (its id) and one of its choices.
        - stop: stop what session id is doing.
        - models: the models agent can use (Claude Code and OpenCode); pass one as model to start or send.
        start, send and answer wait for the turn to end, up to timeout seconds (default 300, at most 1800), and \
        return the agent's reply; pass wait: false to return at once, then use wait or read.
        """,
        parameters: ["type": "object", "properties": [
            "action": ["type": "string", "enum": ["list", "sessions", "read", "start", "send", "wait", "answer", "stop", "models"]],
            "computer": ["type": "string", "description": "The computer's name from list; optional with one computer"],
            "agent": ["type": "string", "enum": ["claude", "opencode", "hermes"]],
            "id": ["type": "string", "description": "A session's id"],
            "message": ["type": "string"],
            "project": ["type": "string", "description": "An existing project's path"],
            "new_project": ["type": "string", "description": "A new project's folder name"],
            "model": ["type": "string", "description": "A model id from models"],
            "request": ["type": "string", "description": "The permission request's id"],
            "choice": ["type": "string", "description": "One of the request's choices"],
            "cursor": ["type": "string"],
            "wait": ["type": "boolean"],
            "timeout": ["type": "integer", "description": "Seconds to wait for the turn to end"],
            "take_over": ["type": "boolean", "description": "Only after the user agreed to stop what the session is doing elsewhere"],
        ], "required": ["action"]]
    ) { _, arguments, _ in
        let action = arguments["action"]?.stringValue ?? ""
        let computers = await directory.computers
        guard !computers.isEmpty else {
            throw ProjectsError("No computers are connected. The user can connect one in Settings → Connections.")
        }
        if action == "list" { return AgentToolResult(text: await listComputers(computers)) }

        let computer = try resolveComputer(arguments["computer"]?.stringValue, in: computers)
        let name = computer.connection.displayName
        guard let client = computer.client else {
            throw ProjectsError("\(name) is signed out. The user can sign in again in Settings → Connections.")
        }
        do {
            let text = try await ComputerAction(
                client: client, connection: computer.connection, arguments: arguments
            ).run(action)
            return AgentToolResult(text: truncateForModel(text).text)
        } catch is ProjectsClient.Unauthorized {
            throw ProjectsError("\(name) is signed out. The user can sign in again in Settings → Connections.")
        } catch let consent as ProjectsClient.NeedsConsent {
            throw ProjectsError("\(consent.message) Ask the user whether to go ahead, and only if they agree, send again with take_over: true.")
        } catch let error as URLError where error.code != .cancelled {
            throw ProjectsError("\(name) didn't answer: it may be asleep or offline. (\(error.localizedDescription))")
        }
    }
}

private func resolveComputer(_ requested: String?, in computers: [ConnectedComputer]) throws -> ConnectedComputer {
    let names = computers.map(\.connection.displayName).joined(separator: ", ")
    guard let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !requested.isEmpty else {
        guard computers.count == 1 else { throw ProjectsError("Say which computer: \(names).") }
        return computers[0]
    }
    let match = computers.first { computer in
        [computer.connection.name, computer.connection.host, computer.connection.id].compactMap { $0?.lowercased() }.contains(requested)
    }
    guard let match else { throw ProjectsError("There's no computer called \(requested). The computers are \(names).") }
    return match
}

/// Each computer with what it reports now, asked for at the same time.
private func listComputers(_ computers: [ConnectedComputer]) async -> String {
    let states = await withTaskGroup(of: (Int, Result<ProjectsState, Error>?).self) { group in
        for (index, computer) in computers.enumerated() {
            group.addTask {
                guard let client = computer.client else { return (index, nil) }
                do { return (index, .success(try await client.state())) } catch { return (index, .failure(error)) }
            }
        }
        var states: [Int: Result<ProjectsState, Error>?] = [:]
        for await (index, state) in group { states[index] = state }
        return states
    }
    let dates = Date.FormatStyle(date: .abbreviated, time: .omitted)
    return computers.enumerated().map { index, computer in
        let connection = computer.connection
        let state = try? (states[index] ?? nil)?.get()
        let platform = state?.host.platform ?? connection.platform
        var lines = ["# \(state?.host.name ?? connection.displayName)" + (platform.map { " (\($0))" } ?? "")]
        switch states[index] ?? nil {
        case nil:
            lines.append("Signed out: the user can sign in again in Settings → Connections.")
        case .failure(is ProjectsClient.Unauthorized):
            lines.append("Signed out: the user can sign in again in Settings → Connections.")
        case .failure:
            lines.append("Offline or asleep.")
        case let .success(state):
            let agents = (state.host.agents.map { agents in ProjectsAgent.allCases.filter { agents.contains($0.rawValue) } } ?? connection.availableAgents)
            lines.append("Online. Agents: " + agents.map { "\($0.rawValue) (\($0.name))" }.joined(separator: ", "))
            let working = state.working?.filter { $0.status == .running }.count ?? 0
            let waiting = state.working?.filter { $0.status == .waiting }.count ?? 0
            let busy = [(working, "working"), (waiting, "waiting for a reply")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
            if !busy.isEmpty { lines.append("Sessions: " + busy.joined(separator: ", ") + ".") }
            let projects = state.projects.sorted { ($0.lastOpenedAt ?? 0) > ($1.lastOpenedAt ?? 0) }
            if !projects.isEmpty {
                lines.append("Projects, most recently opened first:")
                lines += projects.prefix(20).map { project in
                    "- \(project.name): \(project.path)" + (project.lastOpened.map { " (opened \($0.formatted(dates)))" } ?? "")
                }
                if projects.count > 20 { lines.append("[\(projects.count - 20) more projects]") }
            }
        }
        return lines.joined(separator: "\n")
    }.joined(separator: "\n\n")
}

/// One action on one computer.
private struct ComputerAction {
    let client: ProjectsClient
    let connection: ProjectsConnection
    let arguments: JSONObject

    private func string(_ name: String) -> String? {
        arguments[name]?.stringValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func required(_ name: String, for action: String) throws -> String {
        guard let value = string(name) else { throw ProjectsError("\(action) needs \(name).") }
        return value
    }

    private func agent(for action: String) throws -> ProjectsAgent {
        let raw = try required("agent", for: action)
        guard let agent = ProjectsAgent(rawValue: raw) else { throw ProjectsError("agent is claude, opencode or hermes.") }
        guard connection.availableAgents.contains(agent) else {
            throw ProjectsError("\(connection.displayName) doesn't have \(agent.name). It has " + connection.availableAgents.map(\.rawValue).joined(separator: ", ") + ".")
        }
        return agent
    }

    private var timeout: Int { min(max(1, arguments["timeout"]?.intValue ?? 300), 1800) }
    private var waits: Bool { arguments["wait"]?.boolValue ?? true }

    func run(_ action: String) async throws -> String {
        switch action {
        case "sessions":
            return try await sessions()
        case "read":
            let agent = try agent(for: action), id = try required("id", for: action)
            return try await read(agent, id: id)
        case "start":
            return try await start()
        case "send":
            let agent = try agent(for: action), id = try required("id", for: action)
            let sent = try await client.sendChat(agent, id: id, text: try required("message", for: action), model: string("model"), consented: arguments["take_over"]?.boolValue ?? false)
            return try await afterSending(agent, id: sent.id, intro: "Sent.")
        case "wait":
            let agent = try agent(for: action), id = try required("id", for: action)
            return try await turnResult(agent, id: id)
        case "answer":
            let agent = try agent(for: action), id = try required("id", for: action)
            try await client.answerChat(agent, id: id, request: try required("request", for: action), choice: try required("choice", for: action))
            return try await afterSending(agent, id: id, intro: "Answered.")
        case "stop":
            let agent = try agent(for: action), id = try required("id", for: action)
            try await client.stopChat(agent, id: id)
            return "Stopped."
        case "models":
            let agent = try agent(for: action)
            guard agent != .hermes else { throw ProjectsError("Hermes chooses its own model.") }
            let models = try await client.chatModels(agent, id: string("id"))
            let lines = models.models.map { model in
                "- \(model.id): \(model.name)" + (model.group.map { " (\($0))" } ?? "") + (model.id == models.current ? " [current]" : "")
            }
            return lines.isEmpty ? "\(agent.name) lists no models." : lines.joined(separator: "\n")
        default:
            throw ProjectsError("action is list, sessions, read, start, send, wait, answer, stop or models.")
        }
    }

    private func sessions() async throws -> String {
        async let page = client.sessions(path: string("project"), cursor: string("cursor"))
        // Which are working; a computer that can't say still lists its sessions.
        let working = (try? await client.state())?.working ?? []
        let (sessions, next) = try await (page.sessions, page.next)
        guard !sessions.isEmpty else { return "There are no sessions." }
        let dates = Date.FormatStyle(date: .abbreviated, time: .shortened)
        var lines = sessions.map { session in
            var line = "- \(session.id) [\(session.agent.rawValue)]: \(session.title) — \(session.project) (\(session.updated.formatted(dates)))"
            if let work = working.first(where: { $0.id == session.id }) {
                line += work.status == .waiting ? " · waiting for a reply" : " · working"
            }
            let preview = session.preview.split(whereSeparator: \.isNewline).joined(separator: " ")
            if !preview.isEmpty { line += "\n  " + String(preview.prefix(160)) + (preview.count > 160 ? "…" : "") }
            return line
        }
        if let next { lines.append("\n[Older sessions: cursor \(next)]") }
        return lines.joined(separator: "\n")
    }

    private func read(_ agent: ProjectsAgent, id: String) async throws -> String {
        async let page = client.chatMessages(agent, id: id, cursor: string("cursor"))
        let state = string("cursor") == nil ? try? await currentState(agent, id: id) : nil
        let (entries, next) = try await (page.entries, page.next)
        var parts: [String] = []
        if let next { parts.append("[Earlier messages: cursor \(next)]") }
        parts.append(entries.isEmpty ? "(no messages)" : describe(entries, agent: agent))
        if let state, state.status != .idle {
            parts.append(describe(state, agent: agent))
        }
        return parts.joined(separator: "\n\n")
    }

    private func start() async throws -> String {
        let agent = try agent(for: "start")
        let message = try required("message", for: "start")
        let project: ProjectChoice
        switch (string("project"), string("new_project")) {
        case (_?, _?): throw ProjectsError("Pass project or new_project, not both.")
        case let (path?, nil): project = .existing(path: path, name: path)
        case let (nil, name?):
            guard ProjectChoice.isValidName(name) else { throw ProjectsError("new_project: \(ProjectChoice.nameRule)") }
            project = .new(name: name)
        case (nil, nil): project = .none
        }
        if agent == .hermes, project != .none { throw ProjectsError("Hermes doesn't work in projects. Leave out project and new_project.") }
        let sent = try await client.sendChat(agent, id: nil, text: message, project: project, model: string("model"))
        let place = switch project {
        case .none: agent == .hermes ? "" : " in a scratch folder"
        case let .existing(path, _): " in \(path)"
        case let .new(name): " in a new project, \(name)"
        }
        return try await afterSending(agent, id: sent.id, intro: "Started a \(agent.name) session on \(connection.displayName)\(place). Its id is \(sent.id).")
    }

    private func afterSending(_ agent: ProjectsAgent, id: String, intro: String) async throws -> String {
        guard waits else { return intro + " It's working: use wait or read for its reply." }
        return intro + "\n\n" + (try await turnResult(agent, id: id))
    }

    /// Waits for the turn to end or ask for permission, then says what the agent did and said in it.
    private func turnResult(_ agent: ProjectsAgent, id: String) async throws -> String {
        let state = try await waitForTurn(agent, id: id, seconds: timeout)
        guard state.status == .idle else { return describe(state, agent: agent) }
        // A finished turn's rows are in its messages, after the last message sent.
        let entries = try await client.chatMessages(agent, id: id).entries
        let start = entries.lastIndex { $0.kind == .user }.map { $0 + 1 } ?? entries.startIndex
        let turn = Array(entries[start...])
        var text = turn.isEmpty ? "The turn ended without a reply." : "The turn ended:\n\n" + describe(turn, agent: agent)
        if let error = state.error { text += "\n\nError: \(error)" }
        return text
    }

    /// The chat's state once it isn't running, or as it is at the deadline.
    private func waitForTurn(_ agent: ProjectsAgent, id: String, seconds: Int) async throws -> RemoteChatState {
        let client = client
        let deadline = ContinuousClock.now + .seconds(seconds)
        var last: RemoteChatState?
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let remaining = deadline - ContinuousClock.now
            let outcome: (state: RemoteChatState?, done: Bool) = try await withThrowingTaskGroup(of: (RemoteChatState?, Bool).self) { group in
                group.addTask {
                    var seen: RemoteChatState?
                    do {
                        for try await state in client.chatStates(agent, id: id, onConnect: {}) {
                            seen = state
                            if state.status != .running { return (state, true) }
                        }
                    } catch let error as ProjectsClient.Unauthorized {
                        throw error
                    } catch let error as ProjectsError {
                        // The computer refused, such as for an id it doesn't know: listening again won't help.
                        throw error
                    } catch {
                        try Task.checkCancellation()
                    }
                    return (seen, false)
                }
                group.addTask {
                    try await Task.sleep(for: remaining)
                    return (nil, true)
                }
                let first = try await group.next() ?? (nil, true)
                group.cancelAll()
                return first
            }
            if let state = outcome.state { last = state }
            if outcome.done { break }
            // The stream ended, such as on a dropped connection: listen again.
            try await Task.sleep(for: .seconds(1))
        }
        if let last { return last }
        return try await currentState(agent, id: id)
    }

    /// The chat's state now: the first its stream sends.
    private func currentState(_ agent: ProjectsAgent, id: String) async throws -> RemoteChatState {
        for try await state in client.chatStates(agent, id: id, onConnect: {}) { return state }
        throw ProjectsError("\(connection.displayName) didn't say what the session is doing.")
    }

    private func describe(_ state: RemoteChatState, agent: ProjectsAgent) -> String {
        var parts: [String] = []
        let entries = state.entries ?? []
        if !entries.isEmpty { parts.append("This turn so far:\n\n" + describe(entries, agent: agent)) }
        switch state.status {
        case .idle: parts.append("It's idle.")
        case .running: parts.append("It's still working. Use wait for the rest, or read later.")
        case .waiting:
            if let request = state.request {
                parts.append("""
                It's waiting for permission (request \(request.id)): \(request.title)
                \(request.detail)
                Choices: \(request.choices.joined(separator: ", "))
                Answer with answer, or ask the user when it's theirs to decide.
                """)
            } else {
                parts.append("It's waiting for a reply.")
            }
        }
        if let error = state.error { parts.append("Error: \(error)") }
        let working = (state.agents ?? []).filter(\.working)
        if !working.isEmpty { parts.append("Agents it started that are working: " + working.map(\.title).joined(separator: ", ")) }
        return parts.joined(separator: "\n\n")
    }

    private func describe(_ entries: [RemoteChatEntry], agent: ProjectsAgent) -> String {
        entries.map { entry in
            let files = entry.files.flatMap { $0.isEmpty ? nil : " (files: " + $0.map(\.name).joined(separator: ", ") + ")" } ?? ""
            switch entry.kind {
            case .user: return "[User]: \(entry.text ?? "")\(files)"
            case .agent: return "[\(agent.name)]: \(entry.text ?? "")\(files)"
            case .notice: return "[Notice]: \(entry.text ?? "")"
            case .steps:
                return (entry.steps ?? []).map { step in
                    let detail = step.detail.map { ": " + String($0.prefix(300)) + ($0.count > 300 ? "…" : "") } ?? ""
                    let state = step.state == .done ? "" : " [\(step.state.rawValue)]"
                    return "  - \(step.title)\(detail)\(state)"
                }.joined(separator: "\n")
            }
        }.joined(separator: "\n\n")
    }
}

public extension ProjectsClient {
    /// What the instance reports now, as its stream would send it.
    func state() async throws -> ProjectsState {
        try await get("/api/state", [:], timeout: 10)
    }
}
