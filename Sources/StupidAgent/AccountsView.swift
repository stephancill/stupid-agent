// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import OSLog
import StupidAgentCore
import SwiftUI

private let signInLog = Logger(subsystem: "net.stupidtech.StupidAgent", category: "signin")

/// An account in Settings: its name, and who is signed in or which server.
struct AccountRow: View {
    @Environment(AppModel.self) private var model
    let account: ModelAccount

    var body: some View {
        LabeledContent(model.settings.name(of: account), value: detail)
    }

    private var detail: String {
        switch account {
        case .chatGPT: return model.chatGPTEmail ?? "Signed In"
        case .openRouter, .openCodeGo: return "Signed In"
        case .server:
            guard let server = model.settings.server(for: account) else { return "" }
            if server.preset.needsAPIKey, !model.hasCredential(for: account) { return "Needs a Key" }
            // The name is already the host for any other server.
            return server.preset == .custom ? "" : URL(string: server.baseURL)?.host() ?? server.baseURL
        }
    }
}

// MARK: - Adding

/// Add Account: pick a provider, then sign in or enter a key. The sheet closes once the account is added.
struct AddAccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// Servers people bring a key for. OpenRouter signs in instead; OpenCode Go does both, for service account keys.
    private static let presets = ProviderPreset.allCases.filter { $0 != .openRouter && $0 != .custom }
    private static let signIns: [ModelAccount] = [.chatGPT, .openRouter, .openCodeGo]

    var body: some View {
        NavigationStack {
            List {
                let signIns = Self.signIns.filter { !model.hasCredential(for: $0) }
                Section {
                    ForEach(signIns) { account in
                        NavigationLink(model.settings.name(of: account)) { SignInAccountView(account: account, onDone: { dismiss() }) }
                    }
                } header: {
                    if !signIns.isEmpty {
                        Text("Sign In")
                    }
                }
                Section {
                    ForEach(Self.presets) { preset in
                        NavigationLink(preset.name) { AddServerView(preset: preset, onDone: { dismiss() }) }
                    }
                    NavigationLink("Other Server") { AddServerView(preset: .custom, onDone: { dismiss() }) }
                } header: {
                    Text("API Key")
                }
            }
            .navigationTitle("Add Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// Signing in to ChatGPT, OpenRouter or OpenCode Go in a web sheet.
struct SignInAccountView: View {
    @Environment(AppModel.self) private var model
    let account: ModelAccount
    let onDone: () -> Void
    @State private var signingIn = false
    @State private var error: String?
    /// OpenCode's code, to check against the one on its page.
    @State private var code: String?

    var body: some View {
        Form {
            Section {
                Button(signingIn ? "Signing In…" : buttonTitle) { signIn() }
                    .disabled(signingIn)
                if signingIn, let code {
                    LabeledContent("Code", value: code)
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            } footer: {
                Text(footer)
            }
        }
        .navigationTitle(model.settings.name(of: account))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var buttonTitle: String {
        switch account {
        case .chatGPT: "Continue with ChatGPT"
        case .openRouter: "Sign In with OpenRouter"
        default: "Sign In with OpenCode"
        }
    }

    private var footer: String {
        switch account {
        case .chatGPT:
            "Uses your ChatGPT plan's usage. Sign in with the ChatGPT account you pay for; no API key needed."
        case .openRouter:
            "Uses your OpenRouter credits, with hundreds of models from every major lab. Signing in creates a key for stupid agent on your account."
        default:
            "Uses your OpenCode Go subscription. Approve the code on OpenCode's page and choose the workspace with Go."
        }
    }

    private func signIn() {
        signingIn = true
        error = nil
        code = nil
        Task {
            defer { signingIn = false }
            do {
                switch account {
                case .chatGPT: try await model.signInWithChatGPT()
                case .openRouter: try await model.signInWithOpenRouter()
                case .openCodeGo: try await model.signInWithOpenCode { code = $0 }
                case .server: return
                }
            } catch is CancellationError {
                // The user closed the sign-in page.
                signInLog.info("sign-in cancelled")
                return
            } catch {
                signInLog.error("sign-in failed: \(error.localizedDescription, privacy: .public)")
                self.error = error.localizedDescription
                return
            }
            do {
                try await model.startOnDefaultModel(of: account)
            } catch {
                // Signed in; only the starting model couldn't be chosen, which the chat list asks for.
                signInLog.error("couldn't choose a starting model: \(error.localizedDescription, privacy: .public)")
            }
            onDone()
        }
    }
}

/// Adding a server: its URL and key, checked by listing its models before it's added.
struct AddServerView: View {
    @Environment(AppModel.self) private var model
    let preset: ProviderPreset
    let onDone: () -> Void
    @State private var baseURL: String
    @State private var apiKey = ""
    @State private var adding = false
    @State private var error: String?

    init(preset: ProviderPreset, onDone: @escaping () -> Void) {
        self.preset = preset
        self.onDone = onDone
        _baseURL = State(initialValue: preset.baseURL)
    }

    var body: some View {
        Form {
            Section {
                ServerFields(preset: preset, baseURL: $baseURL, apiKey: $apiKey)
            } footer: {
                ServerFooter(preset: preset)
            }
            Section {
                Button(adding ? "Checking…" : "Add Account") { add() }
                    .disabled(adding || baseURL.isEmpty || (preset.needsAPIKey && apiKey.isEmpty))
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(preset == .custom ? "Other Server" : preset.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        adding = true
        error = nil
        Task {
            defer { adding = false }
            do {
                try await model.addServer(preset: preset, baseURL: baseURL, apiKey: apiKey)
                onDone()
            } catch {
                self.error = "Couldn't add the account: \(error.localizedDescription)"
            }
        }
    }
}

/// A server's URL and key fields.
private struct ServerFields: View {
    let preset: ProviderPreset
    @Binding var baseURL: String
    @Binding var apiKey: String

    var body: some View {
        TextField("Base URL", text: $baseURL)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
        SecureField(preset.needsAPIKey ? "API Key" : "API Key (optional)", text: $apiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
    }
}

private struct ServerFooter: View {
    let preset: ProviderPreset

    var body: some View {
        switch preset {
        case .ollama, .lmStudio:
            Text("On a phone, replace localhost with your computer's address on the local network.")
        case .anthropic:
            Text("Claude through the Anthropic API, with a key from platform.claude.com. The key is stored in iCloud Keychain and works on your other devices.")
        case .openCodeGo:
            Text("Uses your OpenCode Go subscription, with a personal API key from opencode.ai/console/account. The key is stored in iCloud Keychain and works on your other devices.")
        default:
            Text("Any server that speaks the OpenAI Chat Completions API. The key is stored in iCloud Keychain and works on your other devices.")
        }
    }
}

// MARK: - An account's settings

/// One account: who is signed in or the server's URL and key, and signing out or removing it.
struct AccountDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let account: ModelAccount
    @State private var confirmRemove = false
    @State private var error: String?

    var body: some View {
        Form {
            switch account {
            case .chatGPT:
                Section {
                    LabeledContent("Signed In As", value: model.chatGPTEmail ?? "ChatGPT")
                } footer: {
                    Text("Uses your ChatGPT plan's usage.")
                }
            case .openRouter:
                Section {
                    LabeledContent("Signed In", value: "OpenRouter")
                } footer: {
                    Text("Uses your OpenRouter credits with the key stupid agent created when you signed in.")
                }
            case .openCodeGo:
                Section {
                    LabeledContent("Signed In", value: "OpenCode")
                } footer: {
                    Text("Uses your OpenCode Go subscription in the workspace you chose when you signed in.")
                }
            case .server:
                if let server = model.settings.server(for: account) {
                    ServerSettings(server: server, error: $error)
                }
            }
            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                }
            }
            Section {
                Button(isSignIn ? "Sign Out" : "Remove Account", role: .destructive) {
                    confirmRemove = true
                }
            }
        }
        .navigationTitle(model.settings.name(of: account))
        .navigationBarTitleDisplayMode(.inline)
        .alert(removeTitle, isPresented: $confirmRemove) {
            Button("Cancel", role: .cancel) {}
            Button(isSignIn ? "Sign Out" : "Remove", role: .destructive) { remove() }
        } message: {
            Text(removeMessage)
        }
    }

    private var isSignIn: Bool {
        if case .server = account { false } else { true }
    }

    private var removeTitle: String {
        let name = model.settings.name(of: account)
        return isSignIn ? "Sign Out of \(name)?" : "Remove \(name)?"
    }

    private var removeMessage: String {
        let models = "Its models leave the model menu."
        switch account {
        case .chatGPT:
            return "stupid agent stops using your ChatGPT plan on all your devices\(Features.keyboard ? ", including in the keyboard" : ""). \(models)"
        case .openRouter:
            return "stupid agent forgets its OpenRouter key on all your devices. Delete the key at openrouter.ai/settings/keys to revoke it. \(models)"
        case .openCodeGo:
            return "stupid agent stops using your OpenCode Go subscription on all your devices. \(models)"
        case .server:
            return "stupid agent forgets the server and its key on all your devices. \(models)"
        }
    }

    private func remove() {
        Task {
            do {
                try await model.remove(account)
                dismiss()
            } catch {
                self.error = "Couldn't remove the account: \(error.localizedDescription)"
            }
        }
    }
}

/// A server's URL and key, saved when a field is left.
private struct ServerSettings: View {
    @Environment(AppModel.self) private var model
    let server: ServerAccount
    @Binding var error: String?
    @State private var baseURL = ""
    @State private var apiKey = ""
    @State private var loaded = false
    @FocusState private var editing: Bool

    var body: some View {
        Section {
            LabeledContent("Provider", value: server.preset == .custom ? "Other Server" : server.preset.name)
            ServerFields(preset: server.preset, baseURL: $baseURL, apiKey: $apiKey)
                .focused($editing)
        } footer: {
            ServerFooter(preset: server.preset)
        }
        .onAppear {
            guard !loaded else { return }
            baseURL = server.baseURL
            apiKey = model.apiKey(server: server)
            loaded = true
        }
        .onChange(of: editing) { _, editing in
            if !editing { save() }
        }
        .onDisappear { save() }
    }

    private func save() {
        // Removing the account leaves this screen too; nothing is left to save then.
        guard loaded, model.settings.server(for: server.account) != nil else { return }
        var changed = server
        changed.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard changed != server || apiKey != model.apiKey(server: server) else { return }
        guard changed.hasValidURL else {
            error = "Enter the server's URL, starting with http:// or https://."
            return
        }
        do {
            try model.updateServer(changed, apiKey: apiKey)
            error = nil
        } catch {
            self.error = "Couldn't save: \(error.localizedDescription)"
        }
    }
}
#endif
