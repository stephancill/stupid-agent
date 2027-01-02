import Foundation
import PiAgent
import PiAI
import PiTools

public let chatsToolName = "chats"

/// The tool `chats` replaced, in conversations saved before: its results still count as another computer's text.
let formerComputersToolName = "computers"

/// The actions that make a chat's agent do something, which go through action review.
let chatActionsReviewed: Set<String> = ["start", "send", "answer", "stop"]

/// A place chats run: this iPhone, or a connection. A chat's id is the host's `key`, a slash, and its id there.
protocol ChatHost: Sendable {
    var key: String { get }
    var name: String { get }
    /// The host and its latest chats, in a few lines, among all the others. Says so when it can't be reached.
    func overview() async -> String
    /// A page of its chats, newest first.
    func list(project: String?, cursor: String?) async throws -> String
    func read(_ chat: String, cursor: String?) async throws -> String
    /// Starts a chat, returning its id and what was started.
    func start(_ request: ChatStart) async throws -> (chat: String, about: String)
    func send(_ message: String, files: [ChatFile], to chat: String, model: String?, takeOver: Bool) async throws
    /// Waits for the chat's turn to end, for it to need an answer or for the time to run out, and says how it stands.
    func result(of chat: String, seconds: Int) async throws -> String
    func answer(_ chat: String, request: String, choice: String) async throws
    func stop(_ chat: String) async throws
    func models(agent: String?, chat: String?) async throws -> String
    /// A file a chat's message lists, saved in the workspace; returns its path there.
    func saveFile(_ file: String, from chat: String, in workspace: Workspace) async throws -> String
    /// An error in words for the agent.
    func explain(_ error: any Error) -> any Error
}

/// What a new chat starts with. Only connections have agents, projects and models to choose.
struct ChatStart: Sendable {
    var message: String
    var files: [ChatFile] = []
    var agent: String?
    var project: String?
    var newProject: String?
    var model: String?
}

/// A workspace file an agent sends with its message to another chat.
struct ChatFile: Sendable, Equatable {
    /// As the agent named it, relative to the workspace.
    var path: String
    var url: URL

    var name: String { url.lastPathComponent }
}

/// At most this many files go with a message, as stupid projects takes them.
let maxChatFiles = 20

struct ChatsError: LocalizedError, Equatable {
    var errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

/// `chats`: works with the user's other live chats, the ones in the app's chat list: with this agent on the iPhone, and
/// with Claude Code, OpenCode and Hermes on connections. `conversations` searches what was said in earlier ones.
func chatsTool(directory: (any ChatDirectory)?, caller: ChatCaller?, connections: (any ConnectionDirectory)?, workspace: Workspace) -> AgentTool {
    AgentTool(
        name: chatsToolName,
        label: "Chats",
        description: """
        Start and work with the user's other chats, the ones in their chat list: chats with you on this \(ThisDevice.name), and \
        with coding agents (Claude Code, OpenCode) and Hermes on connections, the machines connected in \
        Settings → Connections. Each chat works on its own and the user can open it. For help with a task of this chat, \
        use subagent instead. An id says where a chat is: iphone/… or <connection>/<agent>/…. Actions:
        - list: this \(ThisDevice.name) and every connection, with their latest chats and what is working or waiting. With \
        connection (a name, or \(ThisDevice.name)), more of its chats, and a connection's projects (with their paths); project \
        (a path) for one project's; cursor for the next page.
        - read: a chat's messages, the newest page; cursor for earlier ones. Also what it's doing now.
        - start: a new chat with message. On this \(ThisDevice.name) unless you pass connection, which needs agent and can work in \
        project (an existing project's path), new_project (a folder name to create) or neither (a scratch folder). \
        Hermes has no projects.
        - send: a message to chat id. One that is working reads it between steps.
        start and send take files: workspace paths of files to send with the message. A chat on this \(ThisDevice.name) shares \
        your workspace and gets the paths; a chat on a connection gets copies on that computer.
        - wait: wait for chat id to finish its turn, or for the first of ids to.
        - answer: answer the permission request a chat on a connection waits on, with request (its id) and one of its \
        choices. On this \(ThisDevice.name) only the user can.
        - stop: stop what chat id is doing.
        - models: the models an agent on a connection can use (Claude Code and OpenCode); pass one as model to start or send.
        - save_file: save a file a message in chat id lists (file: its id, shown after its name) in the workspace's \
        attachments folder, to open or send on. Chats on this \(ThisDevice.name) name workspace paths instead.
        start, send and answer wait for the turn to end, up to timeout seconds (default 300, at most 1800), and return \
        the reply; pass wait: false to return at once, then use wait or read. To have several chats work at the same \
        time, start them with wait: false and wait with ids. The chat sees only your message, so say everything it needs.
        """,
        parameters: ["type": "object", "properties": [
            "action": ["type": "string", "enum": ["list", "read", "start", "send", "wait", "answer", "stop", "models", "save_file"]],
            "id": ["type": "string", "description": "A chat's id"],
            "ids": ["type": "array", "items": ["type": "string"], "description": "For wait: several chats' ids"],
            "connection": ["type": "string", "description": .string("A connection's name from list, or \(ThisDevice.name)")],
            "agent": ["type": "string", "enum": .array(ProjectsAgent.allCases.map { .string($0.rawValue) })],
            "message": ["type": "string"],
            "files": ["type": "array", "items": ["type": "string"], "description": "Workspace paths of files to send with the message"],
            "file": ["type": "string", "description": "For save_file: a file's id from a message"],
            "project": ["type": "string", "description": "An existing project's path"],
            "new_project": ["type": "string", "description": "A new project's folder name"],
            "model": ["type": "string", "description": "A model id from models"],
            "request": ["type": "string", "description": "The permission request's id"],
            "choice": ["type": "string", "description": "One of the request's choices"],
            "cursor": ["type": "string"],
            "wait": ["type": "boolean"],
            "timeout": ["type": "integer", "description": "Seconds to wait for the turn to end"],
            "take_over": ["type": "boolean", "description": "Only after the user agreed to stop what the chat is doing elsewhere"],
        ], "required": ["action"]]
    ) { _, arguments, _ in
        let local = directory.flatMap { directory in caller.map { LocalChatHost(directory: directory, caller: $0) } }
        let connected = await connections?.connections ?? []
        let action = ChatAction(local: local, connections: connected.map(ConnectionChatHost.init), arguments: arguments, workspace: workspace)
        return AgentToolResult(text: truncateForModel(try await action.run()).text)
    }
}

/// One call of the tool.
private struct ChatAction {
    let local: LocalChatHost?
    let connections: [ConnectionChatHost]
    let arguments: JSONObject
    let workspace: Workspace

    private var hosts: [any ChatHost] { (local.map { [$0] } ?? []) + connections }

    private func string(_ name: String) -> String? {
        arguments[name]?.stringValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func required(_ name: String) throws -> String {
        guard let value = string(name) else { throw ChatsError("\(string("action") ?? "This") needs \(name).") }
        return value
    }

    /// The files to send, each one that's there in the workspace.
    private func files() throws -> [ChatFile] {
        let paths = arguments["files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard paths.count <= maxChatFiles else { throw ChatsError("Send at most \(maxChatFiles) files with a message.") }
        return try paths.map { path in
            let url = try workspace.resolve(path)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else {
                throw ChatsError("There's no file at \(path).")
            }
            guard !isFolder.boolValue else { throw ChatsError("\(path) is a folder: send the files in it, or an archive of them.") }
            return ChatFile(path: workspace.relativePath(url), url: url)
        }
    }

    private var timeout: Int { min(max(1, arguments["timeout"]?.intValue ?? 300), 1800) }
    private var waits: Bool { arguments["wait"]?.boolValue ?? true }

    func run() async throws -> String {
        switch string("action") {
        case "list": return try await list()
        case "read":
            let (host, chat) = try chat(try required("id"))
            return try await asking(host) { try await host.read(chat, cursor: string("cursor")) }
        case "start": return try await start()
        case "send":
            let (host, chat) = try chat(try required("id")), message = try required("message"), files = try files()
            try await asking(host) {
                try await host.send(message, files: files, to: chat, model: string("model"), takeOver: arguments["take_over"]?.boolValue ?? false)
            }
            return try await afterSending(host, chat: chat, intro: "Sent.")
        case "wait": return try await wait()
        case "answer":
            let (host, chat) = try chat(try required("id")), request = try required("request"), choice = try required("choice")
            try await asking(host) { try await host.answer(chat, request: request, choice: choice) }
            return try await afterSending(host, chat: chat, intro: "Answered.")
        case "stop":
            let (host, chat) = try chat(try required("id"))
            try await asking(host) { try await host.stop(chat) }
            return "Stopped."
        case "models":
            if let id = string("id") {
                let (host, chat) = try chat(id)
                return try await asking(host) { try await host.models(agent: nil, chat: chat) }
            }
            let host = try connection(string("connection"))
            return try await asking(host) { try await host.models(agent: string("agent"), chat: nil) }
        case "save_file":
            let (host, chat) = try chat(try required("id")), file = try required("file")
            let path = try await asking(host) { try await host.saveFile(file, from: chat, in: workspace) }
            return "Saved as \(path)."
        default:
            throw ChatsError("action is list, read, start, send, wait, answer, stop, models or save_file.")
        }
    }

    private func asking<Answer: Sendable>(_ host: any ChatHost, _ work: () async throws -> Answer) async throws -> Answer {
        do { return try await work() } catch { throw host.explain(error) }
    }

    // MARK: Which chat, which host

    private static var localNames: Set<String> {
        let name = ThisDevice.name.lowercased()
        return ["iphone", "this iphone", name, "this \(name)"]
    }

    /// The host and the chat's id there. A bare id is a conversation's, as the `conversations` tool lists them.
    private func chat(_ id: String) throws -> (host: any ChatHost, chat: String) {
        if UUID(uuidString: id) != nil, let local { return (local, id) }
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2, let host = hosts.first(where: { $0.key == parts[0].lowercased() }) { return (host, parts[1]) }
        throw ChatsError("There's no chat with the id \(id). Use an id from list, such as iphone/… or <connection>/<agent>/….")
    }

    /// The connection named, or the only one.
    private func connection(_ requested: String?) throws -> any ChatHost {
        let names = connections.map(\.name).joined(separator: ", ")
        guard let requested = requested?.lowercased() else {
            guard connections.count == 1 else {
                throw ChatsError(connections.isEmpty
                    ? "There are no connections. The user can add one in Settings → Connections." : "Say which connection: \(names).")
            }
            return connections[0]
        }
        if let match = connections.first(where: { $0.names.contains(requested) }) { return match }
        if Self.localNames.contains(requested), let local { return local }
        throw ChatsError("There's no connection called \(requested). " + (connections.isEmpty ? "There are none." : "The connections are \(names)."))
    }

    // MARK: Actions

    private func list() async throws -> String {
        // A project or a page is one host's.
        if string("connection") != nil || string("project") != nil || string("cursor") != nil {
            let host = try connection(string("connection"))
            return try await asking(host) { try await host.list(project: string("project"), cursor: string("cursor")) }
        }
        let hosts = hosts
        // Asked at the same time: one that's asleep takes a while to give up on.
        let overviews = await withTaskGroup(of: (Int, String).self) { group in
            for (index, host) in hosts.enumerated() { group.addTask { (index, await host.overview()) } }
            var overviews: [Int: String] = [:]
            for await (index, text) in group { overviews[index] = text }
            return overviews
        }
        return hosts.indices.compactMap { overviews[$0] }.joined(separator: "\n\n")
    }

    private func start() async throws -> String {
        let request = ChatStart(
            message: try required("message"), files: try files(), agent: string("agent"), project: string("project"), newProject: string("new_project"),
            model: string("model"))
        let host: any ChatHost
        if let name = string("connection") {
            host = try connection(name)
        } else if let local, request.agent == nil {
            host = local
        } else {
            // Naming an agent means a connection's.
            host = try connection(nil)
        }
        let (chat, about) = try await asking(host) { try await host.start(request) }
        return try await afterSending(host, chat: chat, intro: "\(about) Its id is \(host.key)/\(chat).")
    }

    private func afterSending(_ host: any ChatHost, chat: String, intro: String) async throws -> String {
        guard waits else { return intro + " It's working: use wait or read for its reply." }
        do {
            return intro + "\n\n" + (try await asking(host) { try await host.result(of: chat, seconds: timeout) })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The message went: sending it again would have the work done twice.
            return intro + "\n\nWaiting for the reply failed: \(error.localizedDescription) Don't send it again: use wait or read."
        }
    }

    private func wait() async throws -> String {
        var ids: [String] = []
        for id in (string("id").map { [$0] } ?? []) + (arguments["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []) where !ids.contains(id) {
            ids.append(id)
        }
        guard !ids.isEmpty else { throw ChatsError("wait needs id or ids.") }
        let chats = try ids.map { try chat($0) }
        let seconds = timeout
        guard chats.count > 1 else {
            return try await asking(chats[0].host) { try await chats[0].host.result(of: chats[0].chat, seconds: seconds) }
        }
        let first = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (index, waiting) in chats.enumerated() {
                group.addTask {
                    do {
                        return (index, try await waiting.host.result(of: waiting.chat, seconds: seconds))
                    } catch {
                        try Task.checkCancellation()
                        // What's wrong with one chat is its result; the others can still be waited for.
                        return (index, "Error: \(waiting.host.explain(error).localizedDescription)")
                    }
                }
            }
            guard let first = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return first
        }
        let rest = ids.indices.filter { $0 != first.0 }.map { ids[$0] }
        return "\(ids[first.0]):\n\n\(first.1)\n\n[The others may still be working. To wait for the next one: \(rest.joined(separator: ", "))]"
    }
}
