// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiTools
import StupidAgentCore
import SwiftUI

/// Settings → Skills: the skills saved in the workspace (skills/<name>/SKILL.md). Tap one to read it, swipe to delete
/// it. The built-in ones aren't listed.
struct SkillsListView: View {
    @Environment(AppModel.self) private var app
    @State private var skills: [Skill] = []
    /// Why some saved skills can't be loaded.
    @State private var problems: [String] = []
    @State private var deleting: Skill?
    @State private var error: String?

    var body: some View {
        List {
            if !skills.isEmpty {
                Section {
                    ForEach(skills, id: \.name) { skill in
                        NavigationLink {
                            SkillDetailView(skill: skill)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skill.name)
                                Text(skill.description)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { deleting = skill }
                        }
                    }
                } footer: {
                    Text("The agent loads a skill when its description fits the work.")
                }
            }
            if !problems.isEmpty {
                Section {
                    ForEach(problems, id: \.self) { Text($0) }
                } header: {
                    Text("Couldn't Load")
                } footer: {
                    Text("Ask the agent to fix these, or edit them in the Files app.")
                }
            }
        }
        .navigationTitle("Skills")
        .overlay {
            if skills.isEmpty && problems.isEmpty {
                ContentUnavailableView(
                    "No Skills", systemImage: "book.closed",
                    description: Text("Teach the agent how to do something in a chat, then ask it to save that as a skill."))
            }
        }
        .onAppear { reload() }
        .refreshable { reload() }
        .alert(
            "Delete \(deleting?.name ?? "")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Delete", role: .destructive) {
                guard let skill = deleting else { return }
                do {
                    try Skills.delete(name: skill.name, workspace: app.workspace)
                } catch {
                    self.error = error.localizedDescription
                }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The skill and every file in its folder are deleted.")
        }
        .alert("Couldn't Delete", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() {
        (skills, problems) = Skills.saved(workspace: app.workspace)
    }
}

/// One skill: when the agent uses it, and its instructions.
private struct SkillDetailView: View {
    let skill: Skill

    var body: some View {
        List {
            Section("When to Use") {
                Text(skill.description).textSelection(.enabled)
            }
            Section("Instructions") {
                if skill.body.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                } else {
                    Text(skill.body).textSelection(.enabled)
                }
            }
        }
        .navigationTitle(skill.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
