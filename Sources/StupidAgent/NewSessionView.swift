// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// Starting a chat: on this iPhone, or with an agent on a connection, in one of its projects.
struct NewSessionView: View {
    let store: ProjectsStore
    /// Whether a model is set up for chats on this iPhone.
    let canChatHere: Bool
    let startHere: () -> Void
    let openChat: (RemoteChatRoute) -> Void

    private enum Place: Hashable {
        case here
        case connection(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var place: Place?
    @State private var agent: ProjectsAgent = .claude
    @State private var project: ProjectChoice = .none

    private var connection: LiveConnection? {
        guard case let .connection(id) = place else { return nil }
        return store.connections.first { $0.id == id }
    }

    private var canStart: Bool {
        switch place {
        case .here: canChatHere
        case .connection: connection?.status == .live && connection?.info.availableAgents.contains(agent) == true
        case nil: false
        }
    }

    private var recents: [RecentProject] {
        recentProjects(connections: store.connections.map { (id: $0.id, projects: $0.state?.projects ?? [], sessions: $0.sessions) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Run On") {
                    placeRow(.here, title: "This \(deviceName)", detail: canChatHere ? nil : "No model chosen", connection: nil)
                        .disabled(!canChatHere)
                    ForEach(store.connections) { connection in
                        placeRow(.connection(connection.id), title: connection.info.displayName, detail: connection.statusText, connection: connection.info)
                    }
                }
                if let connection {
                    Section {
                        let agents = connection.info.availableAgents
                        if agents.count > 1 {
                            Picker("Agent", selection: $agent) {
                                ForEach(agents, id: \.self) { Text($0.name).tag($0) }
                            }
                        } else if let only = agents.first {
                            LabeledContent("Agent", value: only.name)
                        }
                        if agent != .hermes {
                            NavigationLink {
                                ProjectPicker(connection: connection, selection: $project)
                            } label: {
                                LabeledContent("Project", value: project.name ?? "None")
                            }
                        }
                    }
                }
                let recents = recents
                if !recents.isEmpty {
                    Section("Recents") {
                        ForEach(recents) { recent in
                            if let connection = store.connections.first(where: { $0.id == recent.connectionId }) {
                                recentRow(recent, on: connection)
                            }
                        }
                    }
                }
            }
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start", action: start)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canStart)
                }
            }
        }
        .followsConnections(store)
        .onAppear {
            if place == nil, canChatHere { place = .here }
        }
    }

    private func placeRow(_ value: Place, title: String, detail: String?, connection: ProjectsConnection?) -> some View {
        Button {
            guard place != value else { return }
            place = value
            project = .none
            if let connection, !connection.availableAgents.contains(agent), let first = connection.availableAgents.first { agent = first }
        } label: {
            HStack(spacing: 12) {
                ChatAvatar(connection: connection)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if place == value {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .accessibilityAddTraits(place == value ? .isSelected : [])
    }

    /// Starts a chat in the project with the agent last used there; holding it offers the connection's other agents.
    @ViewBuilder
    private func recentRow(_ recent: RecentProject, on connection: LiveConnection) -> some View {
        let agents = connection.info.availableAgents.filter { $0 != .hermes }
        let agent = recent.agent(among: agents)
        Button {
            if let agent { start(recent, on: connection, agent: agent) }
        } label: {
            HStack(spacing: 12) {
                ChatAvatar(connection: connection.info)
                    .accessibilityHidden(true)
                ProjectRow(title: recent.name, detail: [connection.info.displayName, agent?.name].compactMap { $0 }.joined(separator: " · "))
            }
        }
        .tint(.primary)
        .disabled(connection.status != .live || agent == nil)
        .contextMenu {
            ForEach(agents, id: \.self) { choice in
                Button(choice.name) { start(recent, on: connection, agent: choice) }
            }
        }
    }

    private func start(_ recent: RecentProject, on connection: LiveConnection, agent: ProjectsAgent) {
        dismiss()
        openChat(.new(on: connection, agent: agent, project: .existing(path: recent.path, name: recent.name)))
    }

    private func start() {
        guard let connection else {
            dismiss()
            startHere()
            return
        }
        dismiss()
        openChat(.new(on: connection, agent: agent, project: agent == .hermes ? .none : project))
    }
}

/// Choosing a connection's project for a new session, or naming a new one.
private struct ProjectPicker: View {
    let connection: LiveConnection
    @Binding var selection: ProjectChoice
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var naming = false
    @State private var name = ""
    @State private var error: String?

    private var projects: [ProjectsState.Project] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let all = connection.state?.projects ?? []
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if query.isEmpty {
                Section {
                    row(.none) { Text("None") }
                    if case let .new(name) = selection {
                        row(selection) { ProjectRow(title: name, detail: "New project") }
                    }
                    Button("New Project") {
                        name = ""
                        naming = true
                    }
                }
            }
            Section("Projects") {
                if connection.state == nil {
                    ProgressView().frame(maxWidth: .infinity)
                } else if projects.isEmpty {
                    Text(query.isEmpty ? "No projects" : "No matching projects").foregroundStyle(.secondary)
                }
                ForEach(projects) { project in
                    row(.existing(path: project.path, name: project.name)) {
                        ProjectRow(title: project.name, detail: project.path)
                    }
                }
            }
        }
        .navigationTitle("Project")
        .navigationBarTitleDisplayMode(.inline)
        .searchField(text: $query, prompt: "Search Projects")
        .alert("New Project", isPresented: $naming) {
            TextField("Folder name", text: $name)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Choose", action: chooseNew)
        } message: {
            Text("The folder is created on \(connection.info.displayName) when you send the first message.")
        }
        .projectsErrorAlert($error)
    }

    private func chooseNew() {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard ProjectChoice.isValidName(name) else {
            error = ProjectChoice.nameRule
            return
        }
        selection = .new(name: name)
        dismiss()
    }

    private func row(_ choice: ProjectChoice, @ViewBuilder label: () -> some View) -> some View {
        Button {
            selection = choice
            dismiss()
        } label: {
            HStack {
                label()
                Spacer()
                if selection == choice {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .accessibilityAddTraits(selection == choice ? .isSelected : [])
    }
}

extension View {
    /// Keeps the connections' state coming while the view is on screen and the app is active.
    func followsConnections(_ store: ProjectsStore) -> some View { modifier(FollowsConnections(store: store)) }
}

private struct FollowsConnections: ViewModifier {
    let store: ProjectsStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .active: store.start(for: id)
                case .background: store.stop(for: id)
                default: break
                }
            }
            .onDisappear { store.stop(for: id) }
    }
}
#endif
