// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Observation
import StupidAgentCore
import StupidChatKit
import SwiftUI

struct RemoteChatRoute: Hashable {
    let computerId: String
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

    static func existing(_ session: ProjectsPastSession, on computerId: String) -> RemoteChatRoute {
        RemoteChatRoute(computerId: computerId, agent: session.agent, sessionId: session.id, title: session.title, project: session.path.isEmpty ? .none : .existing(path: session.path, name: session.project))
    }

    /// A chat that starts with its first message.
    static func new(on computer: ProjectsComputer, agent: ProjectsAgent, project: ProjectChoice = .none) -> RemoteChatRoute {
        RemoteChatRoute(computerId: computer.id, agent: agent, sessionId: nil, title: project.name ?? "New chat", project: project)
    }

    func subagent(id: String, title: String) -> RemoteChatRoute {
        RemoteChatRoute(computerId: computerId, agent: agent, sessionId: id, title: title, project: project, isSubagent: true)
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

    static func isSubagentLink(_ url: URL) -> Bool { url.scheme == "stupidagent" && url.host() == "subagent" }
}

/// A chat with an agent on a computer.
struct RemoteChatView: View {
    let store: ProjectsStore
    let route: RemoteChatRoute
    let openChat: (RemoteChatRoute) -> Void
    @State private var chat: RemoteChatAdapter?
    @State private var messages: ChatStore?
    @State private var error: String?
    @State private var showsSubagents = false

    var body: some View {
        Group {
            if let chat, let messages {
                NetworkChatView(viewModel: AdapterChatViewModel(adapter: chat, accountId: route.computerId, store: messages))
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
                        SubagentsView(agents: chat.subagents) { openChat(route.subagent(id: $0.id, title: $0.title)) }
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
    }

    private func open() {
        guard chat == nil, let computer = store.computers.first(where: { $0.id == route.computerId }) else { return }
        do {
            let client = try store.client(for: computer)
            messages = try RemoteChatAdapter.temporaryStore()
            chat = RemoteChatAdapter(client: client, connection: computer.connection, route: route)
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

/// Opens the agents a chat's agent started, saying how many are working.
private struct SubagentsButton: View {
    let working: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if working > 0 {
                HStack(spacing: 6) {
                    ProgressView().accessibilityHidden(true)
                    Text(working, format: .number)
                }
            } else {
                Image(systemName: "person.2")
            }
        }
        .accessibilityLabel("Agents")
        .accessibilityValue(working > 0 ? "\(working) working" : "")
    }
}

/// The agents a chat's agent started.
private struct SubagentsView: View {
    let agents: [RemoteSubagent]
    let open: (RemoteSubagent) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                section("Working", agents.filter(\.working))
                section("Finished", agents.filter { !$0.working })
            }
            .navigationTitle("Agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private func section(_ title: String, _ agents: [RemoteSubagent]) -> some View {
        if !agents.isEmpty {
            Section(title) {
                ForEach(agents) { agent in
                    Button {
                        dismiss()
                        open(agent)
                    } label: {
                        if agent.working {
                            HStack {
                                Text(agent.title).lineLimit(1)
                                Spacer()
                                ProgressView().accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        } else {
                            ProjectRow(title: agent.title, detail: ProjectRow.ago(agent.updated))
                        }
                    }
                    .tint(.primary)
                }
            }
        }
    }
}

/// An agent's chat on a computer as a stupid chatkit chat. The computer has the messages; while the agent works, the
/// rows of its turn come with the state and are replaced by the stored ones when it ends.
@MainActor @Observable
final class RemoteChatAdapter: ChatAdapter, ChatLiveUpdating, ChatTyping, ChatStoppable, ChatAlbumSending, ChatVideoSending, ChatVoiceSending, ChatReadOnlyAccess {
    /// What the agent asks permission for.
    private(set) var request: RemoteChatState.Request?
    /// What sending the message would do, for the user to agree to.
    private(set) var consent: String?
    /// The agents it started.
    private(set) var subagents: [RemoteSubagent] = []
    var workingSubagents: Int { subagents.count { $0.working } }
    /// The models the agent can work with, once they've loaded.
    private(set) var models: RemoteModels?
    private(set) var modelsError: String?
    /// The model chosen in this chat, which goes with each message.
    private(set) var chosenModel: String?
    /// The model the chat works with.
    var model: String? { chosenModel ?? models?.current }
    var offersModels: Bool { ProjectsAgent.coding.contains(agent) && !isSubagent }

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
    @ObservationIgnored private let computerId: String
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

    init(client: ProjectsClient, connection: ProjectsConnection, route: RemoteChatRoute) {
        self.client = client
        computerId = route.computerId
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
    /// The avatar's color says which computer.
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
        ChatRendering(messages: records.compactMap { try? $0.decode(RemoteChatEntry.self) }.map(message))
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
            follow()
        }
        return sent.entry.id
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

    /// The models last chosen for the agent on this computer, newest first.
    var recentModels: [String] { UserDefaults.standard.stringArray(forKey: recentModelsKey) ?? [] }

    private var recentModelsKey: String { "remoteRecentModels.\(computerId).\(agent.rawValue)" }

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
                let stored = Set(page.records.map(\.id))
                try history?.delete(ids: live.keys.filter { !stored.contains($0) })
                live = [:]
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
