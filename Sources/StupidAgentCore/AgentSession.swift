import Foundation
import Observation
import PiAgent
import PiJavaScript
import PiAI
import PiTools
import Synchronization

/// What a session's run is doing, for the app to keep it going in the background.
public enum RunActivity: Sendable, Equatable {
    case started
    /// The run streamed text or a tool call finished.
    case progressed
    /// `failed` when the response failed and can be retried.
    case ended(failed: Bool)
}

/// A session's settings for its stream function, which reads them per request and off the main actor.
public final class SessionSettings: Sendable {
    private let settings = Mutex(ModelSettings())

    public init() {}

    public internal(set) var value: ModelSettings {
        get { settings.withLock { $0 } }
        set { settings.withLock { $0 = newValue } }
    }
}

/// A conversation with the agent: its transcript, the run in progress, and the review of what the agent does.
@MainActor @Observable
public final class AgentSession {
    public private(set) var conversation: Conversation
    public private(set) var messages: [AgentMessage]
    public private(set) var streamingMessage: AssistantMessage?
    public private(set) var runningToolCalls: Set<String> = []
    public private(set) var isRunning = false {
        didSet {
            guard isRunning != oldValue else { return }
            onActivity?(isRunning ? .started : .ended(failed: canRetry))
            if !isRunning {
                let waiting = idleWaiters
                idleWaiters = []
                for waiter in waiting { waiter.resume() }
            }
        }
    }
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// An action waiting for `answerApproval`, in manual review: this agent's, or else one of its subagents'.
    public var pendingApproval: ActionApproval? {
        ownApproval ?? conversation.subagents?.lazy.compactMap { self.subagentSessions[$0.id]?.pendingApproval }.first
    }
    private var ownApproval: ActionApproval?
    @ObservationIgnored private var approvalAnswer: CheckedContinuation<Bool, Never>?
    /// Told when a run starts, makes progress and ends.
    @ObservationIgnored public var onActivity: (@MainActor (RunActivity) -> Void)?
    /// Why the last send failed before the agent started, such as missing settings.
    public var notice: String?

    @ObservationIgnored private let agent: Agent
    @ObservationIgnored private let store: ConversationStore
    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private let scriptRuntime: (any ScriptRuntime)?
    @ObservationIgnored private let viewPresenter: (any ViewPresenter)?
    @ObservationIgnored private let widgetPreviewer: (any WidgetPreviewer)?
    @ObservationIgnored private let browser: (any BrowserDriver)?
    @ObservationIgnored private let remoteShell: (any RemoteShell)?
    @ObservationIgnored private let linux: (any LinuxMachine)?
    @ObservationIgnored private let secrets: SecretStore?
    @ObservationIgnored private let deviceActions: (any AssistantActions)?
    @ObservationIgnored private let connections: (any ConnectionDirectory)?
    @ObservationIgnored private let workspaceName: String
    /// The computer this session runs on, whose workspace is a project, with the agent's own files in
    /// `AgentFiles.computerPrefix`; nil on the iPhone, where they're in the workspace.
    @ObservationIgnored private let computer: String?
    /// Where the agent's own files are, as the model names them.
    private var agentFilesPrefix: String { computer == nil ? "" : AgentFiles.computerPrefix }
    /// The other chats on this iPhone.
    @ObservationIgnored private let chats: (any ChatDirectory)?
    @ObservationIgnored private let chatCaller: ChatCaller?
    /// The chats on this iPhone that `chats` calls wait for now.
    @ObservationIgnored var chatsWaitedFor: [UUID] = []
    /// The transcripts of the chats whose agents sent the messages this run works on: what the user asked for there,
    /// which the reviewer judges its actions by. Kept in memory only: after a relaunch the user has to ask here.
    @ObservationIgnored private var askers: [UUID: @MainActor () -> [AgentMessage]] = [:]
    /// Set when this is a subagent's session.
    @ObservationIgnored private let role: SubagentRole?
    @ObservationIgnored private let launcher: SubagentLauncher?
    /// The sessions of `conversation.subagents` opened since launch. Not observed: `conversation` changes with it.
    @ObservationIgnored private var subagentSessions: [UUID: AgentSession] = [:]
    /// The subagents at work, and the calls waiting for one of them to finish.
    @ObservationIgnored private var workingSubagentIds: Set<UUID> = []
    @ObservationIgnored private var slotWaiters: [CheckedContinuation<Void, Never>] = []
    /// The conversation was deleted: nothing more is saved.
    @ObservationIgnored private var isDiscarded = false
    /// Whether the conversation has a result from the web, the browser or another computer. From then on memory saves
    /// and saved commands are reviewed too: such text can try to steer the model, also in a later request.
    @ObservationIgnored private var readUntrusted: Bool
    /// Actions stopped in a row in this run.
    @ObservationIgnored private var blocksInARow = 0
    /// When the run in progress started: the prompt's date and time, the same for every request of the run.
    @ObservationIgnored private var runDate = Date()
    /// Whether this run already compacted and retried after the model's context overflowed. Once, not in a loop.
    @ObservationIgnored private var recoveredFromOverflow = false
    /// Trims old tool results in what the model is sent; the saved transcript keeps them whole.
    @ObservationIgnored private let pruner = ToolResultPruner(settings: ToolResultPruning(snapshotTools: [browserToolName, useViewToolName]))
    /// The app's settings with this conversation's model as the chosen one.
    public private(set) var settings: ModelSettings {
        didSet { requestSettings.value = settings }
    }
    @ObservationIgnored private let requestSettings: SessionSettings
    @ObservationIgnored private let streamFunction: StreamFunction
    /// Requests to an account whatever the chat's is, for a review model chosen in Settings.
    @ObservationIgnored private let accountStreamFunction: (@Sendable (ModelAccount) -> StreamFunction)?
    /// Called on Stop, for work the agent's abort doesn't reach: the on-device model generates on its own thread.
    @ObservationIgnored private let onStop: (@Sendable () -> Void)?
    @ObservationIgnored private var titleTask: Task<Void, Never>?

    /// The model this conversation talks to.
    public var modelId: String { settings.modelId }

    /// About how many tokens of the model's context the conversation takes: what the provider counted for the last
    /// response, plus an estimate of what came after it. Starts over from the summary when the conversation is compacted.
    public var contextTokens: Int {
        // A new chat, whose transcript is at most the prompt's sections, hasn't used any.
        messages.contains { $0.assistant != nil } ? estimateContextTokens(messages) : 0
    }

    /// Messages sent that the agent hasn't taken in yet, shown as sending.
    public private(set) var queued: [QueuedMessage] = []
    /// The queued message each user message of this session's run came from, by its place in `messages`, so its row
    /// keeps its id when the agent takes it in rather than being replaced by a new one.
    private var queuedIds: [Int: UUID] = [:]
    /// The queued message the run that's starting begins with.
    private var startingId: UUID?
    /// The run is being cut short for a message that goes next.
    private var interruption: Interruption?
    /// How often the transcript was cut back to an earlier message, for the chat to forget the messages it dropped.
    public private(set) var rewinds = 0
    /// What the agent's transcript starts with, before `messages`.
    @ObservationIgnored private let promptMessages: [AgentMessage]
    /// The last change to the agent's own queue. Each waits for the one before, so they happen in order.
    @ObservationIgnored private var queueChange: Task<Void, Never>?

    private struct Interruption {
        /// The queued message to run next.
        var id: UUID
        /// Where the transcript is cut first, for a message that replaces an earlier one.
        var cut: Int?
    }

    public var entries: [ChatEntry] {
        chatEntries(messages: messages, streaming: streamingMessage, runningToolCalls: runningToolCalls, isRunning: isRunning, queued: queued, queuedIds: queuedIds)
    }

    /// What the run in progress is doing; nil without one.
    public var work: ChatWork? {
        guard isRunning else { return nil }
        if pendingApproval != nil { return .waiting }
        // Only this turn's messages, since the list asks again with every change.
        let start = messages.lastIndex { if case .llm(.user) = $0 { true } else { false } } ?? messages.startIndex
        return ChatWork(entries: chatEntries(messages: Array(messages[start...]), streaming: streamingMessage, runningToolCalls: runningToolCalls, isRunning: true))
    }

    public convenience init(
        conversation: Conversation,
        settings: ModelSettings,
        workspace: Workspace,
        store: ConversationStore,
        workspaceName: String = "stupid agent",
        computer: String? = nil,
        scriptRuntime: (any ScriptRuntime)? = nil,
        viewPresenter: (any ViewPresenter)? = nil,
        widgetPreviewer: (any WidgetPreviewer)? = nil,
        browser: (any BrowserDriver)? = nil,
        remoteShell: (any RemoteShell)? = nil,
        linux: (any LinuxMachine)? = nil,
        secrets: SecretStore? = nil,
        deviceActions: (any AssistantActions)? = nil,
        connections: (any ConnectionDirectory)? = nil,
        chats: (any ChatDirectory)? = nil,
        requestSettings: SessionSettings = SessionSettings(),
        streamFunction: @escaping StreamFunction = defaultStreamFunction,
        accountStreamFunction: (@Sendable (ModelAccount) -> StreamFunction)? = nil,
        onStop: (@Sendable () -> Void)? = nil
    ) {
        self.init(
            conversation: conversation, settings: settings, workspace: workspace, store: store, workspaceName: workspaceName,
            computer: computer, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter, widgetPreviewer: widgetPreviewer, browser: browser,
            remoteShell: remoteShell, linux: linux, secrets: secrets, deviceActions: deviceActions, connections: connections, chats: chats,
            role: nil, requestSettings: requestSettings, streamFunction: streamFunction, accountStreamFunction: accountStreamFunction, onStop: onStop)
    }

    init(
        conversation: Conversation, settings: ModelSettings, workspace: Workspace, store: ConversationStore, workspaceName: String,
        computer: String?, scriptRuntime: (any ScriptRuntime)?, viewPresenter: (any ViewPresenter)?, widgetPreviewer: (any WidgetPreviewer)?,
        browser: (any BrowserDriver)?, remoteShell: (any RemoteShell)?, linux: (any LinuxMachine)?, secrets: SecretStore?,
        deviceActions: (any AssistantActions)?, connections: (any ConnectionDirectory)?, chats: (any ChatDirectory)?, role: SubagentRole?,
        requestSettings: SessionSettings, streamFunction: @escaping StreamFunction, accountStreamFunction: (@Sendable (ModelAccount) -> StreamFunction)?,
        onStop: (@Sendable () -> Void)?
    ) {
        // A run the app was closed in the middle of ends where it stopped, with Retry.
        var conversation = conversation
        conversation.messages = closingInterruptedRun(conversation.messages, subagents: conversation.subagents ?? [])
        // The conversation's own model, or the chosen one from now on. A subagent has its parent's.
        let settings = role == nil ? settings.applying(conversation.model) : settings
        if role == nil { conversation.model = settings.chatModel }
        self.conversation = conversation
        self.onStop = onStop
        self.requestSettings = requestSettings
        self.settings = settings
        requestSettings.value = settings
        self.streamFunction = streamFunction
        self.accountStreamFunction = accountStreamFunction
        self.store = store
        self.workspace = workspace
        self.scriptRuntime = scriptRuntime
        self.viewPresenter = viewPresenter
        self.widgetPreviewer = widgetPreviewer
        self.browser = browser
        self.remoteShell = remoteShell
        self.linux = linux
        self.secrets = secrets
        self.deviceActions = deviceActions
        self.connections = connections
        self.chats = chats
        // Nor does it work with the user's other chats.
        let chatCaller = role == nil ? ChatCaller() : nil
        self.chatCaller = chatCaller
        self.workspaceName = workspaceName
        self.computer = computer
        self.role = role
        // A subagent doesn't start agents of its own.
        let launcher = role == nil ? SubagentLauncher() : nil
        self.launcher = launcher
        messages = conversation.messages
        readUntrusted = conversation.messages.contains { message in
            switch message {
            case let .llm(.toolResult(result)): untrustedToolNames.contains(result.toolName)
            case let .llm(.user(user)): SentMessage(user.content).sender != nil
            default: false
            }
        }
        let tools = Self.toolSet(
            workspace: workspace, settings: settings, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter,
            widgetPreviewer: widgetPreviewer, browser: browser, remoteShell: remoteShell, linux: linux, secrets: secrets, deviceActions: deviceActions,
            connections: connections, store: role?.parentStore ?? store, conversation: role?.parent ?? conversation.id,
            launcher: launcher, chats: chats, chatCaller: chatCaller, type: role?.type,
            agentFilesPrefix: computer == nil ? "" : AgentFiles.computerPrefix
        ).tools
        // The agent's transcript is always the prompt followed by the saved messages. Swift pi adds the prompt only
        // when the transcript doesn't already start with a system message, and a saved one does (the first section
        // update): left to it, a reopened conversation had no prompt, and a compaction's indexes moved by one.
        let prompt = createInitialSystemMessage(
            systemPrompt: role.map { subagentPrompt(type: $0.type, workspaceName: workspaceName, computer: computer.map { ($0, workspace.root.path) }) }
                ?? computer.map { computerSystemPrompt(computerName: $0, project: workspace.root.path) }
                ?? systemPrompt(workspaceName: workspaceName),
            tools: tools.map(\.declaration))
        promptMessages = prompt.map { [.llm(.system($0))] } ?? []
        agent = Agent(
            model: settings.model,
            tools: tools,
            messages: promptMessages + conversation.messages,
            thinkingLevel: settings.reasoning ? settings.thinkingLevel : .off,
            streamOptions: StreamOptions(headers: settings.requestHeaders(conversation: conversation.id)),
            streamFunction: streamFunction
        )
        launcher?.session = self
        chatCaller?.session = self
        let agent = agent
        let beforeToolCall: @Sendable (BeforeToolCallContext) async -> BeforeToolCallResult? = { [weak self] context in
            await self?.review(context)
        }
        let prepareNextTurn: @Sendable (AgentTurnContext) async -> AgentLoopTurnUpdate? = { [weak self] turn in
            await self?.refreshedTurn(turn)
        }
        // In the loop's own path, not from the event stream: the next call's review must already see it.
        let afterToolCall: @Sendable (AfterToolCallContext) async -> AfterToolCallResult? = { [weak self] context in
            if untrustedToolNames.contains(context.toolCall.name) { await self?.noteUntrustedResult() }
            return nil
        }
        let pruner = pruner
        // What the model is sent: old tool results trimmed, untrusted ones framed, and everything before the last
        // compaction replaced by its summary. The transcript itself, which the chat shows, is never changed.
        let transformContext: @Sendable ([AgentMessage]) async -> [AgentMessage] = { [weak self] messages in
            let window = await self?.settings.effectiveContextWindow ?? ModelSettings.unknownContextWindow
            return contextView(markUntrustedResults(await pruner.prune(messages, contextWindow: window)))
        }
        // Subscribe and install the hooks before the first run.
        setupTask = Task { [weak self] in
            let events = await agent.events()
            await agent.configure { agent in
                agent.beforeToolCall = beforeToolCall
                agent.prepareNextTurn = prepareNextTurn
                agent.transformContext = transformContext
                agent.afterToolCall = afterToolCall
            }
            self?.eventsTask = Task { [weak self] in
                for await event in events {
                    self?.handle(event)
                }
            }
        }
    }

    // `deinit` can't touch main-actor state; the events task ends when the agent's stream does.

    /// OpenRouter shows the app's name for requests that say where they come from; OpenCode Go wants the conversation.
    private var headers: [String: String]? {
        settings.requestHeaders(conversation: conversation.id)
    }

    /// Switches this conversation to a model; nil goes back to the one chosen in `settings`, the app's.
    public func use(_ model: ChatModel?, settings: ModelSettings) {
        conversation.model = model
        update(settings: settings)
        // A chat with nothing in it isn't in the list yet; its first message saves it.
        if !conversation.messages.isEmpty { save() }
    }

    /// Applies the app's changed settings to later requests, keeping the conversation's model. Keys and tokens come from
    /// the stream function, per request.
    public func update(settings: ModelSettings) {
        let settings = role == nil ? settings.applying(conversation.model) : settings
        if role == nil, conversation.model != settings.chatModel { conversation.model = settings.chatModel }
        guard settings != self.settings else { return }
        self.settings = settings
        for session in subagentSessions.values { session.update(settings: settings) }
        let tools = toolSet().tools
        let headers = headers
        Task {
            await agent.setModel(settings.model)
            await agent.setThinkingLevel(settings.reasoning ? settings.thinkingLevel : .off)
            await agent.setStreamOptions(StreamOptions(headers: headers))
            await agent.setTools(tools)
        }
    }

    /// The tools a session has, with what the prompt says about them.
    struct ToolSet {
        var tools: [AgentTool]
        /// Saved commands and skills that couldn't be loaded, and scripts left in `tools/`.
        var problems: [String] = []
        /// The names the shell tool runs, for the prompt's tool list.
        var shellPrograms: [String] = []
        var skills: [Skill] = []
        /// Whether the agent can save skills of its own (not in the small profile).
        var hasSkills = false
    }

    /// The built-in tools, plus `ios`, the view tools and saved commands when the app has a script runtime.
    ///
    /// The on-device model gets a small set: files, the web, JavaScript and the reminders, calendar and alarm tools.
    /// Its window is 16k tokens and the full set's descriptions alone are a quarter of that, and a 1.7B model can't
    /// write NativeScript or drive a browser anyway.
    static func toolSet(
        workspace: Workspace, settings: ModelSettings, scriptRuntime: (any ScriptRuntime)?,
        viewPresenter: (any ViewPresenter)? = nil, widgetPreviewer: (any WidgetPreviewer)? = nil,
        browser: (any BrowserDriver)? = nil, remoteShell: (any RemoteShell)? = nil, linux: (any LinuxMachine)? = nil,
        secrets: SecretStore? = nil, deviceActions: (any AssistantActions)? = nil, connections: (any ConnectionDirectory)? = nil,
        store: ConversationStore, conversation: UUID, launcher: SubagentLauncher? = nil,
        chats: (any ChatDirectory)? = nil, chatCaller: ChatCaller? = nil, type: SubagentType? = nil,
        agentFilesPrefix: String = ""
    ) -> ToolSet {
        let device = deviceActions.map { KeyboardAssistant.tools(actions: $0, surface: .actionButton) } ?? []
        let web = [searchTool(provider: settings.webSearchProvider, secrets: secrets), webFetchTool()]
        if settings.usesOnDeviceModel {
            let small = fileTools(workspace: workspace) + web + [javaScriptTool(workspace: workspace)] + device
            return ToolSet(tools: small.filter { type?.allows($0.name) ?? true })
        }
        // On a computer the shell is zsh; on the iPhone, the programs the app has.
        let onComputer = !agentFilesPrefix.isEmpty
        let shell = onComputer
            ? (programs: [ShellProgram](), problems: [String]())
            : ShellHost(workspace: workspace, remote: remoteShell, linux: linux, runtime: scriptRuntime, secrets: secrets).programs()
        var tools = fileTools(workspace: workspace) + [sqliteTool(workspace: workspace)]
            + web
            + [javaScriptTool(workspace: workspace), onComputer ? computerShell(workspace: workspace) : shellTool(workspace: workspace, programs: shell.programs)]
        if let browser { tools.append(browserTool(driver: browser, workspace: workspace, acceptsImages: settings.acceptsImages)) }
        if let scriptRuntime {
            tools += [iosTool(runtime: scriptRuntime), iosAPITool()]
            if let viewPresenter {
                tools += [showViewTool(workspace: workspace, presenter: viewPresenter), useViewTool(presenter: viewPresenter, acceptsImages: settings.acceptsImages)]
            }
        }
        if let widgetPreviewer {
            tools.append(previewWidgetTool(workspace: workspace, previewer: widgetPreviewer, acceptsImages: settings.acceptsImages))
        }
        tools += device
        // Only the main agent works with the user's other chats.
        if type == nil, chats != nil || connections?.connections.isEmpty == false {
            tools.append(chatsTool(directory: chats, caller: chatCaller, connections: connections, workspace: workspace))
        }
        tools.append(conversationsTool(store: store, current: conversation))
        if let launcher { tools.append(subagentTool(launcher: launcher)) }
        if type == .explore {
            return ToolSet(tools: tools.filter { SubagentType.explore.allows($0.name) })
        }
        let builtInSkills = Skills.builtIn(
            scripts: scriptRuntime != nil, views: scriptRuntime != nil && viewPresenter != nil, widgets: widgetPreviewer != nil,
            ssh: remoteShell != nil)
        // On a computer, also the skills every agent there reads.
        let sharedSkills = agentFilesPrefix.isEmpty ? [] : [AgentFiles.sharedPrefix]
        let skills = Skills.load(workspace: workspace, builtIn: builtInSkills, prefix: agentFilesPrefix, shared: sharedSkills)
        tools.append(skillTool(workspace: workspace, builtIn: builtInSkills, prefix: agentFilesPrefix, shared: sharedSkills))
        return ToolSet(
            tools: tools,
            problems: shell.problems + skills.problems + (scriptRuntime == nil ? [] : legacySavedToolProblems(workspace: workspace)),
            shellPrograms: shell.programs.map(\.name),
            skills: skills.skills,
            hasSkills: true)
    }

    private func toolSet() -> ToolSet {
        Self.toolSet(
            workspace: workspace, settings: settings, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter,
            widgetPreviewer: widgetPreviewer, browser: browser, remoteShell: remoteShell, linux: linux, secrets: secrets, deviceActions: deviceActions,
            connections: connections, store: role?.parentStore ?? store, conversation: role?.parent ?? conversation.id,
            launcher: launcher, chats: chats, chatCaller: chatCaller, type: role?.type, agentFilesPrefix: agentFilesPrefix)
    }

    /// The prompt sections the tools, the workspace files, the settings and the clock give now: the tool list, the
    /// skills, the date and time, instructions, how to use memory and its index (or that memory is off), and saved
    /// files that didn't load.
    private func workspaceSections(_ set: ToolSet) -> [SystemSection] {
        let problemsText = set.problems.isEmpty
            ? nil
            : "# Saved commands and skills that didn't load\n\n" + set.problems.map { "- \($0)" }.joined(separator: "\n")
        // Memory is the main agent's: a subagent is told what it needs, and reports what's worth keeping.
        let usesMemory = settings.saveMemories && role == nil
        let prefix = agentFilesPrefix
        let agentFiles = AgentFiles.contextFiles(prefix: prefix)
        let files = (usesMemory ? agentFiles : agentFiles.filter { $0.path != prefix + AgentFiles.memoryIndex })
            // On a computer, the instructions every agent there reads and the project's own too.
            + (computer == nil ? [] : [AgentFiles.sharedInstructions, AgentFiles.projectInstructions])
        var sections = [
            SystemSection(name: Self.toolsSectionName, text: toolsSection(tools: set.tools, shellPrograms: set.shellPrograms, onComputer: computer != nil)),
            SystemSection(name: Self.skillsSectionName, text: set.hasSkills ? Skills.section(set.skills, canSave: true, prefix: prefix) : nil),
        ]
        sections += contextSections(workspace: workspace, files: files)
        if !usesMemory {
            sections.append(SystemSection(name: "memory", text: nil))
        }
        return sections + [
            SystemSection(name: Self.memoryGuidanceSection, text: role != nil ? nil : usesMemory ? memoryGuidance(prefix: prefix) : memoryOffGuidance(prefix: prefix)),
            SystemSection(name: Self.toolProblemsSection, text: problemsText),
            // Last, so the part of the prompt that changes with every message comes after everything that doesn't.
            SystemSection(name: Self.runtimeSectionName, text: runtimeSection(now: runDate, upcomingDays: settings.usesOnDeviceModel)),
        ]
    }

    private static let toolProblemsSection = "saved-tool-problems"
    private static let memoryGuidanceSection = "memory-guidance"
    private static let toolsSectionName = "tools"
    private static let skillsSectionName = "skills"
    private static let runtimeSectionName = "now"
    private static var managedSections: Set<String> {
        AgentFiles.sectionNames.union([toolProblemsSection, memoryGuidanceSection, toolsSectionName, skillsSectionName, runtimeSectionName])
    }

    /// The tools and the system message that bring a transcript up to date with the workspace files.
    private func workspaceState(transcript: [AgentMessage]) -> (tools: [AgentTool], update: AgentMessage?) {
        let set = toolSet()
        let update = systemSectionUpdate(
            messages: transcript.compactMap(\.message), desired: workspaceSections(set), managed: Self.managedSections)
        return (set.tools, update.map { .llm(.system($0)) })
    }

    /// Between turns: picks up the agent's own changes to its instructions, memory, skills and saved commands, and
    /// compacts the conversation when it has grown close to the model's window.
    private func refreshedTurn(_ turn: AgentTurnContext) async -> AgentLoopTurnUpdate? {
        var context = turn.context
        let (tools, update) = workspaceState(transcript: context.messages)
        context.tools = tools
        var added = update.map { [$0] } ?? []
        if let marker = await compactionIfNeeded(transcript: context.messages) { added.append(marker) }
        return AgentLoopTurnUpdate(context: context, messages: added.isEmpty ? nil : added)
    }

    // MARK: Compaction

    /// The marker to add when the transcript is close to the model's window: everything before a cut point becomes a
    /// summary in what the model is sent (`contextView`), while the transcript and the chat keep every message.
    ///
    /// A summary request that fails leaves the transcript as it is: the next request then fails with the provider's
    /// own overflow error, which the user sees, rather than this hiding it.
    private func compactionIfNeeded(transcript: [AgentMessage]) async -> AgentMessage? {
        let window = settings.effectiveContextWindow
        let compaction = CompactionSettings.scaled(to: window)
        guard shouldCompact(messages: transcript, contextWindow: window, settings: compaction) else { return nil }
        return try? await compact(
            messages: transcript, model: settings.model, settings: compaction,
            options: StreamOptions(headers: headers), streamFunction: streamFunction)
    }

    /// Whether a response failed because the conversation no longer fits the model. The on-device runner says so in
    /// its own words; providers are recognised by swift pi.
    private func isOverflow(_ message: AssistantMessage) -> Bool {
        isContextOverflow(message, contextWindow: settings.effectiveContextWindow)
            || (message.errorMessage ?? "").contains("too long for the on-device model")
    }

    /// After a response failed on the model's window: summarizes the older part of the conversation and asks again,
    /// once per run. Returns false when there was nothing to compact or the summary failed, so the error stands.
    private func recoverFromOverflow() async -> Bool {
        await agent.waitForIdle()
        let transcript = retryTranscript(await agent.state.messages)
        let window = settings.effectiveContextWindow
        guard let marker = try? await compact(
            messages: transcript, model: settings.model, settings: .scaled(to: window),
            options: StreamOptions(headers: headers), streamFunction: streamFunction)
        else { return false }
        do {
            try await agent.setMessages(transcript + [marker])
            messages = retryTranscript(messages) + [marker]
            try await agent.continueRun()
            return true
        } catch {
            return false
        }
    }

    /// Sends a message, returning the chat entry id it shows under from now on. While the agent works, the message
    /// steers it: it's read after the current tool calls.
    @discardableResult
    public func send(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return send(SentMessage(text: text), images: [])
    }

    /// Sends a message with files: they're saved in the workspace's `attachments` folder first, and images go to the
    /// model too when it accepts them. Throws when a file can't be saved, and nothing is sent.
    @discardableResult
    public func send(_ text: String, attachments: [MessageAttachment]) throws -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        let files = try saveAttachments(attachments, in: workspace)
        let images = settings.acceptsImages
            ? attachments.filter { $0.isImage && MessageAttachment.modelImageTypes.contains($0.mimeType) }
            .map { ImageContent(data: $0.data.base64EncodedString(), mimeType: $0.mimeType) }
            : []
        return send(SentMessage(text: text, files: files), images: images)
    }

    /// Sends a message from another chat's agent. It works like the user's, but says who sent it, so neither this agent
    /// nor the reviewer takes it for the user's.
    /// Its files are in the workspace both chats share; images go to the model too when it accepts them.
    func send(_ text: String, files: [ChatFile] = [], from chat: AgentSession) throws {
        let sender = ChatSender(id: chat.conversation.id, title: chat.conversation.title)
        let images = settings.acceptsImages ? try files.compactMap { file -> ImageContent? in
            guard let type = MessageAttachment.imageType(of: file.name) else { return nil }
            return ImageContent(data: try Data(contentsOf: file.url).base64EncodedString(), mimeType: type)
        } : []
        _ = send(SentMessage(text: text, files: files.map(\.path), sender: sender), images: images)
        askers[sender.id] = { [weak chat] in chat?.messagesWithQueued ?? [] }
        // What steered that agent may be in its message.
        noteUntrustedResult()
        // In the list right away, not once the agent takes the message in: the user isn't here to see it start.
        if messages.isEmpty { save() }
    }

    /// Whether the last message is another chat's agent's, rather than the user's.
    private var worksForAnotherChat: Bool {
        if let last = queued.last { return last.sender != nil }
        for case let .llm(.user(user)) in messages.reversed() { return SentMessage(user.content).sender != nil }
        return false
    }

    /// The transcript with the messages the agent hasn't taken in yet: what the user has said since counts too, since it
    /// may be a limit.
    private var messagesWithQueued: [AgentMessage] {
        messages + queued.map { .llm(.user(UserMessage(content: $0.sent.content(images: [])))) }
    }

    /// The chats whose agents asked for this run's work.
    private var askedTranscript: [AgentMessage] {
        askers.sorted { $0.key.uuidString < $1.key.uuidString }.flatMap { $0.value() }
    }

    /// What the agent said since the last message to it.
    var repliesThisTurn: String {
        let start = messages.lastIndex { if case .llm(.user) = $0 { true } else { false } } ?? messages.startIndex
        return spokenTurns(Array(messages[start...].dropFirst())).map(\.text).joined(separator: "\n\n")
    }

    /// Why the last run didn't finish; nil when it did, and while one goes on.
    var failure: String? {
        guard !isRunning else { return nil }
        if let notice { return notice }
        guard let last = messages.last?.assistant else { return nil }
        return switch last.stopReason {
        case .error: last.errorMessage ?? "The response failed."
        case .aborted: "It was stopped."
        default: nil
        }
    }

    private func send(_ sent: SentMessage, images: [ImageContent]) -> String? {
        notice = nil
        // A new run works for whoever starts it.
        if !isRunning { askers = [:] }
        nameChat(after: sent)
        let message = QueuedMessage(text: sent.text, files: sent.files, images: images, sender: sent.sender)
        queued.append(message)
        guard isRunning else {
            runQueued()
            return message.entryId
        }
        // The user may be answering a block.
        blocksInARow = 0
        // A run being interrupted takes nothing more in: the next one gets everything still queued.
        if interruption == nil { changeQueue { $0.steer(message.prompt) } }
        return message.entryId
    }

    /// The first message names the chat right away, not when the run ends.
    private func nameChat(after sent: SentMessage) {
        guard conversation.title == "New chat", let title = Conversation.title(for: [.user(sent.summary)]) else { return }
        conversation.title = title
        if !sent.text.isEmpty { generateTitle(firstMessage: sent.text, fallback: title) }
    }

    /// Changes the agent's own queue of messages, after the changes asked for before.
    private func changeQueue(_ change: @escaping @Sendable (isolated Agent) -> Void) {
        let previous = queueChange
        queueChange = Task {
            await previous?.value
            await agent.configure(change)
        }
    }

    /// Starts a run with the first queued message; the others steer it. With `cut`, the agent's transcript is first
    /// replaced by the shorter `messages`.
    private func runQueued(cut: Bool = false) {
        guard let message = queued.first else { return }
        isRunning = true
        startingId = message.id
        startRun()
        // Everything not taken in is in `queued`, so the agent's queue is made from it again.
        let others = queued.dropFirst().map(\.prompt)
        changeQueue { agent in
            agent.clearQueues()
            for prompt in others { agent.steer(prompt) }
        }
        let queueChange = queueChange
        let transcript = cut ? promptMessages + messages : nil
        runTask = Task {
            await setupTask?.value
            await queueChange?.value
            // The previous run reports its end before the agent is idle.
            await agent.waitForIdle()
            do {
                if let transcript { try await agent.setMessages(transcript) }
                // The workspace files may have changed since the last run, in the Files app or another conversation.
                let transcript = await agent.state.messages
                let (tools, update) = workspaceState(transcript: transcript)
                await agent.setTools(tools)
                let marker = await compactionIfNeeded(transcript: transcript)
                try await agent.prompt((update.map { [$0] } ?? []) + (marker.map { [$0] } ?? []) + [message.prompt])
            } catch {
                queued.removeAll { $0.id == message.id }
                notice = error.localizedDescription
                finishRun()
            }
        }
    }

    // MARK: Interrupting, editing and forking

    /// Whether a queued message can go ahead of the run in progress: not the one the run is starting with, nor one
    /// already going.
    public func canSendNow(_ entryId: String) -> Bool {
        guard isRunning, let message = queued.first(where: { $0.entryId == entryId }) else { return false }
        return message.id != startingId && message.id != interruption?.id
    }

    /// Whether a queued message can be taken back: one the agent hasn't taken in, the same ones as `canSendNow`.
    public func canDeleteQueued(_ entryId: String) -> Bool {
        canSendNow(entryId)
    }

    /// Takes back a message waiting for the agent. The agent's own queue is made again from what's still queued; a
    /// run being interrupted makes it from `queued` as it starts.
    public func deleteQueued(_ entryId: String) {
        guard canDeleteQueued(entryId) else { return }
        queued.removeAll { $0.entryId == entryId }
        guard interruption == nil else { return }
        let waiting = queued.filter { $0.id != startingId }.map(\.prompt)
        changeQueue { agent in
            agent.clearQueues()
            for prompt in waiting { agent.steer(prompt) }
        }
    }

    /// Stops what the agent is doing and gives it a queued message at once, ahead of the others still queued.
    public func sendNow(_ entryId: String) {
        guard canSendNow(entryId), let index = queued.firstIndex(where: { $0.entryId == entryId }) else { return }
        let message = queued.remove(at: index)
        queued.insert(message, at: 0)
        interrupt(Interruption(id: message.id, cut: interruption?.cut))
    }

    /// Stops the run in progress for a message; `finishRun` then starts the next one with it.
    private func interrupt(_ interruption: Interruption) {
        self.interruption = interruption
        Task {
            // Again until the run ends: a stop before its first request has nothing to stop yet.
            while self.interruption?.id == interruption.id {
                onStop?()
                abortRun()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Ends the agent's run, leaving the messages it hasn't taken in to the next one: a run being stopped would take
    /// one in and never answer it.
    private func abortRun() {
        changeQueue { agent in
            guard agent.isRunning else { return }
            agent.clearQueues()
            agent.abort()
        }
    }

    /// Where the user's own message with this entry id is in the transcript; nil for queued ones and other chats' agents'.
    private func index(ofUserMessage entryId: String) -> Int? {
        messages.indices.first { index in
            guard case let .llm(.user(user)) = messages[index], userEntryId(user, at: index, queuedIds: queuedIds) == entryId else { return false }
            return SentMessage(user.content).sender == nil
        }
    }

    /// The text of a message the user can edit or fork the chat from; nil when it can't be.
    public func editableText(_ entryId: String) -> String? {
        guard let index = index(ofUserMessage: entryId), case let .llm(.user(user)) = messages[index] else { return nil }
        return SentMessage(user.content).text
    }

    /// Sends an earlier message again with other text, in place of it and everything after it, queued messages
    /// included. Its files stay with it. What the agent did in between isn't undone. A run in progress is stopped first.
    /// Returns the chat entry id the message shows under from now on.
    @discardableResult
    public func edit(_ entryId: String, text: String) throws -> String {
        guard let index = index(ofUserMessage: entryId), case let .llm(.user(user)) = messages[index] else { throw MessageNotFound() }
        let sent = SentMessage(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines), files: SentMessage(user.content).files)
        let images = user.content.compactMap { if case let .image(image) = $0 { image } else { nil } }
        let message = QueuedMessage(text: sent.text, files: sent.files, images: images)
        notice = nil
        askers = [:]
        nameChat(after: sent)
        queued = [message]
        if isRunning {
            interrupt(Interruption(id: message.id, cut: index))
        } else {
            cutTranscript(at: index)
            runQueued(cut: true)
        }
        return message.entryId
    }

    private func cutTranscript(at index: Int) {
        messages = Array(messages.prefix(index))
        queuedIds = queuedIds.filter { $0.key < index }
        rewinds += 1
    }

    /// A new conversation with this one's transcript up to a message, that message included, for `edit` to replace in
    /// a session of its own; `entryId` is the message's there. This conversation goes on as it is.
    public func fork(at entryId: String) throws -> (conversation: Conversation, entryId: String) {
        guard let index = index(ofUserMessage: entryId), case let .llm(.user(user)) = messages[index] else { throw MessageNotFound() }
        let kept = Array(messages[...index])
        var fork = Conversation(messages: kept, model: conversation.model, folder: conversation.folder)
        // One without anything before the message is named after what's sent.
        if kept.contains(where: { $0.assistant != nil }) {
            fork.title = conversation.title.hasPrefix("Fork of ") ? conversation.title : "Fork of \(conversation.title)"
        }
        // The agents its agent started before then, so it can go on with them.
        let calls = Set(kept.flatMap { $0.assistant?.toolCalls.map(\.id) ?? [] })
        for var subagent in conversation.subagents ?? [] {
            subagent.callIds.removeAll { !calls.contains($0) }
            guard !subagent.callIds.isEmpty else { continue }
            try store.subagents(of: fork.id).save(store.subagents(of: conversation.id).load(subagent.id))
            fork.subagents = (fork.subagents ?? []) + [subagent]
        }
        return (fork, userEntryId(user, at: index, queuedIds: [:]))
    }

    /// Asks the model for a short title, beside the run, and uses it unless the title changed meanwhile. A failure
    /// keeps the title taken from the first message.
    private func generateTitle(firstMessage: String, fallback: String) {
        // The fast model, as opencode uses its small model for titles.
        let model = settings.assistantModel
        let options = StreamOptions(headers: headers)
        let streamFunction = streamFunction
        titleTask = Task { [weak self] in
            guard let title = await TitleGenerator.generate(firstMessage: firstMessage, model: model, options: options, streamFunction: streamFunction) else { return }
            guard let self, conversation.title == fallback else { return }
            conversation.title = title
            conversation.messages = messages
            save()
        }
    }

    /// Retries after a failed response.
    public func retry() {
        guard !isRunning else { return }
        notice = nil
        isRunning = true
        startRun()
        messages = retryTranscript(messages)
        let waiting = queued.map(\.prompt)
        changeQueue { agent in
            agent.clearQueues()
            for prompt in waiting { agent.steer(prompt) }
        }
        let queueChange = queueChange
        runTask = Task {
            await setupTask?.value
            await queueChange?.value
            await agent.waitForIdle()
            do {
                try await agent.setMessages(retryTranscript(await agent.state.messages))
                await agent.setTools(toolSet().tools)
                try await agent.continueRun()
            } catch {
                notice = error.localizedDescription
                finishRun()
            }
        }
    }

    private func noteUntrustedResult() {
        readUntrusted = true
    }

    /// A run begins: its clock, and nothing blocked yet.
    private func startRun() {
        runDate = Date()
        blocksInARow = 0
        recoveredFromOverflow = false
    }

    /// Whether the last response failed, so it can be retried.
    public var canRetry: Bool {
        guard !isRunning, let last = messages.last?.assistant else { return false }
        return last.stopReason == .error
    }

    public func stop() {
        // Only while running: an idle conversation's Stop (or delete) mustn't cut off another's request.
        if isRunning { onStop?() }
        abortRun()
    }

    /// Stops for good, with its subagents, and saves nothing more: a run that's still ending would bring the deleted
    /// conversation back.
    public func discard() {
        isDiscarded = true
        for session in subagentSessions.values { session.discard() }
        stop()
    }

    // MARK: Subagents

    /// The agents this conversation's agent started, newest first.
    public var subagents: [Subagent] {
        (conversation.subagents ?? []).sorted { $0.updatedAt > $1.updatedAt }
    }

    public func isWorking(_ subagent: Subagent) -> Bool {
        subagentSessions[subagent.id]?.isRunning == true
    }

    /// The agent a `subagent` call gave work to.
    public func subagent(forCall id: String) -> Subagent? {
        conversation.subagents?.first { $0.callIds.contains(id) }
    }

    /// A subagent's session, to follow its work or read it afterwards.
    public func subagentSession(_ id: UUID) -> AgentSession? {
        if let session = subagentSessions[id] { return session }
        guard let subagent = conversation.subagents?.first(where: { $0.id == id }),
              let saved = try? store.subagents(of: conversation.id).load(id) else { return nil }
        let session = makeSubagentSession(saved, type: subagent.type)
        subagentSessions[id] = session
        return session
    }

    /// A session with what this one has, except what uses the screen: agents working together would take the browser
    /// and views from each other and from the user.
    /// How a change to the path the model gave is reviewed: by its place among the agent's own files, which on a
    /// computer are outside the workspace. There the workspace's other folders (`~/.agents` and the folders its links
    /// lead to) hold instructions and skills every agent reads, so a change in them is always reviewed. Elsewhere, it's
    /// an ordinary file of the project.
    private func writePolicy(_ path: String) -> WritePolicy {
        guard let url = try? workspace.resolve(path) else { return WritePolicy(path: path) }
        guard let home = try? workspace.resolve(agentFilesPrefix.isEmpty ? "." : agentFilesPrefix) else { return .reviewed }
        let agentFiles = Workspace(root: home)
        if agentFiles.contains(url) { return WritePolicy(path: agentFiles.relativePath(url)) }
        if computer != nil, workspace.additionalRoots.contains(where: { Workspace(root: $0).contains(url) }) { return .reviewed }
        return .ordinary
    }

    /// A computer's shell. Computers are Macs: the iPhone never asks for one.
    private static func computerShell(workspace: Workspace) -> AgentTool {
        #if os(macOS)
        computerShellTool(workspace: workspace)
        #else
        preconditionFailure("A computer's shell runs on macOS")
        #endif
    }

    private func makeSubagentSession(_ conversation: Conversation, type: SubagentType) -> AgentSession {
        let session = AgentSession(
            conversation: conversation, settings: settings, workspace: workspace, store: store.subagents(of: self.conversation.id),
            workspaceName: workspaceName, computer: computer, scriptRuntime: scriptRuntime, viewPresenter: nil, widgetPreviewer: nil, browser: nil,
            remoteShell: remoteShell, linux: linux, secrets: secrets, deviceActions: deviceActions, connections: nil, chats: nil,
            role: SubagentRole(type: type, parent: self.conversation.id, parentStore: store) { [weak self] in
                guard let self else { return [] }
                return askedTranscript + messagesWithQueued
            },
            // The stream function reads the parent's settings, which are the subagent's too.
            requestSettings: SessionSettings(), streamFunction: streamFunction, accountStreamFunction: accountStreamFunction, onStop: nil)
        session.onActivity = { [weak self] activity in
            if activity == .progressed { self?.onActivity?(.progressed) }
        }
        return session
    }

    /// Runs a `subagent` call: starts an agent, or continues one, and returns its report when it's done.
    func runSubagent(_ request: SubagentRequest) async throws -> AgentToolResult {
        while workingSubagentIds.count >= maxWorkingSubagents {
            await withCheckedContinuation { slotWaiters.append($0) }
        }
        try Task.checkCancellation()

        let session: AgentSession
        let id: UUID
        if let existing = request.id {
            guard let found = subagentSession(existing) else { throw SubagentError.unknown(existing.uuidString) }
            guard !workingSubagentIds.contains(existing), !found.isRunning else {
                throw SubagentError("That agent is still working. Wait for its report.")
            }
            (session, id) = (found, existing)
        } else {
            let new = Conversation(title: request.title, folder: conversation.folder)
            session = makeSubagentSession(new, type: request.type)
            id = new.id
            subagentSessions[id] = session
        }
        workingSubagentIds.insert(id)
        defer {
            workingSubagentIds.remove(id)
            let waiting = slotWaiters
            slotWaiters = []
            for waiter in waiting { waiter.resume() }
        }
        // What steered this agent may be in the task it gives.
        if readUntrusted { session.noteUntrustedResult() }
        session.send(request.prompt)
        // After it started, so whoever sees the record sees it working.
        var records = conversation.subagents ?? []
        if let index = records.firstIndex(where: { $0.id == id }) {
            records[index].callIds.append(request.callId)
            records[index].updatedAt = Date()
        } else {
            records.append(Subagent(id: id, type: request.type, title: request.title, callIds: [request.callId]))
        }
        conversation.subagents = records
        save()

        await withTaskCancellationHandler {
            await session.waitUntilIdle()
        } onCancel: {
            Task { @MainActor in
                // Again until it ends: a stop before its first request has nothing to stop yet.
                while session.isRunning {
                    session.stop()
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        if let index = conversation.subagents?.firstIndex(where: { $0.id == id }) {
            conversation.subagents?[index].updatedAt = Date()
            save()
        }
        try Task.checkCancellation()
        return session.report(id: id)
    }

    private func waitUntilIdle() async {
        while isRunning {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    /// What a finished subagent's call returns: its last message, or why there is none.
    private func report(id: UUID) -> AgentToolResult {
        let text = (messages.last?.assistant?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let failure = failure
        var parts: [String] = []
        if let failure { parts.append("The agent didn't finish: \(failure)") }
        if !text.isEmpty {
            parts.append(truncateForModel(text).text)
        } else if failure == nil {
            parts.append("The agent ended without a report.")
        }
        parts.append(subagentNote(id))
        return AgentToolResult(text: parts.joined(separator: "\n\n"), isError: failure != nil)
    }

    /// Decides whether a call runs. Ordinary file changes and lookups do; code, commands and changes to what steers
    /// the agent go to the reviewer (`ActionReviewer`), or to the user in manual review, and the agent hears why when
    /// one is blocked.
    private func review(_ context: BeforeToolCallContext) async -> BeforeToolCallResult? {
        let name = context.toolCall.name
        var files: [String: String] = [:]
        if name == iosToolName {
            // Always: the code can use anything the app can.
        } else if name == chatsToolName {
            // What another chat's agent is asked or allowed to do; reading, listing and waiting change nothing.
            let action = (context.arguments["action"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard chatActionsReviewed.contains(action) else { return nil }
            // Chats that set each other to work could go on without the user forever.
            guard !worksForAnotherChat else {
                return BeforeToolCallResult(block: true, reason: "Another chat's agent sent the last message here, so you can read "
                    + "and wait for chats but not start, message, answer or stop them. Say in your reply what you'd have asked them.")
            }
        } else if name == subagentToolName {
            // Each of the agent's actions is reviewed when it takes it. But a run whose actions no longer go through
            // can't have another agent try them.
            guard blocksInARow >= ActionReview.blocksInARow else { return nil }
        } else if name == browserToolName {
            // The user watches the rest. These hand over their files, or what they copied in another app.
            guard browserActionsReviewed.contains(context.arguments["action"]?.stringValue ?? "") else { return nil }
            // Which site would get it. Only its address: the rest of a URL is the page's to write.
            if let page = try? await browser?.perform(.tabs), let url = URL(string: page.url), let host = url.host() {
                files["website"] = "\(url.scheme ?? "")://\(host)"
            }
        } else if name == shellToolName {
            let command = context.arguments["command"]?.stringValue ?? ""
            // A saved command's code was reviewed when it was saved.
            if !readUntrusted, runsOnlySavedCommands(command) { return nil }
            files = savedCommandSources(command)
        } else if name == "write" || name == "edit" {
            let path = context.arguments["path"]?.stringValue ?? ""
            switch writePolicy(path) {
            case .ordinary: return nil
            case .memory:
                guard role == nil else {
                    return BeforeToolCallResult(block: true, reason: "Only the main agent saves memories. Put what's worth remembering in your report.")
                }
                guard settings.saveMemories else {
                    return BeforeToolCallResult(block: true, reason: "Memory is off in Settings, so don't save memories.")
                }
                guard readUntrusted else { return nil }
            case .reviewed: break
            }
            if let url = try? workspace.resolve(path), let before = try? String(contentsOf: url, encoding: .utf8) {
                files[path] = before
            }
        } else {
            return nil
        }

        guard blocksInARow < ActionReview.blocksInARow else {
            blocksInARow += 1
            return BeforeToolCallResult(
                block: true, reason: ActionReview.closed, terminate: blocksInARow >= ActionReview.blocksBeforeEnding)
        }
        let action = ReviewedAction(tool: name, arguments: context.arguments, files: files)
        if settings.actionReview == .manual {
            let allowed = await askUser(ActionApproval(
                action, purpose: context.arguments["purpose"]?.stringValue, subagent: role == nil ? nil : conversation.title,
                readUntrusted: readUntrusted, chat: name == chatsToolName ? titleOfChat(context.arguments) : nil))
            blocksInARow = allowed ? 0 : blocksInARow + 1
            return allowed ? nil : BeforeToolCallResult(block: true, reason: ActionReview.declined)
        }
        let verdict: ReviewVerdict = if settings.usesOnDeviceModel, settings.reviewModel == nil {
            .undecided(reason: "Checking actions needs an online model.")
        } else {
            await reviewer.review(
                action,
                // Without the call itself, which the reviewer gets in full.
                transcript: reviewedTranscript(context.context.messages).map { $0.removingToolCall(context.toolCall.id) },
                instructions: (try? String(contentsOf: workspace.root.appendingPathComponent(AgentFiles.instructions), encoding: .utf8)) ?? "",
                readUntrusted: readUntrusted)
        }
        switch verdict {
        case .allow:
            blocksInARow = 0
            return nil
        case let .block(reason):
            blocksInARow += 1
            return BeforeToolCallResult(block: true, reason: ActionReview.blocked(reason))
        case let .undecided(reason):
            blocksInARow += 1
            return BeforeToolCallResult(block: true, reason: ActionReview.unchecked(reason))
        }
    }

    private func titleOfChat(_ arguments: JSONObject) -> String? {
        guard let chats, let id = arguments["id"]?.stringValue else { return nil }
        return LocalChatHost.title(id: id, in: chats)
    }

    /// What the reviewer reads: the chats this one works for, then this one. A subagent's is the user's conversation followed by its own actions: the messages it was
    /// sent are the main agent's, which mustn't pass for the user's.
    private func reviewedTranscript(_ messages: [AgentMessage]) -> [AgentMessage] {
        guard let role else { return askedTranscript + messages }
        return role.parentTranscript() + messages.filter { if case .llm(.user) = $0 { false } else { true } }
    }

    /// Shows an action to the user and waits for the answer, however long it takes. Stop counts as no. Swift pi
    /// prepares calls one at a time, so there is never more than one.
    private func askUser(_ approval: ActionApproval) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                approvalAnswer = continuation
                ownApproval = approval
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.answerApproval(approval.id, allowed: false) }
        }
    }

    /// Answers the pending approval; one that was already answered is left alone.
    public func answerApproval(_ id: ActionApproval.ID, allowed: Bool) {
        guard ownApproval?.id == id else {
            for session in subagentSessions.values { session.answerApproval(id, allowed: allowed) }
            return
        }
        ownApproval = nil
        approvalAnswer?.resume(returning: allowed)
        approvalAnswer = nil
    }

    private var reviewer: ActionReviewer {
        let review = settings.reviewSettings
        // The chat's requests carry the chat account's key, and may move to the on-device model.
        let stream = settings.reviewModel.flatMap { accountStreamFunction?($0.account) } ?? streamFunction
        return ActionReviewer(
            quickModel: review.assistantModel, carefulModel: review.model, carefulReasoning: review.reasoning ? .low : nil,
            headers: review.requestHeaders(conversation: conversation.id), streamFunction: stream)
    }

    /// The source of every saved command and skill script a command line names, by path.
    private func savedCommandSources(_ text: String) -> [String: String] {
        guard let script = try? ShellScript(parsing: text) else { return [:] }
        var sources: [String: String] = [:]
        for step in script.steps where step.command.name == runSkillProgramName {
            guard let script = try? SkillScript(arguments: step.command.arguments, workspace: workspace) else { continue }
            sources[script.path] = script.source
        }
        for step in script.steps where !ShellHost.builtInNames.contains(step.command.name) {
            let path = "\(AgentFiles.commandsDirectory)/\(step.command.name).js"
            guard let url = try? workspace.resolve(path), let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            sources[path] = source
        }
        return sources
    }

    /// Whether a command line runs nothing but saved code (commands in `commands/` and the scripts of skills, whose files
    /// are all reviewed when they're written) and the programs that only join it.
    private func runsOnlySavedCommands(_ text: String) -> Bool {
        guard let script = try? ShellScript(parsing: text), !script.steps.isEmpty else { return false }
        var saved = false
        for step in script.steps {
            let name = step.command.name
            if ["echo", "true", "false", "help"].contains(name) { continue }
            if name == runSkillProgramName {
                guard (try? SkillScript(arguments: step.command.arguments, workspace: workspace)) != nil else { return false }
                saved = true
                continue
            }
            guard !ShellHost.builtInNames.contains(name),
                  let url = try? workspace.resolve("\(AgentFiles.commandsDirectory)/\(name).js"),
                  FileManager.default.fileExists(atPath: url.path)
            else { return false }
            saved = true
        }
        return saved
    }

    private func handle(_ event: AgentEvent) {
        if isRunning { onActivity?(.progressed) }
        switch event {
        case let .messageStart(message), let .messageUpdate(message, _):
            streamingMessage = message.assistant
        case let .messageEnd(message):
            streamingMessage = nil
            messages.append(message)
            // With a cut coming, what the run still takes in goes with it, and the queued message is the one to keep.
            if interruption?.cut == nil, case let .llm(.user(user)) = message, let index = queued.firstIndex(where: { $0.sent == SentMessage(user.content) }) {
                queuedIds[messages.count - 1] = queued[index].id
                queued.remove(at: index)
            }
            // Saved as the run goes, so closing the app mid-run keeps what it has done.
            conversation.messages = messages
            save()
        case let .toolExecutionStart(id, _, _):
            runningToolCalls.insert(id)
        case let .toolExecutionEnd(id, _, _, _, _):
            runningToolCalls.remove(id)
        case .agentEnd:
            finishRun()
        default:
            break
        }
    }

    private func save() {
        guard !isDiscarded else { return }
        do {
            try store.save(conversation)
        } catch {
            notice = "Couldn't save the conversation: \(error.localizedDescription)"
        }
    }

    /// Ends the run in the UI and saves. Runs as the `agentEnd` event is handled, so every message event of the run
    /// has been applied: the event stream is the only source of `messages`.
    private func finishRun() {
        let interruption = interruption
        // A response that failed on the model's window is retried once over a compacted conversation.
        if isRunning, interruption == nil, !recoveredFromOverflow, let last = messages.last?.assistant, last.stopReason == .error, isOverflow(last) {
            recoveredFromOverflow = true
            runTask = Task {
                if await !recoverFromOverflow() { finishRun() }
            }
            return
        }
        self.interruption = nil
        if let cut = interruption?.cut { cutTranscript(at: cut) }
        isRunning = false
        streamingMessage = nil
        runningToolCalls = []
        conversation.messages = messages
        conversation.updatedAt = Date()
        if conversation.title == "New chat", let title = Conversation.title(for: messages) {
            conversation.title = title
        }
        save()
        guard !isDiscarded else { return }
        // The run took the message in just as it was interrupted for it: it still gets its answer.
        if let interruption, !queued.contains(where: { $0.id == interruption.id }), messages.last?.assistant?.stopReason == .aborted {
            retry()
            return
        }
        // Messages the run didn't take in start the next one.
        runQueued(cut: interruption?.cut != nil)
    }
}

struct MessageNotFound: LocalizedError {
    var errorDescription: String? { "That message is no longer in the chat." }
}

extension AgentMessage {
    /// The message without one of its tool calls.
    func removingToolCall(_ id: String) -> AgentMessage {
        guard case var .llm(.assistant(assistant)) = self else { return self }
        assistant.content.removeAll { if case let .toolCall(call) = $0 { call.id == id } else { false } }
        return .llm(.assistant(assistant))
    }
}

/// What an error says when the app was closed during the run.
let interruptedRunMessage = "The app closed before the reply finished."

/// The transcript of a run the app was closed in the middle of, closed where it stopped: each tool call without a
/// result gets a failed one, then a failed response that `retryTranscript` drops so Retry continues from there. A
/// transcript ending in a finished response is returned as it is.
func closingInterruptedRun(_ messages: [AgentMessage], subagents: [Subagent] = []) -> [AgentMessage] {
    guard let lastIndex = messages.lastIndex(where: { if case .llm(.system) = $0 { false } else if case .llm = $0 { true } else { false } }) else { return messages }
    if let last = messages[lastIndex].assistant, last.stopReason != .toolUse { return messages }
    // The calls of the last response that asked for tools, without a result.
    var closed = messages
    if let callIndex = messages.lastIndex(where: { $0.assistant != nil }), let response = messages[callIndex].assistant, response.stopReason == .toolUse {
        let answered = Set(messages[callIndex...].compactMap { if case let .llm(.toolResult(result)) = $0 { result.toolCallId } else { nil } })
        for call in response.toolCalls where !answered.contains(call.id) {
            // Its agent's work is saved, so it can go on rather than start over.
            let agent = subagents.first { $0.callIds.contains(call.id) }.map { " " + subagentNote($0.id) } ?? ""
            closed.append(.llm(.toolResult(ToolResultMessage(
                toolCallId: call.id, toolName: call.name, content: [.text(TextContent(text: interruptedRunMessage + agent))], isError: true))))
        }
    }
    let model = messages.last { $0.assistant != nil }?.assistant
    closed.append(.llm(.assistant(AssistantMessage(
        api: model?.api ?? "unknown", provider: model?.provider ?? "unknown", model: model?.model ?? "unknown",
        stopReason: .error, errorMessage: interruptedRunMessage))))
    return closed
}

/// The transcript to retry from: without the failed responses at its end.
func retryTranscript(_ messages: [AgentMessage]) -> [AgentMessage] {
    var messages = messages
    while let last = messages.last?.assistant, last.stopReason == .error || last.stopReason == .aborted {
        messages.removeLast()
    }
    return messages
}
