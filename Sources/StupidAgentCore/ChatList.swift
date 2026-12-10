import Foundation

/// A session on a connected computer, as the chat list shows it.
public struct RemoteChat: Identifiable, Hashable, Sendable {
    public let computerId: String
    public let computerName: String
    public let session: ProjectsPastSession

    public init(computerId: String, computerName: String, session: ProjectsPastSession) {
        self.computerId = computerId
        self.computerName = computerName
        self.session = session
    }

    public var id: String { "\(computerId) \(session.id)" }

    /// What comes before the title, as in "project / title"; nil when the title says it.
    public var titlePrefix: String? {
        let prefix = session.agent == .hermes ? session.agent.name : session.project
        return prefix == session.title ? nil : prefix
    }

    /// The last thing said in it, or empty.
    public var preview: String { plainText(markdown: session.preview) }
}

/// What an agent is doing in a chat.
public enum ChatWork: Hashable, Sendable {
    /// Its latest step or words, or empty.
    case running(String)
    /// It can't go on without the user.
    case waiting

    public var text: String {
        switch self {
        case let .running(doing): doing.isEmpty ? "Working…" : doing
        case .waiting: "Needs your reply"
        }
    }

    /// The last thing the rows of a running turn show. Rows before its user message are earlier turns'.
    public init(entries: [ChatEntry]) {
        for entry in entries.reversed() where entry.kind != .notice && !entry.isSending {
            if entry.kind == .user { break }
            let doing = switch entry.steps.last {
            case .thinking: "Thinking…"
            case let .tool(call): call.title
            case nil: plainText(markdown: entry.text ?? "")
            }
            if !doing.isEmpty {
                self = .running(doing)
                return
            }
        }
        self = .running("")
    }
}

/// A row of the chat list: a conversation on this device, or a session on a computer.
public enum ChatListItem: Identifiable, Hashable, Sendable {
    case conversation(ConversationSummary)
    case remote(RemoteChat)

    public var id: String {
        switch self {
        case let .conversation(conversation): conversation.id.uuidString
        case let .remote(chat): chat.id
        }
    }

    public var updatedAt: Date {
        switch self {
        case let .conversation(conversation): conversation.updatedAt
        case let .remote(chat): chat.session.updated
        }
    }

    func matches(_ query: String) -> Bool {
        let texts = switch self {
        case let .conversation(conversation): [conversation.title, conversation.preview ?? ""]
        case let .remote(chat): [chat.session.title, chat.titlePrefix ?? "", chat.computerName, chat.preview]
        }
        return texts.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// The chat list, newest first unless sorted otherwise (`ChatListOrder`): this device's conversations and each computer's sessions loaded so far. A computer
/// with more to load holds back rows older than its last, which would otherwise move as its next page comes in. A
/// search shows every match.
public func chatListItems(conversations: [ConversationSummary], computers: [(chats: [RemoteChat], hasMore: Bool)], query: String, sort: ([ChatListItem]) -> [ChatListItem] = { $0.sorted { $0.updatedAt > $1.updatedAt } }) -> [ChatListItem] {
    let items = conversations.map(ChatListItem.conversation) + computers.flatMap(\.chats).map(ChatListItem.remote)
    let sorted = sort(items)
    let query = query.trimmingCharacters(in: .whitespaces)
    guard query.isEmpty else { return sorted.filter { $0.matches(query) } }
    guard let oldest = computers.filter(\.hasMore).compactMap({ $0.chats.last?.session.updated }).max() else { return sorted }
    return sorted.filter { $0.updatedAt >= oldest }
}
