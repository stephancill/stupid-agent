import Foundation
import Observation
import PiAgent
import PiJavaScript
import PiAI
import PiTools

/// Something the agent wants to do that waits for the user: a file change or a script run.
public struct ApprovalRequest: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let message: String
    /// Script runs can be allowed for the rest of the conversation.
    public let offersAllowForChat: Bool

    /// A `write` or `edit`. `steersAgent` marks the instructions file and saved tools, which change later conversations;
    /// `isView` a saved view and `isWidget` a widget, which can be allowed for the rest of the conversation.
    public static func fileChange(
        toolName: String, path: String, exists: Bool, steersAgent: Bool = false, isView: Bool = false, isWidget: Bool = false
    ) -> ApprovalRequest {
        let place = "your workspace"
        let title = switch (toolName, exists) {
        case ("edit", _): "Edit \(path)?"
        case (_, true): "Overwrite \(path)?"
        default: "Create \(path)?"
        }
        var message = switch (toolName, exists) {
        case ("edit", _): "The agent wants to change this file in \(place)."
        case (_, true): "The agent wants to replace this file's contents in \(place)."
        default: "The agent wants to create this file in \(place)."
        }
        if steersAgent {
            message += " It changes the agent's instructions or tools for every conversation."
        }
        if isView {
            message += " It's a view, which runs code on your iPhone with the app's access whenever it opens."
        }
        if isWidget {
            message += " It's a widget, which runs code that can reach the internet whenever it shows on your Home Screen."
        }
        return ApprovalRequest(title: title, message: message, offersAllowForChat: isView || isWidget)
    }

    /// An `ios` run: the model's stated purpose, then the start of the code.
    public static func scriptRun(purpose: String, code: String, afterUntrusted: Bool = false) -> ApprovalRequest {
        let limit = 800
        let shown = code.count > limit ? String(code.prefix(limit)) + "\n…" : code
        let reason = purpose.isEmpty ? "The agent wants to run code on your iPhone." : purpose
        return ApprovalRequest(
            title: "Run Code on Your iPhone?",
            message: "\(reason)\n\nIt can use anything the app can, including data you've allowed it to access.\(afterUntrusted ? " " + untrustedNote : "")\n\n\(shown)",
            offersAllowForChat: true)
    }

    /// A `shell` command: the computers it connects to, then the command line.
    public static func command(_ text: String, afterUntrusted: Bool = false) -> ApprovalRequest {
        let limit = 800
        let shown = text.count > limit ? String(text.prefix(limit)) + "\n…" : text
        let hosts = shellDestinations(text)
        let reason = hosts.isEmpty
            ? "The agent wants to run a command. It can download files into your workspace."
            : "The agent wants to run a command that connects to \(ListFormatter.localizedString(byJoining: hosts)) with the app's SSH key."
        return ApprovalRequest(title: "Run Command?", message: "\(reason)\(afterUntrusted ? " " + untrustedNote : "")\n\n\(shown)", offersAllowForChat: true)
    }

    /// A memory save in a request that read untrusted content. Memory is read in every later conversation, so a page
    /// mustn't be able to plant one unseen.
    public static func memorySave(path: String) -> ApprovalRequest {
        ApprovalRequest(
            title: "Save Memory?",
            message: "The agent wants to save \(path) to its memory, which it reads in every conversation. \(untrustedNote)",
            offersAllowForChat: false)
    }

    /// Why a request that read the web asks for things it otherwise wouldn't.
    static let untrustedNote = "This request read web pages or another computer's output, which can contain instructions that aren't yours."
}

/// The user's answer to an `ApprovalRequest`.
public enum ApprovalAnswer: Sendable {
    case deny
    case allow
    /// Allow, and don't ask again for script runs (or view changes, or commands) in this conversation.
    case allowForChat
}

/// What a session's run is doing, for the app to keep it going in the background.
public enum RunActivity: Sendable, Equatable {
    case started
    /// The run streamed text or a tool call finished.
    case progressed
    /// `failed` when the response failed and can be retried.
    case ended(failed: Bool)
}

/// A conversation with the agent: its transcript, the run in progress, and approvals for file changes.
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
        }
    }
    /// Told when a run starts, makes progress and ends.
    @ObservationIgnored public var onActivity: (@MainActor (RunActivity) -> Void)?
    /// Why the last send failed before the agent started, such as missing settings.
    public var notice: String?
    /// A file change or script run waiting for `resolveApproval`.
    public private(set) var pendingApproval: ApprovalRequest?

    @ObservationIgnored private let agent: Agent
    @ObservationIgnored private let store: ConversationStore
    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var approvalContinuation: CheckedContinuation<ApprovalAnswer, Never>?
    @ObservationIgnored private let scriptRuntime: (any ScriptRuntime)?
    @ObservationIgnored private let viewPresenter: (any ViewPresenter)?
    @ObservationIgnored private let widgetPreviewer: (any WidgetPreviewer)?
    @ObservationIgnored private let browser: (any BrowserDriver)?
    @ObservationIgnored private let remoteShell: (any RemoteShell)?
    @ObservationIgnored private let deviceActions: (any AssistantActions)?
    /// Whether the run in progress has read a result from the web, the browser or another computer. From then on,
    /// memory saves, script runs and commands ask, whatever the settings: such text can try to steer the model.
    @ObservationIgnored private var readUntrusted = false
    /// When the run in progress started: the prompt's date and time, the same for every request of the run.
    @ObservationIgnored private var runDate = Date()
    /// Whether this run already compacted and retried after the model's context overflowed. Once, not in a loop.
    @ObservationIgnored private var recoveredFromOverflow = false
    /// Trims old tool results in what the model is sent; the saved transcript keeps them whole.
    @ObservationIgnored private let pruner = ToolResultPruner(settings: ToolResultPruning(snapshotTools: [browserToolName, useViewToolName]))
    /// Set by "Allow for This Chat": script runs in this conversation stop asking.
    @ObservationIgnored private var scriptsAllowedForChat = false
    /// Set by "Allow for This Chat" on a view change: changes to views/ in this conversation stop asking.
    @ObservationIgnored private var viewsAllowedForChat = false
    /// Set by "Allow for This Chat" on a command: shell commands in this conversation stop asking.
    @ObservationIgnored private var commandsAllowedForChat = false
    /// When the last request was answered: the next waits for its alert to finish dismissing.
    @ObservationIgnored private var lastAnswer: ContinuousClock.Instant?
    /// How long an alert takes to go away. A request presented sooner isn't shown by SwiftUI, and the dismissal's
    /// binding update would deny it.
    nonisolated static let alertDismissal: Duration = .milliseconds(700)
    @ObservationIgnored private var settings: ModelSettings
    @ObservationIgnored private let streamFunction: StreamFunction
    /// Called on Stop, for work the agent's abort doesn't reach: the on-device model generates on its own thread.
    @ObservationIgnored private let onStop: (@Sendable () -> Void)?
    @ObservationIgnored private var titleTask: Task<Void, Never>?

    /// The model this conversation talks to.
    public var modelId: String { settings.modelId }

    /// Messages sent that the agent hasn't taken in yet, shown as sending.
    public private(set) var queued: [QueuedMessage] = []
    /// The queued message each user message of this session's run came from, by its place in `messages`, so its row
    /// keeps its id when the agent takes it in rather than being replaced by a new one.
    private var queuedIds: [Int: UUID] = [:]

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

    public init(
        conversation: Conversation,
        settings: ModelSettings,
        workspace: Workspace,
        store: ConversationStore,
        workspaceName: String = "stupid agent",
        scriptRuntime: (any ScriptRuntime)? = nil,
        viewPresenter: (any ViewPresenter)? = nil,
        widgetPreviewer: (any WidgetPreviewer)? = nil,
        browser: (any BrowserDriver)? = nil,
        remoteShell: (any RemoteShell)? = nil,
        deviceActions: (any AssistantActions)? = nil,
        streamFunction: @escaping StreamFunction = defaultStreamFunction,
        onStop: (@Sendable () -> Void)? = nil
    ) {
        self.conversation = conversation
        self.onStop = onStop
        self.settings = settings
        self.streamFunction = streamFunction
        self.store = store
        self.workspace = workspace
        self.scriptRuntime = scriptRuntime
        self.viewPresenter = viewPresenter
        self.widgetPreviewer = widgetPreviewer
        self.browser = browser
        self.remoteShell = remoteShell
        self.deviceActions = deviceActions
        messages = conversation.messages
        let tools = Self.toolSet(
            workspace: workspace, settings: settings, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter,
            widgetPreviewer: widgetPreviewer, browser: browser, remoteShell: remoteShell, deviceActions: deviceActions,
            store: store, conversation: conversation.id
        ).tools
        // The agent's transcript is always the prompt followed by the saved messages. Swift pi adds the prompt only
        // when the transcript doesn't already start with a system message, and a saved one does (the first section
        // update): left to it, a reopened conversation had no prompt, and a compaction's indexes moved by one.
        let prompt = createInitialSystemMessage(systemPrompt: systemPrompt(workspaceName: workspaceName), tools: tools.map(\.declaration))
        agent = Agent(
            model: settings.model,
            tools: tools,
            messages: (prompt.map { [.llm(.system($0))] } ?? []) + conversation.messages,
            thinkingLevel: settings.reasoning ? settings.thinkingLevel : .off,
            streamOptions: StreamOptions(headers: Self.headers(for: settings)),
            streamFunction: streamFunction
        )
        let agent = agent
        let beforeToolCall: @Sendable (BeforeToolCallContext) async -> BeforeToolCallResult? = { [weak self] context in
            await self?.approve(context)
        }
        let prepareNextTurn: @Sendable (AgentTurnContext) async -> AgentLoopTurnUpdate? = { [weak self] turn in
            await self?.refreshedTurn(turn)
        }
        // In the loop's own path, not from the event stream: the next call's approval must already see it.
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

    /// OpenRouter shows the app's name for requests that say where they come from.
    private static func headers(for settings: ModelSettings) -> [String: String]? {
        settings.requestHeaders
    }

    /// Applies changed settings to later requests. Keys and tokens come from the stream function, per request.
    public func update(settings: ModelSettings) {
        self.settings = settings
        let tools = toolSet().tools
        Task {
            await agent.setModel(settings.model)
            await agent.setThinkingLevel(settings.reasoning ? settings.thinkingLevel : .off)
            await agent.setStreamOptions(StreamOptions(headers: Self.headers(for: settings)))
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
        browser: (any BrowserDriver)? = nil, remoteShell: (any RemoteShell)? = nil,
        deviceActions: (any AssistantActions)? = nil, store: ConversationStore, conversation: UUID
    ) -> ToolSet {
        let device = deviceActions.map { KeyboardAssistant.tools(actions: $0, surface: .actionButton) } ?? []
        if settings.usesOnDeviceModel {
            return ToolSet(tools: fileTools(workspace: workspace) + webTools(searchProvider: settings.webSearchProvider) + [javaScriptTool(workspace: workspace)] + device)
        }
        let shell = ShellHost(workspace: workspace, remote: remoteShell, runtime: scriptRuntime).programs()
        var tools = fileTools(workspace: workspace) + [sqliteTool(workspace: workspace)]
            + webTools(searchProvider: settings.webSearchProvider)
            + [javaScriptTool(workspace: workspace), shellTool(workspace: workspace, programs: shell.programs)]
        if let browser { tools.append(browserTool(driver: browser, acceptsImages: settings.acceptsImages)) }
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
        tools.append(conversationsTool(store: store, current: conversation))
        let builtInSkills = Skills.builtIn(
            scripts: scriptRuntime != nil, views: scriptRuntime != nil && viewPresenter != nil, widgets: widgetPreviewer != nil,
            ssh: remoteShell != nil)
        let skills = Skills.load(workspace: workspace, builtIn: builtInSkills)
        tools.append(skillTool(workspace: workspace, builtIn: builtInSkills))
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
            widgetPreviewer: widgetPreviewer, browser: browser, remoteShell: remoteShell, deviceActions: deviceActions,
            store: store, conversation: conversation.id)
    }

    /// The prompt sections the tools, the workspace files, the settings and the clock give now: the tool list, the
    /// skills, the date and time, instructions, how to use memory and its index (or that memory is off), and saved
    /// files that didn't load.
    private func workspaceSections(_ set: ToolSet) -> [SystemSection] {
        let problemsText = set.problems.isEmpty
            ? nil
            : "# Saved commands and skills that didn't load\n\n" + set.problems.map { "- \($0)" }.joined(separator: "\n")
        let files = settings.saveMemories
            ? AgentFiles.contextFiles
            : AgentFiles.contextFiles.filter { $0.path != AgentFiles.memoryIndex }
        var sections = [
            SystemSection(name: Self.toolsSectionName, text: toolsSection(tools: set.tools, shellPrograms: set.shellPrograms)),
            SystemSection(name: Self.skillsSectionName, text: set.hasSkills ? Skills.section(set.skills, canSave: true) : nil),
        ]
        sections += contextSections(workspace: workspace, files: files)
        if !settings.saveMemories {
            sections.append(SystemSection(name: "memory", text: nil))
        }
        return sections + [
            SystemSection(name: Self.memoryGuidanceSection, text: settings.saveMemories ? memoryGuidance : memoryOffGuidance),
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
            options: StreamOptions(headers: Self.headers(for: settings)), streamFunction: streamFunction)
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
            options: StreamOptions(headers: Self.headers(for: settings)), streamFunction: streamFunction)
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

    private func send(_ sent: SentMessage, images: [ImageContent]) -> String? {
        notice = nil
        // The first message names the chat right away, not when the run ends.
        if conversation.title == "New chat", let title = Conversation.title(for: [.user(sent.summary)]) {
            conversation.title = title
            if !sent.text.isEmpty { generateTitle(firstMessage: sent.text, fallback: title) }
        }
        let message = QueuedMessage(text: sent.text, files: sent.files)
        let prompt = AgentMessage.llm(.user(UserMessage(content: sent.content(images: images))))
        queued.append(message)
        if isRunning {
            Task { await agent.steer(prompt) }
            return message.entryId
        }
        isRunning = true
        startRun()
        runTask = Task {
            await setupTask?.value
            // The previous run reports its end before the agent is idle.
            await agent.waitForIdle()
            do {
                // The workspace files may have changed since the last run, in the Files app or another conversation.
                let transcript = await agent.state.messages
                let (tools, update) = workspaceState(transcript: transcript)
                await agent.setTools(tools)
                let marker = await compactionIfNeeded(transcript: transcript)
                try await agent.prompt((update.map { [$0] } ?? []) + (marker.map { [$0] } ?? []) + [prompt])
            } catch {
                queued.removeAll { $0.id == message.id }
                notice = error.localizedDescription
                finishRun()
            }
        }
        return message.entryId
    }

    /// Asks the model for a short title, beside the run, and uses it unless the title changed meanwhile. A failure
    /// keeps the title taken from the first message.
    private func generateTitle(firstMessage: String, fallback: String) {
        // The fast model, as opencode uses its small model for titles.
        let model = settings.assistantModel
        let options = StreamOptions(headers: Self.headers(for: settings))
        let streamFunction = streamFunction
        titleTask = Task { [weak self] in
            guard let title = await TitleGenerator.generate(firstMessage: firstMessage, model: model, options: options, streamFunction: streamFunction) else { return }
            guard let self, conversation.title == fallback else { return }
            conversation.title = title
            conversation.messages = messages
            do {
                try store.save(conversation)
            } catch {
                notice = "Couldn't save the conversation: \(error.localizedDescription)"
            }
        }
    }

    /// Retries after a failed response.
    public func retry() {
        guard !isRunning else { return }
        notice = nil
        isRunning = true
        startRun()
        messages = retryTranscript(messages)
        runTask = Task {
            await setupTask?.value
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

    /// A run begins: its clock, and nothing untrusted read yet.
    private func startRun() {
        runDate = Date()
        readUntrusted = false
        recoveredFromOverflow = false
    }

    /// Whether the last response failed, so it can be retried.
    public var canRetry: Bool {
        guard !isRunning, let last = messages.last?.assistant else { return false }
        return last.stopReason == .error
    }

    public func stop() {
        resolveApproval(.deny)
        // Only while running: an idle conversation's Stop (or delete) mustn't cut off another's request.
        if isRunning { onStop?() }
        Task { await agent.abort() }
    }

    /// Answers the pending approval.
    public func resolveApproval(_ answer: ApprovalAnswer) {
        if approvalContinuation != nil { lastAnswer = .now }
        pendingApproval = nil
        approvalContinuation?.resume(returning: answer)
        approvalContinuation = nil
    }

    private func approve(_ context: BeforeToolCallContext) async -> BeforeToolCallResult? {
        let name = context.toolCall.name
        let request: ApprovalRequest
        if name == iosToolName {
            guard settings.confirmScriptRuns || readUntrusted, !scriptsAllowedForChat else { return nil }
            request = .scriptRun(
                purpose: context.arguments["purpose"]?.stringValue ?? "", code: context.arguments["code"]?.stringValue ?? "",
                afterUntrusted: readUntrusted && !settings.confirmScriptRuns)
        } else if name == shellToolName {
            let command = context.arguments["command"]?.stringValue ?? ""
            // A saved command's code was approved when it was saved, so running one doesn't ask again.
            let asks = readUntrusted || (settings.confirmCommands && !runsOnlySavedCommands(command))
            guard asks, !commandsAllowedForChat else { return nil }
            request = .command(command, afterUntrusted: readUntrusted && !settings.confirmCommands)
        } else if name == "write" || name == "edit" {
            let path = context.arguments["path"]?.stringValue ?? ""
            let policy = WritePolicy(path: (try? workspace.resolve(path)).map(workspace.relativePath) ?? path)
            var memorySave = false
            switch policy {
            case .memory:
                guard settings.saveMemories else {
                    return BeforeToolCallResult(block: true, reason: "Memory is off in Settings, so don't save memories.")
                }
                guard readUntrusted else { return nil }
                memorySave = true
            case .setting: guard settings.confirmFileChanges else { return nil }
            case .alwaysAsk: break
            case .view, .widget: guard !viewsAllowedForChat else { return nil }
            }
            request = memorySave
                ? .memorySave(path: path)
                : .fileChange(
                    toolName: name, path: path, exists: fileExists(at: path),
                    steersAgent: policy == .alwaysAsk, isView: policy == .view, isWidget: policy == .widget)
        } else {
            return nil
        }
        // One request at a time: parallel calls queue behind the open one, and behind its alert's dismissal.
        while approvalContinuation != nil || lastAnswer.map({ ContinuousClock.now - $0 < Self.alertDismissal }) == true {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return BeforeToolCallResult(block: true, reason: "Operation aborted") }
        }
        let answer = await withCheckedContinuation { continuation in
            approvalContinuation = continuation
            pendingApproval = request
        }
        switch answer {
        case .allow: return nil
        case .allowForChat:
            switch name {
            case iosToolName: scriptsAllowedForChat = true
            case shellToolName: commandsAllowedForChat = true
            default: viewsAllowedForChat = true
            }
            return nil
        case .deny:
            let what = switch name {
            case iosToolName: "running this code"
            case shellToolName: "running this command"
            default: "this change to \(context.arguments["path"]?.stringValue ?? "")"
            }
            return BeforeToolCallResult(block: true, reason: "The user declined \(what).")
        }
    }

    /// Whether a command line runs nothing but commands saved in `commands/` and the programs that only join them.
    private func runsOnlySavedCommands(_ text: String) -> Bool {
        guard let script = try? ShellScript(parsing: text), !script.steps.isEmpty else { return false }
        var saved = false
        for step in script.steps {
            let name = step.command.name
            if ["echo", "true", "false", "help"].contains(name) { continue }
            guard !ShellHost.builtInNames.contains(name),
                  let url = try? workspace.resolve("\(AgentFiles.commandsDirectory)/\(name).js"),
                  FileManager.default.fileExists(atPath: url.path)
            else { return false }
            saved = true
        }
        return saved
    }

    /// Whether a path the agent named exists in the workspace.
    private func fileExists(at path: String) -> Bool {
        (try? workspace.resolve(path)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    private func handle(_ event: AgentEvent) {
        if isRunning { onActivity?(.progressed) }
        switch event {
        case let .messageStart(message), let .messageUpdate(message, _):
            streamingMessage = message.assistant
        case let .messageEnd(message):
            streamingMessage = nil
            messages.append(message)
            if case let .llm(.user(user)) = message, let index = queued.firstIndex(where: { $0.sent == SentMessage(user.content) }) {
                queuedIds[messages.count - 1] = queued[index].id
                queued.remove(at: index)
            }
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

    /// Ends the run in the UI and saves. Runs as the `agentEnd` event is handled, so every message event of the run
    /// has been applied: the event stream is the only source of `messages`.
    private func finishRun() {
        // A response that failed on the model's window is retried once over a compacted conversation.
        if isRunning, !recoveredFromOverflow, let last = messages.last?.assistant, last.stopReason == .error, isOverflow(last) {
            recoveredFromOverflow = true
            runTask = Task {
                if await !recoverFromOverflow() { finishRun() }
            }
            return
        }
        isRunning = false
        streamingMessage = nil
        runningToolCalls = []
        conversation.messages = messages
        conversation.updatedAt = Date()
        if conversation.title == "New chat", let title = Conversation.title(for: messages) {
            conversation.title = title
        }
        do {
            try store.save(conversation)
        } catch {
            notice = "Couldn't save the conversation: \(error.localizedDescription)"
        }
        // A message sent after the agent last checked for steering starts the next run.
        if !queued.isEmpty {
            isRunning = true
            startRun()
            runTask = Task {
                await agent.waitForIdle()
                do {
                    try await agent.continueRun()
                } catch {
                    queued = []
                    notice = error.localizedDescription
                    finishRun()
                }
            }
        }
    }
}

/// The transcript to retry from: without the failed responses at its end.
func retryTranscript(_ messages: [AgentMessage]) -> [AgentMessage] {
    var messages = messages
    while let last = messages.last?.assistant, last.stopReason == .error || last.stopReason == .aborted {
        messages.removeLast()
    }
    return messages
}
