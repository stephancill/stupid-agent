// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Observation
import StupidAgentCore
import StupidChatKit
import SwiftUI

struct RemoteChatRoute: Hashable {
    let connectionId: String
    let agent: ProjectsAgent
    /// Nil for a new chat.
    let sessionId: String?
    let title: String
    /// Where a new chat works.
    var project = ProjectChoice.none
    /// Tells new chats apart.
    var newChat = UUID()
    /// The chat is with an agent that a chat's agent started, which can only be read.
    var isSubagent = false

    static func existing(_ session: ProjectsPastSession, on connectionId: String) -> RemoteChatRoute {
        RemoteChatRoute(connectionId: connectionId, agent: session.agent, sessionId: session.id, title: session.title, project: session.path.isEmpty ? .none : .existing(path: session.path, name: session.project))
    }

    /// A chat that starts with its first message.
    static func new(on connection: LiveConnection, agent: ProjectsAgent, project: ProjectChoice = .none) -> RemoteChatRoute {
        RemoteChatRoute(connectionId: connection.id, agent: agent, sessionId: nil, title: project.name ?? "New chat", project: project)
    }

    func subagent(id: String, title: String) -> RemoteChatRoute {
        RemoteChatRoute(connectionId: connectionId, agent: agent, sessionId: id, title: title, project: project, isSubagent: true)
    }

    /// What a step that started an agent links to, from the chat it's in.
    static func subagentLink(id: String, title: String) -> URL? {
        var link = URLComponents()
        link.scheme = "stupidagent"
        link.host = "subagent"
        link.queryItems = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "title", value: title)]
        return link.url
    }

    /// The agent's chat that a link in this one opens.
    func subagent(link: URL) -> RemoteChatRoute? {
        guard Self.isSubagentLink(link), let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value, let title = items.first(where: { $0.name == "title" })?.value else { return nil }
        return subagent(id: id, title: title)
    }

    /// The agent on this device that a link opens.
    static func subagentId(in link: URL) -> UUID? {
        guard isSubagentLink(link) else { return nil }
        return URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value.flatMap(UUID.init(uuidString:))
    }

    static func isSubagentLink(_ url: URL) -> Bool { url.scheme == "stupidagent" && url.host() == "subagent" }
}

/// A chat with an agent on a connection.
struct RemoteChatView: View {
    let store: ProjectsStore
    let route: RemoteChatRoute
    let openChat: (RemoteChatRoute) -> Void
    /// Told the session a new chat started, once its first message is sent.
    var started: (String) -> Void = { _ in }
    @State private var chat: RemoteChatAdapter?
    @State private var messages: ChatStore?
    @State private var error: String?
    @State private var showsSubagents = false

    var body: some View {
        Group {
            if let chat, let messages {
                RemoteChatScreen(chat: chat, store: messages, accountId: route.connectionId, computer: computerName)
                    .toolbar {
                        if chat.offersModels {
                            ToolbarItem(placement: .topBarTrailing) {
                                RemoteModelMenu(chat: chat)
                            }
                        }
                        if !chat.subagents.isEmpty {
                            ToolbarItem(placement: .topBarTrailing) {
                                SubagentsButton(working: chat.workingSubagents) { showsSubagents = true }
                            }
                        }
                    }
                    .sheet(isPresented: $showsSubagents) {
                        SubagentsView(agents: chat.subagents.map(SubagentItem.init)) { openChat(route.subagent(id: $0.id, title: $0.title)) }
                    }
                    .alert(
                        chat.request?.title ?? "",
                        isPresented: Binding(get: { chat.request != nil }, set: { _ in })
                    ) {
                        ForEach(chat.request?.choices ?? [], id: \.self) { choice in
                            Button(Self.label(for: choice, isPermission: chat.request?.choices.contains("once") == true), role: choice == "deny" ? .cancel : nil) { chat.answer(choice) }
                        }
                    } message: {
                        Text(chat.request?.detail ?? "")
                    }
                    .alert(
                        "Move Chat Here?",
                        isPresented: Binding(get: { chat.consent != nil }, set: { if !$0 { chat.resolveConsent(false) } })
                    ) {
                        Button("Cancel", role: .cancel) { chat.resolveConsent(false) }
                        Button("Move Here") { chat.resolveConsent(true) }
                    } message: {
                        Text(chat.consent ?? "")
                    }
            } else if let error {
                ContentUnavailableView("Couldn\u{2019}t Open Chat", systemImage: "exclamationmark.bubble", description: Text(error))
            } else {
                ProgressView()
            }
        }
        .task { open() }
        .onChange(of: chat?.startedSession) { _, session in
            if let session { started(session) }
        }
    }

    private var computerName: String {
        store.connections.first { $0.id == route.connectionId }?.info.name ?? "the computer"
    }

    private func open() {
        guard chat == nil, let connection = store.connections.first(where: { $0.id == route.connectionId }) else { return }
        do {
            let client = try store.client(for: connection)
            messages = try RemoteChatAdapter.temporaryStore()
            chat = RemoteChatAdapter(client: client, connection: connection.info, route: route, openFork: openChat)
            chat?.loadModels()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func label(for choice: String, isPermission: Bool) -> String {
        switch choice {
        case "once": "Allow Once"
        case "session": "Allow for This Chat"
        case "always": "Always Allow"
        case "deny": isPermission ? "Don\u{2019}t Allow" : "Skip"
        default: choice
        }
    }
}

/// The chat, and its info from the title where there's something to show.
private struct RemoteChatScreen: View {
    let chat: RemoteChatAdapter
    let computer: String
    @StateObject private var viewModel: AdapterChatViewModel<RemoteChatAdapter>
    @State private var showsInfo = false

    init(chat: RemoteChatAdapter, store: ChatStore, accountId: String, computer: String) {
        self.chat = chat
        self.computer = computer
        _viewModel = StateObject(wrappedValue: AdapterChatViewModel(adapter: chat, accountId: accountId, store: store))
    }

    var body: some View {
        ChatView(viewModel: viewModel, onTitleTap: titleTap, keepsConnection: showsInfo)
            .navigationDestination(isPresented: $showsInfo) {
                RemoteChatInfoView(chat: chat, computer: computer)
            }
    }

    /// Only Claude Code chats have something to show.
    private var titleTap: (() -> Void)? {
        guard chat.canMove else { return nil }
        return { showsInfo = true }
    }
}

/// Chat info for a Claude Code chat: whether it's open in another program on the computer, and moving it here.
private struct RemoteChatInfoView: View {
    let chat: RemoteChatAdapter
    let computer: String
    @State private var confirmsMove = false
    @State private var moving = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Text(status)
                if chat.elsewhere != nil {
                    Button("Move Here") { confirmsMove = true }
                        .disabled(moving)
                }
            } footer: {
                if let error { Text(error) }
            }
        }
        .navigationTitle("Chat Info")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Move Chat Here?", isPresented: $confirmsMove) {
            Button("Cancel", role: .cancel) {}
            Button("Move Here", role: .destructive) { move() }
        } message: {
            Text(chat.elsewhere?.busy == true
                ? "Claude Code stops what it\u{2019}s doing on \(computer) and your waiting messages are sent from here."
                : "Claude Code closes this chat on \(computer).")
        }
    }

    private var status: String {
        switch chat.elsewhere?.busy {
        case true?: "Claude Code is working on this chat on \(computer). Messages you send wait until it\u{2019}s done."
        case false?: "Claude Code has this chat open on \(computer). Sending a message moves it here."
        case nil: "This chat isn\u{2019}t open anywhere else on \(computer)."
        }
    }

    private func move() {
        moving = true
        error = nil
        Task {
            do {
                try await chat.move()
            } catch {
                self.error = error.localizedDescription
            }
            moving = false
        }
    }
}

/// An agent's chat on a connection as a stupid chatkit chat. The connection has the messages; while the agent works, the
/// rows of its turn come with the state and are replaced by the stored ones when it ends.
@MainActor @Observable
final class RemoteChatAdapter: ChatAdapter, ChatLiveUpdating, ChatTyping, ChatStoppable, ChatAlbumSending, ChatVideoSending, ChatVoiceSending, ChatReadOnlyAccess, ChatEditing, ChatForking {
    /// What the agent asks permission for.
    private(set) var request: RemoteChatState.Request?
    /// What sending the message would do, for the user to agree to.
    private(set) var consent: String?
    /// The agents it started.
    private(set) var subagents: [RemoteSubagent] = []
    /// The session a new chat's first message started on the connection.
    private(set) var startedSession: String?
    var workingSubagents: Int { subagents.count { $0.working } }
    /// How full its model's context is.
    private(set) var context: RemoteChatContext?
    /// Set while another program on the computer has the chat open.
    private(set) var elsewhere: RemoteChatState.Elsewhere?
    /// Claude Code chats can be open in other programs, and moved here from them.
    var canMove: Bool { agent == .claude && !isSubagent }
    /// The models the agent can work with, once they've loaded.
    private(set) var models: RemoteModels?
    private(set) var modelsError: String?
    /// The model chosen in this chat, which goes with each message.
    private(set) var chosenModel: String?
    /// The model the chat works with.
    var model: String? { chosenModel ?? models?.current }
    var offersModels: Bool { agent.worksInProjects && !isSubagent }

    @ObservationIgnored let network = ChatNetwork.agent
    @ObservationIgnored let key: String
    @ObservationIgnored let canReply = false
    var acceptsAttachments: Bool { !isSubagent }
    var isReadOnly: Bool { isSubagent }
    @ObservationIgnored let pollInterval: Duration? = nil
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onConnectionLost: ((Error?) -> Void)?
    @ObservationIgnored var onError: ((Error) -> Void)?
    @ObservationIgnored var onCatchUp: (() -> Void)?
    @ObservationIgnored var history: ChatHistory?

    @ObservationIgnored private let client: ProjectsClient
    @ObservationIgnored private let agent: ProjectsAgent
    @ObservationIgnored private let connectionId: String
    @ObservationIgnored private let avatarURL: URL
    @ObservationIgnored private let title: String
    @ObservationIgnored private let project: ProjectChoice
    @ObservationIgnored private let isSubagent: Bool
    @ObservationIgnored private var hasSent = false
    @ObservationIgnored private let isNew: Bool
    @ObservationIgnored private var answeredRequest: String?
    @ObservationIgnored private var consentContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private let agentUser: ChatUser
    @ObservationIgnored private var sessionId: String?
    @ObservationIgnored private var turn: RemoteChatState?
    /// The rows of the turn in progress, by id.
    @ObservationIgnored private var live: [String: RemoteChatEntry] = [:]
    @ObservationIgnored private var following: Task<Void, Never>?
    /// The ids of files being fetched, and of those that couldn't be.
    @ObservationIgnored private var fetching: Set<String> = []
    @ObservationIgnored private var unavailable: Set<String> = []
    /// The rows on screen, by id.
    @ObservationIgnored private var shown: [String: RemoteChatEntry] = [:]
    /// Shows a chat forked from this one.
    @ObservationIgnored private let openFork: (RemoteChatRoute) -> Void

    init(client: ProjectsClient, connection: ProjectsConnection, route: RemoteChatRoute, openFork: @escaping (RemoteChatRoute) -> Void) {
        self.client = client
        self.openFork = openFork
        connectionId = route.connectionId
        agent = route.agent
        title = route.title
        project = route.project
        isSubagent = route.isSubagent
        sessionId = route.sessionId
        isNew = route.sessionId == nil
        key = "agent:\(route.sessionId ?? route.newChat.uuidString)"
        avatarURL = AgentAvatar.url(for: connection)
        agentUser = ChatUser(id: "agent", name: route.agent.name, avatarURL: avatarURL)
    }

    private static let directory = FileManager.default.temporaryDirectory.appending(path: "remote-chats", directoryHint: .isDirectory)
    private static var clearedStores = false

    /// Where one opening of a chat keeps its messages, so none stay on the phone.
    static func temporaryStore() throws -> ChatStore {
        if !clearedStores {
            try? FileManager.default.removeItem(at: directory)
            clearedStores = true
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ChatStore(url: directory.appending(path: "\(UUID().uuidString).sqlite"))
    }

    /// A new chat is titled with its project and says the agent under it; a chat with a title of its own says both.
    /// The avatar's color says which connection.
    var info: ChatInfo {
        let working = workingSubagents
        let about = isNew ? agent.name : [project.name, agent.name].compactMap(\.self).joined(separator: " \u{00B7} ")
        var info = ChatInfo(title: title, subtitle: working > 0 ? "\(working) \(working == 1 ? "agent" : "agents") working" : about, showsSenderNames: false)
        info.avatarUserId = agentUser.id
        info.avatarURL = avatarURL
        return info
    }

    var isBusy: Bool { !isSubagent && turn.map { $0.status != .idle } ?? false }

    var typingNames: [String] {
        if isSubagent, turn?.status == .running { return [agentUser.name] }
        // Typing stands in for the text being written, which shows once it's whole.
        guard turn?.status == .running, let entries = turn?.entries, !entries.isEmpty, !entries.contains(where: \.isWorking) else { return [] }
        return [agentUser.name]
    }

    func typingUser(named name: String) -> ChatUser? { name == agentUser.name ? agentUser : nil }
    func draftDidChange(_: String) {}

    // MARK: Messages

    func fetch(_ request: ChatPageRequest) async throws -> ChatPage {
        guard let sessionId else { return ChatPage(records: [], earlier: nil) }
        var cursor: String?
        if case let .before(position) = request { cursor = position.value }
        let page = try await client.chatMessages(agent, id: sessionId, cursor: cursor)
        return ChatPage(records: try page.entries.map(Self.record), earlier: page.next.map(ChatCursor.init))
    }

    private static func record(_ entry: RemoteChatEntry) throws -> ChatRecord {
        try ChatRecord(id: entry.id, sortKey: entry.order, encoding: entry)
    }

    func render(_ records: [ChatRecord]) -> ChatRendering {
        let entries = records.compactMap { try? $0.decode(RemoteChatEntry.self) }
        shown = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        return ChatRendering(messages: entries.map(message))
    }

    private func message(for entry: RemoteChatEntry) -> ChatMessage {
        switch entry.kind {
        case .user:
            ChatMessage(id: entry.id, sender: AgentChatAdapter.user, timestamp: entry.date, text: entry.text?.isEmpty == false ? entry.text : nil, embeds: (entry.files ?? []).map(embed), isOwn: true)
        case .agent:
            ChatMessage(id: entry.id, sender: agentUser, timestamp: entry.date, text: entry.text?.isEmpty == false ? entry.text : nil, isMarkdown: true, embeds: (entry.files ?? []).map(embed), isOwn: false)
        case .steps:
            ChatMessage(id: entry.id, sender: agentUser, timestamp: entry.date, text: nil, embeds: [.activity(activity(for: entry.steps ?? []))], isOwn: false)
        case .notice:
            ChatMessage(id: entry.id, sender: agentUser, timestamp: entry.date, text: entry.text, isOwn: false, isNotice: true)
        }
    }

    // MARK: Files

    private static func localURL(of file: RemoteChatEntry.File) -> URL {
        directory.appending(path: "files").appending(path: file.id)
    }

    private static func store(_ data: Data, for file: RemoteChatEntry.File) throws {
        let url = localURL(of: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// An image or video shows itself and anything else is a file that opens, once it's on the phone.
    private func embed(for file: RemoteChatEntry.File) -> ChatEmbed {
        let url = Self.localURL(of: file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if unavailable.contains(file.id) { return .file(url: url, filename: file.name, subtitle: "Not available", thumbnailURL: nil) }
            fetch(file)
            return .pending(title: file.name)
        }
        return AgentChatAdapter.embed(for: url, name: file.name)
    }

    private func fetch(_ file: RemoteChatEntry.File) {
        guard fetching.insert(file.id).inserted else { return }
        Task {
            do {
                try Self.store(try await client.chatFile(agent, id: file.id), for: file)
            } catch {
                unavailable.insert(file.id)
            }
            fetching.remove(file.id)
            onChange?()
        }
    }

    private func activity(for steps: [RemoteChatEntry.Step]) -> ChatActivity {
        let activities = steps.map { step in
            // One that started an agent opens its chat.
            if let id = step.agent {
                let title = subagents.first { $0.id == id }?.title ?? step.title
                return ChatActivity(title: step.title, systemImage: "person.2", link: RemoteChatRoute.subagentLink(id: id, title: title))
            }
            let state: ChatActivity.State = switch step.state {
            case .running: .running
            case .done: .done
            case .failed: .failed
            }
            return ChatActivity(title: step.title, systemImage: "wrench.and.screwdriver", detail: step.detail, state: state)
        }
        if activities.count == 1 { return activities[0] }
        if let running = activities.last(where: { $0.state == .running }) {
            return ChatActivity(title: running.title, systemImage: running.systemImage, state: .running, steps: activities)
        }
        return ChatActivity(title: "\(activities.count) steps", systemImage: "list.bullet", state: activities.contains { $0.state == .failed } ? .failed : .done, steps: activities)
    }

    /// A voice message goes as what was said.
    func send(voice: ChatVoiceNote, replyToId: String?) async throws -> String? {
        let text = try await VoiceTranscriber.transcribe(voice.fileURL)
        return try await send(ChatOutgoing(text: text, attachments: [], replyToId: replyToId))
    }

    func send(_ message: ChatOutgoing) async throws -> String? {
        var files: [String] = []
        for attachment in message.attachments {
            let file = try await client.uploadChatFile(agent, name: attachment.filename, data: attachment.data)
            try Self.store(attachment.data, for: file)
            files.append(file.id)
        }
        let sent: ProjectsClient.SentChat
        do {
            sent = try await client.sendChat(agent, id: sessionId, text: message.text, files: files, project: project, model: chosenModel)
        } catch let needed as ProjectsClient.NeedsConsent {
            guard await askConsent(needed.message) else { throw ProjectsError("Not sent.") }
            sent = try await client.sendChat(agent, id: sessionId, text: message.text, files: files, project: project, model: chosenModel, consented: true)
        }
        hasSent = true
        // The kit swaps its sending copy for this row; a turn that has ended already has its stored one.
        if live[sent.entry.id] == nil {
            live[sent.entry.id] = sent.entry
            try history?.write([Self.record(sent.entry)])
        }
        if sessionId == nil {
            sessionId = sent.id
            startedSession = sent.id
            follow()
        }
        return sent.entry.id
    }

    // MARK: Editing and forking

    /// One of the user's messages the computer has saved; those of the turn in progress aren't yet.
    private func rewindable(_ id: String) -> RemoteChatEntry? {
        guard agent.canRewind, !isSubagent, live[id] == nil, let entry = shown[id], entry.kind == .user else { return nil }
        return entry
    }

    func editableText(of message: ChatMessage) -> String? {
        rewindable(message.id).map { $0.text ?? "" }
    }

    /// Sending a message again as it was gets another answer.
    let savesUnchangedEdits = true

    /// The message and everything after it make way for the new text, which keeps the message's files.
    func edit(_ messageId: String, text: String) async throws {
        guard let sessionId, let entry = rewindable(messageId) else { throw ProjectsError("This message can\u{2019}t be edited.") }
        let files = (entry.files ?? []).map(\.id)
        let sent: ProjectsClient.SentChat
        do {
            sent = try await client.editChat(agent, id: sessionId, message: messageId, text: text, files: files)
        } catch let needed as ProjectsClient.NeedsConsent {
            guard await askConsent(needed.message) else { throw ProjectsError("Not sent.") }
            sent = try await client.editChat(agent, id: sessionId, message: messageId, text: text, files: files, consented: true)
        }
        hasSent = true
        let dropped = shown.values.filter { $0.order >= entry.order }.map(\.id) + live.keys
        try history?.delete(ids: dropped)
        for id in dropped { shown[id] = nil }
        live = [sent.entry.id: sent.entry]
        try history?.write([Self.record(sent.entry)])
    }

    func forkableText(of message: ChatMessage) -> String? {
        editableText(of: message)
    }

    func fork(_ messageId: String, text: String) async throws {
        guard let sessionId, let entry = rewindable(messageId) else { throw ProjectsError("This message can\u{2019}t be forked.") }
        let sent = try await client.forkChat(agent, id: sessionId, message: messageId, text: text, files: (entry.files ?? []).map(\.id))
        openFork(RemoteChatRoute(connectionId: connectionId, agent: agent, sessionId: sent.id, title: "Fork of \(title)", project: project))
    }

    func move() async throws {
        guard let sessionId else { return }
        try await client.moveChat(agent, id: sessionId)
    }

    private func askConsent(_ message: String) async -> Bool {
        consent = message
        return await withCheckedContinuation { consentContinuation = $0 }
    }

    func resolveConsent(_ agreed: Bool) {
        consent = nil
        consentContinuation?.resume(returning: agreed)
        consentContinuation = nil
    }

    func stop() {
        guard let sessionId else { return }
        perform { try await $0.client.stopChat($0.agent, id: sessionId) }
    }

    func answer(_ choice: String) {
        guard let sessionId, let request else { return }
        self.request = nil
        answeredRequest = request.id
        perform { try await $0.client.answerChat($0.agent, id: sessionId, request: request.id, choice: choice) }
    }

    private func perform(_ action: @escaping @MainActor (RemoteChatAdapter) async throws -> Void) {
        Task {
            do {
                try await action(self)
            } catch {
                onError?(error)
            }
        }
    }

    // MARK: Models

    func loadModels() {
        guard offersModels else { return }
        modelsError = nil
        Task {
            do {
                models = try await client.chatModels(agent, id: sessionId)
            } catch {
                modelsError = "Couldn\u{2019}t load the models: \(error.localizedDescription)"
            }
        }
    }

    func choose(_ model: RemoteModel) {
        chosenModel = model.id
        var recent = recentModels.filter { $0 != model.id }
        recent.insert(model.id, at: 0)
        UserDefaults.standard.set(Array(recent.prefix(5)), forKey: recentModelsKey)
    }

    /// The models last chosen for the agent on this connection, newest first.
    var recentModels: [String] { UserDefaults.standard.stringArray(forKey: recentModelsKey) ?? [] }

    private var recentModelsKey: String { "remoteRecentModels.\(connectionId).\(agent.rawValue)" }

    // MARK: Following

    func startFollowing() async { follow() }

    func stopFollowing() {
        following?.cancel()
        following = nil
    }

    private func follow() {
        following?.cancel()
        guard let sessionId else { return }
        let client = client, agent = agent
        following = Task { [weak self] in
            var reconnecting = false
            while !Task.isCancelled {
                do {
                    for try await state in client.chatStates(agent, id: sessionId, onConnect: {}) {
                        guard let self, !Task.isCancelled else { return }
                        await receive(state, catchingUp: reconnecting)
                        reconnecting = false
                    }
                } catch let error as ProjectsClient.Unauthorized {
                    self?.onError?(error)
                    return
                } catch {}
                reconnecting = true
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func receive(_ new: RemoteChatState, catchingUp: Bool) async {
        let old = turn
        turn = new
        // An answer takes a moment to arrive, and until then the old request keeps coming.
        let asked = new.request?.id == answeredRequest ? nil : new.request
        if request != asked { request = asked }
        if subagents != new.agents ?? [] { subagents = new.agents ?? [] }
        if context != new.context { context = new.context }
        if elsewhere != new.elsewhere { elsewhere = new.elsewhere }
        do {
            let entries = new.entries ?? []
            // A turn on messages sent during the last one can start before the last one's end arrives.
            let current = Set(entries.map(\.id))
            let ended = live.keys.filter { !current.contains($0) }
            if new.status != .idle, let old, old.turn != new.turn, !ended.isEmpty {
                let page = try await fetch(.newest)
                try history?.apply(newest: page)
                try history?.delete(ids: ended)
                for id in ended { live[id] = nil }
            }
            let changed = new.writtenEntries.filter { live[$0.id] != $0 }
            for entry in changed { live[entry.id] = entry }
            if !changed.isEmpty { try history?.write(changed.map(Self.record)) }
            // The turn ended, or the connection did and it may have: the stored messages take the rows' place. An
            // agent it started only has stored ones.
            if new.status == .idle || isSubagent, catchingUp || !live.isEmpty || old.map({ $0.status != .idle || $0.turn != new.turn }) == true {
                let page = try await fetch(.newest)
                try history?.apply(newest: page)
                // Messages waiting on the computer come with the state until they're sent.
                let kept = Set(page.records.map(\.id)).union(current)
                try history?.delete(ids: live.keys.filter { !kept.contains($0) })
                live = live.filter { current.contains($0.key) }
            }
        } catch {
            if !Task.isCancelled { onError?(error) }
        }
        if let failure = new.error, hasSent, old?.error != failure { onError?(ProjectsError(failure)) }
        onChange?()
    }

    // MARK: Unused abilities

    func isAfterReadPosition(_: ChatMessage) -> Bool { false }
    func markRead(upTo _: ChatMessage) -> (@MainActor () async throws -> Void)? { nil }
    func reactors(of _: String, on _: String) -> [ChatReactor] { [] }
    func state() -> Data? { nil }
    func restore(state _: Data) {}
}
#endif
