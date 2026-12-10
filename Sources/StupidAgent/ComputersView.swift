// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// The computers running stupid projects that this app is connected to.
struct ComputersView: View {
    let store: ProjectsStore
    let openChat: (RemoteChatRoute) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var address = ""
    @State private var connecting = false
    @State private var removing: ProjectsComputer?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if !store.isUnlocked {
                    Section {
                        Button("Unlock") { Task { await store.unlock() } }
                    } footer: {
                        if let problem = store.unlockError { Text(problem) }
                    }
                }
                Section {
                    ForEach(store.computers) { computer in
                        NavigationLink(value: computer.id) {
                            HStack(spacing: 12) {
                                ChatAvatar(connection: computer.connection)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(computer.connection.displayName)
                                    Text(store.isUnlocked ? computer.statusText : computer.connection.host)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { removing = computer }
                        }
                    }
                    Button(connecting ? "Connecting…" : "Add Connection") {
                        address = ""
                        adding = true
                    }
                    .disabled(connecting)
                } footer: {
                    if store.computers.isEmpty {
                        Text("Connect a computer running stupid projects to start and stop its coding sessions from here.")
                    }
                }
            }
            .navigationTitle("Computers")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { id in
                if let computer = store.computers.first(where: { $0.id == id }) {
                    ComputerView(store: store, computer: computer) { route in
                        dismiss()
                        openChat(route)
                    }
                }
            }
            .navigationDestination(for: ProjectRoute.self) { route in
                if let computer = store.computers.first(where: { $0.id == route.computerId }) {
                    ProjectSessionsView(store: store, computer: computer, route: route) { route in
                        dismiss()
                        openChat(route)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("Add Connection", isPresented: $adding) {
                TextField("my-pc.example.com", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Connect") { connect() }
            } message: {
                Text("Enter the computer's address.")
            }
            .alert(
                "Remove \(removing?.connection.displayName ?? "")?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
            ) {
                Button("Cancel", role: .cancel) {}
                Button("Remove Computer", role: .destructive) {
                    if let removing { perform { try await store.remove(removing) } }
                }
            } message: {
                Text("Sessions on the computer keep running.")
            }
            .projectsErrorAlert($error)
        }
        .followsComputers(store)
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

/// One computer: its sessions and projects.
private struct ComputerView: View {
    let store: ProjectsStore
    let computer: ProjectsComputer
    let openChat: (RemoteChatRoute) -> Void
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var creating = false
    @State private var projectName = ""
    @State private var stopping: ProjectsState.Session?
    /// What's being asked of the computer, such as "wake".
    @State private var pending: Set<String> = []
    @State private var notice: String?
    @State private var error: String?

    private var isLive: Bool { computer.status == .live }

    private var sessions: [ProjectsState.Session] {
        (computer.state?.sessions ?? []).sorted { ($0.startedAt ?? 0) > ($1.startedAt ?? 0) }
    }

    private var projects: [ProjectsState.Project] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let all = computer.state?.projects ?? []
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if !isLive || computer.state?.error != nil || computer.state?.openCodeError != nil { statusSection }
            if computer.connection.hasHermes {
                Button("New Hermes Chat") {
                    openChat(.new(on: computer, agent: .hermes))
                }
                .disabled(!isLive)
            }
            if computer.state != nil, computer.connection.hasCodingAgents {
                if query.isEmpty {
                    Section("Sessions") {
                        if sessions.isEmpty { Text("No active sessions").foregroundStyle(.secondary) }
                        ForEach(sessions) { session in sessionRow(session) }
                    }
                }
                Section("Projects") {
                    if projects.isEmpty { Text(query.isEmpty ? "No projects" : "No matching projects").foregroundStyle(.secondary) }
                    ForEach(projects) { project in projectRow(project) }
                }
            }
        }
        .navigationTitle(computer.connection.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ProjectSearch(query: $query, isShown: computer.connection.hasCodingAgents))
        .toolbar {
            if computer.connection.hasCodingAgents {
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
            ForEach(ProjectsAgent.coding.filter(computer.connection.availableAgents.contains), id: \.self) { agent in
                Button("New \(agent.name) Chat") {
                    let name = projectName.trimmingCharacters(in: .whitespaces)
                    guard ProjectChoice.isValidName(name) else {
                        error = ProjectChoice.nameRule
                        return
                    }
                    openChat(.new(on: computer, agent: agent, project: .new(name: name)))
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The folder is created on \(computer.connection.displayName) when you send the first message.")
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
            Text(stopping?.agent == .opencode ? "It stops what it's doing. You can still continue the session." : "This ends the session on \(computer.connection.displayName).")
        }
        .projectsErrorAlert($error)
    }

    @ViewBuilder private var statusSection: some View {
        Section {
            if !isLive { Text(computer.statusText) }
            if computer.state?.error != nil { Text(loadFailure(.claude)).foregroundStyle(.red) }
            if computer.state?.openCodeError != nil { Text(loadFailure(.opencode)).foregroundStyle(.red) }
            if computer.status == .signedOut {
                Button("Sign In") { perform("signIn") { try await store.signIn(base: computer.connection.base) } }
            }
            if store.canWake(computer) {
                Button(pending.contains("wake") ? "Waking…" : "Wake") {
                    perform("wake") {
                        try await store.wake(computer)
                        notice = "Waking up can take a few minutes."
                    }
                }
                .disabled(pending.contains("wake"))
            }
        } footer: {
            if computer.status == .offline {
                Text(notice ?? "Check that it's awake and connected.")
            }
        }
    }

    private func loadFailure(_ agent: ProjectsAgent) -> String {
        "Couldn't load \(agent.name) sessions. Open stupid projects on \(computer.connection.displayName) to see why."
    }

    @ViewBuilder private func sessionRow(_ session: ProjectsState.Session) -> some View {
        let detail = [session.title == session.folder ? nil : session.folder, session.agent.name, session.activity, session.started.map(ProjectRow.ago)]
            .compactMap { $0 }.joined(separator: " · ")
        Group {
            if session.agent.chatsHere, let id = session.sessionId {
                Button {
                    openChat(RemoteChatRoute(computerId: computer.id, agent: session.agent, sessionId: id, title: session.title, project: .existing(path: session.cwd, name: session.folder)))
                } label: {
                    ProjectRow(title: session.title, detail: detail)
                }
                .tint(.primary)
            } else if let url = session.remoteURL {
                Button { openURL(url) } label: { ProjectRow(title: session.title, detail: detail) }.tint(.primary)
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
        NavigationLink(value: ProjectRoute(computerId: computer.id, path: project.path, name: project.name)) {
            ProjectRow(title: project.name, detail: [project.lastOpened.map(ProjectRow.ago), project.path].compactMap { $0 }.joined(separator: " · "))
        }
    }

    private func stop(_ session: ProjectsState.Session) {
        guard let id = session.stopId else { return }
        perform(session.id) { try await store.client(for: computer).stop(id: id, agent: session.agent) }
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
            content.searchable(text: $query, prompt: "Search Projects")
        } else {
            content
        }
    }
}
#endif
