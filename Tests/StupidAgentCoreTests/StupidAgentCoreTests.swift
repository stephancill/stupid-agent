import Foundation
import PiAgent
import PiAI
import PiTools
import SQLite3
@testable import StupidAgentCore
import Testing

@Suite struct ChatEntryTests {
    @Test func keepsAResponsesBlocksInOrder() {
        let call = ToolCall(id: "c1", name: "read", arguments: ["path": "notes.md"])
        let messages: [AgentMessage] = [
            .llm(.system(SystemMessage(content: "prompt", timestamp: 0))),
            .user("hi"),
            .llm(.assistant(AssistantMessage(content: [.thinking(ThinkingContent(thinking: "hmm")), .text(TextContent(text: "Looking")), .toolCall(call)], api: "x", provider: "x", model: "x", stopReason: .toolUse, timestamp: 1))),
            .llm(.toolResult(ToolResultMessage(toolCallId: "c1", toolName: "read", content: [.text(TextContent(text: "contents"))], isError: false))),
            .llm(.assistant(AssistantMessage(content: [.thinking(ThinkingContent(thinking: "ok")), .text(TextContent(text: "Done"))], api: "x", provider: "x", model: "x", stopReason: .stop, timestamp: 2))),
        ]
        let entries = chatEntries(messages: messages, streaming: nil, runningToolCalls: [], isRunning: false)
        #expect(entries.map(\.kind) == [.user, .steps, .agent, .steps, .agent])
        #expect(entries[1].steps == [.thinking("hmm", isActive: false)])
        #expect(entries[2].text == "Looking")
        // The tool call and the next response's thinking have no text between them: one run of steps.
        guard entries[3].steps.count == 2, case let .tool(item) = entries[3].steps[0] else {
            Issue.record("expected a tool call then thinking")
            return
        }
        #expect(item.status == .succeeded)
        #expect(item.title == "Read notes.md")
        #expect(item.output == "contents")
        #expect(entries[3].steps[1] == .thinking("ok", isActive: false))
        #expect(entries[4].text == "Done")
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @Test func keepsIdsWhileStreaming() {
        var streaming = AssistantMessage(content: [.thinking(ThinkingContent(thinking: "hm"))], api: "x", provider: "x", model: "x", stopReason: .stop, timestamp: 1)
        let first = chatEntries(messages: [], streaming: streaming, runningToolCalls: [], isRunning: true)
        #expect(first.first?.steps == [.thinking("hm", isActive: true)])
        streaming.content.append(.toolCall(ToolCall(id: "c1", name: "ls", arguments: [:])))
        let second = chatEntries(messages: [], streaming: streaming, runningToolCalls: [], isRunning: true)
        #expect(second.first?.id == first.first?.id)
        #expect(second.first?.steps.first == .thinking("hm", isActive: false))
    }

    @Test func namesWhatToolCallsWorkOn() {
        #expect(toolSummary(name: "ls", arguments: ["path": "."]) == "")
        #expect(toolSummary(name: "ls", arguments: ["path": "notes"]) == "notes")
        #expect(ToolCallItem(id: "1", name: "ls", summary: "", arguments: [:], status: .succeeded).title == "List")
        #expect(toolSummary(name: "grep", arguments: ["pattern": "todo", "path": "notes"]) == "todo in notes")
        #expect(ToolCallItem(id: "1", name: "web_search", summary: toolSummary(name: "web_search", arguments: ["query": "swift 6"]), arguments: [:], status: .succeeded).title == "Search the web for swift 6")
        #expect(toolSummary(name: "web_fetch", arguments: ["url": "https://www.swift.org/blog/?x=1"]) == "www.swift.org/blog/")
        #expect(ToolCallItem(id: "1", name: "javascript", summary: toolSummary(name: "javascript", arguments: ["code": "return 1"]), arguments: [:], status: .succeeded).title == "Run JavaScript")
        // Memory saves, in the workspace and in a computer's home folder.
        #expect(ToolCallItem(id: "1", name: "write", summary: "memory/user.md", arguments: [:], status: .succeeded).title == "Save memory user.md")
        #expect(ToolCallItem(id: "1", name: "edit", summary: "~/.stupid-agent/memory/user.md", arguments: [:], status: .succeeded).title == "Update memory user.md")
    }

    @Test func marksUnfinishedToolCalls() {
        let call = ToolCall(id: "c1", name: "write", arguments: ["path": "a.txt"])
        let messages: [AgentMessage] = [.llm(.assistant(AssistantMessage(content: [.toolCall(call)], api: "x", provider: "x", model: "x", stopReason: .toolUse)))]
        #expect(chatEntries(messages: messages, streaming: nil, runningToolCalls: ["c1"], isRunning: true).first?.steps.first == .tool(ToolCallItem(id: "c1", name: "write", summary: "a.txt", arguments: ["path": "a.txt"], status: .running)))
        #expect(chatEntries(messages: messages, streaming: nil, runningToolCalls: [], isRunning: false).first?.steps.first == .tool(ToolCallItem(id: "c1", name: "write", summary: "a.txt", arguments: ["path": "a.txt"], status: .interrupted)))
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
        var settings = ModelSettings(modelId: "openai/gpt-4o-mini")
        #expect(!settings.isComplete(hasCredential: false))
        #expect(settings.isComplete(hasCredential: true))
        settings = ModelSettings.onServer(.ollama, modelId: "llama3.2")
        #expect(settings.isComplete(hasCredential: false))
        #expect(settings.model.baseURL == "http://localhost:11434/v1")
        settings = ModelSettings(account: .chatGPT, modelId: "gpt")
        #expect(!settings.isComplete(hasCredential: false))
        #expect(settings.model.api == OpenAIResponses.api)
        #expect(settings.model.baseURL == "https://api.openai.com/v1")
        #expect(settings.requestHeaders(conversation: UUID()) == nil)
    }

    @Test func choosingAModelSwitchesItsAccount() {
        var settings = ModelSettings.onServer(.groq, modelId: "llama")
        settings.assistantModelId = "fast"
        settings.select(ModelChoice(account: .chatGPT, modelId: "gpt-a", reasoning: true, acceptsImages: true))
        #expect(settings.account == .chatGPT)
        #expect(settings.reasoning && settings.acceptsImages)
        // The fast model was set for the account it left.
        #expect(settings.assistantModelId == "")
        #expect(settings.menuModels.map(\.modelId) == ["gpt-a", "llama"])
        let llama = settings.menuModels[1]
        settings.select(llama)
        #expect(settings.account == llama.account)
        #expect(settings.currentServer?.preset == .groq)
        #expect(!settings.reasoning)
        // Removing an account forgets its models and the chosen model on it.
        settings.remove(account: llama.account)
        #expect(settings.servers.isEmpty)
        #expect(settings.modelId == "")
        #expect(settings.menuModels.map(\.modelId) == ["gpt-a"])
    }

    @Test func decodesSettingsFromBeforeAccountsWereAList() throws {
        // Before accounts existed: a custom server and key.
        let legacy = #"{"preset":"groq","baseURL":"https://api.groq.com/openai/v1","modelId":"llama"}"#
        let decoded = try JSONDecoder().decode(ModelSettings.self, from: Data(legacy.utf8))
        #expect(decoded.account == .server(ModelAccount.legacyServerId))
        #expect(decoded.currentServer?.preset == .groq)
        #expect(decoded.isComplete(hasCredential: true))
        // One account in use, the others' models kept aside.
        let accounts = #"{"account":"chatGPT","preset":"groq","baseURL":"https://api.groq.com/openai/v1","modelId":"gpt-a","reasoning":true,"acceptsImages":true,"recentModelIds":["gpt-a","gpt-b"],"otherAccountModels":{"custom":{"modelId":"llama","recentModelIds":["llama"],"reasoning":false,"acceptsImages":false}}}"#
        let settings = try JSONDecoder().decode(ModelSettings.self, from: Data(accounts.utf8))
        #expect(settings.account == .chatGPT)
        #expect(settings.servers.map(\.id) == [ModelAccount.legacyServerId])
        #expect(settings.recentModels.map(\.modelId) == ["gpt-a", "gpt-b", "llama"])
        #expect(settings.recentModels[0].reasoning && !settings.recentModels[1].reasoning)
        #expect(settings.recentModels[2].account == .server(ModelAccount.legacyServerId))
        // As the app really saved it: the account-keyed dictionary as a flat array of keys and values.
        let saved = #"{"account":"openRouter","preset":"groq","baseURL":"https://api.groq.com/openai/v1","modelId":"x","recentModelIds":["x"],"otherAccountModels":["custom",{"modelId":"llama","recentModelIds":["llama"],"reasoning":false,"acceptsImages":true}]}"#
        let real = try JSONDecoder().decode(ModelSettings.self, from: Data(saved.utf8))
        #expect(real.servers.first?.preset == .groq)
        #expect(real.recentModels.map(\.modelId) == ["x", "llama"])
        #expect(real.recentModels[1].acceptsImages)
        // Without a custom account, no server is made up from the default preset.
        let signedIn = #"{"account":"openRouter","preset":"openRouter","baseURL":"https://openrouter.ai/api/v1","modelId":"x"}"#
        #expect(try JSONDecoder().decode(ModelSettings.self, from: Data(signedIn.utf8)).servers.isEmpty)
        // And back.
        let again = try JSONDecoder().decode(ModelSettings.self, from: JSONEncoder().encode(settings))
        #expect(again == settings)
    }

    @Test func remembersRecentModels() throws {
        var settings = ModelSettings(modelId: "openrouter/free")
        #expect(settings.menuModels.map(\.modelId) == ["openrouter/free"])
        settings.select(ModelChoice(account: .openRouter, modelId: "openai/gpt-4o-mini", reasoning: false, acceptsImages: true))
        // The model it switched from stays in the menu.
        #expect(settings.recentModels.map(\.modelId) == ["openai/gpt-4o-mini", "openrouter/free"])
        settings.select(settings.recentModels[1])
        #expect(settings.modelId == "openrouter/free")
        #expect(settings.recentModels.map(\.modelId) == ["openrouter/free", "openai/gpt-4o-mini"])
        // Detected again later, the abilities change wherever the model is kept.
        settings.update(capabilitiesOf: ModelChoice(account: .openRouter, modelId: "openrouter/free", reasoning: true, acceptsImages: false))
        #expect(settings.reasoning)
        #expect(settings.recentModels[0].reasoning)
        for index in 0 ..< 10 { settings.select(ModelChoice(account: .openRouter, modelId: "m\(index)", reasoning: false, acceptsImages: false)) }
        #expect(settings.recentModels.count == ModelSettings.recentLimit)
        #expect(shortModelName("openai/gpt-4o-mini") == "gpt-4o-mini")
        #expect(shortModelName("llama3.2") == "llama3.2")
    }

    @Test func olderChatsKeepTheModelFromBeforeTheUpdate() throws {
        let saved = #"{"account":"openRouter","servers":[],"modelId":"a","recentModels":[]}"#
        var settings = try JSONDecoder().decode(ModelSettings.self, from: Data(saved.utf8))
        #expect(settings.olderChatsModel?.choice.modelId == "a")
        settings.select(ModelChoice(account: .openRouter, modelId: "b", reasoning: false, acceptsImages: false))
        settings = try JSONDecoder().decode(ModelSettings.self, from: JSONEncoder().encode(settings))
        #expect(settings.olderChatsModel?.choice.modelId == "a")
        // A new install has no older chats, whatever is chosen later.
        let new = try JSONDecoder().decode(ModelSettings.self, from: JSONEncoder().encode(ModelSettings(modelId: "a")))
        #expect(new.olderChatsModel == nil)
    }

    @Test func appliesAChatsModel() throws {
        var settings = ModelSettings.onServer(.groq, modelId: "llama")
        settings.assistantModelId = "fast"
        let chat = ChatModel(choice: ModelChoice(account: .openRouter, modelId: "a", reasoning: false, acceptsImages: false), thinkingLevel: .low)
        let applied = settings.applying(chat)
        #expect(applied.chatModel == chat)
        // The fast model was for the other account.
        #expect(applied.assistantModelId.isEmpty)
        #expect(settings.applying(settings.chatModel) == settings)
        #expect(settings.applying(nil) == settings)
        // Detected again since the chat was saved.
        settings.recentModels = [ModelChoice(account: .openRouter, modelId: "a", reasoning: true, acceptsImages: true)]
        #expect(settings.applying(chat).reasoning)
        // The on-device model has no account of its own.
        let onDevice = ModelChoice(account: .openRouter, modelId: OnDeviceModel.current.modelId, reasoning: false, acceptsImages: false)
        #expect(settings.applying(ChatModel(choice: onDevice, thinkingLevel: .low)).account == settings.account)
    }

    @Test func decodesSettingsSavedBeforeRecentModels() throws {
        let saved = #"{"preset":"openRouter","baseURL":"https://openrouter.ai/api/v1","modelId":"openrouter/free","reasoning":false,"thinkingLevel":"medium","acceptsImages":false,"confirmFileChanges":true}"#
        let settings = try JSONDecoder().decode(ModelSettings.self, from: Data(saved.utf8))
        #expect(settings.modelId == "openrouter/free")
        #expect(settings.recentModels.isEmpty)
        #expect(settings.webSearchProvider == .exa)
    }

    @Test func detectsWhatAModelSupports() throws {
        let openRouter = try JSONValue.parse(#"{"id":"a/vl","architecture":{"input_modalities":["text","image"]},"supported_parameters":["tools","reasoning"]}"#)
        let listed = try #require(ListedModel(item: openRouter, slugs: false))
        #expect(listed.reasoning == true && listed.acceptsImages == true)
        let anthropic = try JSONValue.parse(#"{"id":"claude","capabilities":{"image_input":{"supported":true},"thinking":{"supported":false}}}"#)
        let claude = try #require(ListedModel(item: anthropic, slugs: false))
        #expect(claude.reasoning == false && claude.acceptsImages == true)
        let codex = try JSONValue.parse(#"{"slug":"gpt-x","supported_reasoning_levels":[{"effort":"low"}],"input_modalities":["text"]}"#)
        let gpt = try #require(ListedModel(item: codex, slugs: true))
        #expect(gpt.id == "gpt-x" && gpt.reasoning == true && gpt.acceptsImages == false)

        // A plain list says nothing: the catalog fills in, by provider, then by id or short name anywhere.
        let catalog = try ModelCatalog(modelsDevJSON: Data(#"{"openai":{"models":{"gpt-4o":{"reasoning":false,"modalities":{"input":["text","image"]}}}},"groq":{"models":{"qwen3":{"reasoning":true}}}}"#.utf8))
        let plain = ListedModel(id: "gpt-4o")
        let choice = plain.choice(on: .chatGPT, catalog: catalog.entry(provider: "openai", modelId: "gpt-4o"))
        #expect(!choice.reasoning && choice.acceptsImages)
        #expect(catalog.entry(provider: nil, modelId: "lab/qwen3")?.reasoning == true)
        // Nobody describes it: neither thinking nor images.
        let unknown = ListedModel(id: "mystery").choice(on: .openRouter, catalog: catalog.entry(provider: nil, modelId: "mystery"))
        #expect(!unknown.reasoning && !unknown.acceptsImages)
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

    @Test func closesARunTheAppClosedDuring() {
        let call = AssistantMessage(content: [.toolCall(ToolCall(id: "a", name: "read", arguments: [:])), .toolCall(ToolCall(id: "b", name: "ls", arguments: [:]))], api: "x", provider: "x", model: "x", stopReason: .toolUse)
        let result = AgentMessage.llm(.toolResult(ToolResultMessage(toolCallId: "a", toolName: "read", content: [], isError: false)))
        let closed = closingInterruptedRun([.user("a"), .llm(.assistant(call)), result])
        #expect(closed.map(\.role) == ["user", "assistant", "toolResult", "toolResult", "assistant"])
        if case let .llm(.toolResult(missing)) = closed[3] {
            #expect(missing.toolCallId == "b" && missing.isError)
        } else {
            Issue.record("No result for the unanswered call")
        }
        #expect(closed.last?.assistant?.stopReason == .error)
        #expect(closed.last?.assistant?.errorMessage == interruptedRunMessage)
        // Retry continues from the tool results.
        #expect(retryTranscript(closed).last?.role == "toolResult")
        // A message the model never answered.
        #expect(closingInterruptedRun([.user("a")]).map(\.role) == ["user", "assistant"])
        // Finished runs are left as they are.
        let done = AgentMessage.llm(.assistant(AssistantMessage(content: [.text(TextContent(text: "hi"))], api: "x", provider: "x", model: "x", stopReason: .stop)))
        // One value for both sides: messages carry the time they were made.
        let finished: [AgentMessage] = [.user("a"), done]
        #expect(closingInterruptedRun(finished) == finished)
        #expect(closingInterruptedRun([]) == [])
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
    func makeSession() throws -> (AgentSession, Workspace, ConversationStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = Workspace(root: root)
        let store = ConversationStore(directory: root.appendingPathComponent(".conversations"))
        let settings = ModelSettings.onServer(.custom, baseURL: "https://example.test/v1", modelId: "m")
        let session = AgentSession(conversation: Conversation(), settings: settings, workspace: workspace, store: store, streamFunction: scriptedStream(path: "out.txt"))
        return (session, workspace, store)
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func runsToolsAndSaves() async throws {
        let (session, workspace, store) = try makeSession()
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

    @Test func savesWhileRunningAndRetriesAfterTheAppClosed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = Workspace(root: root)
        let store = ConversationStore(directory: root.appendingPathComponent(".conversations"))
        let settings = ModelSettings.onServer(.custom, baseURL: "https://example.test/v1", modelId: "m")
        let running = AgentSession(conversation: Conversation(), settings: settings, workspace: workspace, store: store, streamFunction: stalledStream())
        running.send("write a file")
        // The tool ran and the next response never comes: what's done so far is already saved.
        try await waitUntil { (try? store.load(running.conversation.id))?.messages.contains { $0.role == "toolResult" } == true }
        let saved = try store.load(running.conversation.id)
        #expect(saved.messages.filter { $0.role != "system" }.map(\.role) == ["user", "assistant", "toolResult"])
        running.stop()

        // Reopened as after a relaunch: ends in an error with Retry, which finishes the run.
        let reopened = AgentSession(conversation: saved, settings: settings, workspace: workspace, store: store, streamFunction: scriptedStream(path: "again.txt"))
        #expect(reopened.canRetry)
        #expect(reopened.messages.last?.assistant?.errorMessage == interruptedRunMessage)
        reopened.retry()
        try await waitUntil { !reopened.isRunning && reopened.messages.last?.assistant?.text == "Wrote it" }
        #expect(reopened.messages.last?.assistant?.text == "Wrote it")
        #expect(try store.load(reopened.conversation.id).messages == reopened.messages)
    }
}

/// A provider that writes a file, then never answers.
private func stalledStream() -> StreamFunction {
    let calls = Counter()
    return { model, context, _ in
        let stream = AssistantMessageEventStream()
        if getCurrentSystemPrompt(context.messages) == TitleGenerator.instructions {
            stream.push(.done(reason: .stop, message: AssistantMessage(content: [.text(TextContent(text: "Title"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)))
            stream.end()
            return stream
        }
        guard await calls.next() == 0 else { return stream }
        let message = AssistantMessage(content: [.toolCall(ToolCall(id: "w1", name: "write", arguments: ["path": "out.txt", "content": "hello"]))], api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse)
        stream.push(.start(partial: AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .pending)))
        stream.push(.done(reason: .toolUse, message: message))
        stream.end()
        return stream
    }
}

private func text(of result: AgentToolResult) -> String {
    result.content.compactMap { content in
        if case let .text(text) = content { text.text } else { nil }
    }.joined(separator: "\n")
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
        var settings = ModelSettings(modelId: "anthropic/claude-opus")
        #expect(settings.resolvedAssistantModelId == KeyboardAssistant.defaultOpenRouterModel)
        settings.assistantModelId = " deepseek/deepseek-v4.1-flash "
        #expect(settings.assistantModel.id == "deepseek/deepseek-v4.1-flash")
        // Marked as reasoning so swift pi asks OpenRouter for no reasoning; elsewhere nothing is sent.
        #expect(settings.assistantModel.reasoning)
        #expect(!ModelSettings.onServer(.groq, modelId: "llama").assistantModel.reasoning)
        #expect(ModelSettings.onServer(.ollama, modelId: "llama").resolvedAssistantModelId == "llama")
        #expect(ModelSettings.onServer(.custom, modelId: "m").requestHeaders(conversation: UUID()) == nil)
    }

    @Test func asksOpenRouterForNoReasoning() {
        let model = ModelSettings(modelId: "x").assistantModel
        let context = TranscriptContext(normalizing: Context(systemPrompt: "s", messages: [.user(UserMessage(text: "hi"))]))
        #expect(OpenAICompletions.requestBody(model: model, context: context, options: StreamOptions())["reasoning"] == ["effort": "none"])
    }

    @Test func runsToolsAndReturnsTheReply() async throws {
        let actions = RecordingActions()
        let now = try #require(LocalTime.parse("2026-11-26T14:05", calendar: calendar)).date
        let reply = try await KeyboardAssistant.run(
            request: "remind me to call mom tomorrow at 6 and reply on my way",
            fieldText: "Where are you?",
            model: ModelSettings.onServer(.custom, baseURL: "https://example.test/v1", modelId: "m").assistantModel,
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
        try SettingsStore(defaults: legacy, keychain: Keychain(service: service), servers: Keychain(service: service, inDefaults: legacy)).save(ModelSettings.onServer(.groq, modelId: "llama"))
        let store = SettingsStore(defaults: shared, keychain: Keychain(service: service, accessGroup: "group.test"), servers: Keychain(service: service, inDefaults: shared))
        try store.migrate(from: legacy, legacyKeychain: Keychain(service: service))
        #expect(store.load().modelId == "llama")
        #expect(legacy.data(forKey: "modelSettings") == nil)
        // Settings already in the shared store are kept.
        try SettingsStore(defaults: legacy, keychain: Keychain(service: service), servers: Keychain(service: service, inDefaults: legacy)).save(ModelSettings.onServer(.groq, modelId: "other"))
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

extension ModelSettings {
    /// Settings with one server, its model chosen.
    static func onServer(
        _ preset: ProviderPreset, baseURL: String? = nil, modelId: String,
        saveMemories: Bool = true
    ) -> ModelSettings {
        let server = ServerAccount(preset: preset, baseURL: baseURL)
        return ModelSettings(
            account: server.account, servers: [server], modelId: modelId,
            saveMemories: saveMemories
        )
    }
}

@Suite struct StepsSummaryTests {
    @Test func sumsUpARunOfSteps() {
        func tool(_ name: String, _ path: String = "", _ status: ToolCallItem.Status = .succeeded) -> ChatStep {
            .tool(ToolCallItem(id: UUID().uuidString, name: name, summary: path, arguments: [:], status: status))
        }
        #expect(stepsSummary([.thinking("hm", isActive: false), tool("read", "a.md"), tool("read", "b.md"), tool("javascript", "", .failed)]) == "Thought, read 2 files, ran code (1 failed)")
        #expect(stepsSummary([tool("write", "memory/runs.md"), tool("ls"), tool("grep")]) == "Saved a memory, looked through files")
    }
}

@Suite struct StreamingTextTests {
    @Test func showsTextOnlyOnceWritten() {
        var streaming = AssistantMessage(content: [.text(TextContent(text: "Looking"))], api: "x", provider: "x", model: "x", stopReason: .stop, timestamp: 1)
        #expect(chatEntries(messages: [], streaming: streaming, runningToolCalls: [], isRunning: true).isEmpty)
        streaming.content.append(.toolCall(ToolCall(id: "c1", name: "ls", arguments: [:])))
        let entries = chatEntries(messages: [], streaming: streaming, runningToolCalls: [], isRunning: true)
        #expect(entries.map(\.kind) == [.agent, .steps])
        #expect(entries[0].text == "Looking")
        #expect(entries[1].hasStepInProgress)
    }
}

@Suite struct SentMessageIdTests {
    @Test func keepsTheQueuedIdOnceTakenIn() {
        let queued = QueuedMessage(text: "Test")
        let before = chatEntries(messages: [], streaming: nil, runningToolCalls: [], isRunning: true, queued: [queued])
        let after = chatEntries(messages: [.user("Test")], streaming: nil, runningToolCalls: [], isRunning: true, queuedIds: [0: queued.id])
        #expect(before.map(\.id) == [queued.entryId])
        #expect(after.map(\.id) == [queued.entryId])
        #expect(before[0].isSending && !after[0].isSending)
    }
}

@Suite struct AttachmentTests {
    @Test func aSentMessageReadsBackFromItsContent() {
        let sent = SentMessage(text: "What's this?", files: ["attachments/photo.jpg", "attachments/a b.pdf"])
        let content = sent.content(images: [ImageContent(data: "AA==", mimeType: "image/jpeg")])
        #expect(content.count == 3)
        #expect(SentMessage(content) == sent)
        #expect(SentMessage([.text(TextContent(text: "plain"))]) == SentMessage(text: "plain"))
    }

    @Test func filesAloneAreSummedUpByName() {
        let sent = SentMessage(text: "", files: ["attachments/photo.jpg"])
        #expect(SentMessage(sent.content(images: [])) == sent)
        #expect(sent.summary == "photo.jpg")
        #expect(Conversation.title(for: [.llm(.user(UserMessage(content: sent.content(images: []))))]) == "photo.jpg")
    }

    @Test func savesFilesUnderNamesNotYetTaken() throws {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let photo = MessageAttachment(data: Data("1".utf8), mimeType: "image/jpeg", filename: "photo.jpg", isImage: true)
        let odd = MessageAttachment(data: Data(), mimeType: "text/plain", filename: "../.notes", isImage: false)
        #expect(try saveAttachments([photo, photo, odd], in: workspace) == ["attachments/photo.jpg", "attachments/photo 2.jpg", "attachments/-.notes"])
    }

    @Test func showsTheFilesOnTheUserEntry() {
        let sent = SentMessage(text: "Look", files: ["attachments/photo.jpg"])
        let entries = chatEntries(messages: [.llm(.user(UserMessage(content: sent.content(images: []))))], streaming: nil, runningToolCalls: [], isRunning: false)
        #expect(entries.first?.text == "Look")
        #expect(entries.first?.files == ["attachments/photo.jpg"])
    }
}
