// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// The computers running stupid projects that this app is connected to.
struct ComputersView: View {
    let store: ProjectsStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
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
                            VStack(alignment: .leading, spacing: 2) {
                                Text(computer.connection.displayName)
                                Text(store.isUnlocked ? computer.statusText : computer.connection.host)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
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
                    ComputerView(store: store, computer: computer)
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
            .errorAlert($error)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active: store.start()
            case .background: store.stop()
            default: break
            }
        }
        .onDisappear { store.stop() }
    }

    private func connect() {
        connecting = true
        perform {
            defer { connecting = false }
            try await store.add(address: address)
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { await run(action, error: $error) }
    }
}

/// One computer: its sessions and projects.
private struct ComputerView: View {
    let store: ProjectsStore
    let computer: ProjectsComputer
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var creating = false
    @State private var projectName = ""
    @State private var stopping: ProjectsState.Session?
    /// What's being asked of the computer, such as a project's path while its session starts.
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
            if computer.state != nil {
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
        .searchable(text: $query, prompt: "Search Projects")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Project", systemImage: "plus") {
                    projectName = ""
                    creating = true
                }
                .disabled(!isLive || pending.contains("new"))
            }
        }
        .alert("New Project", isPresented: $creating) {
            TextField("Folder name", text: $projectName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            ForEach(ProjectsAgent.allCases, id: \.self) { agent in
                Button("Start \(agent.name)") {
                    let name = projectName.trimmingCharacters(in: .whitespaces)
                    start(key: "new") { try await $0.createProject(name: name, agent: agent) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Creates a folder on \(computer.connection.displayName) and starts a session in it.")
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
        .errorAlert($error)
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
        let detail = [session.title == session.folder ? nil : session.folder, session.agent.name, session.activity, session.started.map(Self.ago)]
            .compactMap { $0 }.joined(separator: " · ")
        Group {
            if let url = session.remoteURL {
                Button { openURL(url) } label: { row(title: session.title, detail: detail) }.tint(.primary)
            } else {
                row(title: session.title, detail: detail)
            }
        }
        .swipeActions {
            if session.canStop, isLive {
                Button(session.agent == .opencode ? "Interrupt" : "Stop") { stopping = session }.tint(.red)
            }
        }
    }

    private func projectRow(_ project: ProjectsState.Project) -> some View {
        Menu {
            ForEach(ProjectsAgent.allCases, id: \.self) { agent in
                Button("New \(agent.name) Session") { start(key: project.path) { try await $0.startSession(path: project.path, agent: agent) } }
            }
        } label: {
            row(title: project.name, detail: pending.contains(project.path) ? "Starting…" : [project.lastOpened.map(Self.ago), project.path].compactMap { $0 }.joined(separator: " · "))
        }
        .tint(.primary)
        .disabled(!isLive || pending.contains(project.path))
    }

    private func row(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).lineLimit(1)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private static func ago(_ date: Date) -> String {
        guard Date().timeIntervalSince(date) >= 60 else { return "now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .narrow))
    }

    /// Starts a session; OpenCode answers with a link to it, which opens. Claude's appears in the list.
    private func start(key: String, _ request: @escaping @MainActor (ProjectsClient) async throws -> ProjectsClient.Started) {
        perform(key) {
            let started = try await request(store.client(for: computer))
            if let url = started.url { openURL(url) }
        }
    }

    private func stop(_ session: ProjectsState.Session) {
        guard let id = session.stopId else { return }
        perform(session.id) { try await store.client(for: computer).stop(id: id, agent: session.agent) }
    }

    private func perform(_ key: String, _ action: @escaping @MainActor () async throws -> Void) {
        pending.insert(key)
        Task {
            await run(action, error: $error)
            pending.remove(key)
        }
    }
}

/// Runs an action, showing why it failed; a cancelled sign-in or Face ID says nothing.
@MainActor
private func run(_ action: @MainActor () async throws -> Void, error: Binding<String?>) async {
    do {
        try await action()
    } catch is CancellationError {
    } catch let failure {
        error.wrappedValue = failure.localizedDescription
    }
}

private extension View {
    func errorAlert(_ error: Binding<String?>) -> some View {
        alert("Something Went Wrong", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error.wrappedValue ?? "")
        }
    }
}
#endif
