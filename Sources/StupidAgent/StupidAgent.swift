// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Observation
import PiAI
import PiTools
import StupidAgentCore
import StupidAgentLocalModel
import StupidAgentNative
import StupidChatKit
import SwiftUI

@main
struct StupidAgentApp: App {
    @State private var model = AppModel()
    @State private var alarms = AlarmScheduler.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ConversationsView()
                // The minimized browser, over every screen; the screens end where it starts. The chat screen is
                // full-bleed, so it's told the bar's height to keep its composer above it.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if model.webBrowser.bar.isShown {
                        BrowserBarView(host: model.webBrowser)
                    }
                }
                .environment(\.chatBottomInset, model.webBrowser.bar.isShown ? BrowserBarView.height : 0)
                .environment(model)
                // The keyboard opens the app to schedule alarms; activation also catches a request queued earlier.
                .onOpenURL { url in
                    if url == AlarmHandoff.url { Task { await alarms.runPending() } }
                    if let name = ViewHost.viewName(in: url) { model.viewHost.open(name: name) }
                    #if targetEnvironment(simulator)
                    model.webBrowser.runTestLink(url, workspace: model.workspace)
                    #endif
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { Task { await alarms.runPending() } }
                }
                .alert("Alarms", isPresented: Binding(get: { alarms.outcome != nil }, set: { if !$0 { alarms.outcome = nil } })) {
                    Button("OK") {}
                } message: {
                    Text(alarms.outcome ?? "")
                }
        }
    }
}

/// App-wide state: the model settings, the workspace and the conversation list.
@MainActor @Observable
final class AppModel {
    private(set) var settings: ModelSettings
    /// The custom account's pasted key.
    private(set) var apiKey: String?
    /// Who is signed in to ChatGPT (their email), when someone is.
    private(set) var chatGPTSignedIn = false
    private(set) var chatGPTEmail: String?
    private(set) var openRouterSignedIn = false
    /// Each request's key or token, refreshed as needed.
    let credentials: Credentials
    private(set) var conversations: [ConversationSummary]
    let workspace: Workspace
    let store: ConversationStore
    /// The background index of other apps' containers, and the access object the agent sessions read.
    let containerIndex = ContainerIndex()
    private var containers: SandboxContainers { containerIndex.access }
    /// Shared with the keyboard through the App Group.
    private let settingsStore: SettingsStore
    /// Why settings saved by an earlier version couldn't move to the shared store, shown in Settings.
    private(set) var settingsStorageError: String?
    /// Open sessions, so a running conversation keeps going while the user looks elsewhere.
    private var sessions: [UUID: AgentSession] = [:]
    /// The NativeScript runtime behind the ios tool and saved script tools, shared by every conversation.
    private let scriptRuntime: NativeScriptRuntime
    /// Shows saved views, for the agent's show_view, chat cards and Settings → Views.
    let viewHost: ViewHost
    /// The in-app browser the agent drives, shared by every conversation so logins and the open page carry over.
    let webBrowser = BrowserHost()
    /// The downloadable on-device model, for conversations and the Action Button.
    let onDeviceModel = OnDeviceModelStore()

    init() {
        Connectivity.start()
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        workspace = Workspace(root: documents)
        scriptRuntime = NativeScriptRuntime(workspace: documents)
        viewHost = ViewHost(runtime: scriptRuntime, workspace: Workspace(root: documents))
        // A show_view card in the chat links to stupidagent://view/<name>; the chat kit hands app links here.
        let viewHost = viewHost
        ChatKit.openAppLink = { url, _ in
            guard let name = ViewHost.viewName(in: url) else { return false }
            MainActor.assumeIsolated { viewHost.open(name: name) }
            return true
        }
        store = ConversationStore.appDefault()
        do {
            settingsStore = try SettingsStore.shared()
        } catch {
            fatalError(error.localizedDescription)
        }
        do {
            try settingsStore.migrate()
        } catch {
            settingsStorageError = "Couldn't move saved settings to the keyboard's shared storage: \(error.localizedDescription)"
        }
        settings = settingsStore.load()
        credentials = Credentials(store: settingsStore)
        conversations = store.list()
        reloadCredentials()
        seedWorkspace(documents)
        seedAgentFiles(documents)
        // Index other apps' containers in the background so the list is ready (and up to date) when the agent asks.
        if settings.allowOtherApps { containerIndex.start() }
    }

    /// Whether the account can list and run its models: signed in, or a server (and key) set.
    var isConfiguredOnline: Bool {
        settings.isComplete(hasCredential: hasCredential(for: settings.account))
    }

    var isConfigured: Bool {
        settings.canSend(hasCredential: hasCredential(for: settings.account), onDeviceModelDownloaded: onDeviceModel.state == .ready)
    }

    func hasCredential(for account: ModelAccount) -> Bool {
        switch account {
        case .chatGPT: chatGPTSignedIn
        case .openRouter: openRouterSignedIn
        case .custom: !(apiKey ?? "").isEmpty
        }
    }

    private func reloadCredentials() {
        apiKey = settingsStore.apiKey()
        let tokens = settingsStore.chatGPTTokens()
        chatGPTSignedIn = tokens != nil
        chatGPTEmail = tokens?.email
        openRouterSignedIn = settingsStore.hasCredential(for: .openRouter)
    }

    /// Saves the settings and, for the custom account, its key.
    func save(settings: ModelSettings, apiKey: String?) throws {
        var settings = settings
        settings.rememberModel()
        // The key first: if it can't be stored, nothing changes.
        try settingsStore.setAPIKey(apiKey)
        try settingsStore.save(settings)
        self.settings = settings
        self.apiKey = apiKey
        for session in sessions.values {
            session.update(settings: settings)
        }
        // Begin indexing the first time the user turns the feature on.
        if settings.allowOtherApps { containerIndex.start() }
    }

    /// Switches every conversation to a model, as the composer's model menu does.
    func selectModel(_ modelId: String) throws {
        var settings = settings
        settings.select(modelId: modelId)
        try save(settings: settings, apiKey: apiKey)
    }

    // MARK: Accounts

    private let browser = BrowserSignIn()

    /// Signs in with ChatGPT in a web sheet, registering this install the first time.
    func signInWithChatGPT() async throws {
        let server = try await LoopbackServer.start(hosts: ["127.0.0.1"], port: ChatGPTAuth.defaultPort, path: ChatGPTAuth.callbackPath)
        let attempt = ChatGPTAuth.start(
            port: server.port, clientID: settingsStore.chatGPTClientID(), hostID: settingsStore.chatGPTHostID(), loginHint: chatGPTEmail)
        let callback = try await browser.run(url: attempt.url, server: server)
        let (code, clientID) = try ChatGPTAuth.parseCallback(callback, attempt: attempt)
        let tokens = try await ChatGPTAuth.exchange(code: code, clientID: clientID, attempt: attempt)
        try settingsStore.setChatGPTTokens(tokens)
        reloadCredentials()
    }

    /// Signs in to OpenRouter in a web sheet and keeps the key it issues.
    func signInWithOpenRouter() async throws {
        // `localhost` may resolve to either loopback address in the browser.
        let server = try await LoopbackServer.start(hosts: ["127.0.0.1", "::1"], port: OpenRouterAuth.defaultPort, path: OpenRouterAuth.callbackPath)
        let attempt = OpenRouterAuth.start(port: server.port)
        let callback = try await browser.run(url: attempt.url, server: server)
        let code = try OpenRouterAuth.parseCallback(callback, attempt: attempt)
        let key = try await OpenRouterAuth.exchange(code: code, attempt: attempt)
        try settingsStore.setOpenRouterKey(key)
        reloadCredentials()
    }

    /// Signs out: ChatGPT's session is revoked at OpenAI first; OpenRouter's key stays valid until the user deletes it
    /// at openrouter.ai/settings/keys, since the key can't revoke itself.
    func signOut(of account: ModelAccount) async throws {
        switch account {
        case .chatGPT:
            if let tokens = settingsStore.chatGPTTokens() {
                try await ChatGPTAuth.revoke(tokens)
            }
            try settingsStore.setChatGPTTokens(nil)
        case .openRouter:
            try settingsStore.setOpenRouterKey(nil)
        case .custom:
            try settingsStore.setAPIKey(nil)
        }
        reloadCredentials()
    }

    /// The models an account offers, listed with its current credential. `custom` lists the given server with the
    /// given key, as typed in Settings before saving.
    func modelIds(for settings: ModelSettings, customKey: String? = nil) async throws -> [String] {
        let bearer = settings.account == .custom ? customKey ?? apiKey : try await credentials.bearer(for: settings.account)
        return try await fetchModelIds(settings: settings, bearer: bearer)
    }

    func newConversation() -> UUID {
        let conversation = Conversation()
        sessions[conversation.id] = makeSession(conversation)
        return conversation.id
    }

    func session(for id: UUID) -> AgentSession? {
        if let session = sessions[id] { return session }
        guard let conversation = try? store.load(id) else { return nil }
        let session = makeSession(conversation)
        sessions[id] = session
        return session
    }

    func refresh() {
        conversations = store.list()
    }

    func delete(_ id: UUID) {
        sessions[id]?.stop()
        sessions[id] = nil
        try? store.delete(id)
        refresh()
    }

    private func makeSession(_ conversation: Conversation) -> AgentSession {
        let settingsStore = settingsStore
        return AgentSession(
            conversation: conversation, settings: settings, workspace: workspace, store: store,
            containers: containers, scriptRuntime: scriptRuntime, viewPresenter: viewHost, browser: webBrowser,
            // The account and the on-device setting are read per request, so a session follows Settings and the
            // connection as they change.
            streamFunction: OnDevice.streamFunction(
                online: authorizing(credentials: credentials, account: { settingsStore.load().account }),
                useOnDevice: { OnDevice.routes(settingsStore.load()) }
            ),
            // The runner generates on its own thread, which the agent's abort doesn't reach.
            onStop: { LlamaRunner.shared.cancel() })
    }

    /// A first file, so the workspace folder shows in the Files app and the agent has something to read.
    private func seedWorkspace(_ documents: URL) {
        let marker = "workspaceSeeded"
        guard !UserDefaults.standard.bool(forKey: marker) else { return }
        let welcome = documents.appendingPathComponent("Welcome.md")
        let text = """
        # Welcome

        This folder is the agent's workspace. The agent can read, create and edit files here, and you can see \
        them in the Files app under On My iPhone → stupid agent.
        """
        try? Data(text.utf8).write(to: welcome, options: .withoutOverwriting)
        UserDefaults.standard.set(true, forKey: marker)
    }

    /// The instructions file and memory folder, once per install (including installs from before they existed), so
    /// the user finds AGENTS.md in Files. Never overwrites: the user or the agent may have changed them.
    private func seedAgentFiles(_ documents: URL) {
        let marker = "agentFilesSeeded"
        guard !UserDefaults.standard.bool(forKey: marker) else { return }
        try? FileManager.default.createDirectory(
            at: documents.appendingPathComponent(AgentFiles.memoryDirectory), withIntermediateDirectories: true)
        try? Data(AgentFiles.starterInstructions.utf8)
            .write(to: documents.appendingPathComponent(AgentFiles.instructions), options: .withoutOverwriting)
        UserDefaults.standard.set(true, forKey: marker)
    }
}

#endif
