import Foundation
import PiAgent
import PiAI
import PiTools
import Synchronization
import Testing
@testable import StupidAgentCore

/// Answers "re: <the last user message>", except where told to call a tool or never answer.
private final class Provider: Sendable {
    /// Messages answered with a call of the `slow` tool's stand-in, a subagent that never finishes.
    let callsAgent: Set<String>
    /// Messages whose first request is never answered.
    private let stalls: Mutex<Set<String>>
    private let seen = Mutex<[[Message]]>([])

    init(stalls: Set<String> = [], callsAgent: Set<String> = []) {
        self.stalls = Mutex(stalls)
        self.callsAgent = callsAgent
    }

    /// The user messages of each request that wasn't a title's.
    var requests: [[String]] { seen.withLock { $0 }.map(Self.asked) }

    private static func asked(_ messages: [Message]) -> [String] {
        messages.compactMap { if case let .user(user) = $0 { SentMessage(user.content).text } else { nil } }
    }

    var stream: StreamFunction {
        { model, context, _ in
            let stream = AssistantMessageEventStream()
            func answer(_ content: [AssistantContent], _ reason: StopReason) {
                stream.push(.start(partial: AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .pending)))
                stream.push(.done(reason: reason, message: AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id, stopReason: reason)))
                stream.end()
            }
            if getCurrentSystemPrompt(context.messages) == TitleGenerator.instructions {
                answer([.text(TextContent(text: "Title"))], .stop)
                return stream
            }
            self.seen.withLock { $0.append(context.messages) }
            let last = Self.asked(context.messages).last ?? ""
            if self.stalls.withLock({ $0.remove(last) }) != nil { return stream }
            if self.callsAgent.contains(last) {
                answer([.toolCall(ToolCall(id: "agent-\(last)", name: subagentToolName, arguments: ["description": "Slow", "prompt": "agent"]))], .toolUse)
            } else {
                answer([.text(TextContent(text: "re: \(last)"))], .stop)
            }
            return stream
        }
    }
}

@Suite(.serialized) @MainActor struct InterruptTests {
    private func makeSession(_ provider: Provider, conversation: Conversation = Conversation(), store: ConversationStore? = nil) throws -> (AgentSession, ConversationStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = store ?? ConversationStore(directory: root.appendingPathComponent(".conversations"))
        let settings = ModelSettings.onServer(.custom, baseURL: "https://example.test/v1", modelId: "m")
        return (AgentSession(conversation: conversation, settings: settings, workspace: Workspace(root: root), store: store, streamFunction: provider.stream), store)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    /// What the chat shows, users' messages and replies.
    private func texts(_ session: AgentSession) -> [String] {
        session.entries.filter { $0.kind == .user || $0.kind == .agent }.compactMap(\.text)
    }

    private func run(_ session: AgentSession, _ texts: String...) async throws {
        for text in texts {
            session.send(text)
            try await waitUntil { !session.isRunning }
        }
    }

    @Test func sendNowInterruptsAResponse() async throws {
        let provider = Provider(stalls: ["one"])
        let (session, store) = try makeSession(provider)
        let first = try #require(session.send("one"))
        #expect(!session.canSendNow(first))
        try await waitUntil { provider.requests.count == 1 }
        let second = try #require(session.send("two"))
        #expect(session.canSendNow(second))
        session.sendNow(second)
        #expect(!session.canSendNow(second))
        try await waitUntil { !session.isRunning }
        #expect(texts(session) == ["one", "two", "re: two"])
        #expect(session.queued.isEmpty)
        #expect(session.entries.contains { $0.id == second && !$0.isSending })
        #expect(try store.load(session.conversation.id).messages == session.messages)
    }

    @Test func sendNowGoesAheadOfOthersAndInterruptsTools() async throws {
        let provider = Provider(stalls: ["agent"], callsAgent: ["one"])
        let (session, _) = try makeSession(provider)
        session.send("one")
        try await waitUntil { provider.requests.contains(["agent"]) }
        session.send("two")
        let third = try #require(session.send("three"))
        session.sendNow(third)
        try await waitUntil { !session.isRunning }
        #expect(texts(session).filter { !$0.hasPrefix("re: ") } == ["one", "three", "two"])
        #expect(session.queued.isEmpty)
        #expect(session.messages.last?.assistant?.stopReason == .stop)
        #expect(!session.subagents.contains(where: session.isWorking))
    }

    @Test func sendNowBeforeTheRunsFirstRequest() async throws {
        let provider = Provider(stalls: ["one"])
        let (session, _) = try makeSession(provider)
        session.send("one")
        let second = try #require(session.send("two"))
        session.sendNow(second)
        try await waitUntil { !session.isRunning }
        #expect(Set(texts(session)) == ["one", "two", "re: two"])
        #expect(session.queued.isEmpty)
    }

    @Test func aWaitingMessageCanBeDeleted() async throws {
        let provider = Provider(stalls: ["agent"], callsAgent: ["one"])
        let (session, _) = try makeSession(provider)
        let first = try #require(session.send("one"))
        #expect(!session.canDeleteQueued(first))
        try await waitUntil { provider.requests.contains(["agent"]) }
        let second = try #require(session.send("two"))
        session.send("three")
        #expect(session.canDeleteQueued(second))
        session.deleteQueued(second)
        #expect(!session.entries.contains { $0.id == second })
        session.stop()
        try await waitUntil { !session.isRunning && session.queued.isEmpty }
        #expect(texts(session) == ["one", "three", "re: three"])
        #expect(!provider.requests.joined().contains("two"))
    }

    @Test func messagesWaitingWhenToolsAreStoppedAreAnswered() async throws {
        let provider = Provider(stalls: ["agent"], callsAgent: ["one"])
        let (session, _) = try makeSession(provider)
        session.send("one")
        try await waitUntil { provider.requests.contains(["agent"]) }
        session.send("two")
        session.stop()
        try await waitUntil { !session.isRunning && session.queued.isEmpty }
        #expect(texts(session) == ["one", "two", "re: two"])
    }

    @Test func editingDropsWhatFollows() async throws {
        let provider = Provider()
        let (session, store) = try makeSession(provider)
        try await run(session, "one", "two", "three")
        let two = try #require(session.entries.first { $0.text == "two" })
        #expect(session.editableText(two.id) == "two")
        try session.edit(two.id, text: "2")
        #expect(texts(session) == ["one", "re: one", "2"])
        try await waitUntil { !session.isRunning }
        #expect(texts(session) == ["one", "re: one", "2", "re: 2"])
        #expect(provider.requests.last == ["one", "2"])
        #expect(try store.load(session.conversation.id).messages == session.messages)
        // The transcript stays in step with the agent's.
        try await run(session, "four")
        #expect(provider.requests.last == ["one", "2", "four"])
        #expect(session.editableText(two.id) == nil)
        #expect(throws: MessageNotFound.self) { try session.edit(two.id, text: "x") }
    }

    @Test func editingTheFirstMessageAfterReopening() async throws {
        let provider = Provider()
        let (session, store) = try makeSession(provider)
        try await run(session, "one", "two")
        let (reopened, _) = try makeSession(provider, conversation: store.load(session.conversation.id), store: store)
        let one = try #require(reopened.entries.first { $0.text == "one" })
        try reopened.edit(one.id, text: "1")
        try await waitUntil { !reopened.isRunning }
        #expect(texts(reopened) == ["1", "re: 1"])
        #expect(provider.requests.last == ["1"])
    }

    @Test func editingWhileTheAgentWorksStopsItAndDropsQueuedMessages() async throws {
        let provider = Provider(stalls: ["two"])
        let (session, _) = try makeSession(provider)
        try await run(session, "one")
        session.send("two")
        try await waitUntil { provider.requests.count == 2 }
        session.send("queued")
        let one = try #require(session.entries.first { $0.text == "one" })
        try session.edit(one.id, text: "1")
        try await waitUntil { !session.isRunning }
        #expect(texts(session) == ["1", "re: 1"])
        #expect(provider.requests.last == ["1"])
    }

    @Test func editingKeepsFilesAndImages() async throws {
        let provider = Provider()
        let content = SentMessage(text: "look", files: ["attachments/a.png"]).content(images: [ImageContent(data: "AA==", mimeType: "image/png")])
        let reply = AssistantMessage(content: [.text(TextContent(text: "ok"))], api: "a", provider: "p", model: "m", stopReason: .stop)
        let conversation = Conversation(messages: [.llm(.user(UserMessage(content: content, timestamp: 1))), .llm(.assistant(reply))])
        let (session, _) = try makeSession(provider, conversation: conversation)
        try session.edit("u0-1", text: "look again")
        try await waitUntil { !session.isRunning }
        let user = try #require(session.messages.compactMap { if case let .llm(.user(user)) = $0 { user } else { nil } }.first)
        #expect(SentMessage(user.content) == SentMessage(text: "look again", files: ["attachments/a.png"]))
        #expect(user.content.contains { if case .image = $0 { true } else { false } })
    }

    @Test func otherChatsMessagesCantBeEdited() throws {
        let content = SentMessage(text: "do it", sender: ChatSender(id: UUID(), title: "Other")).content(images: [])
        let (session, _) = try makeSession(Provider(), conversation: Conversation(messages: [.llm(.user(UserMessage(content: content, timestamp: 1)))]))
        #expect(session.editableText("u0-1") == nil)
    }

    @Test func forkingLeavesTheChatAsItIs() async throws {
        let provider = Provider(stalls: ["agent"], callsAgent: ["one"])
        let (session, store) = try makeSession(provider)
        session.send("one")
        try await waitUntil { provider.requests.contains(["agent"]) }
        session.stop()
        try await waitUntil { !session.isRunning }
        try await run(session, "two", "three")
        let before = session.messages
        let two = try #require(session.entries.first { $0.text == "two" })
        let (conversation, entryId) = try session.fork(at: two.id)
        #expect(conversation.title == "Fork of \(session.conversation.title)")
        // Its agent comes along.
        #expect(conversation.subagents?.count == 1)
        let (fork, _) = try makeSession(provider, conversation: conversation, store: store)
        try fork.edit(entryId, text: "2")
        try await waitUntil { !fork.isRunning }
        #expect(texts(fork) == ["one", "2", "re: 2"])
        #expect(!fork.entries.contains { $0.isError })
        #expect(fork.subagents.first.flatMap { fork.subagentSession($0.id) } != nil)
        #expect(session.messages == before)
        #expect(store.list().count == 2)
    }

    @Test func aForkOfTheFirstMessageIsNamedAfterIt() async throws {
        let provider = Provider()
        let (session, store) = try makeSession(provider)
        try await run(session, "one")
        let (conversation, entryId) = try session.fork(at: try #require(session.entries.first).id)
        let (fork, _) = try makeSession(provider, conversation: conversation, store: store)
        try fork.edit(entryId, text: "another")
        #expect(fork.conversation.title == "another")
        try await waitUntil { !fork.isRunning }
        #expect(texts(fork) == ["another", "re: another"])
    }
}
