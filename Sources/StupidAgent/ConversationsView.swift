// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// A chat on this device, or with an agent on a computer.
private enum ChatRoute: Hashable {
    case conversation(UUID)
    case remote(RemoteChatRoute)
}

struct ConversationsView: View {
    @Environment(AppModel.self) private var model
    @State private var path: [ChatRoute] = []
    @State private var showSettings = false
    @State private var choosingModel = false
    @State private var showComputers = false
    @State private var pendingDelete: ConversationSummary?
    @State private var query = ""
    /// The last new-chat request handled: the list's `onChange(initial:)` runs again whenever the list reappears, such
    /// as on going back from a chat, which opened a new chat each time.
    @State private var handledNewChatRequest = 0

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    /// The computer's session being opened.
    @State private var opening: String?
    @State private var error: String?

    private var hasMore: Bool { model.projects.computers.contains { $0.moreSessions != nil } }

    /// The chats, with the sessions on connected computers, that have the search text.
    private var items: [ChatListItem] {
        chatListItems(
            conversations: model.conversations,
            computers: model.projects.computers.map { computer in
                (computer.sessions.map { RemoteChat(computerId: computer.id, computerName: computer.connection.displayName, session: $0) }, computer.moreSessions != nil)
            },
            query: query
        )
    }

    var body: some View {
        let items = items
        NavigationStack(path: $path) {
            List {
                if !model.isConfigured {
                    if model.accounts.contains(where: model.isUsable) {
                        Section {
                            Button("Choose a Model") { choosingModel = true }
                        } footer: {
                            Text("Pick the model the agent answers with from your accounts.")
                        }
                    } else {
                        Section {
                            Button("Add an Account") { showSettings = true }
                        } footer: {
                            Text("Bring your own model: sign in with ChatGPT or OpenRouter, or add an API key from OpenAI, Anthropic or another OpenAI-compatible server, or a model running on your computer.")
                        }
                    }
                }
                ForEach(items) { item in
                    row(item)
                        .alignmentGuide(.listRowSeparatorLeading) { dimensions in dimensions[.leading] + ConversationRow.textInset }
                        // Messages has no line above the first row.
                        .listRowSeparator(item.id == items.first?.id ? .hidden : .automatic, edges: .top)
                }
                if hasMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                        // Again for each page, while the end of the list is on screen.
                        .task(id: model.projects.computers.map(\.moreSessions)) { await model.projects.loadMoreSessions() }
                }
            }
            .listStyle(.plain)
            .listSectionSeparator(.hidden, edges: .top)
            .searchable(text: $query, prompt: "Search")
            .overlay {
                if !query.trimmingCharacters(in: .whitespaces).isEmpty, items.isEmpty, !hasMore {
                    ContentUnavailableView.search(text: query)
                } else if query.isEmpty, items.isEmpty, model.isConfigured {
                    ContentUnavailableView("No Chats", systemImage: "bubble.left.and.text.bubble.right", description: Text("Start a chat to ask the agent to work with your files."))
                }
            }
            .refreshable { await model.projects.refreshSessions(prompting: true) }
            .task(id: path.isEmpty && scenePhase == .active) {
                guard path.isEmpty, scenePhase == .active else { return }
                // A launch passes through the list on its way to a new chat.
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                await model.projects.refreshSessions()
            }
            .projectsErrorAlert($error)
            .navigationTitle("Chats")
            .navigationDestination(for: ChatRoute.self) { route in
                switch route {
                case let .conversation(id):
                    if let session = model.session(for: id) {
                        AgentChatView(session: session)
                    } else {
                        ContentUnavailableView("Chat Not Found", systemImage: "exclamationmark.bubble")
                    }
                case let .remote(route):
                    RemoteChatView(store: model.projects, route: route)
                        .id(route)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gear") { showSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Computers", systemImage: "desktopcomputer") { showComputers = true }
                }
                // As in Messages on iOS 26: the search field and the compose button share the bottom bar.
                if #available(iOS 26.0, *) {
                    DefaultToolbarItem(kind: .search, placement: .bottomBar)
                    ToolbarSpacer(.fixed, placement: .bottomBar)
                    ToolbarItem(placement: .bottomBar) { newChatButton }
                } else {
                    ToolbarItem(placement: .topBarTrailing) { newChatButton }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .sheet(isPresented: $showComputers, onDismiss: { Task { await model.projects.refreshSessions() } }) {
                ComputersView(store: model.projects) { path = [.remote($0)] }
            }
            .sheet(isPresented: $choosingModel) {
                ModelPickerView()
            }
            .alert(
                "Delete \u{201C}\(pendingDelete?.title ?? "")\u{201D}?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
            ) {
                Button("Cancel", role: .cancel) {}
                Button("Delete Chat", role: .destructive) {
                    if let id = pendingDelete?.id { model.delete(id) }
                }
            } message: {
                Text("This deletes the conversation. Files the agent made stay in your workspace.")
            }
            .onChange(of: path) { model.refresh() }
            // The browser bar floats above this screen's bottom toolbar and docks on a chat, moving as screens change.
            .onChange(of: path.isEmpty, initial: true) { _, isEmpty in
                withAnimation(.smooth(duration: 0.35)) { model.showsChatList = isEmpty }
            }
            .onChange(of: model.newChatRequest, initial: true) { _, request in
                openNewChat(request: request)
            }
        }
    }

    /// Opens a new chat when the app asks (at launch, or back after a while), unless no model is set up or the chat
    /// on screen is already an empty one.
    private func openNewChat(request: Int) {
        guard request > handledNewChatRequest else { return }
        handledNewChatRequest = request
        guard model.isConfigured else { return }
        if case let .conversation(current) = path.last, model.session(for: current)?.messages.isEmpty == true { return }
        path = [.conversation(model.newConversation())]
    }

    @ViewBuilder private func row(_ item: ChatListItem) -> some View {
        switch item {
        case let .conversation(conversation):
            ConversationRow(title: conversation.title, preview: conversation.preview ?? "No messages yet", date: conversation.updatedAt)
                // The link without its chevron: the row draws one beside the time, as Messages does.
                .background(NavigationLink(value: ChatRoute.conversation(conversation.id)) { EmptyView() }.opacity(0))
                .swipeActions {
                    Button("Delete", role: .destructive) { pendingDelete = conversation }
                }
        case let .remote(chat):
            Button { open(chat) } label: {
                ConversationRow(title: chat.session.title, preview: opening == chat.id ? "Opening…" : chat.preview, date: chat.session.updated, isRemote: true)
            }
            .buttonStyle(.plain)
            .disabled(opening != nil)
        }
    }

    private func open(_ chat: RemoteChat) {
        guard let computer = model.projects.computers.first(where: { $0.id == chat.computerId }) else { return }
        if chat.session.agent == .hermes {
            path = [.remote(RemoteChatRoute(computerId: computer.id, agent: .hermes, sessionId: chat.session.id, title: chat.session.title))]
            return
        }
        opening = chat.id
        Task {
            await runProjectsAction(error: $error) { openURL(try await model.projects.resume(chat.session, on: computer)) }
            opening = nil
        }
    }

    /// Tapping starts a chat here; holding offers the agents on computers.
    @ViewBuilder private var newChatButton: some View {
        let computers = model.projects.computers.filter(\.connection.hasHermes)
        if computers.isEmpty {
            Button("New Chat", systemImage: "square.and.pencil", action: startChat)
                .disabled(!model.isConfigured)
        } else {
            Menu("New Chat", systemImage: "square.and.pencil") {
                Button("New Chat", action: startChat)
                    .disabled(!model.isConfigured)
                ForEach(computers) { computer in
                    Button("Hermes on \(computer.connection.displayName)") {
                        path = [.remote(RemoteChatRoute(computerId: computer.id, agent: .hermes, sessionId: nil, title: "Hermes"))]
                    }
                }
            } primaryAction: {
                if model.isConfigured { startChat() }
            }
        }
    }

    private func startChat() {
        path = [.conversation(model.newConversation())]
    }
}

/// A conversation in the list, laid out like a Messages row: avatar, title with the time and a chevron, and the last
/// message under it.
struct ConversationRow: View {
    let title: String
    let preview: String
    let date: Date
    /// On a computer rather than this device, which the avatar shows.
    var isRemote = false

    static let avatarSize: CGFloat = 44
    static let textInset: CGFloat = avatarSize + 12

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "brain")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: Self.avatarSize, height: Self.avatarSize)
                .background(Circle().fill(Color.gray.gradient))
                .overlay(alignment: .bottomTrailing) {
                    if isRemote {
                        Image(systemName: "desktopcomputer")
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(.blue))
                            .background(Circle().fill(Color(.systemBackground)).padding(-2))
                            .offset(x: 4, y: 4)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("On a computer")
                .accessibilityHidden(!isRemote)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.shortDate(date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                }
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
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
