// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// Every model each account lists, searchable, for the model menu's "Choose Model…". Thinking and images follow what
/// the chosen model supports. A typed id no list has can be used on any account.
struct ModelPickerView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var models: [ModelAccount: [ListedModel]] = [:]
    @State private var loadErrors: [ModelAccount: String] = [:]
    @State private var catalog: ModelCatalog?
    @State private var query = ""
    @State private var loading = true
    @State private var selecting: String?
    @State private var selectError: String?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(on account: ModelAccount) -> [ListedModel] {
        let listed = models[account] ?? []
        guard !trimmedQuery.isEmpty else { return listed }
        return listed.filter { $0.id.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    /// The usable accounts, the chosen model's first.
    private var accounts: [ModelAccount] {
        let usable = app.accounts.filter(app.isUsable)
        return usable.filter { $0 == app.settings.account } + usable.filter { $0 != app.settings.account }
    }

    var body: some View {
        NavigationStack {
            List {
                if !trimmedQuery.isEmpty, !accounts.contains(where: { models[$0]?.contains { $0.id == trimmedQuery } == true }) {
                    Section {
                        ForEach(accounts) { account in
                            Button(accounts.count == 1 ? "Use \u{201C}\(trimmedQuery)\u{201D}" : "Use \u{201C}\(trimmedQuery)\u{201D} on \(app.settings.name(of: account))") {
                                select(ListedModel(id: trimmedQuery), on: account)
                            }
                        }
                    }
                }
                if let selectError {
                    Section {
                        Text(selectError).foregroundStyle(.red)
                    }
                }
                if OnDevice.isSupported, trimmedQuery.isEmpty || OnDevice.model.name.localizedCaseInsensitiveContains(trimmedQuery) {
                    onDeviceSection
                }
                ForEach(accounts) { account in
                    let listed = matches(on: account)
                    if !listed.isEmpty || loadErrors[account] != nil {
                        Section {
                            if let error = loadErrors[account] {
                                Text(error).foregroundStyle(.red)
                            }
                            ForEach(listed, id: \.id) { model in
                                row(model, on: account)
                            }
                        } header: {
                            Text(app.settings.name(of: account))
                        }
                    }
                }
            }
            .overlay {
                if loading {
                    ProgressView()
                } else if accounts.isEmpty, !OnDevice.isSupported {
                    ContentUnavailableView("No Accounts", systemImage: "person.crop.circle.badge.plus", description: Text("Add an account in Settings to choose its models."))
                } else if !trimmedQuery.isEmpty, accounts.isEmpty {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search or Type a Model ID")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func row(_ model: ListedModel, on account: ModelAccount) -> some View {
        let choice = model.choice(on: account, catalog: catalog?.entry(provider: ModelCatalog.provider(for: account, settings: app.settings), modelId: model.id))
        let selected = !app.settings.usesOnDeviceModel && app.settings.account == account && app.settings.modelId == model.id
        return Button {
            select(model, on: account)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    // Explicit colors: inside a button label, `.primary` takes the tint.
                    Text(shortModelName(model.id))
                        .foregroundStyle(Color.primary)
                    if shortModelName(model.id) != model.id {
                        Text(model.id)
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                }
                Spacer()
                if selecting == model.id {
                    ProgressView()
                } else {
                    // What the model supports, so it's clear before choosing.
                    if choice.reasoning {
                        Image(systemName: "brain").foregroundStyle(Color.secondary).accessibilityLabel("Thinks")
                    }
                    if choice.acceptsImages {
                        Image(systemName: "photo").foregroundStyle(Color.secondary).accessibilityLabel("Sees images")
                    }
                    if selected {
                        Image(systemName: "checkmark").foregroundStyle(.tint)
                    }
                }
            }
        }
        .disabled(selecting != nil)
    }

    /// The downloaded model, offered whatever the On-Device Model setting says.
    private var onDeviceSection: some View {
        let ready = app.onDeviceModel.state == .ready
        return Section {
            Button {
                do {
                    try app.selectOnDeviceModel()
                    dismiss()
                } catch {
                    selectError = "Couldn't switch models: \(error.localizedDescription)"
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OnDevice.model.name)
                            .foregroundStyle(ready ? Color.primary : Color.secondary)
                        Text(ready ? "Runs on this iPhone, also offline" : "Download it in Settings → On-Device Model")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    if app.settings.usesOnDeviceModel {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                    }
                }
            }
            .disabled(!ready)
        } header: {
            Text("On This iPhone")
        }
    }

    /// Lists every account's models at once; the catalog marks plain lists' models with what they support.
    private func load() async {
        loading = true
        defer { loading = false }
        // Started together, so the lists load at once.
        let app = app
        let loads = accounts.map { account in (account, Task { try await app.models(on: account) }) }
        for (account, load) in loads {
            do {
                let listed = try await load.value
                models[account] = listed
                if listed.isEmpty { loadErrors[account] = "The server listed no models. Type a model ID to use it." }
            } catch {
                loadErrors[account] = "Couldn't load the models: \(error.localizedDescription)"
            }
        }
        // Only for the icons; choosing a model fetches it again and says when it can't.
        catalog = try? await app.modelCatalog()
    }

    private func select(_ model: ListedModel, on account: ModelAccount) {
        selecting = model.id
        selectError = nil
        Task {
            defer { selecting = nil }
            do {
                let listed = models[account]?.first { $0.id == model.id } ?? model
                try app.selectModel(try await app.choice(for: listed, on: account))
                dismiss()
            } catch {
                selectError = "Couldn't check what \(model.id) supports: \(error.localizedDescription)"
            }
        }
    }
}
#endif
