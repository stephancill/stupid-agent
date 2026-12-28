// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// An agent that a chat's agent started, on this device or on a connection.
struct SubagentItem: Identifiable {
    let id: String
    let title: String
    let working: Bool
    let updated: Date

    init(_ agent: RemoteSubagent) {
        id = agent.id
        title = agent.title
        working = agent.working
        updated = agent.updated
    }

    @MainActor
    init(_ agent: Subagent, in session: AgentSession) {
        id = agent.id.uuidString
        title = agent.title
        working = session.isWorking(agent)
        updated = agent.updatedAt
    }
}

/// Opens the agents a chat's agent started, saying how many are working.
struct SubagentsButton: View {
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
struct SubagentsView: View {
    let agents: [SubagentItem]
    let open: (SubagentItem) -> Void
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

    @ViewBuilder private func section(_ title: String, _ agents: [SubagentItem]) -> some View {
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
#endif
