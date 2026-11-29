import Foundation
import PiAgent
import PiAI
import PiTools
import SQLite3
@testable import StupidAgentCore
import Testing

@Suite struct ChatEntryTests {
    @Test func groupsAResponseWithItsThinkingAndTools() {
        let call = ToolCall(id: "c1", name: "read", arguments: ["path": "notes.md"])
        let messages: [AgentMessage] = [
            .llm(.system(SystemMessage(content: "prompt", timestamp: 0))),
            .user("hi"),
            .llm(.assistant(AssistantMessage(content: [.thinking(ThinkingContent(thinking: "hmm")), .text(TextContent(text: "Looking")), .toolCall(call)], api: "x", provider: "x", model: "x", stopReason: .toolUse, timestamp: 1))),
            .llm(.toolResult(ToolResultMessage(toolCallId: "c1", toolName: "read", content: [.text(TextContent(text: "contents"))], isError: false))),
            .llm(.assistant(AssistantMessage(content: [.text(TextContent(text: "Done"))], api: "x", provider: "x", model: "x", stopReason: .stop, timestamp: 2))),
        ]
        let entries = chatEntries(messages: messages, streaming: nil, runningToolCalls: [], isRunning: false)
        #expect(entries.map(\.kind) == [.user, .agent, .agent])
        #expect(entries[1].text == "Looking")
        #expect(entries[1].thinking == ["hmm"])
        #expect(entries[1].toolCalls.first?.status == .succeeded)
        #expect(entries[1].toolCalls.first?.title == "Read notes.md")
        #expect(entries[1].toolCalls.first?.output == "contents")
        #expect(entries[2].text == "Done")
    }

    @Test func namesWhatToolCallsWorkOn() {
        #expect(toolSummary(name: "ls", arguments: ["path": "."]) == "")
        #expect(toolSummary(name: "ls", arguments: ["path": "notes"]) == "notes")
        #expect(ToolCallItem(id: "1", name: "ls", summary: "", arguments: [:], status: .succeeded).title == "List")
        #expect(toolSummary(name: "grep", arguments: ["pattern": "todo", "path": "notes"]) == "todo in notes")
        #expect(ToolCallItem(id: "1", name: "web_search", summary: toolSummary(name: "web_search", arguments: ["query": "swift 6"]), arguments: [:], status: .succeeded).title == "Search the web for swift 6")
        #expect(toolSummary(name: "web_fetch", arguments: ["url": "https://www.swift.org/blog/?x=1"]) == "www.swift.org/blog/")
        #expect(ToolCallItem(id: "1", name: "javascript", summary: toolSummary(name: "javascript", arguments: ["code": "return 1"]), arguments: [:], status: .succeeded).title == "Run JavaScript")
    }

    @Test func marksUnfinishedToolCalls() {
        let call = ToolCall(id: "c1", name: "write", arguments: ["path": "a.txt"])
        let messages: [AgentMessage] = [.llm(.assistant(AssistantMessage(content: [.toolCall(call)], api: "x", provider: "x", model: "x", stopReason: .toolUse)))]
        #expect(chatEntries(messages: messages, streaming: nil, runningToolCalls: ["c1"], isRunning: true).first?.toolCalls.first?.status == .running)
        #expect(chatEntries(messages: messages, streaming: nil, runningToolCalls: [], isRunning: false).first?.toolCalls.first?.status == .interrupted)
    }

    @Test func showsErrorsAndQueuedMessages() {
        var failed = AssistantMessage(api: "x", provider: "x", model: "x", stopReason: .error)
        failed.errorMessage = "401 Invalid API key"
        let entries = chatEntries(messages: [.llm(.assistant(failed))], streaming: nil, runningToolCalls: [], isRunning: false, queued: [QueuedMessage(text: "next")])
        #expect(entries.map(\.kind) == [.notice, .user])
        #expect(entries[0].isError)
        #expect(entries[0].text == "401 Invalid API key")
        #expect(entries[1].isSending)
    }
}

@Suite struct StorageTests {
    @Test func savesListsAndDeletesConversations() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("conversations-\(UUID().uuidString)")
        let store = ConversationStore(directory: directory)
        var conversation = Conversation(messages: [.user("Plan my week\nwith details")])
        conversation.title = Conversation.title(for: conversation.messages) ?? "New chat"
        try store.save(conversation)
        #expect(store.list().map(\.title) == ["Plan my week"])
        #expect(try store.load(conversation.id) == conversation)
        try store.delete(conversation.id)
        #expect(store.list().isEmpty)
    }

    @Test func settingsRequireWhatTheProviderNeeds() {
        var settings = ModelSettings(preset: .openRouter, modelId: "openai/gpt-4o-mini")
        #expect(!settings.isComplete(hasCredential: false))
        #expect(settings.isComplete(hasCredential: true))
        settings = ModelSettings(account: .custom, preset: .ollama, modelId: "llama3.2")
        #expect(settings.isComplete(hasCredential: false))
        #expect(settings.model.baseURL == "http://localhost:11434/v1")
        settings = ModelSettings(account: .chatGPT, modelId: "gpt")
        #expect(!settings.isComplete(hasCredential: false))
        #expect(settings.model.api == OpenAIResponses.api)
        #expect(settings.model.baseURL == "https://api.openai.com/v1")
        #expect(settings.requestHeaders == nil)
    }

    @Test func switchingAccountsKeepsEachAccountsModel() {
        var settings = ModelSettings(account: .custom, preset: .groq, modelId: "llama")
        settings.switchAccount(to: .chatGPT)
        #expect(settings.modelId == "")
        #expect(settings.reasoning)
        settings.select(modelId: "gpt-a")
        settings.switchAccount(to: .custom)
        #expect(settings.modelId == "llama")
        #expect(settings.preset == .groq)
        settings.switchAccount(to: .chatGPT)
        #expect(settings.modelId == "gpt-a")
        // Settings saved before accounts existed are the custom account.
        let legacy = #"{"preset":"groq","baseURL":"https://api.groq.com/openai/v1","modelId":"llama"}"#
        let decoded = try? JSONDecoder().decode(ModelSettings.self, from: Data(legacy.utf8))
        #expect(decoded?.account == .custom)
    }

    @Test func remembersRecentModels() throws {
        var settings = ModelSettings(preset: .openRouter, modelId: "openrouter/free")
        #expect(settings.menuModelIds == ["openrouter/free"])
        settings.select(modelId: "openai/gpt-4o-mini")
        // The model it switched from stays in the menu.
        #expect(settings.recentModelIds == ["openai/gpt-4o-mini", "openrouter/free"])
        settings.select(modelId: "openrouter/free")
        #expect(settings.modelId == "openrouter/free")
        #expect(settings.recentModelIds == ["openrouter/free", "openai/gpt-4o-mini"])
        for index in 0 ..< 10 { settings.select(modelId: "m\(index)") }
        #expect(settings.recentModelIds.count == ModelSettings.recentLimit)
        #expect(shortModelName("openai/gpt-4o-mini") == "gpt-4o-mini")
        #expect(shortModelName("llama3.2") == "llama3.2")
    }

    @Test func decodesSettingsSavedBeforeRecentModels() throws {
        let saved = #"{"preset":"openRouter","baseURL":"https://openrouter.ai/api/v1","modelId":"openrouter/free","reasoning":false,"thinkingLevel":"medium","acceptsImages":false,"confirmFileChanges":true}"#
        let settings = try JSONDecoder().decode(ModelSettings.self, from: Data(saved.utf8))
        #expect(settings.modelId == "openrouter/free")
        #expect(settings.recentModelIds.isEmpty)
        #expect(settings.webSearchProvider == .exa)
    }

    @Test func cleansGeneratedTitles() {
        // opencode's cleanup: thinking dropped, the first non-empty line as it is, long titles cut at 97 + "...".
        #expect(TitleGenerator.clean("<think>hmm\nok</think>\n\n  Weekly meal prep  \nmore") == "Weekly meal prep")
        #expect(TitleGenerator.clean("  \n ") == nil)
        #expect(TitleGenerator.clean(String(repeating: "a", count: 100)) == String(repeating: "a", count: 100))
        #expect(TitleGenerator.clean(String(repeating: "a", count: 101)) == String(repeating: "a", count: 97) + "...")
    }

    @Test func previewsTheLastMessage() {
        let messages: [AgentMessage] = [
            .user("first"),
            .llm(.assistant(AssistantMessage(content: [.text(TextContent(text: "Here is\n\nthe answer"))], api: "x", provider: "x", model: "x", stopReason: .stop))),
            .llm(.assistant(AssistantMessage(content: [.toolCall(ToolCall(id: "1", name: "ls", arguments: [:]))], api: "x", provider: "x", model: "x", stopReason: .toolUse))),
        ]
        #expect(Conversation.preview(for: messages) == "Here is the answer")
        #expect(Conversation.preview(for: [.user("only you")]) == "only you")
        let markdown = AgentMessage.llm(.assistant(AssistantMessage(content: [.text(TextContent(text: "Wrote `notes/hello.md` with **two** lines, see [docs](https://x.test)"))], api: "x", provider: "x", model: "x", stopReason: .stop)))
        #expect(Conversation.preview(for: [markdown]) == "Wrote notes/hello.md with two lines, see docs")
        #expect(Conversation.preview(for: []) == nil)
    }

    @Test func backfillsPreviewsFromConversations() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("conversations-\(UUID().uuidString)")
        let store = ConversationStore(directory: directory)
        let conversation = Conversation(title: "Old", messages: [.user("hello there")])
        try store.save(conversation)
        // An index from before previews.
        let index = directory.appendingPathComponent("index.json")
        try JSONEncoder().encode([ConversationSummary(id: conversation.id, title: "Old", updatedAt: conversation.updatedAt)]).write(to: index)
        #expect(store.list().first?.preview == "hello there")
        #expect(try JSONDecoder().decode([ConversationSummary].self, from: Data(contentsOf: index)).first?.preview == "hello there")
    }

    @Test func readsIndexesSavedBeforePreviews() throws {
        let saved = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","updatedAt":0}]"#
        let summaries = try JSONDecoder().decode([ConversationSummary].self, from: Data(saved.utf8))
        #expect(summaries.first?.preview == nil)
    }

    @Test func retryDropsFailedResponses() {
        let failed = AgentMessage.llm(.assistant(AssistantMessage(api: "x", provider: "x", model: "x", stopReason: .error)))
        #expect(retryTranscript([.user("a"), failed, failed]).map(\.role) == ["user"])
    }
}

/// A provider that writes a file, then answers; title requests get `title`.
private func scriptedStream(path: String, title: String = "Writing Out A File") -> StreamFunction {
    let calls = Counter()
    return { model, context, _ in
        let stream = AssistantMessageEventStream()
        if getCurrentSystemPrompt(context.messages) == TitleGenerator.instructions {
            stream.push(.done(reason: .stop, message: AssistantMessage(content: [.text(TextContent(text: title))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)))
            stream.end()
            return stream
        }
        let turn = await calls.next()
        let message = turn == 0
            ? AssistantMessage(content: [.toolCall(ToolCall(id: "w1", name: "write", arguments: ["path": .string(path), "content": "hello"]))], api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse)
            : AssistantMessage(content: [.text(TextContent(text: "Wrote it"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)
        stream.push(.start(partial: AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .pending)))
        stream.push(.done(reason: message.stopReason, message: message))
        stream.end()
        return stream
    }
}

private actor Counter {
    private var value = 0

    func next() -> Int {
        defer { value += 1 }
        return value
    }
}

@Suite(.serialized) @MainActor struct AgentSessionTests {
    func makeSession(confirm: Bool) throws -> (AgentSession, Workspace, ConversationStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = Workspace(root: root)
        let store = ConversationStore(directory: root.appendingPathComponent(".conversations"))
        let settings = ModelSettings(account: .custom, preset: .custom, baseURL: "https://example.test/v1", modelId: "m", confirmFileChanges: confirm)
        let session = AgentSession(conversation: Conversation(), settings: settings, workspace: workspace, store: store, streamFunction: scriptedStream(path: "out.txt"))
        return (session, workspace, store)
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func runsToolsAndSaves() async throws {
        let (session, workspace, store) = try makeSession(confirm: false)
        session.send("write a file")
        // Titled as soon as it's sent.
        #expect(session.conversation.title == "write a file")
        try await waitUntil { !session.isRunning && session.messages.contains { $0.assistant?.text == "Wrote it" } && session.conversation.title != "write a file" }
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("out.txt"), encoding: .utf8) == "hello")
        // Then the model's title replaces it and is saved.
        #expect(session.conversation.title == "Writing Out A File")
        #expect(store.list().first?.title == "Writing Out A File")
        #expect(store.list().first?.preview == "Wrote it")
        #expect(session.queued.isEmpty)
        // Each message once: events are the only source of the transcript.
        #expect(session.messages.filter { $0.role != "system" }.map(\.role) == ["user", "assistant", "toolResult", "assistant"])
        let saved = try store.load(session.conversation.id)
        #expect(saved.messages == session.messages)
    }

    @Test func asksBeforeWritingAndHonorsDenial() async throws {
        let (session, workspace, _) = try makeSession(confirm: true)
        session.send("write a file")
        try await waitUntil { session.pendingApproval != nil }
        #expect(session.pendingApproval?.title == "Create out.txt?")
        session.resolveApproval(.deny)
        try await waitUntil { !session.isRunning && session.messages.contains { $0.assistant?.text == "Wrote it" } }
        #expect(!FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("out.txt").path))
        let result = session.messages.compactMap { if case let .llm(.toolResult(result)) = $0 { result } else { nil } }.first
        #expect(result?.isError == true)
    }
}

private struct FakeContainers: AppContainerAccess {
    let root: URL

    var isAvailable: Bool { true }

    func containers() async throws -> [AppContainer] {
        [
            AppContainer(kind: .app, identifier: "com.example.notes", path: root.path),
            AppContainer(kind: .group, identifier: "group.com.example", path: root.path),
        ]
    }

    func root(for container: AppContainer) async throws -> URL { root }
}

private func text(of result: AgentToolResult) -> String {
    result.content.compactMap { content in
        if case let .text(text) = content { text.text } else { nil }
    }.joined(separator: "\n")
}

@Suite struct ContainerToolTests {
    func makeTools() throws -> (workspace: Workspace, tools: [AgentTool], containerRoot: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("containers-\(UUID().uuidString)")
        let workspace = Workspace(root: root.appendingPathComponent("workspace"))
        let containerRoot = root.appendingPathComponent("container")
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: containerRoot, withIntermediateDirectories: true)
        return (workspace, agentFileTools(workspace: workspace, containers: FakeContainers(root: containerRoot)), containerRoot)
    }

    @Test func parsesContainerPaths() {
        #expect(ContainerPath.parse("/apps/com.example.notes/Documents/a.txt") == ContainerPath(kind: .app, identifier: "com.example.notes", relativePath: "Documents/a.txt"))
        #expect(ContainerPath.parse("apps/com.example.notes")?.relativePath == ".")
        #expect(ContainerPath.parse("/app-groups/group.com.example/") == ContainerPath(kind: .group, identifier: "group.com.example", relativePath: "."))
        #expect(ContainerPath.parse("/other/com.example.notes/x") == nil)
        #expect(ContainerPath.parse("/apps/../etc/passwd") == nil)
        #expect(ContainerPath.parse("notes.md") == nil)
    }

    @Test func listsContainers() async throws {
        let (_, tools, _) = try makeTools()
        let apps = try #require(tools.first { $0.name == "apps" })
        let output = text(of: try await apps.execute("1", [:], { _ in }))
        #expect(output.contains("/apps/com.example.notes"))
        #expect(output.contains("/app-groups/group.com.example"))
    }

    @Test func readsAndWritesInAContainer() async throws {
        let (workspace, tools, containerRoot) = try makeTools()
        try "hello".write(to: containerRoot.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        let read = try #require(tools.first { $0.name == "read" })
        let readResult = text(of: try await read.execute("1", ["path": "/apps/com.example.notes/note.txt"], { _ in }))
        #expect(readResult.contains("hello"))

        let write = try #require(tools.first { $0.name == "write" })
        _ = try await write.execute("2", ["path": "/app-groups/group.com.example/new.txt", "content": "written"], { _ in })
        #expect(try String(contentsOf: containerRoot.appendingPathComponent("new.txt"), encoding: .utf8) == "written")

        let ls = try #require(tools.first { $0.name == "ls" })
        let listing = text(of: try await ls.execute("3", ["path": "/apps/com.example.notes"], { _ in }))
        #expect(listing.contains("note.txt"))

        // Workspace paths still go to the workspace.
        try "in workspace".write(to: workspace.root.appendingPathComponent("mine.txt"), atomically: true, encoding: .utf8)
        let workspaceRead = text(of: try await read.execute("4", ["path": "mine.txt"], { _ in }))
        #expect(workspaceRead.contains("in workspace"))
    }

    @Test func rejectsUnknownContainers() async throws {
        let (_, tools, _) = try makeTools()
        let read = try #require(tools.first { $0.name == "read" })
        await #expect(throws: WorkspaceError.self) {
            try await read.execute("1", ["path": "/apps/com.example.other/note.txt"], { _ in })
        }
    }

    @Test func disabledAccessKeepsTheWorkspaceTools() throws {
        let (workspace, _, _) = try makeTools()
        let tools = agentFileTools(workspace: workspace, containers: nil)
        #expect(!tools.contains { $0.name == "apps" })
        #expect(tools.map(\.name) == ["read", "write", "edit", "ls", "find", "grep", "sqlite"])
    }
}

private func makeDatabase(in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent("data.sqlite")
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
        throw WorkspaceError("Could not create a test database.")
    }
    defer { sqlite3_close(database) }
    let sql = """
    CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);
    INSERT INTO notes (title) VALUES ('alpha'), ('beta');
    """
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw WorkspaceError("Could not fill the test database.")
    }
    return url
}

@Suite struct SQLiteToolTests {
    func makeWorkspace() throws -> (Workspace, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = Workspace(root: root)
        _ = try makeDatabase(in: root)
        return (workspace, root)
    }

    @Test func listsTablesWhenNoQueryIsGiven() async throws {
        let (workspace, _) = try makeWorkspace()
        let tool = sqliteTool(workspace: workspace)
        let output = text(of: try await tool.execute("1", ["path": "data.sqlite"], { _ in }))
        #expect(output.contains("\"name\":\"notes\""))
        #expect(output.contains("\"type\":\"table\""))
    }

    @Test func readsRowsAndTruncates() async throws {
        let (workspace, _) = try makeWorkspace()
        let tool = sqliteTool(workspace: workspace)
        let output = text(of: try await tool.execute("1", ["path": "data.sqlite", "query": "SELECT * FROM notes ORDER BY id"], { _ in }))
        #expect(output.contains("\"title\":\"alpha\""))
        #expect(output.contains("\"title\":\"beta\""))

        let limited = text(of: try await tool.execute("2", ["path": "data.sqlite", "query": "SELECT * FROM notes", "limit": 1], { _ in }))
        #expect(limited.contains("Truncated to 1 row"))
    }

    @Test func refusesWrites() async throws {
        let (workspace, _) = try makeWorkspace()
        let tool = sqliteTool(workspace: workspace)
        await #expect(throws: WorkspaceError.self) {
            try await tool.execute("1", ["path": "data.sqlite", "query": "INSERT INTO notes (title) VALUES ('gamma')"], { _ in })
        }
        let output = text(of: try await tool.execute("2", ["path": "data.sqlite", "query": "SELECT COUNT(*) AS count FROM notes"], { _ in }))
        #expect(output.contains("\"count\":2"))
    }

    @Test func readsAContainerDatabase() async throws {
        let (workspace, tools, containerRoot) = try ContainerToolTests().makeTools()
        _ = try makeDatabase(in: containerRoot)
        let sqlite = try #require(tools.first { $0.name == "sqlite" })
        let output = text(of: try await sqlite.execute("1", ["path": "/apps/com.example.notes/data.sqlite", "query": "SELECT title FROM notes ORDER BY id"], { _ in }))
        #expect(output.contains("\"title\":\"alpha\""))
        #expect(workspace.root.path.isEmpty == false)
    }
}

@Suite struct KeyboardAssistantTests {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Africa/Johannesburg")!
        return calendar
    }

    @Test func readsTheModelsDates() throws {
        let morning = try #require(LocalTime.parse("2026-11-27T06:30", calendar: calendar))
        #expect(morning.hasTime)
        #expect(LocalTime.format(morning.date, calendar: calendar) == "2026-11-27T06:30")
        #expect(LocalTime.parse("2026-11-27T06:30:00", calendar: calendar)?.date == morning.date)
        #expect(LocalTime.parse("2026-11-27 06:30", calendar: calendar)?.date == morning.date)
        // An explicit zone wins over the calendar's.
        #expect(LocalTime.parse("2026-11-27T04:30Z", calendar: calendar)?.date == morning.date)
        let day = try #require(LocalTime.parse("2026-11-27", calendar: calendar))
        #expect(!day.hasTime)
        #expect(LocalTime.format(day.date, hasTime: false, calendar: calendar) == "2026-11-27")
        #expect(LocalTime.parse("tomorrow", calendar: calendar) == nil)
        #expect(LocalTime.parse("2026-02-30", calendar: calendar) == nil)
    }

    @Test func spellsOutTheComingWeek() throws {
        let now = try #require(LocalTime.parse("2026-11-26T14:05", calendar: calendar)).date
        let prompt = KeyboardAssistant.systemPrompt(now: now, calendar: calendar)
        #expect(prompt.contains("Today is Thursday 2026-11-26 and the time is 14:05"))
        #expect(prompt.contains("\n- today: Thursday 2026-11-26\n- tomorrow: Friday 2026-11-27\n- Saturday 2026-11-28\n"))
        #expect(prompt.contains("\n- Wednesday 2026-12-02\n"))
        // Six days out: the next Thursday is a week away and isn't listed, so "Thursday" can't be read as today + 7.
        #expect(!prompt.contains("2026-12-03"))
        #expect(prompt.contains("full local date and time like 2026-11-26T14:05, never a bare time like 14:05"))
        #expect(prompt.contains("at 14:05, \"7\" is 19:00 today and \"7 am\" is 07:00 tomorrow"))
    }

    @Test func worksTheBareHourRuleThroughForTheTime() throws {
        let example = { (time: String) in
            KeyboardAssistant.bareHourExample(now: try #require(LocalTime.parse(time, calendar: self.calendar)).date, calendar: self.calendar)
        }
        #expect(try example("2026-11-26T06:15") == "at 06:15, \"7\" is 07:00 today and \"7 am\" is 07:00 today")
        #expect(try example("2026-11-26T07:00") == "at 07:00, \"7\" is 19:00 today and \"7 am\" is 07:00 tomorrow")
        #expect(try example("2026-11-26T21:30") == "at 21:30, \"7\" is 07:00 tomorrow and \"7 am\" is 07:00 tomorrow")
    }

    @Test func leavesTypingOutOfTheActionButton() throws {
        let now = try #require(LocalTime.parse("2026-11-26T14:05", calendar: calendar)).date
        let keyboard = KeyboardAssistant.systemPrompt(now: now, calendar: calendar)
        let actionButton = KeyboardAssistant.systemPrompt(surface: .actionButton, now: now, calendar: calendar)
        #expect(keyboard.contains("insert_text"))
        #expect(keyboard.contains("in the user's iPhone keyboard"))
        #expect(!actionButton.contains("insert_text"))
        #expect(actionButton.contains("Action Button"))
        #expect(actionButton.contains("Today is Thursday 2026-11-26 and the time is 14:05"))
        let names = { (surface: AssistantSurface) in
            KeyboardAssistant.tools(actions: RecordingActions(), surface: surface, calendar: self.calendar).map(\.name)
        }
        #expect(names(.keyboard).contains("insert_text"))
        #expect(!names(.actionButton).contains("insert_text"))
        #expect(names(.actionButton).count == names(.keyboard).count - 1)
    }

    @Test func includesTheFieldOnlyWhenItHasText() {
        #expect(KeyboardAssistant.userMessage(request: "reply yes", fieldText: "  \n") == "reply yes")
        #expect(KeyboardAssistant.userMessage(request: "reply yes", fieldText: "Coming?") == "reply yes\n\n<field>\nComing?\n</field>")
    }

    @Test func picksAFastModelForTheKeyboard() {
        var settings = ModelSettings(preset: .openRouter, modelId: "anthropic/claude-opus")
        #expect(settings.resolvedAssistantModelId == KeyboardAssistant.defaultOpenRouterModel)
        settings.assistantModelId = " deepseek/deepseek-v4.1-flash "
        #expect(settings.assistantModel.id == "deepseek/deepseek-v4.1-flash")
        // Marked as reasoning so swift pi asks OpenRouter for no reasoning; elsewhere nothing is sent.
        #expect(settings.assistantModel.reasoning)
        #expect(!ModelSettings(account: .custom, preset: .groq, modelId: "llama").assistantModel.reasoning)
        #expect(ModelSettings(account: .custom, preset: .ollama, modelId: "llama").resolvedAssistantModelId == "llama")
        #expect(ModelSettings(account: .custom, preset: .custom, modelId: "m").requestHeaders == nil)
    }

    @Test func asksOpenRouterForNoReasoning() {
        let model = ModelSettings(preset: .openRouter, modelId: "x").assistantModel
        let context = TranscriptContext(normalizing: Context(systemPrompt: "s", messages: [.user(UserMessage(text: "hi"))]))
        #expect(OpenAICompletions.requestBody(model: model, context: context, options: StreamOptions())["reasoning"] == ["effort": "none"])
    }

    @Test func runsToolsAndReturnsTheReply() async throws {
        let actions = RecordingActions()
        let now = try #require(LocalTime.parse("2026-11-26T14:05", calendar: calendar)).date
        let reply = try await KeyboardAssistant.run(
            request: "remind me to call mom tomorrow at 6 and reply on my way",
            fieldText: "Where are you?",
            model: ModelSettings(account: .custom, preset: .custom, baseURL: "https://example.test/v1", modelId: "m").assistantModel,
            options: StreamOptions(),
            actions: actions,
            now: now,
            calendar: calendar,
            streamFunction: assistantStream()
        )
        #expect(reply == "Reminder set and reply typed.")
        let calls = await actions.calls
        #expect(calls.contains("reminder Call mom 2026-11-27T18:00"))
        #expect(calls.contains("insert On my way"))
    }

    @Test func reportsBadArgumentsToTheModel() async throws {
        let tools = KeyboardAssistant.tools(actions: RecordingActions(), calendar: calendar)
        let alarm = try #require(tools.first { $0.name == "set_alarm" })
        await #expect(throws: AssistantError.self) {
            _ = try await alarm.execute("1", ["time": "at six"], { _ in })
        }
        await #expect(throws: AssistantError.self) {
            _ = try await alarm.execute("1", ["time": "2020-01-01T06:00"], { _ in })
        }
    }

    @Test func movesSettingsIntoTheSharedStore() throws {
        let legacy = try #require(UserDefaults(suiteName: "legacy-\(UUID().uuidString)"))
        let shared = try #require(UserDefaults(suiteName: "shared-\(UUID().uuidString)"))
        let service = "test-\(UUID().uuidString)"
        try SettingsStore(defaults: legacy, keychain: Keychain(service: service)).save(ModelSettings(account: .custom, preset: .groq, modelId: "llama"))
        let store = SettingsStore(defaults: shared, keychain: Keychain(service: service, accessGroup: "group.test"))
        try store.migrate(from: legacy, legacyKeychain: Keychain(service: service))
        #expect(store.load().modelId == "llama")
        #expect(legacy.data(forKey: "modelSettings") == nil)
        // Settings already in the shared store are kept.
        try SettingsStore(defaults: legacy, keychain: Keychain(service: service)).save(ModelSettings(account: .custom, preset: .groq, modelId: "other"))
        try store.migrate(from: legacy, legacyKeychain: Keychain(service: service))
        #expect(store.load().modelId == "llama")
    }
}

actor RecordingActions: AssistantActions {
    private(set) var calls: [String] = []

    private func record(_ call: String) -> String {
        calls.append(call)
        return "Done."
    }

    func createReminder(title: String, due: LocalTime?, notes: String?) async throws -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Africa/Johannesburg")!
        return record("reminder \(title) \(due.map { LocalTime.format($0.date, hasTime: $0.hasTime, calendar: calendar) } ?? "-")")
    }
    func listReminders() async throws -> String { record("list reminders") }
    func createEvent(title: String, start: LocalTime, end: LocalTime?, location: String?, notes: String?) async throws -> String { record("event \(title)") }
    func listEvents(from start: Date, to end: Date) async throws -> String { record("list events") }
    func setAlarm(at date: Date, label: String?) async throws -> String { record("alarm") }
    func setTimer(seconds: Int, label: String?) async throws -> String { record("timer \(seconds)") }
    func listAlarms() async throws -> String { record("list alarms") }
    func cancelAlarm(id: String) async throws -> String { record("cancel \(id)") }
    func insertText(_ text: String) async throws -> String { record("insert \(text)") }
}

/// A model that adds a reminder and types a reply in one turn, then answers.
private func assistantStream() -> StreamFunction {
    let calls = Counter()
    return { model, _, _ in
        let stream = AssistantMessageEventStream()
        let message = await calls.next() == 0
            ? AssistantMessage(content: [
                .toolCall(ToolCall(id: "r1", name: "create_reminder", arguments: ["title": "Call mom", "due": "2026-11-27T18:00"])),
                .toolCall(ToolCall(id: "t1", name: "insert_text", arguments: ["text": "On my way"])),
            ], api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse)
            : AssistantMessage(content: [.text(TextContent(text: " Reminder set and reply typed.\n"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)
        stream.push(.start(partial: AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .pending)))
        stream.push(.done(reason: message.stopReason, message: message))
        stream.end()
        return stream
    }
}

@Suite struct AlarmHandoffTests {
    private func handoff() -> AlarmHandoff {
        let suite = "AlarmHandoffTests-\(UUID().uuidString)"
        return AlarmHandoff(defaults: UserDefaults(suiteName: suite)!)
    }

    @Test func queuesAndRemovesRequestsInOrder() throws {
        let handoff = handoff()
        let first = AlarmHandoff.Request.set(id: UUID(), date: Date(timeIntervalSince1970: 1000), title: "Wake")
        let second = AlarmHandoff.Request.cancel(id: UUID())
        try handoff.enqueue(first)
        try handoff.enqueue(second)
        #expect(try handoff.pending() == [first, second])
        try handoff.remove(first)
        #expect(try handoff.pending() == [second])
    }

    @Test func listsOnlyAlarmsStillToRingSoonestFirst() throws {
        let handoff = handoff()
        let now = Date(timeIntervalSince1970: 10000)
        let later = AlarmHandoff.Alarm(id: UUID(), date: now.addingTimeInterval(600), title: "Later")
        let sooner = AlarmHandoff.Alarm(id: UUID(), date: now.addingTimeInterval(60), title: "Sooner")
        let rang = AlarmHandoff.Alarm(id: UUID(), date: now.addingTimeInterval(-60), title: "Rang")
        try handoff.setAlarms([later, rang, sooner])
        #expect(try handoff.alarms(now: now) == [sooner, later])
    }
}
