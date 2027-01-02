// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Observation
import OSLog
import PiAI
import PiTools
import StupidAgentCore
import StupidAgentLinux
import StupidAgentLocalModel
import StupidAgentNative
import StupidAgentSSH
import StupidChatKit
import SwiftUI

@main
struct StupidAgentApp: App {
    @State private var model: AppModel
    @State private var alarms = AlarmScheduler.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Before the model makes any prompt or tool, which name the device.
        ThisDevice.name = deviceName
        _model = State(initialValue: AppModel())
    }

    var body: some Scene {
        WindowGroup {
            ConversationsView()
                // The minimized browser of the chat on screen.
                .overlay { BrowserIconView(host: model.webBrowser) }
                .environment(model)
                // The keyboard opens the app to schedule alarms; activation also catches a request queued earlier.
                .onOpenURL { url in
                    if url == AlarmHandoff.url { Task { await alarms.runPending() } }
                    if let name = ViewHost.viewName(in: url) { model.viewHost.open(name: name) }
                    #if targetEnvironment(simulator)
                    model.webBrowser.runTestLink(url, workspace: model.workspace)
                    model.viewHost.runTestLink(url)
                    #endif
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    model.backgroundRuns.sceneChanged(to: phase)
                    // The agent or the Files app may have changed a widget; the Home Screen shows next.
                    if phase != .inactive { model.widgetHost.sync() }
                    guard phase == .active else { return }
                    model.refreshAccounts()
                    Task { await alarms.runPending() }
                }
                .alert("Alarms", isPresented: Binding(get: { alarms.outcome != nil }, set: { if !$0 { alarms.outcome = nil } })) {
                    Button("OK") {}
                } message: {
                    Text(alarms.outcome ?? "")
                }
        }
    }
}

private let modelsLog = Logger(subsystem: "net.stupidtech.StupidAgent", category: "models")

/// App-wide state: the model settings, the workspace and the conversation list.
@MainActor @Observable
final class AppModel {
    /// The saved settings. Their model is the one new chats start with; an open chat's is in its session's settings.
    private(set) var settings: ModelSettings
    /// The servers with a saved key, by id.
    private(set) var serversWithKeys: Set<String> = []
    /// Who is signed in to ChatGPT (their email), when someone is.
    private(set) var chatGPTSignedIn = false
    private(set) var chatGPTEmail: String?
    private(set) var openRouterSignedIn = false
    private(set) var openCodeSignedIn = false
    /// Each request's key or token, refreshed as needed.
    let credentials: Credentials
    private(set) var conversations: [ConversationSummary]
    let workspace: Workspace
    let store: ConversationStore

    /// Shared with the keyboard through the App Group.
    private let settingsStore: SettingsStore
    /// Why settings saved by an earlier version couldn't move to the shared store, shown in Settings.
    private(set) var settingsStorageError: String?
    /// Why the accounts couldn't be read or synced, when they couldn't.
    private(set) var accountsError: String?
    /// Open sessions, so a running conversation keeps going while the user looks elsewhere.
    private var sessions: [UUID: AgentSession] = [:]
    /// The NativeScript runtime behind the ios tool and saved script tools, shared by every conversation.
    private let scriptRuntime: NativeScriptRuntime
    /// Shows saved views, for the agent's show_view, chat cards and Settings → Views.
    let viewHost: ViewHost
    /// Runs the Home Screen widgets in `widgets/`, for the agent's previews and Settings → Widgets.
    let widgetHost: WidgetHost
    /// The in-app browser the agent drives: every conversation has its own tabs, and they share logins.
    let webBrowser: BrowserHost
    /// Keeps runs going when the user switches apps, and retries one that was cut off.
    let backgroundRuns = BackgroundRuns()
    /// The downloadable on-device model, for conversations and the Action Button.
    let onDeviceModel = OnDeviceModelStore()
    /// The stupid projects instances the user connected.
    let projects = ProjectsStore()
    /// A tapped link to an agent that the chat on screen started, until it's opened.
    var openedSubagentLink: URL?
    /// Chats moved out of the list, here and on connections. Kept on this iPhone: connections don't hear of it.
    private(set) var archived: ArchivedChats = AppModel.loadArchived()

    private static let archivedKey = "archivedChats"

    private static func loadArchived() -> ArchivedChats {
        guard let data = UserDefaults.standard.data(forKey: archivedKey) else { return ArchivedChats() }
        do {
            return try JSONDecoder().decode(ArchivedChats.self, from: data)
        } catch {
            fatalError("Couldn't read the archived chats: \(error)")
        }
    }

    /// The chats here and on connections that aren't archived, or the archived ones.
    func chatItems(
        query: String = "",
        inArchive: Bool = false,
        sort: ([ChatListItem]) -> [ChatListItem] = { $0.sorted { $0.updatedAt > $1.updatedAt } }
    ) -> [ChatListItem] {
        chatListItems(
            conversations: conversations,
            connections: projects.connections.map { connection in
                (connection.sessions.map { RemoteChat(connectionId: connection.id, connectionName: connection.info.displayName, session: $0) }, connection.moreSessions != nil)
            },
            query: query,
            archived: archived,
            inArchive: inArchive,
            sort: sort
        )
    }

    /// When the user last read each chat, here and on connections. Reads of chats on connections sync to the user's
    /// other devices through iCloud key-value storage.
    private(set) var readChats: ReadChats = AppModel.loadReadChats()

    private static let readChatsKey = "readChats"
    private var readChatsObserver: NSObjectProtocol?

    private static func loadReadChats() -> ReadChats {
        // From the first launch that keeps them, so the chats from before don't all arrive unread.
        do {
            guard let data = UserDefaults.standard.data(forKey: readChatsKey) else {
                let readChats = ReadChats()
                UserDefaults.standard.set(try JSONEncoder().encode(readChats), forKey: readChatsKey)
                return readChats
            }
            return try JSONDecoder().decode(ReadChats.self, from: data)
        } catch {
            fatalError("Couldn't read which chats were read: \(error)")
        }
    }

    /// Whether the chat changed since the user last had it open.
    func isUnread(_ item: ChatListItem) -> Bool { readChats.isUnread(item) }

    /// Marks the chat read as it is now.
    func markRead(_ item: ChatListItem) {
        readChats.read(item)
        saveReadChats()
    }

    /// Marks read a chat the list hasn't shown yet, such as one just started on a connection.
    func markRead(id: String) {
        readChats.read(id: id)
        saveReadChats()
    }

    private func saveReadChats() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(readChats), forKey: Self.readChatsKey)
            let cloud = NSUbiquitousKeyValueStore.default
            let synced = readChats.synced()
            guard synced != syncedReadChats(in: cloud) else { return }
            cloud.set(try JSONEncoder().encode(synced), forKey: Self.readChatsKey)
        } catch {
            fatalError("Couldn't save which chats were read: \(error)")
        }
    }

    private func syncedReadChats(in cloud: NSUbiquitousKeyValueStore) -> [String: Date] {
        guard let data = cloud.data(forKey: Self.readChatsKey) else { return [:] }
        do {
            return try JSONDecoder().decode([String: Date].self, from: data)
        } catch {
            fatalError("Couldn't read which chats were read on your other devices: \(error)")
        }
    }

    /// Takes the reads from the user's other devices, now and as they come, and gives them this one's.
    private func syncReadChats() {
        let cloud = NSUbiquitousKeyValueStore.default
        readChatsObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.mergeSyncedReadChats() }
        }
        cloud.synchronize()
        mergeSyncedReadChats()
    }

    private func mergeSyncedReadChats() {
        var merged = readChats
        merged.merge(syncedReadChats(in: .default))
        if merged != readChats { readChats = merged }
        saveReadChats()
    }

    func archive(_ item: ChatListItem) {
        archived.archive(item)
        saveArchived()
    }

    func unarchive(_ item: ChatListItem) {
        archived.unarchive(id: item.id)
        saveArchived()
    }

    private func saveArchived() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(archived), forKey: Self.archivedKey)
        } catch {
            fatalError("Couldn't save the archived chats: \(error)")
        }
    }

    init() {
        Connectivity.start()
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        workspace = Workspace(root: documents)
        // Scripts reach SSH, downloads and the shell through host.call; the shell they get runs built-in programs only.
        let hostFunctions = scriptHostFunctions(shell: ShellHost(
            workspace: Workspace(root: documents), remote: CitadelRemoteShell(), runtime: nil, secrets: .standard))
        scriptRuntime = NativeScriptRuntime(
            workspace: documents,
            functions: hostFunctions.merging(nativeBridgeHostFunctions()) { _, new in new })
        webBrowser = BrowserHost(workspace: Workspace(root: documents))
        viewHost = ViewHost(runtime: scriptRuntime, workspace: Workspace(root: documents))
        widgetHost = WidgetHost(workspace: Workspace(root: documents))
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
        do {
            settings = try Self.syncedSettings(settingsStore)
        } catch {
            settings = settingsStore.load()
            accountsError = "Couldn't read your saved accounts: \(error.localizedDescription)"
        }
        credentials = Credentials(store: settingsStore)
        conversations = store.list()
        syncReadChats()
        // Chats here never miss an update: each adapter writes the whole session as its chat opens. Without this, closing
        // one chat (a fork, a subagent's) makes the kit take the open one's stored messages for outdated, and its next
        // message shows alone.
        ChatKit.store.setFollowed(true, accountId: AgentChatView.accountId)
        // A show_view card links to stupidagent://view/<name>, and a step that started an agent on a connection to the
        // agent's chat; the chat kit hands app links here.
        let viewHost = viewHost
        ChatKit.openAppLink = { [weak self] url, _ in
            if RemoteChatRoute.isSubagentLink(url) {
                MainActor.assumeIsolated { self?.openedSubagentLink = url }
                return true
            }
            guard let name = ViewHost.viewName(in: url) else { return false }
            MainActor.assumeIsolated { viewHost.open(name: name) }
            return true
        }
        // The view the agent opened to try closes when it's done, so its timers stop.
        let webBrowser = webBrowser
        backgroundRuns.onAllEnded = {
            viewHost.agentFinished()
            webBrowser.agentFinished()
        }
        reloadCredentials()
        seedWorkspace(documents)
        seedAgentFiles(documents)
        // What the model supports may have been set by hand before it was detected, or changed since.
        if isConfiguredOnline, !settings.usesOnDeviceModel {
            let current = settings.currentChoice
            Task { await refreshCapabilities(of: current) }
        }
    }

    /// Whether the account can list and run its models: signed in, or a server (and key) set.
    var isConfiguredOnline: Bool {
        settings.isComplete(hasCredential: hasCredential(for: settings.account))
    }

    var isConfigured: Bool {
        settings.canSend(hasCredential: hasCredential(for: settings.account), onDeviceModelDownloaded: onDeviceModel.state == .ready)
    }

    /// Whether nothing can answer until the user adds an account.
    var needsAccount: Bool { !isConfigured && !accounts.contains(where: isUsable) }

    func hasCredential(for account: ModelAccount) -> Bool {
        switch account {
        case .chatGPT: chatGPTSignedIn
        case .openRouter: openRouterSignedIn
        case .openCodeGo: openCodeSignedIn
        case let .server(id): serversWithKeys.contains(id)
        }
    }

    /// The accounts models can come from: ChatGPT, OpenRouter and OpenCode Go while signed in, and every server added.
    var accounts: [ModelAccount] {
        (chatGPTSignedIn ? [.chatGPT] : []) + (openRouterSignedIn ? [.openRouter] : []) + (openCodeSignedIn ? [.openCodeGo] : [])
            + settings.servers.map(\.account)
    }

    /// Whether an account can list and run models: signed in, or a server with its key when it needs one.
    func isUsable(_ account: ModelAccount) -> Bool {
        switch account {
        case .chatGPT, .openRouter, .openCodeGo: return hasCredential(for: account)
        case .server:
            guard let server = settings.server(for: account) else { return false }
            return server.hasValidURL && (!server.preset.needsAPIKey || hasCredential(for: account))
        }
    }

    private func reloadCredentials() {
        serversWithKeys = Set(settings.servers.map(\.id).filter { settingsStore.hasCredential(for: .server($0)) })
        let tokens = settingsStore.chatGPTTokens()
        chatGPTSignedIn = tokens != nil
        chatGPTEmail = tokens?.email
        openRouterSignedIn = settingsStore.hasCredential(for: .openRouter)
        openCodeSignedIn = settingsStore.hasCredential(for: .openCodeGo)
    }

    /// The settings with the synced servers, once what earlier builds kept on this device only is synced too.
    private static func syncedSettings(_ store: SettingsStore) throws -> ModelSettings {
        try store.syncSecrets()
        // The simulator's builds have no Keychain access.
        if !SettingsStore.isSimulator { try SSHIdentity.syncKey() }
        return try store.refreshServers()
    }

    /// Brings accounts and connections up to date with changes made on the user's other devices.
    func refreshAccounts() {
        projects.refreshConnections()
        do {
            let refreshed = try Self.syncedSettings(settingsStore)
            for server in refreshed.servers where !settings.servers.contains(server) { listedModels[server.account] = nil }
            let removed = Set(settings.servers.map(\.account)).subtracting(refreshed.servers.map(\.account))
            if refreshed != settings { apply(refreshed) }
            for session in sessions.values where removed.contains(session.settings.account) && !session.settings.usesOnDeviceModel {
                session.use(nil, settings: refreshed)
            }
            accountsError = nil
        } catch {
            accountsError = "Couldn't read your saved accounts: \(error.localizedDescription)"
        }
        reloadCredentials()
    }

    /// Saves the settings and applies them to the open conversations, which keep their own models.
    func save(settings: ModelSettings) throws {
        guard settings != self.settings else { return }
        try settingsStore.save(settings)
        apply(settings)
    }

    private func apply(_ settings: ModelSettings) {
        self.settings = settings
        for session in sessions.values {
            session.update(settings: settings)
        }
    }

    /// Changes the saved settings, starting from what's saved now.
    func update(_ change: (inout ModelSettings) -> Void) throws {
        var settings = settings
        change(&settings)
        try save(settings: settings)
    }

    /// Switches a chat to a model, and new chats with it. Other chats keep theirs.
    func selectModel(_ choice: ModelChoice, in session: AgentSession? = nil) throws {
        try update { $0.select(choice) }
        useChosenModel(in: session)
    }

    private func useChosenModel(in session: AgentSession?) {
        guard let session else { return }
        session.use(ChatModel(choice: settings.currentChoice, thinkingLevel: session.settings.thinkingLevel), settings: settings)
    }

    /// Changes how hard a chat's model thinks, and new chats' with it.
    func setThinkingLevel(_ level: ThinkingLevel, in session: AgentSession) throws {
        try update { $0.thinkingLevel = level }
        session.use(ChatModel(choice: session.settings.currentChoice, thinkingLevel: level), settings: settings)
    }

    /// Switches to a model from the chat's menu with what it was found to support then, and checks again in the
    /// background: the model may have changed, or been chosen before abilities were detected.
    func selectRecentModel(_ choice: ModelChoice, in session: AgentSession) throws {
        try selectModel(choice, in: session)
        guard !OnDeviceModel.isOnDevice(choice.modelId) else { return }
        Task { await refreshCapabilities(of: choice) }
    }

    func selectOnDeviceModel(in session: AgentSession? = nil) throws {
        try update { $0.selectOnDeviceModel() }
        useChosenModel(in: session)
    }

    // MARK: Models

    /// Each account's model list, kept for this launch.
    private var listedModels: [ModelAccount: [ListedModel]] = [:]
    private let catalogStore = ModelCatalogStore.appDefault()

    /// The models an account offers, from the list fetched earlier this launch unless `reload`.
    func models(on account: ModelAccount, reload: Bool = false) async throws -> [ListedModel] {
        if !reload, let listed = listedModels[account] { return listed }
        let bearer = try await credentials.bearer(for: account)
        let listed = try await fetchModels(settings: settings, account: account, bearer: bearer)
        listedModels[account] = listed
        return listed
    }

    /// models.dev's catalog, for models whose list doesn't say what they support.
    func modelCatalog() async throws -> ModelCatalog {
        try await catalogStore.catalog()
    }

    /// A listed model with what it supports: from the list where it says, else from models.dev. The catalog is only
    /// fetched when the list doesn't say.
    func choice(for listed: ListedModel, on account: ModelAccount) async throws -> ModelChoice {
        guard listed.reasoning == nil || listed.acceptsImages == nil || listed.contextWindow == nil else { return listed.choice(on: account, catalog: nil) }
        let catalog = try await modelCatalog()
        let entry = catalog.entry(provider: ModelCatalog.provider(for: account, settings: settings), modelId: listed.id)
        return listed.choice(on: account, catalog: entry)
    }

    /// Detects what a model supports again and saves it. Failures leave what was saved: it was detected (or set)
    /// before, and requests still work with it.
    private func refreshCapabilities(of choice: ModelChoice) async {
        do {
            let listed = try await models(on: choice.account).first { $0.id == choice.modelId } ?? ListedModel(id: choice.modelId)
            let detected = try await self.choice(for: listed, on: choice.account)
            guard detected != choice else { return }
            try update { $0.update(capabilitiesOf: detected) }
        } catch {
            modelsLog.error("couldn't detect what \(choice.modelId, privacy: .public) supports: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// After signing in: when no model can be used yet, start on the account's usual one (OpenRouter's router, the
    /// first of the few on the ChatGPT plan) so there's nothing to choose. Servers list too many models to guess.
    func startOnDefaultModel(of account: ModelAccount) async throws {
        guard !isConfiguredOnline, !settings.usesOnDeviceModel else { return }
        let listed = try await models(on: account, reload: true)
        let pick: ListedModel? = switch account {
        case .openRouter: listed.first { $0.id == "openrouter/auto" } ?? ListedModel(id: "openrouter/auto")
        case .chatGPT: listed.first
        case .openCodeGo, .server: nil
        }
        guard let pick else { return }
        try selectModel(try await choice(for: pick, on: account))
    }

    // MARK: Servers

    /// Adds a server after listing its models with the key, so a wrong URL or key fails here rather than in a chat.
    @discardableResult
    func addServer(preset: ProviderPreset, baseURL: String, apiKey: String) async throws -> ServerAccount {
        let server = ServerAccount(preset: preset, baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        guard server.hasValidURL else { throw AssistantError("Enter the server's URL, starting with http:// or https://.") }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.needsAPIKey, key.isEmpty { throw AssistantError("Enter an API key.") }
        var trial = settings
        trial.servers.append(server)
        listedModels[server.account] = try await fetchModels(settings: trial, account: server.account, bearer: key.isEmpty ? nil : key)
        // The key first: if it can't be stored, the server isn't added.
        try settingsStore.setAPIKey(key.isEmpty ? nil : key, server: server.id)
        try update { $0.servers.append(server) }
        reloadCredentials()
        return server
    }

    /// Changes a server's URL or key; the next request uses them.
    func updateServer(_ server: ServerAccount, apiKey: String?) throws {
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        try settingsStore.setAPIKey(key?.isEmpty == false ? key : nil, server: server.id)
        try update { settings in
            settings.servers = settings.servers.map { $0.id == server.id ? server : $0 }
        }
        listedModels[server.account] = nil
        reloadCredentials()
    }

    /// The key saved for a server, for its settings.
    func apiKey(server: ServerAccount) -> String {
        settingsStore.apiKey(server: server.id) ?? ""
    }

    /// Signs out of ChatGPT or OpenRouter, or removes a server and its key. Its models leave the menu, and chats on them
    /// go to the model new chats use.
    func remove(_ account: ModelAccount) async throws {
        try await signOut(of: account)
        try update { $0.remove(account: account) }
        for session in sessions.values where session.settings.account == account && !session.settings.usesOnDeviceModel {
            session.use(nil, settings: settings)
        }
        listedModels[account] = nil
        reloadCredentials()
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

    /// Signs in to OpenCode's console with a device code: the console's page opens in a web sheet with the code filled
    /// in, and the sheet closes once the user approves it there. `showCode` gets the code to check against the page's.
    func signInWithOpenCode(showCode: @MainActor (String) -> Void) async throws {
        let authorization = try await OpenCodeAuth.start()
        showCode(authorization.userCode)
        let tokens = try await browser.run(url: authorization.verificationURL) {
            try await OpenCodeAuth.poll(authorization)
        }
        try settingsStore.setOpenCodeTokens(tokens)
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
        case .openCodeGo:
            try settingsStore.setOpenCodeTokens(nil)
        case let .server(id):
            try settingsStore.setAPIKey(nil, server: id)
        }
        reloadCredentials()
    }

    func newConversation() -> UUID {
        let conversation = Conversation(model: settings.chatModel)
        sessions[conversation.id] = makeSession(conversation)
        return conversation.id
    }

    /// Starts a chat with another's history up to one of its messages, which it sends with the new text instead.
    func fork(_ session: AgentSession, at entryId: String, text: String) throws -> UUID {
        let (conversation, forkedId) = try session.fork(at: entryId)
        let fork = makeSession(conversation)
        try fork.edit(forkedId, text: text)
        sessions[conversation.id] = fork
        return conversation.id
    }

    func session(for id: UUID) -> AgentSession? {
        if let session = sessions[id] { return session }
        guard var conversation = try? store.load(id) else { return nil }
        if conversation.model == nil { conversation.model = settings.olderChatsModel }
        // Its account may have been removed since: it goes to the model new chats use.
        if let choice = conversation.model?.choice, !OnDeviceModel.isOnDevice(choice.modelId), !accounts.contains(choice.account) {
            conversation.model = nil
        }
        let session = makeSession(conversation)
        sessions[id] = session
        return session
    }

    /// The session of a chat opened since launch; only those can be working.
    func openSession(for id: UUID) -> AgentSession? { sessions[id] }

    func refresh() {
        conversations = store.list()
    }

    func delete(_ id: UUID) {
        let subagents = session(for: id)?.subagents ?? []
        sessions[id]?.discard()
        sessions[id] = nil
        webBrowser.close(conversation: id)
        try? store.delete(id)
        try? FileManager.default.removeItem(at: AgentChatAdapter.toolImagesFolder(conversation: id))
        for subagent in subagents {
            try? FileManager.default.removeItem(at: AgentChatAdapter.toolImagesFolder(conversation: subagent.id))
        }
        archived.unarchive(id: id.uuidString)
        saveArchived()
        readChats.forget(id: id.uuidString)
        saveReadChats()
        refresh()
    }

    private func makeSession(_ conversation: Conversation) -> AgentSession {
        let requestSettings = SessionSettings()
        let session = AgentSession(
            conversation: conversation, settings: settings, workspace: workspace, store: store,
            scriptRuntime: scriptRuntime, viewPresenter: viewHost, widgetPreviewer: widgetHost, browser: webBrowser.driver(for: conversation.id),
            remoteShell: CitadelRemoteShell(),
            linux: LinuxHost.machine(workspace: workspace.root),
            secrets: .standard,
            // Reminders, the calendar and alarms, as the Action Button's assistant has them.
            deviceActions: DeviceActions(insert: nil, alarms: { request in try await AlarmScheduler.shared.runNow(request) }),
            // Sessions on the connections in Settings → Connections.
            connections: projects.directory,
            chats: self,
            // The account and the on-device setting are read per request, so a session follows its model, Settings and
            // the connection as they change.
            requestSettings: requestSettings,
            streamFunction: OnDevice.streamFunction(
                online: authorizing(credentials: credentials, account: { requestSettings.value.account }),
                useOnDevice: { OnDevice.routes(requestSettings.value) }
            ),
            // A review model can be on another account than the chat's.
            accountStreamFunction: { [credentials] account in authorizing(credentials: credentials, account: { account }) },
            // The runner generates on its own thread, which the agent's abort doesn't reach.
            onStop: { LlamaRunner.shared.cancel() })
        backgroundRuns.observe(session, id: conversation.id)
        return session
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

/// This iPhone's chats as the agent's `chats` tool sees them.
extension AppModel: ChatDirectory {
    var savedChats: [ConversationSummary] {
        store.list().filter { !archived.contains(.conversation($0)) }
    }

    func openChat(_ id: UUID) -> AgentSession? { openSession(for: id) }

    func chat(_ id: UUID) -> AgentSession? { session(for: id) }

    func newChat() throws -> AgentSession {
        guard isConfigured, let session = session(for: newConversation()) else {
            throw AssistantError("No model is set up for new chats. The user can choose one in Settings.")
        }
        return session
    }

    func chatStarted() { refresh() }
}

#endif
