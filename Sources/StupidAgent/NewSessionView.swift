// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// Starting a chat: on this iPhone, or with an agent on a computer, in one of its projects.
struct NewSessionView: View {
    let store: ProjectsStore
    /// Whether a model is set up for chats on this iPhone.
    let canChatHere: Bool
    let startHere: () -> Void
    let openChat: (RemoteChatRoute) -> Void

    private enum Place: Hashable {
        case here
        case computer(String)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var place: Place?
    @State private var agent: ProjectsAgent = .claude
    @State private var project: ProjectChoice = .none
    @State private var starting = false
    @State private var startedWithoutLink = false
    @State private var error: String?

    private var computer: ProjectsComputer? {
        guard case let .computer(id) = place else { return nil }
        return store.computers.first { $0.id == id }
    }

    private var canStart: Bool {
        switch place {
        case .here: canChatHere
        case .computer: computer?.status == .live && computer?.connection.availableAgents.contains(agent) == true && !starting
        case nil: false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Run On") {
                    placeRow(.here, title: "This iPhone", detail: canChatHere ? nil : "No model chosen", connection: nil)
                        .disabled(!canChatHere)
                    ForEach(store.computers) { computer in
                        placeRow(.computer(computer.id), title: computer.connection.displayName, detail: store.isUnlocked ? computer.statusText : nil, connection: computer.connection)
                    }
                    if !store.isUnlocked {
                        Button("Unlock Computers") { Task { await store.unlock() } }
                    }
                }
                if let computer {
                    Section {
                        let agents = computer.connection.availableAgents
                        if agents.count > 1 {
                            Picker("Agent", selection: $agent) {
                                ForEach(agents, id: \.self) { Text($0.name).tag($0) }
                            }
                        } else if let only = agents.first {
                            LabeledContent("Agent", value: only.name)
                        }
                        if agent != .hermes {
                            NavigationLink {
                                ProjectPicker(computer: computer, selection: $project)
                            } label: {
                                LabeledContent("Project", value: projectName)
                            }
                        }
                    }
                }
            }
            .disabled(starting)
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if starting {
                        ProgressView()
                    } else {
                        Button("Start", action: start).disabled(!canStart)
                    }
                }
            }
            .projectsErrorAlert($error)
            .alert("Session Started", isPresented: $startedWithoutLink) {
                Button("OK") { dismiss() }
            } message: {
                Text("Open it from \(computer?.connection.displayName ?? "the computer") in Computers.")
            }
        }
        .followsComputers(store)
        .onAppear {
            if place == nil, canChatHere { place = .here }
        }
    }

    private var projectName: String {
        switch project {
        case .none: "None"
        case let .existing(_, name), let .new(name): name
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

    private func start() {
        guard let computer else {
            dismiss()
            startHere()
            return
        }
        if agent == .hermes {
            dismiss()
            openChat(RemoteChatRoute(computerId: computer.id, agent: .hermes, sessionId: nil, title: "Hermes"))
            return
        }
        starting = true
        Task {
            await runProjectsAction(error: $error) {
                let started = try await store.client(for: computer).start(project, agent: agent)
                if let url = started.url {
                    dismiss()
                    openURL(url)
                } else {
                    startedWithoutLink = true
                }
            }
            starting = false
        }
    }
}

/// Choosing a computer's project for a new session, or naming a new one.
private struct ProjectPicker: View {
    let computer: ProjectsComputer
    @Binding var selection: ProjectChoice
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var naming = false
    @State private var name = ""
    @State private var error: String?

    private var projects: [ProjectsState.Project] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let all = computer.state?.projects ?? []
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
                if computer.state == nil {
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
        .searchable(text: $query, prompt: "Search Projects")
        .alert("New Project", isPresented: $naming) {
            TextField("Folder name", text: $name)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Choose", action: chooseNew)
        } message: {
            Text("The folder is created on \(computer.connection.displayName) when you start the chat.")
        }
        .projectsErrorAlert($error)
    }

    private func chooseNew() {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard ProjectChoice.isValidName(name) else {
            error = "Use letters, numbers, dots, dashes and underscores, starting with a letter or number."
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
    /// Keeps the computers' state coming while the view is on screen and the app is active.
    func followsComputers(_ store: ProjectsStore) -> some View { modifier(FollowsComputers(store: store)) }
}

private struct FollowsComputers: ViewModifier {
    let store: ProjectsStore
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .active: store.start()
                case .background: store.stop()
                default: break
                }
            }
            .task { await store.unlock() }
            .onDisappear { store.stop() }
    }
}
#endif
