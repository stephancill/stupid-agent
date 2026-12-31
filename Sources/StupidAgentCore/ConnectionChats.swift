import Foundation
import PiAgent
import PiAI
import PiTools

/// A stupid projects instance the user connected in Settings → Connections, as the `chats` tool sees it.
public struct Connection: Sendable {
    public var info: ProjectsConnection
    /// Nil while it's signed out.
    public var client: ProjectsClient?

    public init(info: ProjectsConnection, client: ProjectsClient?) {
        self.info = info
        self.client = client
    }
}

/// The user's connections. The app implements it with its `ProjectsStore`; tests use a fixed list.
public protocol ConnectionDirectory: Sendable {
    @MainActor var connections: [Connection] { get }
}

/// A connection's chats: Claude Code, OpenCode and Hermes sessions, the ones the app's chat list shows. A chat's id
/// here is its agent, a slash, and the session's id.
struct ConnectionChatHost: ChatHost {
    private let info: ProjectsConnection
    private let maybeClient: ProjectsClient?

    init(_ connection: Connection) {
        info = connection.info
        maybeClient = connection.client
    }

    /// The address, which stays the same when the machine is renamed, and holds no slash.
    var key: String { (info.host + (info.base.port.map { ":\($0)" } ?? "")).lowercased() }
    var name: String { info.displayName }
    /// What it can be called by, in lowercase.
    var names: Set<String> { Set([info.name, info.host, info.id, key].compactMap { $0?.lowercased() }) }

    private static let signedOut = "signed out. The user can sign in again in Settings → Connections."

    private var client: ProjectsClient {
        get throws {
            guard let maybeClient else { throw ProjectsClient.Unauthorized() }
            return maybeClient
        }
    }

    func explain(_ error: any Error) -> any Error {
        switch error {
        case is ProjectsClient.Unauthorized:
            ProjectsError("\(name) is \(Self.signedOut)")
        case let consent as ProjectsClient.NeedsConsent:
            ProjectsError("\(consent.message) Ask the user whether to go ahead, and only if they agree, send again with take_over: true.")
        case let error as URLError where error.code != .cancelled:
            ProjectsError("\(name) didn't answer: it may be asleep or offline. (\(error.localizedDescription))")
        default: error
        }
    }

    /// The agent and session id in a chat's id here.
    private func parse(_ chat: String) throws -> (agent: ProjectsAgent, id: String) {
        let parts = chat.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let agent = ProjectsAgent(rawValue: parts[0]) else {
            throw ProjectsError("\(key)/\(chat) isn't a chat's id. Use one from list.")
        }
        return (agent, parts[1])
    }

    private func agent(_ requested: String?) throws -> ProjectsAgent {
        let has = info.availableAgents.map(\.rawValue).joined(separator: ", ")
        guard let requested else { throw ProjectsError("Say which agent on \(name): \(has).") }
        guard let agent = ProjectsAgent(rawValue: requested) else { throw ProjectsError("agent is claude, opencode or hermes.") }
        guard info.availableAgents.contains(agent) else { throw ProjectsError("\(name) doesn't have \(agent.name). It has \(has).") }
        return agent
    }

    // MARK: Listing

    func overview() async -> String {
        do {
            let state = try await client.state()
            var parts = [header(state, projects: 5)]
            let page = try await client.sessions()
            if !page.sessions.isEmpty {
                parts.append("Latest chats:\n" + lines(page.sessions.prefix(5), working: state.working ?? []))
                if page.sessions.count > 5 || page.next != nil { parts.append("[More with connection: \(name)]") }
            }
            return parts.joined(separator: "\n")
        } catch is ProjectsClient.Unauthorized {
            return "# \(name)\nIt's \(Self.signedOut)"
        } catch {
            return "# \(name)\nOffline or asleep."
        }
    }

    func list(project: String?, cursor: String?) async throws -> String {
        let client = try client
        // Which are working; a connection that can't say still lists its chats.
        let state = try? await client.state()
        let page = try await client.sessions(path: project, cursor: cursor)
        var parts: [String] = []
        if project == nil, cursor == nil, let state { parts.append(header(state, projects: 20)) }
        parts.append(page.sessions.isEmpty ? "There are no chats." : lines(page.sessions[...], working: state?.working ?? []))
        if let next = page.next { parts.append("[Older chats: cursor \(next)]") }
        return parts.joined(separator: "\n\n")
    }

    /// What it is and has: its agents, what they're doing and its latest projects.
    private func header(_ state: ProjectsState, projects limit: Int) -> String {
        let dates = Date.FormatStyle(date: .abbreviated, time: .omitted)
        let agents = state.host.agents.map { agents in ProjectsAgent.allCases.filter { agents.contains($0.rawValue) } } ?? info.availableAgents
        var lines = [
            "# \(state.host.name)" + ((state.host.platform ?? info.platform).map { " (\($0))" } ?? ""),
            "Online. Agents: " + agents.map { "\($0.rawValue) (\($0.name))" }.joined(separator: ", "),
        ]
        let working = state.working?.count { $0.status == .running } ?? 0
        let waiting = state.working?.count { $0.status == .waiting } ?? 0
        let busy = [(working, "working"), (waiting, "waiting for a reply")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        if !busy.isEmpty { lines.append("Chats: " + busy.joined(separator: ", ") + ".") }
        let projects = state.projects.sorted { ($0.lastOpenedAt ?? 0) > ($1.lastOpenedAt ?? 0) }
        if !projects.isEmpty {
            lines.append("Projects, most recently opened first:")
            lines += projects.prefix(limit).map { project in
                "- \(project.name): \(project.path)" + (project.lastOpened.map { " (opened \($0.formatted(dates)))" } ?? "")
            }
            if projects.count > limit { lines.append("[\(projects.count - limit) more projects]") }
        }
        return lines.joined(separator: "\n")
    }

    private func lines(_ sessions: ArraySlice<ProjectsPastSession>, working: [ProjectsState.Working]) -> String {
        sessions.map { session in
            chatLine(
                id: "\(key)/\(session.agent.rawValue)/\(session.id)", title: session.title, place: session.project, updated: session.updated,
                work: working.first { $0.id == session.id }?.work, preview: session.preview)
        }.joined(separator: "\n")
    }

    // MARK: Actions

    func read(_ chat: String, cursor: String?) async throws -> String {
        let (agent, id) = try parse(chat)
        return try await read(agent, id: id, cursor: cursor)
    }

    func start(_ request: ChatStart) async throws -> (chat: String, about: String) {
        let agent = try agent(request.agent)
        let project: ProjectChoice
        switch (request.project, request.newProject) {
        case (_?, _?): throw ProjectsError("Pass project or new_project, not both.")
        case let (path?, nil): project = .existing(path: path, name: path)
        case let (nil, name?):
            guard ProjectChoice.isValidName(name) else { throw ProjectsError("new_project: \(ProjectChoice.nameRule)") }
            project = .new(name: name)
        case (nil, nil): project = .none
        }
        if agent == .hermes, project != .none { throw ProjectsError("Hermes doesn't work in projects. Leave out project and new_project.") }
        let files = try await upload(request.files, for: agent)
        let sent = try await client.sendChat(agent, id: nil, text: request.message, files: files, project: project, model: request.model)
        let place = switch project {
        case .none: agent == .hermes ? "" : " in a scratch folder"
        case let .existing(path, _): " in \(path)"
        case let .new(name): " in a new project, \(name)"
        }
        return ("\(agent.rawValue)/\(sent.id)", "Started a \(agent.name) chat on \(name)\(place).")
    }

    func send(_ message: String, files: [ChatFile], to chat: String, model: String?, takeOver: Bool) async throws {
        let (agent, id) = try parse(chat)
        let uploaded = try await upload(files, for: agent)
        _ = try await client.sendChat(agent, id: id, text: message, files: uploaded, model: model, consented: takeOver)
    }

    /// Puts the files on the computer, returning their ids there.
    private func upload(_ files: [ChatFile], for agent: ProjectsAgent) async throws -> [String] {
        let client = try client
        var ids: [String] = []
        for file in files {
            let data = try Data(contentsOf: file.url)
            guard data.count <= Self.maxFileSize else {
                throw ProjectsError("\(file.path) is larger than \(Self.maxFileSize >> 20) MB, the most a computer takes.")
            }
            ids.append(try await client.uploadChatFile(agent, name: file.name, data: data).id)
        }
        return ids
    }

    /// What stupid projects takes in one file.
    static let maxFileSize = 25 << 20

    func saveFile(_ file: String, from chat: String, in workspace: Workspace) async throws -> String {
        let (agent, _) = try parse(chat)
        let data = try await client.chatFile(agent, id: file)
        let name = file.split(separator: "/").last.map(String.init) ?? file
        return try saveAttachments([MessageAttachment(data: data, mimeType: "", filename: name, isImage: false)], in: workspace)[0]
    }

    func answer(_ chat: String, request: String, choice: String) async throws {
        let (agent, id) = try parse(chat)
        try await client.answerChat(agent, id: id, request: request, choice: choice)
    }

    func stop(_ chat: String) async throws {
        let (agent, id) = try parse(chat)
        try await client.stopChat(agent, id: id)
    }

    func models(agent requested: String?, chat: String?) async throws -> String {
        let (agent, id) = try chat.map { try parse($0) }.map { ($0.agent, $0.id as String?) } ?? (try agent(requested), nil)
        guard agent != .hermes else { throw ProjectsError("Hermes chooses its own model.") }
        let models = try await client.chatModels(agent, id: id)
        let lines = models.models.map { model in
            "- \(model.id): \(model.name)" + (model.group.map { " (\($0))" } ?? "") + (model.id == models.current ? " [current]" : "")
        }
        return lines.isEmpty ? "\(agent.name) lists no models." : lines.joined(separator: "\n")
    }

    private func read(_ agent: ProjectsAgent, id: String, cursor: String?) async throws -> String {
        async let page = try client.chatMessages(agent, id: id, cursor: cursor)
        let state = cursor == nil ? try? await currentState(agent, id: id) : nil
        let (entries, next) = try await (page.entries, page.next)
        var parts: [String] = []
        if let next { parts.append("[Earlier messages: cursor \(next)]") }
        parts.append(entries.isEmpty ? "(no messages)" : describe(entries, agent: agent))
        if let state, state.status != .idle {
            parts.append(describe(state, agent: agent))
        }
        return parts.joined(separator: "\n\n")
    }

    /// Waits for the turn to end or ask for permission, then says what the agent did and said in it.
    func result(of chat: String, seconds: Int) async throws -> String {
        let (agent, id) = try parse(chat)
        let state = try await waitForTurn(agent, id: id, seconds: seconds)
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
        let client = try client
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
                        // The connection refused, such as for an id it doesn't know: listening again won't help.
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
        for try await state in try client.chatStates(agent, id: id, onConnect: {}) { return state }
        throw ProjectsError("\(name) didn't say what the chat is doing.")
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
            let files = entry.files.flatMap { $0.isEmpty ? nil : " (files: " + $0.map { "\($0.name) [\($0.id)]" }.joined(separator: ", ") + ")" } ?? ""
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
