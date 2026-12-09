// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import OSLog
import SwiftUI


struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var fastModel = ""
    @State private var saveError: String?
    @State private var addingAccount = false
    @State private var confirmDeleteModel = false
    @State private var confirmClearBrowser = false
    @State private var browserCleared = false
    /// The fast model saves when its field is left, so a half-typed id never reaches the Action Button.
    @FocusState private var editingFastModel: Bool

    var body: some View {
        NavigationStack {
            Form {
                accountsSection
                onDeviceSection

                Section {
                    Toggle("Ask Before Changing Files", isOn: setting(\.confirmFileChanges))
                    Toggle("Ask Before Running Code", isOn: setting(\.confirmScriptRuns))
                    Toggle("Ask Before Running Commands", isOn: setting(\.confirmCommands))
                    Toggle("Save Memories", isOn: setting(\.saveMemories))
                    NavigationLink("Memory") { MemoryView() }
                    NavigationLink("Views") { ViewsListView() }
                    NavigationLink("SSH") { SSHSettingsView() }
                    Toggle("Access Other Apps", isOn: setting(\.allowOtherApps))
                } header: {
                    Text("Workspace")
                } footer: {
                    Text("The agent works in this app's folder, which you can open in the Files app under On My iPhone → stupid agent. Code it runs on your iPhone can use anything the app can, including data you've allowed it to access. It always asks before changing its instructions, skills, commands and views, and, once a request has read the web or another computer, before saving a memory or running code.")
                    if model.settings.allowOtherApps {
                        Text("The agent can also read and write files in other apps' containers. Requires iOS 26 or later on a real device.")
                    }
                }

                if model.settings.allowOtherApps, model.containerIndex.isAvailable {
                    appIndexSection
                }

                Section {
                    Picker("Web Search", selection: setting(\.webSearchProvider)) {
                        ForEach(WebSearchProvider.allCases, id: \.self) { provider in
                            Text(provider.name).tag(provider)
                        }
                    }
                } header: {
                    Text("Tools")
                } footer: {
                    Text("The agent can search the web, read pages, run JavaScript, download files and run commands on your computers over SSH. Searches go to the provider chosen here; neither needs an API key.")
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
                        Text("Ask for reminders, events, alarms, timers and writing from the stupid agent keyboard in any app. It uses the chat model's account (\(currentAccountName)) with a fast model, which also names conversations; leave it empty for \(assistantModelPlaceholder).")
                    } else {
                        Text("The Action Button and conversation titles use the chat model's account (\(currentAccountName)) with a fast model; leave it empty for \(assistantModelPlaceholder).")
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
                        saveFastModel()
                        dismiss()
                    }
                }
            }
            .onAppear { fastModel = model.settings.assistantModelId }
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
            .sheet(isPresented: $addingAccount) {
                AddAccountView()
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
            Button("Add Account") { addingAccount = true }
        } header: {
            Text("Accounts")
        } footer: {
            Text("Choose the model from any account with the brain button in a chat.")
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
