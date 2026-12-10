// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

struct ProjectRoute: Hashable {
    let computerId: String
    let path: String
    let name: String
}

/// One project's sessions, newest first.
struct ProjectSessionsView: View {
    let store: ProjectsStore
    let computer: ProjectsComputer
    let route: ProjectRoute
    @Environment(\.openURL) private var openURL
    @State private var sessions: [ProjectsPastSession] = []
    @State private var next: String?
    @State private var loaded = false
    @State private var loading = false
    @State private var loadFailed = false
    @State private var starting = false
    @State private var opening: String?
    @State private var error: String?

    private var isLive: Bool { computer.status == .live }

    var body: some View {
        List {
            ForEach(sessions) { session in
                Button { open(session) } label: {
                    ProjectRow(
                        title: session.title,
                        detail: opening == session.id ? "Opening…" : "\(session.agent.name) · \(ProjectRow.ago(session.updated))"
                    )
                }
                .tint(.primary)
                .disabled(opening != nil || !isLive)
            }
            if loadFailed {
                Button("Try Again") { Task { await loadMore() } }
            } else if !loaded || next != nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .task(id: next) { await loadMore() }
            } else if sessions.isEmpty {
                Text("No sessions yet").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(route.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("New Session", systemImage: "plus") {
                    ForEach(ProjectsAgent.allCases, id: \.self) { agent in
                        Button("New \(agent.name) Session") { start(agent) }
                    }
                }
                .disabled(starting || !isLive)
            }
        }
        .projectsErrorAlert($error)
    }

    private func loadMore() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await store.client(for: computer).sessions(path: route.path, cursor: next)
            let known = Set(sessions.map(\.id))
            sessions += page.sessions.filter { !known.contains($0.id) }
            next = page.next
            loaded = true
            loadFailed = false
        } catch {
            if !Task.isCancelled { loadFailed = true }
        }
    }

    private func reload() async {
        do {
            let page = try await store.client(for: computer).sessions(path: route.path, cursor: nil)
            sessions = page.sessions
            next = page.next
            loaded = true
            loadFailed = false
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func open(_ session: ProjectsPastSession) {
        opening = session.id
        Task {
            await runProjectsAction(error: $error) { openURL(try await store.resume(session, on: computer)) }
            opening = nil
        }
    }

    private func start(_ agent: ProjectsAgent) {
        starting = true
        Task {
            await runProjectsAction(error: $error) {
                let started = try await store.client(for: computer).startSession(path: route.path, agent: agent)
                if let url = started.url { openURL(url) }
                await reload()
            }
            starting = false
        }
    }
}

/// A title over a line of detail.
struct ProjectRow: View {
    let title: String
    let detail: String

    var body: some View {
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

    static func ago(_ date: Date) -> String {
        guard Date().timeIntervalSince(date) >= 60 else { return "now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .narrow))
    }
}

/// Runs an action, showing why it failed; a cancelled sign-in or Face ID says nothing.
@MainActor
func runProjectsAction(error: Binding<String?>, _ action: @MainActor () async throws -> Void) async {
    do {
        try await action()
    } catch is CancellationError {
    } catch let failure {
        error.wrappedValue = failure.localizedDescription
    }
}

extension View {
    func projectsErrorAlert(_ error: Binding<String?>) -> some View {
        alert("Something Went Wrong", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error.wrappedValue ?? "")
        }
    }
}
#endif
