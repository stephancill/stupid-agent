// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// The brain at the top right of a chat on a connection: the agent's models, or the recent ones and "Choose Model…"
/// when it has many. A choice applies to this chat from its next message on.
/// The ring around it is how much of the model's context the chat takes, where the computer tells.
struct RemoteModelMenu: View {
    let chat: RemoteChatAdapter
    @State private var choosing = false

    /// Up to this many models, the menu lists them all.
    private static let menuLimit = 20

    var body: some View {
        Menu {
            // Above the models, which can be more than fit on screen.
            if let contextText {
                Section { Text(contextText) }
            }
            if let models = chat.models {
                Section {
                    ForEach(menuModels(models)) { model in
                        Button {
                            chat.choose(model)
                        } label: {
                            if model.id == chat.model {
                                // A text check, so it sits after the name: a menu puts a label's image first and drops inline images.
                                Text("\(model.name)  ✓")
                            } else {
                                Text(model.name)
                            }
                            if let detail = model.detail ?? model.group {
                                Text(detail)
                            }
                        }
                    }
                } header: {
                    if let current = chat.model {
                        Text(models.model(current).name)
                    }
                }
                if models.models.count > Self.menuLimit {
                    Button("Choose Model…", systemImage: "magnifyingglass") { choosing = true }
                }
            } else if let error = chat.modelsError {
                Section(error) {
                    Button("Try Again", systemImage: "arrow.clockwise") { chat.loadModels() }
                }
            } else {
                Text("Loading Models…")
            }
        } label: {
            Image(systemName: "brain")
        }
        .overlay {
            ContextRing(fraction: chat.context?.fraction ?? 0)
        }
        .accessibilityLabel("Model")
        .accessibilityValue(contextText ?? "")
        .sheet(isPresented: $choosing) {
            if let models = chat.models {
                RemoteModelPicker(models: models, selected: chat.model) { chat.choose($0) }
            }
        }
    }

    /// "Context: 84K of 200K", or only what's used while the model's size isn't known.
    private var contextText: String? {
        guard let context = chat.context else { return nil }
        func short(_ tokens: Int) -> String { tokens.formatted(.number.notation(.compactName)) }
        return "Context: \(short(context.used))" + (context.window.map { " of \(short($0))" } ?? "")
    }

    /// Every model when there are few; else the recent ones and the chat's.
    private func menuModels(_ models: RemoteModels) -> [RemoteModel] {
        guard models.models.count > Self.menuLimit else { return models.models }
        var ids = chat.recentModels
        if let current = chat.model, !ids.contains(current) { ids.insert(current, at: 0) }
        return ids.map(models.model)
    }
}

/// Every model the agent can work with, by provider, searchable.
struct RemoteModelPicker: View {
    let models: RemoteModels
    let selected: String?
    let choose: (RemoteModel) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// The providers the filter pills show; none selected shows every one.
    @State private var shownGroups: Set<String> = []

    private var matches: [RemoteModel] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return models.models }
        return models.models.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query) }
    }

    /// Every provider, in the order the connection lists them, for the filter pills.
    private var allGroups: [String] {
        var names: [String] = []
        for model in models.models where !names.contains(model.group ?? "") { names.append(model.group ?? "") }
        return names
    }

    /// The models by provider, in the order the connection lists them.
    private var groups: [(name: String, models: [RemoteModel])] {
        var groups: [(name: String, models: [RemoteModel])] = []
        for model in matches where shownGroups.isEmpty || shownGroups.contains(model.group ?? "") {
            let name = model.group ?? ""
            if let index = groups.firstIndex(where: { $0.name == name }) {
                groups[index].models.append(model)
            } else {
                groups.append((name, [model]))
            }
        }
        return groups
    }

    var body: some View {
        NavigationStack {
            List {
                if allGroups.count > 1 {
                    // As in Choose Model… for chats here: a header, out by its inset, so the pills reach the edges.
                    Section {} header: {
                        FilterPillBar(selection: $shownGroups) {
                            ForEach(allGroups, id: \.self) { name in
                                FilterPill(filter: name, selection: $shownGroups) {
                                    Text(name)
                                }
                            }
                        }
                        .textCase(nil)
                        .padding(.horizontal, -16)
                    }
                    .listSectionSpacing(.compact)
                }
                ForEach(groups, id: \.name) { group in
                    Section(group.name) {
                        ForEach(group.models) { model in
                            Button {
                                choose(model)
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        // Explicit colors: inside a button label, `.primary` takes the tint.
                                        Text(model.name)
                                            .foregroundStyle(Color.primary)
                                        if let detail = model.detail {
                                            Text(detail)
                                                .font(.footnote)
                                                .foregroundStyle(Color.secondary)
                                        }
                                    }
                                    Spacer()
                                    if model.id == selected {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if groups.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchField(text: $query, prompt: "Search", alwaysShown: true)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
#endif
