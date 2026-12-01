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
    /// `isView` a saved view, which can be allowed for the rest of the conversation.
    public static func fileChange(toolName: String, path: String, exists: Bool, inWorkspace: Bool, steersAgent: Bool = false, isView: Bool = false) -> ApprovalRequest {
        let place = inWorkspace ? "your workspace" : "another app's container"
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
        return ApprovalRequest(title: title, message: message, offersAllowForChat: isView)
    }

    /// An `ios` run: the model's stated purpose, then the start of the code.
    public static func scriptRun(purpose: String, code: String) -> ApprovalRequest {
        let limit = 800
        let shown = code.count > limit ? String(code.prefix(limit)) + "\n…" : code
        let reason = purpose.isEmpty ? "The agent wants to run code on your iPhone." : purpose
        return ApprovalRequest(
            title: "Run Code on Your iPhone?",
            message: "\(reason)\n\nIt can use anything the app can, including data you've allowed it to access.\n\n\(shown)",
            offersAllowForChat: true)
    }

    /// A `shell` command: the computers it connects to, then the command line.
    public static func command(_ text: String) -> ApprovalRequest {
        let limit = 800
        let shown = text.count > limit ? String(text.prefix(limit)) + "\n…" : text
        let hosts = shellDestinations(text)
        let reason = hosts.isEmpty
            ? "The agent wants to run a command. It can download files into your workspace."
            : "The agent wants to run a command that connects to \(ListFormatter.localizedString(byJoining: hosts)) with the app's SSH key."
        return ApprovalRequest(title: "Run Command?", message: "\(reason)\n\n\(shown)", offersAllowForChat: true)
    }
}

/// The user's answer to an `ApprovalRequest`.
public enum ApprovalAnswer: Sendable {
    case deny
    case allow
    /// Allow, and don't ask again for script runs (or view changes, or commands) in this conversation.
    case allowForChat
}

/// The instructions every conversation starts with.
public func systemPrompt(workspaceName: String, date: Date = Date(), containerAccess: Bool = false, scripts: Bool = false, browser: Bool = false, ssh: Bool = false) -> String {
    let day = date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    let appsTool = containerAccess ? "\n- apps: list other apps' containers you can read and write" : ""
    let containers = containerAccess
        ? """

    Paths that start with /apps/<bundle id>/ or /app-groups/<group id>/ reach another app's files. List the \
    containers with apps first. ls and find report paths relative to the container's root, so add that prefix \
    before using them in another call. Changing another app's files can affect that app, so prefer copying a file \
    into the workspace before editing it.
    """
        : ""
    let sshPrograms = ssh ? ", ssh and scp" : ""
    let sshElsewhere = ssh ? ", and anything else can run on a computer the user reaches with ssh" : ""
    return """
    You are stupid agent, an assistant that runs on the user's iPhone. You can work with files in the user's \
    workspace, a folder the user also sees in the Files app as "\(workspaceName)".

    Tools:
    - read: read a file (text or image)
    - write: create or overwrite a file
    - edit: change part of a file by exact text replacement
    - ls: list a directory
    - find: find files by glob pattern
    - grep: search file contents
    - sqlite: query a SQLite database read-only\(appsTool)
    - web_search: search the web for current information
    - web_fetch: read a web page or other URL
    - shell: curl and wget to download files into the workspace\(ssh ? ", ssh and scp to run commands on and copy files to and from the user's computers and servers" : "")\(scripts ? ", and the commands you saved in commands/" : "")\(browser ? "\n- browser: use web pages in a browser the user sees, with their logins: click, type, read and screenshot" : "")
    - javascript: run JavaScript for calculations and data processing; it can read workspace files but not change them\(scripts ? "\n- ios: run JavaScript with the iOS SDK (location, calendars, notifications, device settings and more)\n- ios_api: look up an iOS class or protocol's members by their JavaScript names; check names here before an ios run\n- show_view: show a native, interactive view saved in views/\n- use_view: tap, type and read the view on screen to check it works" : "")

    Paths are relative to the workspace root. The shell runs only curl and wget\(sshPrograms)\(scripts ? " and saved commands" : ""): \
    there are no other programs on the iPhone, but javascript covers calculations, parsing and transforming data\(sshElsewhere). Search the web for anything recent or that you're unsure of. Read a \
    file before you edit it, and prefer edit over rewriting a whole file. Keep answers short; the user reads them on a phone. Today is \(day).\(containers)

    Instructions and memory:
    - AGENTS.md holds the user's instructions; it is in this prompt. Change it only when the user asks, and the user \
    approves the change.
    - Memory: see the memory section below.\(scripts ? scriptsPrompt : "")
    """
}

/// How to use memory, as a prompt section so the Save Memories setting applies mid-conversation.
let memoryGuidance = """
    # Memory
    memory/ is your memory across conversations: one fact per file (memory/<short-name>.md) and one line per memory \
    in memory/MEMORY.md (- [Title](file.md): what it's about). The index is in this prompt; read a memory file when \
    it's relevant. Save what will help later: who the user is, their preferences and corrections, ongoing plans, with \
    absolute dates. Don't save secrets, what the workspace already holds, or details of this conversation only. \
    Update a memory rather than adding a duplicate, and delete one that turned out wrong. Memory saves need no \
    approval, so keep them accurate. The user can see, edit and delete memories in Settings → Memory.
    """

let memoryOffGuidance = """
    # Memory
    Memory is off in Settings: don't read or write memory/, and don't offer to remember things.
    """

/// The system prompt's part about saved script tools.
private let scriptsPrompt = """

    - tools/ holds scripts you saved as tools. When an ios script works and the user will want it again, save it as \
    tools/<name>.js (lowercase, digits, underscores): the first line is // tool: {"description": "...", "parameters": \
    {JSON schema}}, the rest is the script's body, which reads its arguments from args. It becomes a tool named \
    <name> from your next step and runs without asking, so saving one always asks the user.
    - commands/ holds programs you wrote for the shell tool. For command-line work the user will want again (a \
    deploy, a backup, a status check across computers), save commands/<name>.js: the first line is // command: \
    {"description": "...", "usage": "<name> <args>"}, the rest is the body of an async function that reads argv (an \
    array of strings) and returns stdout as a string, or {stdout, stderr, exitCode}. Besides the iOS SDK it can use \
    host.ssh.run(destination, command), host.ssh.download(destination, remotePath, path), \
    host.ssh.upload(path, destination, remotePath), host.download(url, {path}) and host.exec(commandLine). It's a \
    shell program from your next step and runs without asking, so saving one always asks the user.
    - views/ holds views you built: screens the user opens again, such as a tracker, a timer, a form or a dashboard. \
    When the user wants something to look at or use rather than an answer, write views/<name>.js and show it with \
    show_view (its description says how). Then try it with use_view and fix what doesn't work before you say it's \
    done. Views keep their own data, so update one rather than making another.
    """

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
    @ObservationIgnored private let containers: (any AppContainerAccess)?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var approvalContinuation: CheckedContinuation<ApprovalAnswer, Never>?
    @ObservationIgnored private let scriptRuntime: (any ScriptRuntime)?
    @ObservationIgnored private let viewPresenter: (any ViewPresenter)?
    @ObservationIgnored private let browser: (any BrowserDriver)?
    @ObservationIgnored private let remoteShell: (any RemoteShell)?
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

    public init(
        conversation: Conversation,
        settings: ModelSettings,
        workspace: Workspace,
        store: ConversationStore,
        workspaceName: String = "stupid agent",
        containers: (any AppContainerAccess)? = nil,
        scriptRuntime: (any ScriptRuntime)? = nil,
        viewPresenter: (any ViewPresenter)? = nil,
        browser: (any BrowserDriver)? = nil,
        remoteShell: (any RemoteShell)? = nil,
        streamFunction: @escaping StreamFunction = defaultStreamFunction,
        onStop: (@Sendable () -> Void)? = nil
    ) {
        self.conversation = conversation
        self.onStop = onStop
        self.settings = settings
        self.streamFunction = streamFunction
        self.store = store
        self.workspace = workspace
        self.containers = containers
        self.scriptRuntime = scriptRuntime
        self.viewPresenter = viewPresenter
        self.browser = browser
        self.remoteShell = remoteShell
        messages = conversation.messages
        let containerAccess = settings.allowOtherApps && (containers?.isAvailable ?? false)
        agent = Agent(
            model: settings.model,
            systemPrompt: systemPrompt(workspaceName: workspaceName, containerAccess: containerAccess, scripts: scriptRuntime != nil, browser: browser != nil, ssh: remoteShell != nil),
            tools: Self.tools(workspace: workspace, settings: settings, containers: containers, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter, browser: browser, remoteShell: remoteShell).tools,
            messages: conversation.messages,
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
        // Subscribe and install the hooks before the first run.
        setupTask = Task { [weak self] in
            let events = await agent.events()
            await agent.configure { agent in
                agent.beforeToolCall = beforeToolCall
                agent.prepareNextTurn = prepareNextTurn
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
        let tools = Self.tools(workspace: workspace, settings: settings, containers: containers, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter, browser: browser, remoteShell: remoteShell).tools
        Task {
            await agent.setModel(settings.model)
            await agent.setThinkingLevel(settings.reasoning ? settings.thinkingLevel : .off)
            await agent.setStreamOptions(StreamOptions(headers: Self.headers(for: settings)))
            await agent.setTools(tools)
        }
    }

    /// The built-in tools, plus `ios`, `show_view` and the saved script tools when the app has a script runtime.
    /// `problems` says which saved scripts couldn't be loaded.
    static func tools(
        workspace: Workspace, settings: ModelSettings, containers: (any AppContainerAccess)?, scriptRuntime: (any ScriptRuntime)?,
        viewPresenter: (any ViewPresenter)? = nil, browser: (any BrowserDriver)? = nil, remoteShell: (any RemoteShell)? = nil
    ) -> (tools: [AgentTool], problems: [String]) {
        let shell = ShellHost(workspace: workspace, remote: remoteShell, runtime: scriptRuntime).programs()
        var tools = agentFileTools(workspace: workspace, containers: settings.allowOtherApps ? containers : nil)
            + webTools(searchProvider: settings.webSearchProvider)
            + [javaScriptTool(workspace: workspace), shellTool(workspace: workspace, programs: shell.programs)]
        if let browser { tools.append(browserTool(driver: browser, acceptsImages: settings.acceptsImages)) }
        guard let scriptRuntime else { return (tools, shell.problems) }
        tools += [iosTool(runtime: scriptRuntime), iosAPITool()]
        if let viewPresenter {
            tools += [showViewTool(workspace: workspace, presenter: viewPresenter), useViewTool(presenter: viewPresenter, acceptsImages: settings.acceptsImages)]
        }
        let saved = savedScriptTools(workspace: workspace, runtime: scriptRuntime, reservedNames: Set(tools.map(\.name)))
        return (tools + saved.tools, saved.problems + shell.problems)
    }

    /// The prompt sections the workspace files and settings give now: instructions, how to use memory and its index
    /// (or that memory is off), and saved tools that didn't load.
    private func workspaceSections(problems: [String]) -> [SystemSection] {
        let problemsText = problems.isEmpty
            ? nil
            : "# Saved tools and commands that didn't load\n\n" + problems.map { "- \($0)" }.joined(separator: "\n")
        let files = settings.saveMemories
            ? AgentFiles.contextFiles
            : AgentFiles.contextFiles.filter { $0.path != AgentFiles.memoryIndex }
        var sections = contextSections(workspace: workspace, files: files)
        if !settings.saveMemories {
            sections.append(SystemSection(name: "memory", text: nil))
        }
        return sections + [
            SystemSection(name: Self.memoryGuidanceSection, text: settings.saveMemories ? memoryGuidance : memoryOffGuidance),
            SystemSection(name: Self.toolProblemsSection, text: problemsText),
        ]
    }

    private static let toolProblemsSection = "saved-tool-problems"
    private static let memoryGuidanceSection = "memory-guidance"
    private static var managedSections: Set<String> {
        AgentFiles.sectionNames.union([toolProblemsSection, memoryGuidanceSection])
    }

    /// The tools and the system message that bring a transcript up to date with the workspace files.
    private func workspaceState(transcript: [AgentMessage]) -> (tools: [AgentTool], update: AgentMessage?) {
        let (tools, problems) = Self.tools(workspace: workspace, settings: settings, containers: containers, scriptRuntime: scriptRuntime, viewPresenter: viewPresenter, browser: browser, remoteShell: remoteShell)
        let update = systemSectionUpdate(
            messages: transcript.compactMap(\.message), desired: workspaceSections(problems: problems), managed: Self.managedSections)
        return (tools, update.map { .llm(.system($0)) })
    }

    /// Between turns: picks up the agent's own changes to its instructions, memory and saved tools.
    private func refreshedTurn(_ turn: AgentTurnContext) -> AgentLoopTurnUpdate? {
        var context = turn.context
        let (tools, update) = workspaceState(transcript: context.messages)
        context.tools = tools
        return AgentLoopTurnUpdate(context: context, messages: update.map { [$0] })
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
        runTask = Task {
            await setupTask?.value
            // The previous run reports its end before the agent is idle.
            await agent.waitForIdle()
            do {
                // The workspace files may have changed since the last run, in the Files app or another conversation.
                let (tools, update) = workspaceState(transcript: await agent.state.messages)
                await agent.setTools(tools)
                try await agent.prompt((update.map { [$0] } ?? []) + [prompt])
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
        messages = retryTranscript(messages)
        runTask = Task {
            await setupTask?.value
            await agent.waitForIdle()
            do {
                try await agent.setMessages(retryTranscript(await agent.state.messages))
                await agent.setTools(workspaceState(transcript: []).tools)
                try await agent.continueRun()
            } catch {
                notice = error.localizedDescription
                finishRun()
            }
        }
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
            guard settings.confirmScriptRuns, !scriptsAllowedForChat else { return nil }
            request = .scriptRun(
                purpose: context.arguments["purpose"]?.stringValue ?? "", code: context.arguments["code"]?.stringValue ?? "")
        } else if name == shellToolName {
            guard settings.confirmCommands, !commandsAllowedForChat else { return nil }
            request = .command(context.arguments["command"]?.stringValue ?? "")
        } else if name == "write" || name == "edit" {
            let path = context.arguments["path"]?.stringValue ?? ""
            let container = ContainerPath.parse(path)
            let policy: WritePolicy
            if let container {
                // The app's own container holds the workspace: reaching AGENTS.md or tools/ through it still asks.
                policy = container.identifier == Bundle.main.bundleIdentifier ? .alwaysAsk : .setting
            } else {
                policy = WritePolicy(path: (try? workspace.resolve(path)).map(workspace.relativePath) ?? path)
            }
            switch policy {
            case .memory:
                guard settings.saveMemories else {
                    return BeforeToolCallResult(block: true, reason: "Memory is off in Settings, so don't save memories.")
                }
                return nil
            case .setting: guard settings.confirmFileChanges else { return nil }
            case .alwaysAsk: break
            case .view: guard !viewsAllowedForChat else { return nil }
            }
            request = .fileChange(
                toolName: name, path: path, exists: await fileExists(at: path), inWorkspace: container == nil,
                steersAgent: policy == .alwaysAsk, isView: policy == .view)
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

    /// Whether a path the agent named exists, in the workspace or in another app's container.
    private func fileExists(at path: String) async -> Bool {
        if let parsed = ContainerPath.parse(path) {
            guard let containers, containers.isAvailable else { return false }
            let all = (try? await containers.containers()) ?? []
            guard let container = all.first(where: { $0.kind == parsed.kind && $0.identifier == parsed.identifier }),
                  let root = try? await containers.root(for: container) else { return false }
            return FileManager.default.fileExists(atPath: root.appendingPathComponent(parsed.relativePath).path)
        }
        return (try? workspace.resolve(path)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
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
