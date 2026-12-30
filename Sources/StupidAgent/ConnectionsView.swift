// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// A screen in Settings' Connections. Every link in it pushes one of these, and Settings registers their destinations
/// at its root: a link that builds its screen inline, mixed with value links in one stack, bounces pushes back and
/// makes Back skip a level.
enum ConnectionsRoute: Hashable {
    case list
    case connection(id: String)
    case project(ProjectRoute)
}

extension View {
    /// The Connections screens, for the root of the stack they're pushed on. The stack itself follows the connections'
    /// live state (`followsConnections`): a pushed screen's onDisappear would stop it whenever another is pushed over it.
    func connectionsDestinations(store: ProjectsStore, openChat: @escaping (RemoteChatRoute) -> Void) -> some View {
        navigationDestination(for: ConnectionsRoute.self) { route in
            switch route {
            case .list:
                ConnectionsView(store: store, openChat: openChat)
            case let .connection(id):
                if let connection = store.connections.first(where: { $0.id == id }) {
                    ConnectionView(store: store, connection: connection, openChat: openChat)
                }
            case let .project(route):
                if let connection = store.connections.first(where: { $0.id == route.connectionId }) {
                    ProjectSessionsView(store: store, connection: connection, route: route, openChat: openChat)
                }
            }
        }
    }
}

/// Settings → Connections: the stupid projects instances this app is connected to.
struct ConnectionsView: View {
    let store: ProjectsStore
    let openChat: (RemoteChatRoute) -> Void
    @State private var adding = false
    @State private var address = ""
    @State private var connecting = false
    @State private var removing: LiveConnection?
    @State private var error: String?

    var body: some View {
        List {
            if let problem = store.tokensError {
                Section {
                    Text(problem).foregroundStyle(.red)
                }
            }
            Section {
                ForEach(store.connections) { connection in
                    NavigationLink(value: ConnectionsRoute.connection(id: connection.id)) {
                        HStack(spacing: 12) {
                            ChatAvatar(connection: connection.info)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(connection.info.displayName)
                                Text(connection.statusText)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) { removing = connection }
                    }
                }
                Button(connecting ? "Connecting…" : "Add Connection") {
                    address = ""
                    adding = true
                }
                .disabled(connecting)
            } footer: {
                if store.connections.isEmpty {
                    Text("Connect to stupid projects to start and stop its coding sessions from here.")
                }
            }
        }
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Add Connection", isPresented: $adding) {
            TextField("my-pc.example.com", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Connect") { connect() }
        } message: {
            Text("Enter the address stupid projects runs at.")
        }
        .alert(
            "Remove \(removing?.info.displayName ?? "")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Connection", role: .destructive) {
                if let removing { perform { try await store.remove(removing) } }
            }
        } message: {
            Text("It's removed from all your devices. Its sessions keep running.")
        }
        .projectsErrorAlert($error)
    }

    private func connect() {
        connecting = true
        perform {
            defer { connecting = false }
            try await store.add(address: address)
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { await runProjectsAction(error: $error, action) }
    }
}

/// One connection: its sessions and projects.
private struct ConnectionView: View {
    let store: ProjectsStore
    let connection: LiveConnection
    let openChat: (RemoteChatRoute) -> Void
    @State private var query = ""
    @State private var creating = false
    @State private var projectName = ""
    @State private var stopping: ProjectsState.Session?
    /// What's being asked of the connection, such as "wake".
    @State private var pending: Set<String> = []
    @State private var notice: String?
    @State private var error: String?

    private var isLive: Bool { connection.status == .live }

    private var sessions: [ProjectsState.Session] {
        (connection.state?.sessions ?? []).sorted { ($0.startedAt ?? 0) > ($1.startedAt ?? 0) }
    }

    private var projects: [ProjectsState.Project] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let all = connection.state?.projects ?? []
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if !isLive || connection.state?.error != nil || connection.state?.openCodeError != nil { statusSection }
            if connection.info.hasHermes {
                Button("New Hermes Chat") {
                    openChat(.new(on: connection, agent: .hermes))
                }
                .disabled(!isLive)
            }
            if connection.state != nil, connection.info.hasCodingAgents {
                if query.isEmpty {
                    Section("Sessions") {
                        if sessions.isEmpty { Text("No sessions running").foregroundStyle(.secondary) }
                        ForEach(sessions) { session in sessionRow(session) }
                    }
                }
                Section("Projects") {
                    if projects.isEmpty { Text(query.isEmpty ? "No projects" : "No matching projects").foregroundStyle(.secondary) }
                    ForEach(projects) { project in projectRow(project) }
                }
            }
        }
        .navigationTitle(connection.info.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ProjectSearch(query: $query, isShown: connection.info.hasCodingAgents))
        .toolbar {
            if connection.info.hasCodingAgents {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Project", systemImage: "plus") {
                        projectName = ""
                        creating = true
                    }
                    .disabled(!isLive)
                }
            }
        }
        .alert("New Project", isPresented: $creating) {
            TextField("Folder name", text: $projectName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            ForEach(ProjectsAgent.coding.filter(connection.info.availableAgents.contains), id: \.self) { agent in
                Button("New \(agent.name) Chat") {
                    let name = projectName.trimmingCharacters(in: .whitespaces)
                    guard ProjectChoice.isValidName(name) else {
                        error = ProjectChoice.nameRule
                        return
                    }
                    openChat(.new(on: connection, agent: agent, project: .new(name: name)))
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The folder is created on \(connection.info.displayName) when you send the first message.")
        }
        .alert(
            "\(stopping?.agent == .opencode ? "Interrupt" : "Stop") \u{201C}\(stopping?.title ?? "")\u{201D}?",
            isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button(stopping?.agent == .opencode ? "Interrupt" : "Stop Session", role: .destructive) {
                if let stopping { stop(stopping) }
            }
        } message: {
            Text(stopping?.agent == .opencode ? "It stops what it's doing. You can still continue the session." : "This ends the session on \(connection.info.displayName).")
        }
        .projectsErrorAlert($error)
    }

    @ViewBuilder private var statusSection: some View {
        Section {
            if !isLive { Text(connection.statusText) }
            if connection.state?.error != nil { Text(loadFailure(.claude)).foregroundStyle(.red) }
            if connection.state?.openCodeError != nil { Text(loadFailure(.opencode)).foregroundStyle(.red) }
            if connection.status == .signedOut {
                Button("Sign In") { perform("signIn") { try await store.signIn(base: connection.info.base) } }
            }
            if store.canWake(connection) {
                Button(pending.contains("wake") ? "Waking…" : "Wake") {
                    perform("wake") {
                        try await store.wake(connection)
                        notice = "Waking up can take a few minutes."
                    }
                }
                .disabled(pending.contains("wake"))
            }
        } footer: {
            if connection.status == .offline {
                Text(notice ?? "Check that it's awake and connected.")
            }
        }
    }

    private func loadFailure(_ agent: ProjectsAgent) -> String {
        "Couldn't load \(agent.name) sessions. Open stupid projects on \(connection.info.displayName) to see why."
    }

    @ViewBuilder private func sessionRow(_ session: ProjectsState.Session) -> some View {
        let detail = [session.title == session.folder ? nil : session.folder, session.agent.name, session.activity, session.started.map(ProjectRow.ago)]
            .compactMap { $0 }.joined(separator: " · ")
        Group {
            if let id = session.chatId {
                Button {
                    openChat(RemoteChatRoute(connectionId: connection.id, agent: session.agent, sessionId: id, title: session.title, project: .existing(path: session.cwd, name: session.folder)))
                } label: {
                    ProjectRow(title: session.title, detail: detail)
                }
                .tint(.primary)
            } else {
                ProjectRow(title: session.title, detail: detail)
            }
        }
        .swipeActions {
            if session.canStop, isLive {
                Button(session.agent == .opencode ? "Interrupt" : "Stop") { stopping = session }.tint(.red)
            }
        }
    }

    private func projectRow(_ project: ProjectsState.Project) -> some View {
        NavigationLink(value: ConnectionsRoute.project(ProjectRoute(connectionId: connection.id, path: project.path, name: project.name))) {
            ProjectRow(title: project.name, detail: [project.lastOpened.map(ProjectRow.ago), project.path].compactMap { $0 }.joined(separator: " · "))
        }
    }

    private func stop(_ session: ProjectsState.Session) {
        guard let id = session.stopId else { return }
        perform(session.id) { try await store.client(for: connection).stop(id: id, agent: session.agent) }
    }

    private func perform(_ key: String, _ action: @escaping @MainActor () async throws -> Void) {
        pending.insert(key)
        Task {
            await runProjectsAction(error: $error, action)
            pending.remove(key)
        }
    }
}

private struct ProjectSearch: ViewModifier {
    @Binding var query: String
    let isShown: Bool

    func body(content: Content) -> some View {
        if isShown {
            content.searchField(text: $query, prompt: "Search Projects")
        } else {
            content
        }
    }
}
#endif
