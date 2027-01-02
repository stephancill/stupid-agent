// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// A chat on this device, or with an agent on a connection.
private enum ChatRoute: Hashable {
    case conversation(UUID)
    /// An agent that a conversation's agent started.
    case subagent(UUID, in: UUID)
    case remote(RemoteChatRoute)
}

struct ConversationsView: View {
    @Environment(AppModel.self) private var model
    @State private var path: [ChatRoute] = []
    @State private var showSettings = false
    @State private var choosingModel = false
    @State private var startingSession = false
    @State private var pendingDelete: ChatListItem?
    @State private var query = ""
    @State private var order = ChatListOrder()
    /// A chat that was in Active when it was opened, kept there while it's open though opening it read it.
    @State private var keptActive: String?
    /// The list's id of the session a new chat on a connection started, while that chat is open.
    @State private var startedRemote: String?

    @Environment(\.scenePhase) private var scenePhase
    /// Regular on an iPad, or a Mac: the list beside the open chat instead of under it.
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// What this screen follows the connections' state as.
    @State private var followerId = UUID()

    private var hasMore: Bool { model.projects.connections.contains { $0.moreSessions != nil } }

    /// The chats, with the sessions on connections, that have the search text.
    private var items: [ChatListItem] {
        model.chatItems(query: query) { order.sort($0, isWorking: isWorking) }
    }

    private var isSideBySide: Bool { sizeClass == .regular }

    /// The chat open beside the list or over it, archived or not.
    private var openItem: ChatListItem? {
        guard path.first != nil else { return nil }
        return (model.chatItems() + model.chatItems(inArchive: true)).first(where: isOpen)
    }

    /// Whether the chat goes in Active: its agent is at work or waiting for the user, or it has something unread.
    private func isActive(_ item: ChatListItem) -> Bool {
        item.id == keptActive || hasWork(item) || model.isUnread(item)
    }

    /// Whether an agent is known to be at work in the chat, or waiting for the user.
    private func hasWork(_ item: ChatListItem) -> Bool {
        switch item {
        case let .conversation(conversation):
            return model.openSession(for: conversation.id)?.isRunning == true
        case let .remote(chat):
            return model.projects.connections.first { $0.id == chat.connectionId }?.work(in: chat.session) != nil
        }
    }

    /// Whether the chat list is on screen.
    private var isOnList: Bool { isSideBySide || path.isEmpty }

    /// Whether an agent is at work in the chat, or may be.
    private func isWorking(_ item: ChatListItem) -> Bool {
        switch item {
        case let .conversation(conversation):
            return model.openSession(for: conversation.id)?.isRunning == true
        case let .remote(chat):
            guard let connection = model.projects.connections.first(where: { $0.id == chat.connectionId }) else { return false }
            if !connection.hasCurrentState { return true }
            if case .running = connection.work(in: chat.session) { return true }
            return false
        }
    }

    var body: some View {
        Group {
            if isSideBySide {
                NavigationSplitView {
                    chatList
                        .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 440)
                } detail: {
                    NavigationStack(path: openChatPath) {
                        if let route = path.first {
                            destination(route)
                                .navigationDestination(for: ChatRoute.self, destination: destination)
                        } else {
                            ContentUnavailableView("No Chat Selected", systemImage: "bubble.left.and.text.bubble.right")
                        }
                    }
                    // Another chat starts its own stack, scrolled to its end.
                    .id(path.first)
                }
            } else {
                NavigationStack(path: $path) {
                    chatList
                        .navigationDestination(for: ChatRoute.self, destination: destination)
                }
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: { Task { await model.projects.refreshSessions() } }) {
            SettingsView { route in
                showSettings = false
                path = [.remote(route)]
            } openArchived: { item in
                showSettings = false
                switch item {
                case let .conversation(conversation): path = [.conversation(conversation.id)]
                case let .remote(chat): path = [.remote(.existing(chat.session, on: chat.connectionId))]
                }
            }
        }
        .sheet(isPresented: $startingSession, onDismiss: { Task { await model.projects.refreshSessions() } }) {
            NewSessionView(store: model.projects, canChatHere: model.isConfigured, startHere: startChat) { path = [.remote($0)] }
        }
        .sheet(isPresented: $choosingModel) {
            ModelPickerView()
        }
        .deletingChat($pendingDelete)
        .onChange(of: path) { model.refresh() }
        .onChange(of: path.first) { startedRemote = nil }
        // The open chat is read as it changes, so a reply beside the list isn't marked, and once more as it's left.
        .onChange(of: openItem, initial: true) { old, new in
            if let old, old.id != new?.id { model.markRead(old) }
            if old?.id != new?.id { keptActive = new.flatMap { isActive($0) ? $0.id : nil } }
            if let new { model.markRead(new) }
        }
        .onChange(of: model.openedSubagentLink) { _, link in
            guard let link else { return }
            model.openedSubagentLink = nil
            switch path.last {
            case let .conversation(conversation):
                if let id = RemoteChatRoute.subagentId(in: link) { path.append(.subagent(id, in: conversation)) }
            case let .remote(chat):
                if let route = chat.subagent(link: link) { path.append(.remote(route)) }
            default: break
            }
        }
        // The browser's sheet and bar belong to a conversation and show only in its chat.
        .onChange(of: path.last, initial: true) { _, route in
            if case let .conversation(id) = route {
                model.webBrowser.setVisibleChat(id)
            } else {
                model.webBrowser.setVisibleChat(nil)
            }
        }
    }

    /// The chats pushed over the open one, beside the list.
    private var openChatPath: Binding<[ChatRoute]> {
        Binding {
            Array(path.dropFirst())
        } set: { pushed in
            path = Array(path.prefix(1)) + pushed
        }
    }

    @ViewBuilder private func destination(_ route: ChatRoute) -> some View {
        switch route {
        case let .conversation(id):
            if let session = model.session(for: id) {
                AgentChatView(session: session) { path.append(.subagent($0, in: id)) } openFork: { path.append(.conversation($0)) }
            } else {
                ContentUnavailableView("Chat Not Found", systemImage: "exclamationmark.bubble")
            }
        case let .subagent(id, conversation):
            if let session = model.session(for: conversation)?.subagentSession(id) {
                AgentChatView(session: session, isSubagent: true)
            } else {
                ContentUnavailableView("Chat Not Found", systemImage: "exclamationmark.bubble")
            }
        case let .remote(route):
            RemoteChatView(store: model.projects, route: route) { path.append(.remote($0)) } started: { session in
                let id = RemoteChat.id(connectionId: route.connectionId, sessionId: session)
                model.markRead(id: id)
                if path.first == .remote(route) { startedRemote = id }
            }
            .id(route)
        }
    }

    private var chatList: some View {
        let items = items
        // A search shows its matches in one list.
        let sections = query.trimmingCharacters(in: .whitespaces).isEmpty ? chatListSections(items, isActive: isActive) : (active: [], others: items)
        return List {
            // With no chats yet, the overlay below asks instead. A missing account is marked on the Settings button.
            if !model.isConfigured, !model.needsAccount, !items.isEmpty {
                Button("Choose a Model") { choosingModel = true }
                    .listRowSeparator(.hidden, edges: .top)
            }
            if sections.active.isEmpty {
                rows(sections.others)
            } else {
                Section("Active") { rows(sections.active) }
                if !sections.others.isEmpty {
                    Section("Other Chats") { rows(sections.others) }
                }
            }
            if hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    // Again for each page, while the end of the list is on screen.
                    .task(id: model.projects.connections.map(\.moreSessions)) { await model.projects.loadMoreSessions() }
            }
        }
        .listStyle(.plain)
        .listSectionSeparator(.hidden, edges: .top)
        // Rows that move, arrive or leave slide into place instead of jumping.
        .animation(.default, value: [sections.active.map(\.id), sections.others.map(\.id)])
        .searchField(text: $query, prompt: "Search")
        .overlay {
            if !query.trimmingCharacters(in: .whitespaces).isEmpty, items.isEmpty, !hasMore {
                ContentUnavailableView.search(text: query)
            } else if query.isEmpty, items.isEmpty, !hasMore {
                if model.isConfigured {
                    ContentUnavailableView {
                        Label("No Chats", systemImage: "bubble.left.and.text.bubble.right")
                    } description: {
                        Text("Ask the agent to work with your files, the web and your \(deviceName).")
                    } actions: {
                        Button("New Chat") {
                            if model.projects.connections.isEmpty { startChat() } else { startingSession = true }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if model.accounts.contains(where: model.isUsable) {
                    ContentUnavailableView {
                        Label("No Model Chosen", systemImage: "brain")
                    } description: {
                        Text("Pick the model the agent answers with.")
                    } actions: {
                        Button("Choose a Model") { choosingModel = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView {
                        Label("Bring Your Own Model", systemImage: "brain")
                    } description: {
                        Text("Sign in with ChatGPT or OpenRouter, or add an API key or a model on your computer.")
                    } actions: {
                        Button("Add an Account") { showSettings = true }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .refreshable { await model.projects.refreshSessions() }
        // Followed while a chat is open too: a new stream's first state takes the computer seconds, and the
        // list would show no chat working until then.
        .task(id: scenePhase == .active) {
            if scenePhase == .active { model.projects.start(for: followerId) }
        }
        .onChange(of: scenePhase == .background) { _, isAway in
            if isAway { model.projects.stop(for: followerId) }
        }
        .task(id: isOnList && scenePhase == .active) {
            guard isOnList, scenePhase == .active else { return }
            // A launch passes through the list on its way to a new chat.
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await model.projects.refreshSessions()
        }
        .navigationTitle("Chats")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: {
                    Image(systemName: "gear")
                        .overlay(alignment: .topTrailing) {
                            if model.needsAccount { AlertDot().offset(x: 3, y: -3) }
                        }
                }
                .accessibilityLabel("Settings")
                .accessibilityValue(model.needsAccount ? "Account needed" : "")
            }
            // As in Messages on iOS 26: the search field and the compose button share the bottom bar. Beside a chat,
            // the search field is at the top of the list and the button above it.
            if #available(iOS 26.0, *), !isOnMac, !isSideBySide {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.fixed, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) { newChatButton }
            } else {
                ToolbarItem(placement: .topBarTrailing) { newChatButton }
            }
        }
    }

    private func rows(_ items: [ChatListItem]) -> some View {
        ForEach(items) { item in
            row(item)
                .listRowInsets(ConversationRow.insets)
                .alignmentGuide(.listRowSeparatorLeading) { dimensions in dimensions[.leading] + ConversationRow.textInset }
                // Messages has no line above the first row.
                .listRowSeparator(item.id == items.first?.id ? .hidden : .automatic, edges: .top)
        }
    }

    @ViewBuilder private func row(_ item: ChatListItem) -> some View {
        if isSideBySide {
            // The open chat is marked, as in Messages on an iPad, so there's no chevron.
            Button { open(item) } label: { ChatItemRow(item: item, showsChevron: false) }
                .buttonStyle(.plain)
                .listRowBackground(isOpen(item) ? RoundedRectangle(cornerRadius: 12).fill(.fill.tertiary).padding(.horizontal, 8) : nil)
                .swipeActions { ChatSwipeActions(item: item, pendingDelete: $pendingDelete) }
        } else {
            stackedRow(item)
        }
    }

    @ViewBuilder private func stackedRow(_ item: ChatListItem) -> some View {
        switch item {
        case let .conversation(conversation):
            ChatItemRow(item: item)
                // The link without its chevron: the row draws one beside the time, as Messages does.
                .background(NavigationLink(value: ChatRoute.conversation(conversation.id)) { EmptyView() }.opacity(0))
                .swipeActions { ChatSwipeActions(item: item, pendingDelete: $pendingDelete) }
        case let .remote(chat):
            Button { open(item) } label: { ChatItemRow(item: item) }
                .buttonStyle(.plain)
                .swipeActions { ChatSwipeActions(item: item, pendingDelete: $pendingDelete) }
        }
    }

    private func open(_ item: ChatListItem) {
        guard !isOpen(item) else { return }
        switch item {
        case let .conversation(conversation):
            path = [.conversation(conversation.id)]
        case let .remote(chat):
            guard let connection = model.projects.connections.first(where: { $0.id == chat.connectionId }) else { return }
            path = [.remote(.existing(chat.session, on: connection.id))]
        }
    }

    /// Whether the chat is the one open beside the list.
    private func isOpen(_ item: ChatListItem) -> Bool {
        switch (item, path.first) {
        case let (.conversation(conversation), .conversation(id)?): conversation.id == id
        case let (.remote(chat), .remote(route)?):
            route.sessionId == nil ? chat.id == startedRemote : route.connectionId == chat.connectionId && route.sessionId == chat.session.id
        default: false
        }
    }

    /// Tapping asks where to run the chat; holding starts one straight away, outside any project.
    private var newChatButton: some View {
        Menu("New Chat", systemImage: "square.and.pencil") {
            if !model.projects.connections.isEmpty {
                Button("This \(deviceName)", systemImage: deviceSymbol, action: startChat)
                    .disabled(!model.isConfigured)
                // The list doesn't follow the connections' live state, so only signed-out ones are left out.
                ForEach(model.projects.connections.filter(\.isSignedIn)) { connection in
                    let agents = connection.info.availableAgents
                    if agents.count > 1 {
                        Menu(connection.info.displayName, systemImage: "desktopcomputer") {
                            ForEach(agents, id: \.self) { agent in
                                Button(agent.name) { startRemoteChat(on: connection, agent: agent) }
                            }
                        }
                    } else if let agent = agents.first {
                        Button(connection.info.displayName, systemImage: "desktopcomputer") {
                            startRemoteChat(on: connection, agent: agent)
                        }
                    }
                }
            }
        } primaryAction: {
            if model.projects.connections.isEmpty { startChat() } else { startingSession = true }
        }
        .disabled(!model.isConfigured && model.projects.connections.isEmpty)
    }

    private func startRemoteChat(on connection: LiveConnection, agent: ProjectsAgent) {
        path = [.remote(.new(on: connection, agent: agent))]
    }

    private func startChat() {
        path = [.conversation(model.newConversation())]
    }
}

/// Marks what leads to something the user has to do.
struct AlertDot: View {
    var body: some View {
        Circle()
            .fill(.red)
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }
}

/// The chats the user archived, from Settings. Swiping one back returns it to the list.
struct ArchivedChatsView: View {
    let open: (ChatListItem) -> Void
    @Environment(AppModel.self) private var model
    @State private var pendingDelete: ChatListItem?

    var body: some View {
        let items = model.chatItems(inArchive: true)
        List {
            ForEach(items) { item in
                Button { open(item) } label: { ChatItemRow(item: item) }
                    .buttonStyle(.plain)
                    .swipeActions { ChatSwipeActions(item: item, pendingDelete: $pendingDelete) }
                    .listRowInsets(ConversationRow.insets)
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in dimensions[.leading] + ConversationRow.textInset }
                    .listRowSeparator(item.id == items.first?.id ? .hidden : .automatic, edges: .top)
            }
        }
        .listStyle(.plain)
        .listSectionSeparator(.hidden, edges: .top)
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("No Archived Chats", systemImage: "archivebox")
            }
        }
        .navigationTitle("Archived Chats")
        .navigationBarTitleDisplayMode(.inline)
        .deletingChat($pendingDelete)
    }
}

/// A chat's row, here or on a connection, without what tapping it does.
private struct ChatItemRow: View {
    let item: ChatListItem
    var showsChevron = true
    @Environment(AppModel.self) private var model

    var body: some View {
        switch item {
        case let .conversation(conversation):
            LocalConversationRow(conversation: conversation, session: model.openSession(for: conversation.id), isUnread: model.isUnread(item), showsChevron: showsChevron) { model.refresh() }
        case let .remote(chat):
            let connection = model.projects.connections.first { $0.id == chat.connectionId }
            ConversationRow(title: chat.session.title, titlePrefix: chat.titlePrefix, preview: chat.preview, work: connection?.work(in: chat.session), date: chat.session.updated, connection: connection?.info, isUnread: model.isUnread(item), showsChevron: showsChevron)
        }
    }
}

/// Archive or Unarchive, and Delete where the chat can be deleted.
private struct ChatSwipeActions: View {
    let item: ChatListItem
    @Binding var pendingDelete: ChatListItem?
    @Environment(AppModel.self) private var model

    var body: some View {
        // First, so a full swipe archives: it can be undone, unlike Delete.
        if model.archived.contains(item) {
            Button("Unarchive", systemImage: "tray.and.arrow.up") {
                withAnimation { model.unarchive(item) }
            }
            .tint(.indigo)
        } else {
            Button("Archive", systemImage: "archivebox") {
                withAnimation { model.archive(item) }
            }
            .tint(.indigo)
        }
        if canDelete {
            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = item }
        }
    }

    private var canDelete: Bool {
        switch item {
        case .conversation: true
        case let .remote(chat): chat.session.agent.canDelete
        }
    }
}

/// Asks before deleting the pending chat, and says so when a connection can't.
private struct ChatDeletion: ViewModifier {
    @Binding var pendingDelete: ChatListItem?
    @Environment(AppModel.self) private var model
    @State private var deleteError: String?

    func body(content: Content) -> some View {
        content
        .alert(
            "Delete \u{201C}\(pendingDelete.map(title) ?? "")\u{201D}?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete Chat", role: .destructive) { delete(item) }
        } message: { item in
            switch item {
            case .conversation:
                Text("This deletes the conversation. Files the agent made stay in your workspace.")
            case let .remote(chat):
                Text("This deletes the conversation on \(chat.connectionName). Files the agent made stay there.")
            }
        }
        .alert(
            "Couldn\u{2019}t Delete the Chat",
            isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }),
            presenting: deleteError
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    private func title(_ item: ChatListItem) -> String {
        switch item {
        case let .conversation(conversation): conversation.title
        case let .remote(chat): chat.session.title
        }
    }

    private func delete(_ item: ChatListItem) {
        switch item {
        case let .conversation(conversation):
            model.delete(conversation.id)
        case let .remote(chat):
            Task {
                do {
                    try await model.projects.delete(chat.session, on: chat.connectionId)
                    model.unarchive(item)
                } catch {
                    deleteError = error.localizedDescription
                }
            }
        }
    }
}

private extension View {
    func deletingChat(_ pendingDelete: Binding<ChatListItem?>) -> some View {
        modifier(ChatDeletion(pendingDelete: pendingDelete))
    }
}

/// A chat on this device. A view of its own, so a run's changes only redraw its row.
private struct LocalConversationRow: View {
    let conversation: ConversationSummary
    let session: AgentSession?
    let isUnread: Bool
    let showsChevron: Bool
    let ended: () -> Void

    var body: some View {
        ConversationRow(title: conversation.title, preview: conversation.preview ?? "No messages yet", work: session?.work, date: conversation.updatedAt, isUnread: isUnread, showsChevron: showsChevron)
            .onChange(of: session?.isRunning) { _, isRunning in
                if isRunning != true { ended() }
            }
    }
}

/// A conversation in the list, laid out like a Messages row: avatar, title with the time and a chevron, and the last
/// message under it.
struct ConversationRow: View {
    let title: String
    /// The project the chat is in, before its title.
    var titlePrefix: String?
    let preview: String
    /// What the agent is doing in it now, shown instead of the preview.
    var work: ChatWork?
    let date: Date
    /// The connection it's on; nil for this device.
    var connection: ProjectsConnection?
    /// It changed since the user last read it.
    var isUnread = false
    var showsChevron = true

    /// Room before the avatar for the unread dot, kept in every row as Messages does, so avatars line up.
    static let dotInset: CGFloat = 16
    static let textInset: CGFloat = dotInset + ChatAvatar.size + 12
    /// The list's own inset is mostly taken by the dot's gutter, so the avatar sits where other rows start and
    /// the time keeps the same margin on the other side.
    static let insets = EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 20)

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ChatAvatar(connection: connection, isWorking: isRunning)
                // As in Messages: a dot centered on the avatar, in the margin before it. Not while the agent works,
                // which the row shows.
                .overlay(alignment: .leading) {
                    if isUnread, !isRunning {
                        Circle()
                            .fill(.tint)
                            .frame(width: 10, height: 10)
                            .offset(x: -14)
                            .accessibilityLabel("Unread")
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    styledTitle
                        .font(.body)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.shortDate(date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    if showsChevron {
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.semibold))
                            .imageScale(.small)
                            .foregroundStyle(.tertiary)
                    }
                }
                // An empty string takes no lines, even reserved, so the row would grow when text arrives.
                Text(Self.nonEmpty(work?.text ?? preview))
                    .font(.subheadline)
                    .foregroundStyle(isRunning ? .primary : .secondary)
                    .lineLimit(2, reservesSpace: true)
                    .glimmering(isRunning)
            }
        }
        .padding(.vertical, 4)
        .padding(.leading, Self.dotInset)
        .contentShape(Rectangle())
    }

    private static func nonEmpty(_ text: String) -> String { text.isEmpty ? " " : text }

    private var isRunning: Bool {
        if case .running = work { true } else { false }
    }

    private var styledTitle: Text {
        let title = Text(title).fontWeight(.semibold)
        guard let titlePrefix else { return title }
        return Text("\(Text("\(titlePrefix) / ").foregroundStyle(.secondary))\(title)")
    }

    /// As Messages shows dates: the time today, "Yesterday", the weekday within a week, else the date.
    static func shortDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

#endif
