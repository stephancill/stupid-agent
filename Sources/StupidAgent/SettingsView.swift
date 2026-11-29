// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import OSLog
import SwiftUI

private let signInLog = Logger(subsystem: "net.stupidtech.StupidAgent", category: "signin")

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var settings = ModelSettings()
    @State private var apiKey = ""
    @State private var availableModels: [String] = []
    @State private var loadingModels = false
    @State private var modelListError: String?
    @State private var saveError: String?
    /// The form loads the saved settings once; `onAppear` runs again when the model picker pops back.
    @State private var loaded = false
    @State private var signingIn = false
    @State private var signInError: String?
    @State private var confirmSignOut = false
    @State private var confirmDeleteModel = false
    @State private var confirmClearBrowser = false
    @State private var browserCleared = false
    /// The text field being edited. Changes save as they're made, except typing, which saves when the field is left,
    /// so a half-typed URL or key never reaches the conversations.
    @FocusState private var editing: TextSetting?

    private enum TextSetting: Hashable {
        case baseURL, apiKey, modelId, fastModel
    }

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                modelSection
                onDeviceSection

                Section {
                    Toggle("Ask Before Changing Files", isOn: $settings.confirmFileChanges)
                    Toggle("Ask Before Running Code", isOn: $settings.confirmScriptRuns)
                    Toggle("Save Memories", isOn: $settings.saveMemories)
                    NavigationLink("Memory") { MemoryView() }
                    NavigationLink("Views") { ViewsListView() }
                    Toggle("Access Other Apps", isOn: $settings.allowOtherApps)
                } header: {
                    Text("Workspace")
                } footer: {
                    Text("The agent works in this app's folder, which you can open in the Files app under On My iPhone → stupid agent. Code it runs on your iPhone can use anything the app can, including data you've allowed it to access.")
                    if settings.allowOtherApps {
                        Text("The agent can also read and write files in other apps' containers. Requires iOS 26 or later on a real device.")
                    }
                }

                if settings.allowOtherApps, model.containerIndex.isAvailable {
                    appIndexSection
                }

                Section {
                    Picker("Web Search", selection: $settings.webSearchProvider) {
                        ForEach(WebSearchProvider.allCases, id: \.self) { provider in
                            Text(provider.name).tag(provider)
                        }
                    }
                } header: {
                    Text("Tools")
                } footer: {
                    Text("The agent can search the web, read pages and run JavaScript. Searches go to the provider chosen here; neither needs an API key.")
                }

                Section {
                    TextField("Fast Model", text: $settings.assistantModelId, prompt: Text(assistantModelPlaceholder))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($editing, equals: .fastModel)
                        .submitLabel(.done)
                    if Features.keyboard {
                        NavigationLink("Set Up Keyboard") { KeyboardSetupView() }
                    }
                } header: {
                    Text(Features.keyboard ? "Keyboard" : "Fast Model")
                } footer: {
                    if Features.keyboard {
                        Text("Ask for reminders, events, alarms, timers and writing from the stupid agent keyboard in any app. It uses this account with a fast model, which also names conversations; leave it empty for \(assistantModelPlaceholder).")
                    } else {
                        Text("The Action Button and conversation titles use this account with a fast model; leave it empty for \(assistantModelPlaceholder).")
                    }
                }

                Section {
                    if !Features.keyboard {
                        NavigationLink("Permissions") { KeyboardSetupView() }
                    }
                    NavigationLink("Voice Request Log") { VoiceAskLogView() }
                } header: {
                    Text("Action Button")
                } footer: {
                    Text("Add the \u{201C}Ask stupid agent\u{201D} control to the Action Button in Settings → Action Button → Controls. It listens without opening the app, runs your request with the fast model and shows the reply in a Live Activity. It uses the microphone and speech permissions from \(Features.keyboard ? "Set Up Keyboard" : "Permissions").")
                }

                Section {
                    Button(browserCleared ? "Browser Data Cleared" : "Clear Browser Data", role: .destructive) {
                        confirmClearBrowser = true
                    }
                    .disabled(browserCleared)
                } header: {
                    Text("Browser")
                } footer: {
                    Text("The agent uses web pages in a browser it shows you, which keeps sites signed in. Clearing signs it out of every site.")
                }

                if let error = saveError ?? model.settingsStorageError {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        editing = nil
                        save()
                        dismiss()
                    }
                }
            }
            .onAppear {
                guard !loaded else { return }
                settings = model.settings
                apiKey = model.apiKey ?? ""
                loaded = true
                if signedIn { loadModels() }
            }
            // Toggles and pickers save at once; typing saves when the field is left.
            .onChange(of: settings) {
                if editing == nil { save() }
            }
            .onChange(of: editing) { _, field in
                if field == nil { save() }
            }
            // Swiping the sheet away doesn't leave the field first.
            .onDisappear { save() }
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
            .alert("Sign Out of \(settings.account.name)?", isPresented: $confirmSignOut) {
                Button("Cancel", role: .cancel) {}
                Button("Sign Out", role: .destructive) { signOut() }
            } message: {
                Text(settings.account == .chatGPT
                    ? "stupid agent stops using your ChatGPT plan on this iPhone\(Features.keyboard ? ", including in the keyboard" : "")."
                    : "stupid agent forgets its OpenRouter key on this iPhone. Delete the key at openrouter.ai/settings/keys to revoke it.")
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
            Picker("Use", selection: $settings.onDeviceModelUse) {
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

    /// Progress and controls for the background index of other apps' containers.
    @ViewBuilder private var appIndexSection: some View {
        let index = model.containerIndex
        Section {
            switch index.status {
            case .unavailable:
                Text("Not available on this device.")
                    .foregroundStyle(.secondary)
            case let .indexing(found, _, _):
                // Apps cluster in low inodes, so nearly all are found in the first moments; the rest of the scan is a
                // background sweep of empty inode space to catch any recently-installed app. Lead with the found count
                // (the value, delivered fast) and present the sweep as a secondary completeness check.
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(found) apps found")
                    if let fraction = index.fractionComplete {
                        ProgressView(value: fraction) {
                            Text("Checking for recently-installed apps…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Starting…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            case .ready:
                if let lastIndexed = index.lastIndexed {
                    Text("Last indexed \(lastIndexed.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not indexed yet.")
                        .foregroundStyle(.secondary)
                }
                Button("Reindex Apps") { index.reindex() }
            }
            if let error = index.errorMessage {
                Text(error).foregroundStyle(.red)
            }
        } header: {
            Text("App Index")
        } footer: {
            Text("The agent finds other apps by scanning once in the background; this can take a few minutes the first time. Later launches are instant and pick up newly installed apps automatically.")
        }
    }

    /// The fast model used when its field is empty.
    private var assistantModelPlaceholder: String {
        var defaults = settings
        defaults.assistantModelId = ""
        let id = defaults.resolvedAssistantModelId
        return id.isEmpty ? "the chat model" : id
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        Section {
            Picker("Provider", selection: Binding(get: { settings.account }, set: chooseAccount)) {
                ForEach(ModelAccount.allCases) { account in
                    Text(account.name).tag(account)
                }
            }
            switch settings.account {
            case .chatGPT, .openRouter:
                if signedIn {
                    LabeledContent("Signed In", value: settings.account == .chatGPT ? model.chatGPTEmail ?? "ChatGPT" : "OpenRouter")
                    Button("Sign Out", role: .destructive) { confirmSignOut = true }
                } else {
                    Button(signingIn ? "Signing In…" : settings.account == .chatGPT ? "Continue with ChatGPT" : "Sign In with OpenRouter") { signIn() }
                        .disabled(signingIn)
                }
            case .custom:
                Picker("Server", selection: Binding(get: { settings.preset }, set: choose)) {
                    ForEach(ProviderPreset.allCases) { preset in
                        Text(preset.name).tag(preset)
                    }
                }
                TextField("Base URL", text: $settings.baseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($editing, equals: .baseURL)
                    .submitLabel(.done)
                SecureField(settings.preset.needsAPIKey ? "API Key" : "API Key (optional)", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($editing, equals: .apiKey)
                    .submitLabel(.done)
            }
            if let signInError {
                Text(signInError).foregroundStyle(.red)
            }
            if let missing = missingForAccount {
                Text(missing).foregroundStyle(.secondary)
            }
        } header: {
            Text("Account")
        } footer: {
            switch settings.account {
            case .chatGPT:
                Text("Uses your ChatGPT plan's usage. Sign in with the ChatGPT account you pay for; no API key needed.")
            case .openRouter:
                Text("Uses your OpenRouter credits, with hundreds of models from every major lab. Signing in creates a key for stupid agent on your account.")
            case .custom:
                if settings.preset == .ollama || settings.preset == .lmStudio {
                    Text("On a phone, replace localhost with your computer's address on the local network.")
                } else if settings.preset == .anthropic {
                    Text("Claude through the Anthropic API, with a key from platform.claude.com. The key is stored in the Keychain on this device.")
                } else {
                    Text("Any server that speaks the OpenAI Chat Completions API. The key is stored in the Keychain on this device.")
                }
            }
        }
    }

    @ViewBuilder private var modelSection: some View {
        Section {
            if settings.account == .custom {
                TextField("Model ID", text: $settings.modelId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($editing, equals: .modelId)
                    .submitLabel(.done)
            }
            if !availableModels.isEmpty {
                Picker("Model", selection: $settings.modelId) {
                    // A model chosen before but no longer listed stays visible.
                    if !settings.modelId.isEmpty, !availableModels.contains(settings.modelId) {
                        Text(settings.modelId).tag(settings.modelId)
                    }
                    ForEach(availableModels, id: \.self) { id in
                        Text(id).tag(id)
                    }
                }
                .pickerStyle(.navigationLink)
            } else if loadingModels {
                LabeledContent("Model") { ProgressView() }
            } else if settings.account != .custom, !settings.modelId.isEmpty {
                LabeledContent("Model", value: settings.modelId)
            }
            if settings.account == .custom || modelListError != nil {
                Button(loadingModels ? "Loading Models…" : "Load Models") { loadModels() }
                    .disabled(loadingModels || !canListModels)
            }
            Toggle("Reasoning Model", isOn: $settings.reasoning)
            if settings.reasoning {
                Picker("Thinking", selection: $settings.thinkingLevel) {
                    ForEach(ThinkingLevel.allCases.filter { $0 != .off }, id: \.self) { level in
                        Text(level.rawValue.capitalized).tag(level)
                    }
                }
            }
            Toggle("Accepts Images", isOn: $settings.acceptsImages)
        } header: {
            Text("Model")
        } footer: {
            if let modelListError {
                Text(modelListError).foregroundStyle(.red)
            } else if settings.account != .custom, !signedIn {
                Text("Sign in to choose a model.")
            }
        }
    }

    /// What the account still needs before conversations can use it, if anything. Saving isn't blocked: the chat
    /// list asks to set up a model while nothing can send.
    private var missingForAccount: String? {
        guard !settings.usesOnDeviceModel else { return nil }
        let noModel = settings.modelId.trimmingCharacters(in: .whitespaces).isEmpty
        switch settings.account {
        case .chatGPT, .openRouter:
            // Signed out, the sign-in button says what's needed.
            return signedIn && noModel ? "Choose a model below." : nil
        case .custom:
            if URL(string: settings.resolvedBaseURL)?.scheme?.hasPrefix("http") != true { return "Needs the server's URL." }
            if settings.preset.needsAPIKey, apiKey.isEmpty { return "Needs an API key." }
            return noModel ? "Needs a model ID." : nil
        }
    }

    /// Whether the account in the form can send requests.
    private var signedIn: Bool {
        model.hasCredential(for: settings.account)
    }

    private var canListModels: Bool {
        settings.account == .custom ? !settings.baseURL.isEmpty : signedIn
    }

    private func chooseAccount(_ account: ModelAccount) {
        guard account != settings.account else { return }
        settings.switchAccount(to: account)
        // OpenRouter routes to a suitable model until the user picks one.
        if account == .openRouter, settings.modelId.isEmpty { settings.modelId = "openrouter/auto" }
        availableModels = []
        modelListError = nil
        signInError = nil
        if signedIn { loadModels() }
    }

    private func signIn() {
        signingIn = true
        signInError = nil
        let account = settings.account
        Task {
            defer { signingIn = false }
            do {
                switch account {
                case .chatGPT: try await model.signInWithChatGPT()
                case .openRouter: try await model.signInWithOpenRouter()
                case .custom: return
                }
                loadModels()
            } catch is CancellationError {
                // The user closed the sign-in page.
                signInLog.info("sign-in cancelled")
            } catch {
                signInLog.error("sign-in failed: \(error.localizedDescription, privacy: .public)")
                signInError = error.localizedDescription
            }
        }
    }

    private func signOut() {
        let account = settings.account
        Task {
            do {
                try await model.signOut(of: account)
                availableModels = []
            } catch {
                signInError = "Couldn't sign out: \(error.localizedDescription)"
            }
        }
    }

    /// A picked provider brings its base URL; loading saved settings doesn't go through here.
    private func choose(_ preset: ProviderPreset) {
        guard preset != settings.preset else { return }
        settings.preset = preset
        settings.baseURL = preset.baseURL
        availableModels = []
    }

    private func loadModels() {
        loadingModels = true
        modelListError = nil
        let settings = settings
        let key = apiKey
        Task {
            do {
                availableModels = try await model.modelIds(for: settings, customKey: key)
                if availableModels.isEmpty {
                    modelListError = "The server listed no models."
                } else if settings.account == .chatGPT, self.settings.account == .chatGPT, self.settings.modelId.isEmpty, let first = availableModels.first {
                    // ChatGPT lists only the plan's few models; start on one so there's nothing to fill in.
                    self.settings.modelId = first
                }
            } catch {
                modelListError = "Couldn't load models: \(error.localizedDescription)"
            }
            loadingModels = false
        }
    }

    /// Writes the form to the store and the open conversations; unchanged settings aren't written again.
    private func save() {
        guard loaded else { return }
        let key = apiKey.isEmpty ? nil : apiKey
        var current = model.settings
        current.rememberModel()
        guard settings != current || key != model.apiKey else { return }
        do {
            try model.save(settings: settings, apiKey: key)
            saveError = nil
        } catch {
            saveError = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

#endif
