import Foundation

/// A session on a connection, as the chat list shows it.
public struct RemoteChat: Identifiable, Hashable, Sendable {
    public let connectionId: String
    public let connectionName: String
    public let session: ProjectsPastSession

    public init(connectionId: String, connectionName: String, session: ProjectsPastSession) {
        self.connectionId = connectionId
        self.connectionName = connectionName
        self.session = session
    }

    public var id: String { Self.id(connectionId: connectionId, sessionId: session.id) }

    /// The list's id for a session on a connection.
    public static func id(connectionId: String, sessionId: String) -> String { "\(connectionId) \(sessionId)" }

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

/// A row of the chat list: a conversation on this device, or a session on a connection.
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
        case let .remote(chat): [chat.session.title, chat.titlePrefix ?? "", chat.connectionName, chat.preview]
        }
        return texts.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// The chat list, newest first unless sorted otherwise (`ChatListOrder`): this device's conversations and each connection's sessions loaded so far. A connection
/// with more to load holds back rows older than its last, which would otherwise move as its next page comes in. A
/// search shows every match, archived or not. `inArchive` lists the archived chats instead of the others.
public func chatListItems(conversations: [ConversationSummary], connections: [(chats: [RemoteChat], hasMore: Bool)], query: String, archived: ArchivedChats = ArchivedChats(), inArchive: Bool = false, sort: ([ChatListItem]) -> [ChatListItem] = { $0.sorted { $0.updatedAt > $1.updatedAt } }) -> [ChatListItem] {
    let items = conversations.map(ChatListItem.conversation) + connections.flatMap(\.chats).map(ChatListItem.remote)
    let sorted = sort(items)
    let query = query.trimmingCharacters(in: .whitespaces)
    guard query.isEmpty else { return sorted.filter { $0.matches(query) } }
    if inArchive { return sorted.filter(archived.contains) }
    return visible(sorted.filter { !archived.contains($0) }, connections: connections)
}

/// Rows a connection with more to load would move once its next page comes in are held back.
private func visible(_ sorted: [ChatListItem], connections: [(chats: [RemoteChat], hasMore: Bool)]) -> [ChatListItem] {
    guard let oldest = connections.filter(\.hasMore).compactMap({ $0.chats.last?.session.updated }).max() else { return sorted }
    return sorted.filter { $0.updatedAt >= oldest }
}

/// Chats the user archived, by `ChatListItem.id`, with when. A chat that changes after it was archived comes back to
/// the list, so a connection's session that goes on isn't missed.
public struct ArchivedChats: Codable, Hashable, Sendable {
    public private(set) var dates: [String: Date]

    public init(dates: [String: Date] = [:]) {
        self.dates = dates
    }

    public func contains(_ item: ChatListItem) -> Bool {
        guard let archivedAt = dates[item.id] else { return false }
        return item.updatedAt <= archivedAt
    }

    public mutating func archive(_ item: ChatListItem, now: Date = Date()) {
        // Never before its last change, whatever the clocks say, or it would come straight back.
        dates[item.id] = max(now, item.updatedAt)
    }

    public mutating func unarchive(id: String) {
        dates[id] = nil
    }
}

/// When the user last read each chat, by `ChatListItem.id`. A chat is unread when it has changed since: an agent's
/// reply, or a message sent from elsewhere, such as the computer. Chats that last changed before `since`, when these
/// started being kept, count as read.
public struct ReadChats: Codable, Hashable, Sendable {
    public private(set) var dates: [String: Date]
    public let since: Date

    public init(dates: [String: Date] = [:], since: Date = Date()) {
        self.dates = dates
        self.since = since
    }

    public func isUnread(_ item: ChatListItem) -> Bool {
        item.updatedAt > (dates[item.id] ?? since)
    }

    /// Read as it is now. Never before its last change, whatever the clocks say; a connection's date for a reply that
    /// came while the chat was open can arrive after the user leaves it, and it is earlier than then.
    public mutating func read(_ item: ChatListItem, now: Date = Date()) {
        read(id: item.id, now: max(now, item.updatedAt))
    }

    /// Read now, for a chat that the list hasn't shown yet.
    public mutating func read(id: String, now: Date = Date()) {
        dates[id] = max(now, dates[id] ?? .distantPast)
    }

    public mutating func forget(id: String) {
        dates[id] = nil
    }

    /// The dates the user's other devices need: those of chats on connections, which every device lists, and not
    /// conversations on this device, which others don't have. The most recent `limit`, to stay within the room iCloud
    /// key-value storage gives.
    public func synced(limit: Int = 2000) -> [String: Date] {
        let remote = dates.filter { UUID(uuidString: $0.key) == nil }
        guard remote.count > limit else { return remote }
        return Dictionary(uniqueKeysWithValues: remote.sorted { $0.value > $1.value }.prefix(limit).map { ($0.key, $0.value) })
    }

    /// Takes another device's reads: the later date for each chat. `since` stays this device's.
    public mutating func merge(_ other: [String: Date]) {
        dates.merge(other) { max($0, $1) }
    }
}

/// The chat list in two parts: chats that need a look, because their agent is at work or they have something unread,
/// and the others, each in the list's order.
public func chatListSections(_ items: [ChatListItem], isActive: (ChatListItem) -> Bool) -> (active: [ChatListItem], others: [ChatListItem]) {
    var active: [ChatListItem] = []
    var others: [ChatListItem] = []
    for item in items {
        if isActive(item) { active.append(item) } else { others.append(item) }
    }
    return (active, others)
}
