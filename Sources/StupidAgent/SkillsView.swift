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

/// One skill: when the agent uses it, its instructions and its other files.
private struct SkillDetailView: View {
    @Environment(AppModel.self) private var app
    let skill: Skill
    @State private var files: [String] = []

    var body: some View {
        List {
            Section("When to Use") {
                Text(skill.description).textSelection(.enabled)
            }
            if let compatibility = skill.compatibility {
                Section("Needs") {
                    Text(compatibility).textSelection(.enabled)
                }
            }
            Section("Instructions") {
                if skill.body.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                } else {
                    Text(skill.body).textSelection(.enabled)
                }
            }
            if !files.isEmpty {
                Section("Files") {
                    ForEach(files, id: \.self) { file in
                        NavigationLink(file) { SkillFileView(skill: skill, file: file) }
                    }
                }
            }
        }
        .onAppear { files = skill.files(workspace: app.workspace) }
        .navigationTitle(skill.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One of a skill's files, such as a script, as text.
private struct SkillFileView: View {
    @Environment(AppModel.self) private var app
    let skill: Skill
    let file: String
    @State private var text: String?
    @State private var loaded = false

    var body: some View {
        List {
            if let text {
                Text(text.isEmpty ? "Empty" : text).textSelection(.enabled)
            }
        }
        .overlay {
            if loaded, text == nil {
                ContentUnavailableView("Not a Text File", systemImage: "doc", description: Text("Open it in the Files app."))
            }
        }
        .navigationTitle((file as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            text = skill.directory.flatMap { try? app.workspace.resolve("\($0)/\(file)") }.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            loaded = true
        }
    }
}
#endif
