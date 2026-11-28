// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Observation
import PiTools
import StupidAgentCore
import StupidAgentNative
import SwiftUI

@main
struct StupidAgentApp: App {
    @State private var model = AppModel()
    @State private var alarms = AlarmScheduler()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ConversationsView()
                .environment(model)
                // The keyboard opens the app to schedule alarms; activation also catches a request queued earlier.
                .onOpenURL { url in
                    if url == AlarmHandoff.url { Task { await alarms.runPending() } }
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
    private(set) var apiKey: String?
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

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        workspace = Workspace(root: documents)
        scriptRuntime = NativeScriptRuntime(workspace: documents)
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
        apiKey = settingsStore.apiKey()
        conversations = store.list()
        seedWorkspace(documents)
        seedAgentFiles(documents)
        // Index other apps' containers in the background so the list is ready (and up to date) when the agent asks.
        if settings.allowOtherApps { containerIndex.start() }
    }

    var isConfigured: Bool { settings.isComplete(apiKey: apiKey) }

    func save(settings: ModelSettings, apiKey: String?) throws {
        var settings = settings
        settings.rememberModel()
        // The key first: if it can't be stored, nothing changes.
        try settingsStore.setAPIKey(apiKey)
        try settingsStore.save(settings)
        self.settings = settings
        self.apiKey = apiKey
        for session in sessions.values {
            session.update(settings: settings, apiKey: apiKey)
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
        AgentSession(
            conversation: conversation, settings: settings, apiKey: apiKey, workspace: workspace, store: store,
            containers: containers, scriptRuntime: scriptRuntime)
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
