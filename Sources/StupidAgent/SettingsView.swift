// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import OSLog
import SwiftUI


struct SettingsView: View {
    /// Opens a chat on a connection, from Connections.
    let openChat: (RemoteChatRoute) -> Void
    let openArchived: (ChatListItem) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var fastModel = ""
    @State private var saveError: String?
    @State private var addingAccount = false
    @State private var choosingReviewModel = false
    @State private var confirmDeleteModel = false
    @State private var confirmClearBrowser = false
    @State private var browserCleared = false
    @State private var editingExaKey = false
    @State private var exaKey = ""
    @State private var hasExaKey = false
    /// The fast model saves when its field is left, so a half-typed id never reaches the Action Button.
    @FocusState private var editingFastModel: Bool

    var body: some View {
        NavigationStack {
            Form {
                accountsSection

                Section {
                    NavigationLink("Connections", value: ConnectionsRoute.list)
                }

                onDeviceSection

                Section {
                    Toggle("Save Memories", isOn: setting(\.saveMemories))
                    NavigationLink("Memory") { MemoryView() }
                    NavigationLink("Skills") { SkillsListView() }
                    NavigationLink("Views") { ViewsListView() }
                    NavigationLink("Widgets") { WidgetsListView() }
                    NavigationLink("SSH") { SSHSettingsView() }
                    NavigationLink("Secrets") { SecretsView() }
                } header: {
                    Text("Workspace")
                } footer: {
                    Text("The agent's files are in the Files app under On My iPhone → stupid agent. Code it runs can use anything the app can, including data you've allowed it to access.")
                }

                actionReviewSection

                Section {
                    Picker("Web Search", selection: setting(\.webSearchProvider)) {
                        ForEach(WebSearchProvider.allCases, id: \.self) { provider in
                            Text(provider.name).tag(provider)
                        }
                    }
                    if model.settings.webSearchProvider == .exa {
                        Button { editingExaKey = true } label: {
                            LabeledContent {
                                Text(hasExaKey ? "Saved" : "None").foregroundStyle(Color.secondary)
                            } label: {
                                Text("Exa API Key").foregroundStyle(Color.primary)
                            }
                        }
                    }
                } header: {
                    Text("Tools")
                } footer: {
                    if model.settings.webSearchProvider == .exa {
                        Text("The agent's searches go to this provider. Exa works without an API key up to a limit. For more, get a free key at [dashboard.exa.ai](https://dashboard.exa.ai/api-keys).")
                    } else {
                        Text("The agent's searches go to this provider. No API key needed.")
                    }
                }

                Section {
                    TextField("Fast Model", text: $fastModel, prompt: Text(assistantModelPlaceholder))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($editingFastModel)
                        .submitLabel(.done)
                    if Features.keyboard {
                        NavigationLink("Set Up Keyboard") { KeyboardSetupView() }
                    }
                } header: {
                    Text(Features.keyboard ? "Keyboard" : "Fast Model")
                } footer: {
                    if Features.keyboard {
                        Text("Answers keyboard and Action Button requests and names conversations, using your \(currentAccountName) account. Leave it empty for \(assistantModelPlaceholder).")
                    } else {
                        Text("Answers Action Button requests\(checksWithFastModel ? ", checks what the agent does" : "") and names conversations, using your \(currentAccountName) account. Leave it empty for \(assistantModelPlaceholder).")
                    }
                }

                Section {
                    if !Features.keyboard {
                        NavigationLink("Permissions") { KeyboardSetupView() }
                    }
                    #if DEBUG
                    NavigationLink("Voice Request Log") { VoiceAskLogView() }
                    #endif
                } header: {
                    Text("Action Button")
                } footer: {
                    Text("To ask without opening the app, choose the \u{201C}Ask stupid agent\u{201D} control in Settings → Action Button → Controls, and allow the microphone and speech recognition in \(Features.keyboard ? "Set Up Keyboard" : "Permissions").")
                }

                Section {
                    Button(browserCleared ? "Browser Data Cleared" : "Clear Browser Data", role: .destructive) {
                        confirmClearBrowser = true
                    }
                    .disabled(browserCleared)
                } header: {
                    Text("Browser")
                } footer: {
                    Text("The agent's browser keeps you signed in to sites.")
                }

                Section {
                    NavigationLink("Archived Chats") { ArchivedChatsView(open: openArchived) }
                }

                if let error = saveError ?? model.settingsStorageError {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .connectionsDestinations(store: model.projects, openChat: openChat)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveFastModel()
                        dismiss()
                    }
                }
            }
            .onAppear {
                fastModel = model.settings.assistantModelId
                reloadExaKey()
            }
            // Toggles and pickers save at once; the fast model when its field is left.
            .onChange(of: editingFastModel) { _, editing in
                if !editing { saveFastModel() }
            }
            // Swiping the sheet away doesn't leave the field first.
            .onDisappear { saveFastModel() }
            // A new account may also have changed the fast model's account.
            .onChange(of: model.settings.assistantModelId) { _, id in
                if !editingFastModel { fastModel = id }
            }
            .sheet(isPresented: $choosingReviewModel) {
                ModelPickerView(reviewModel: model.settings.reviewModel) { choice in
                    try model.update { $0.reviewModel = choice }
                }
            }
            .sheet(isPresented: $addingAccount) {
                AddAccountView()
            }
            .alert("Exa API Key", isPresented: $editingExaKey) {
                SecureField(hasExaKey ? "New Key" : "Key", text: $exaKey)
                Button("Save", action: saveExaKey)
                if hasExaKey {
                    Button("Remove", role: .destructive, action: removeExaKey)
                }
                Button("Cancel", role: .cancel) { exaKey = "" }
            } message: {
                Text("Searches use your Exa account's limits. The key is kept in Settings → Secrets.")
            }
            .alert("Delete the On-Device Model?", isPresented: $confirmDeleteModel) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { model.onDeviceModel.delete() }
            } message: {
                Text("This frees \(model.onDeviceModel.totalSize). Conversations and the Action Button won't work offline until you download it again.")
            }
            .alert("Clear Browser Data?", isPresented: $confirmClearBrowser) {
                Button("Cancel", role: .cancel) {}
                Button("Clear", role: .destructive) {
                    Task {
                        await model.webBrowser.clearData()
                        browserCleared = true
                    }
                }
            } message: {
                Text("The browser forgets its cookies, storage and history, and is signed out of every site.")
            }
        }
        .followsConnections(model.projects)
    }

    /// Whether the fast model makes the first check of the agent's actions.
    private var checksWithFastModel: Bool {
        model.settings.actionReview == .automatic && model.settings.reviewModel == nil
    }

    /// Who checks what the agent does: a model, and which, or the user.
    @ViewBuilder private var actionReviewSection: some View {
        let settings = model.settings
        Section {
            Picker("Review Actions", selection: setting(\.actionReview)) {
                ForEach(ActionReviewMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            if settings.actionReview == .automatic {
                Button {
                    choosingReviewModel = true
                } label: {
                    LabeledContent("Model", value: settings.reviewModel.map { modelDisplayName($0.modelId) } ?? "Default")
                }
                .tint(.primary)
            }
        } header: {
            Text("Action Review")
        } footer: {
            switch settings.actionReview {
            case .automatic:
                Text("A model checks code, commands and changes to the agent's instructions and saved code before they run. It blocks what looks harmful or wasn't asked for. \(settings.reviewModel == nil ? "By default the fast model checks first, and the chat's model decides when it isn't sure." : "The chosen model checks every chat, including ones on the on-device model.")")
            case .manual:
                Text("You're asked before the agent runs code or commands, or changes its instructions or saved code. It waits for your answer.")
            }
        }
    }

    /// The downloadable model that runs on this iPhone, and when it's used.
    @ViewBuilder private var onDeviceSection: some View {
        let store = model.onDeviceModel
        Section {
            switch store.state {
            case .unsupported:
                LabeledContent(OnDevice.model.name, value: "Not Available")
                Text("Needs iPhone 11 or later.").foregroundStyle(.secondary)
            case .absent:
                LabeledContent(OnDevice.model.name, value: "Not Downloaded")
                Button("Download (\(store.totalSize))") { store.download() }
            case let .downloading(fraction):
                ProgressView(value: fraction) {
                    Text("Downloading \(OnDevice.model.name)")
                } currentValueLabel: {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                }
                Button("Cancel Download") { store.cancel() }
            case .verifying:
                LabeledContent(OnDevice.model.name, value: "Checking…")
            case .ready:
                LabeledContent(OnDevice.model.name, value: "Downloaded")
                Button("Delete Model", role: .destructive) { confirmDeleteModel = true }
            case let .failed(message):
                LabeledContent(OnDevice.model.name, value: "Not Downloaded")
                Text(message).foregroundStyle(.red)
                Button("Download (\(store.totalSize))") { store.download() }
            }
            Picker("Use", selection: setting(\.onDeviceModelUse)) {
                ForEach(OnDeviceModelUse.allCases, id: \.self) { use in
                    Text(use.title).tag(use)
                }
            }
        } header: {
            Text("On-Device Model")
        } footer: {
            Text("Runs on this iPhone, without a connection, in conversations and from the Action Button.\(Features.keyboard ? " The keyboard always uses the account." : "") Liquid AI's LFM3 1.7B, under the LFM Open License.")
        }
    }

    /// The fast model used when its field is empty.
    private var assistantModelPlaceholder: String {
        var defaults = model.settings
        defaults.assistantModelId = ""
        let id = defaults.resolvedAssistantModelId
        return id.isEmpty ? "the chat model" : id
    }

    private var currentAccountName: String {
        model.settings.name(of: model.settings.account)
    }

    // MARK: Accounts

    @ViewBuilder private var accountsSection: some View {
        Section {
            ForEach(model.accounts) { account in
                NavigationLink {
                    AccountDetailView(account: account)
                } label: {
                    AccountRow(account: account)
                }
            }
            Button { addingAccount = true } label: {
                HStack {
                    Text("Add Account")
                    Spacer()
                    if model.needsAccount { AlertDot() }
                }
            }
            .accessibilityValue(model.needsAccount ? "Account needed" : "")
        } header: {
            Text("Accounts")
        } footer: {
            Text("Choose a chat's model from any account with its brain button. New chats start with the model you chose last.")
        }
    }

    /// A setting that saves as it changes, starting from what's saved now so it never undoes a change made elsewhere.
    private func setting<Value>(_ keyPath: WritableKeyPath<ModelSettings, Value>) -> Binding<Value> {
        Binding(get: { model.settings[keyPath: keyPath] }, set: { value in
            do {
                try model.update { $0[keyPath: keyPath] = value }
                saveError = nil
            } catch {
                saveError = "Couldn't save: \(error.localizedDescription)"
            }
        })
    }

    private func reloadExaKey() {
        do {
            hasExaKey = try ExaKey.isSaved(in: .standard)
        } catch {
            saveError = "Couldn't read the Exa key: \(error.localizedDescription)"
        }
    }

    private func saveExaKey() {
        let key = exaKey.trimmingCharacters(in: .whitespacesAndNewlines)
        exaKey = ""
        guard !key.isEmpty else { return }
        changeExaKey { try ExaKey.save(key, in: .standard) }
    }

    private func removeExaKey() {
        exaKey = ""
        changeExaKey { try SecretStore.standard.delete(name: ExaKey.secretName) }
    }

    private func changeExaKey(_ change: () throws -> Void) {
        do {
            try change()
            saveError = nil
            reloadExaKey()
        } catch {
            saveError = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func saveFastModel() {
        let id = fastModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id != model.settings.assistantModelId else { return }
        do {
            try model.update { $0.assistantModelId = id }
            saveError = nil
        } catch {
            saveError = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

#endif
