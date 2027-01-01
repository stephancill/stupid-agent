import Foundation

/// A row of a chat with an agent on a computer.
public struct RemoteChatEntry: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case user, agent, steps, notice }

    public struct Step: Codable, Hashable, Sendable {
        public enum State: String, Codable, Sendable { case running, done, failed }
        public let title: String
        public let detail: String?
        public let state: State
        /// The chat of the agent the step started.
        public let agent: String?
    }

    public struct File: Codable, Hashable, Identifiable, Sendable {
        public let id: String
        public let name: String
    }

    public let id: String
    /// Orders rows across pages.
    public let order: Int64
    public let kind: Kind
    public let text: String?
    public let steps: [Step]?
    /// Files sent with the message.
    public let files: [File]?
    /// Unix milliseconds.
    public let at: Double

    public var date: Date { Date(timeIntervalSince1970: at / 1000) }
    public var isWorking: Bool { steps?.contains { $0.state == .running } == true }
}

/// An agent that a chat's agent started to work for it.
public struct RemoteSubagent: Decodable, Hashable, Identifiable, Sendable {
    /// Its chat's id.
    public let id: String
    public let title: String
    public let working: Bool
    /// Unix milliseconds.
    public let updatedAt: Double

    public var updated: Date { Date(timeIntervalSince1970: updatedAt / 1000) }
}

/// How full the context of a chat's model is, in tokens.
public struct RemoteChatContext: Decodable, Hashable, Sendable {
    public let used: Int
    /// How much the model takes in, when the computer knows.
    public let window: Int?

    public init(used: Int, window: Int?) {
        self.used = used
        self.window = window
    }

    /// The used part, or nil without a window to compare it to.
    public var fraction: Double? {
        guard let window, window > 0 else { return nil }
        return min(1, Double(used) / Double(window))
    }
}

/// What the agent is doing in a chat now.
public struct RemoteChatState: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable { case idle, running, waiting }

    /// Something the agent may only do with permission.
    public struct Request: Decodable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let detail: String
        public let choices: [String]
    }

    public let status: Status
    /// The rows of the turn in progress.
    public let entries: [RemoteChatEntry]?
    public let request: Request?
    public let error: String?
    /// Changes when a turn ends.
    public let turn: String
    /// The agents it started, the working ones first.
    public let agents: [RemoteSubagent]?
    /// Nil before the first answer, and from agents and older computers that don't tell.
    public let context: RemoteChatContext?
    /// Set while another program on the computer has the chat open, such as Claude Code in a terminal. Messages sent
    /// while it's busy there wait on the computer, in `entries`, until it's done.
    public let elsewhere: Elsewhere?

    public struct Elsewhere: Decodable, Equatable, Sendable {
        public let busy: Bool
    }

    /// The turn's rows without the text the agent is still writing, which shows whole once the agent moves past it or
    /// the turn ends. A message sent meanwhile comes after the text but doesn't end it.
    public var writtenEntries: [RemoteChatEntry] {
        var written = entries ?? []
        guard status == .running, let last = written.lastIndex(where: { $0.kind != .user }),
              written[last].kind == .agent, written[last].files?.isEmpty != false else { return written }
        written.remove(at: last)
        return written
    }
}

/// A model an agent on a computer can work with.
public struct RemoteModel: Decodable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let detail: String?
    /// Its provider, for agents with several.
    public let group: String?
    /// Whether it thinks and takes images, for agents that say: nil when the computer doesn't.
    public let reasoning: Bool?
    public let images: Bool?

    public init(id: String, name: String, detail: String? = nil, group: String? = nil, reasoning: Bool? = nil, images: Bool? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
        self.group = group
        self.reasoning = reasoning
        self.images = images
    }
}

/// The models an agent can work with, and the one a chat works with.
public struct RemoteModels: Decodable, Equatable, Sendable {
    public let models: [RemoteModel]
    public let current: String?

    public init(models: [RemoteModel], current: String?) {
        self.models = models
        self.current = current
    }

    /// The model with the id, or one named by it when the list doesn't have it.
    public func model(_ id: String) -> RemoteModel {
        models.first { $0.id == id } ?? RemoteModel(id: id, name: id)
    }
}

public extension ProjectsClient {
    struct ChatPage: Decodable, Sendable {
        public let entries: [RemoteChatEntry]
        /// The cursor of the page before this one.
        public let next: String?
    }

    struct SentChat: Decodable, Sendable {
        /// The chat's id, for a new one.
        public let id: String
        public let entry: RemoteChatEntry
    }

    private struct Done: Decodable {}

    func chatMessages(_ agent: ProjectsAgent, id: String, cursor: String? = nil) async throws -> ChatPage {
        try await get("/api/chats/\(agent.rawValue)/messages", ["id": id, "cursor": cursor], timeout: 60)
    }

    private struct Message: Encodable {
        let id: String
        let text: String
        let files: [String]
        var path: String?
        var name: String?
        var takeOver: Bool?
        var model: String?
        /// For edit and fork: the row of the user's message.
        var message: String?
    }

    /// The models the agent can work with, and the chat's, or a new chat's without an id. Claude Code and OpenCode
    /// have them.
    func chatModels(_ agent: ProjectsAgent, id: String?) async throws -> RemoteModels {
        try await get("/api/chats/\(agent.rawValue)/models", ["id": id], timeout: 60)
    }

    /// Sends a message with files already uploaded; without an id, in a new chat working in the project. `consented`
    /// answers a `NeedsConsent` it threw. A model, from `chatModels`, has the chat work with it from this message on.
    func sendChat(_ agent: ProjectsAgent, id: String?, text: String, files: [String] = [], project: ProjectChoice = .none, model: String? = nil, consented: Bool = false) async throws -> SentChat {
        var message = Message(id: id ?? "", text: text, files: files, takeOver: consented ? true : nil, model: model)
        if id == nil {
            switch project {
            case .none: break
            case let .existing(path, _): message.path = path
            case let .new(name): message.name = name
            }
        }
        return try await post("/api/chats/\(agent.rawValue)/messages", message)
    }

    /// Sends the text in place of one of the user's messages, dropping it and everything after it, and stopping the
    /// agent first if it's working. Claude Code and OpenCode chats; needs stupid projects from 2027-01-01 or later.
    func editChat(_ agent: ProjectsAgent, id: String, message: String, text: String, files: [String] = [], consented: Bool = false) async throws -> SentChat {
        try await rewindChat("edit", agent, id: id, message: message, text: text, files: files, consented: consented)
    }

    /// Starts a chat with this one's history before one of the user's messages and sends it the text; `SentChat.id` is
    /// the new chat's. This chat isn't touched. Claude Code and OpenCode chats; needs stupid projects from 2027-01-01
    /// or later.
    func forkChat(_ agent: ProjectsAgent, id: String, message: String, text: String, files: [String] = []) async throws -> SentChat {
        try await rewindChat("fork", agent, id: id, message: message, text: text, files: files, consented: false)
    }

    private func rewindChat(_ action: String, _ agent: ProjectsAgent, id: String, message: String, text: String, files: [String], consented: Bool) async throws -> SentChat {
        do {
            return try await post("/api/chats/\(agent.rawValue)/\(action)", Message(id: id, text: text, files: files, takeOver: consented ? true : nil, message: message))
        } catch let error as ProjectsError where error.message == "Not found" {
            // What stupid projects from before editing answers.
            throw ProjectsError("Update stupid projects to edit and fork its chats from here.")
        }
    }

    /// Puts a file on the computer, to send with a message.
    func uploadChatFile(_ agent: ProjectsAgent, name: String, data: Data) async throws -> RemoteChatEntry.File {
        try JSONDecoder().decode(RemoteChatEntry.File.self, from: try await upload(url("/api/chats/\(agent.rawValue)/upload", ["name": name]), data: data))
    }

    func chatFile(_ agent: ProjectsAgent, id: String) async throws -> Data {
        try await download(url("/api/chats/\(agent.rawValue)/files", ["file": id]))
    }

    func stopChat(_ agent: ProjectsAgent, id: String) async throws {
        let _: Done = try await post("/api/chats/\(agent.rawValue)/stop", ["id": id])
    }

    /// Deletes a session and its messages on the computer, for good. Needs stupid projects from 2026-12-18 or later.
    func deleteChat(_ agent: ProjectsAgent, id: String) async throws {
        do {
            let _: Done = try await post("/api/chats/\(agent.rawValue)/delete", ["id": id])
        } catch let error as ProjectsError where error.message == "Not found" {
            // What stupid projects from before deleting answers.
            throw ProjectsError("Update stupid projects to delete its chats from here.")
        }
    }

    /// Closes the chat wherever else it's open on the computer, stopping what it's doing there, and sends the
    /// messages waiting for it. Claude Code chats; needs stupid projects from 2027-01-01 or later.
    func moveChat(_ agent: ProjectsAgent, id: String) async throws {
        do {
            let _: Done = try await post("/api/chats/\(agent.rawValue)/move", ["id": id])
        } catch let error as ProjectsError where error.message == "Not found" {
            throw ProjectsError("Update stupid projects to move its chats from here.")
        }
    }

    func answerChat(_ agent: ProjectsAgent, id: String, request: String, choice: String) async throws {
        let _: Done = try await post("/api/chats/\(agent.rawValue)/answer", ["id": id, "request": request, "choice": choice])
    }

    /// The chat's state now and on every change, until the connection ends.
    func chatStates(_ agent: ProjectsAgent, id: String, onConnect: @escaping @Sendable () async -> Void) -> AsyncThrowingStream<RemoteChatState, Error> {
        events(url("/api/chats/\(agent.rawValue)/events", ["id": id]), onConnect: onConnect)
    }
}
