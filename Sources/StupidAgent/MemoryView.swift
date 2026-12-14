// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// Settings → Memory: the agent's instructions (AGENTS.md) and what it remembers (memory/), to read, edit and delete.
/// Changes are files in the workspace, so they apply to every conversation from its next request.
struct MemoryView: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [MemoryEntry] = []
    @State private var deleting: MemoryEntry?
    @State private var forgettingAll = false
    @State private var error: String?

    private var store: MemoryStore { MemoryStore(workspace: model.workspace) }

    var body: some View {
        List {
            Section {
                NavigationLink("Instructions") { InstructionsEditor(store: store) }
            } footer: {
                Text("How the agent should work, in every conversation.")
            }

            Section {
                if entries.isEmpty {
                    Text("No memories yet. The agent saves what it learns about you here.").foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    NavigationLink {
                        MemoryEditor(store: store, entry: entry)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                            if !entry.summary.isEmpty {
                                Text(entry.summary)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    deleting = offsets.first.map { entries[$0] }
                }
            } header: {
                Text("Memories")
            } footer: {
                if !model.settings.saveMemories {
                    Text("Memory is off, so the agent doesn't read or save these. Turn on Save Memories in Settings.")
                }
            }

            if !entries.isEmpty {
                Section {
                    Button("Forget Everything", role: .destructive) { forgettingAll = true }
                }
            }
        }
        .navigationTitle("Memory")
        // Again after an editor pops back, so edits and deletions show.
        .onAppear(perform: reload)
        .alert(
            "Delete \(deleting?.title ?? "Memory")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Memory", role: .destructive) {
                if let deleting { perform { try store.delete(file: deleting.file) } }
            }
        } message: {
            Text("The agent won't remember this in any conversation.")
        }
        .alert("Forget Everything?", isPresented: $forgettingAll) {
            Button("Cancel", role: .cancel) {}
            Button("Forget Everything", role: .destructive) { perform { try store.deleteAll() } }
        } message: {
            Text("This deletes every memory the agent has saved. Your instructions stay.")
        }
        .alert("Couldn't Change Memory", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() {
        do {
            // Memories deleted in the Files app leave index lines behind; drop them so the agent stops seeing them.
            try store.pruneIndex()
            entries = try store.entries()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func perform(_ change: () throws -> Void) {
        do {
            try change()
        } catch {
            self.error = error.localizedDescription
        }
        reload()
    }
}

/// One memory's file, to read and edit, or delete.
private struct MemoryEditor: View {
    let store: MemoryStore
    let entry: MemoryEntry
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var deleting = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 240)
            } footer: {
                Text("memory/\(entry.file)")
            }
            Section {
                Button("Delete Memory", role: .destructive) { deleting = true }
            }
        }
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Save") {
                do {
                    try store.save(text, file: entry.file)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            .disabled(text == entry.content)
        }
        .onAppear { text = entry.content }
        .alert("Delete \(entry.title)?", isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Memory", role: .destructive) {
                do {
                    try store.delete(file: entry.file)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } message: {
            Text("The agent won't remember this in any conversation.")
        }
        .alert("Couldn't Change Memory", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }
}

/// AGENTS.md, to edit.
private struct InstructionsEditor: View {
    let store: MemoryStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saved = ""
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 320)
            } footer: {
                Text("Every conversation starts with these instructions. The agent can change them when you ask, after you approve.")
            }
        }
        .navigationTitle("Instructions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Save") {
                do {
                    try store.saveInstructions(text)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            .disabled(text == saved)
        }
        .onAppear {
            saved = store.instructions()
            text = saved
        }
        .alert("Couldn't Save Instructions", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }
}
#endif
