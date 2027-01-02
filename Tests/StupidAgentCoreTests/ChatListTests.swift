import Foundation
import PiAgent
import PiAI
@testable import StupidAgentCore
import Testing

@Suite struct ChatListTests {
    private func chat(_ id: String, at seconds: Double, preview: String = "") -> RemoteChat {
        RemoteChat(connectionId: "c", connectionName: "my-pc", session: ProjectsPastSession(agent: .claude, id: id, title: "Remote \(id)", preview: preview, path: "/p", project: "app", updatedAt: seconds * 1000))
    }

    private func conversation(_ title: String, at seconds: Double) -> ConversationSummary {
        ConversationSummary(id: UUID(), title: title, updatedAt: Date(timeIntervalSince1970: seconds), preview: "hello")
    }

    private func titles(_ items: [ChatListItem]) -> [String] {
        items.map {
            switch $0 {
            case let .conversation(conversation): conversation.title
            case let .remote(chat): chat.session.title
            }
        }
    }

    @Test func mergesByDate() {
        let items = chatListItems(conversations: [conversation("A", at: 30), conversation("B", at: 10)], connections: [([chat("1", at: 20)], false)], query: "")
        #expect(titles(items) == ["A", "Remote 1", "B"])
    }

    @Test func holdsBackRowsOlderThanAnUnfinishedPage() {
        let conversations = [conversation("A", at: 30), conversation("B", at: 10)]
        let first = [chat("1", at: 20)]
        #expect(titles(chatListItems(conversations: conversations, connections: [(first, true)], query: "")) == ["A", "Remote 1"])
        #expect(titles(chatListItems(conversations: conversations, connections: [(first + [chat("2", at: 15)], false)], query: "")) == ["A", "Remote 1", "Remote 2", "B"])
    }

    @MainActor @Test func workingChatsKeepTheirPlace() {
        let order = ChatListOrder()
        func list(_ first: Double, _ second: Double, working: Set<String>) -> [String] {
            titles(chatListItems(conversations: [], connections: [([chat("1", at: first), chat("2", at: second)], false)], query: "") { items in
                order.sort(items) { if case let .remote(chat) = $0 { working.contains(chat.session.id) } else { false } }
            })
        }
        // Both were working when first seen.
        #expect(list(20, 10, working: ["1", "2"]) == ["Remote 1", "Remote 2"])
        // The message that started 2's work arrives after the work: it moves up once.
        #expect(list(20, 30, working: ["1", "2"]) == ["Remote 2", "Remote 1"])
        #expect(list(35, 40, working: ["1", "2"]) == ["Remote 1", "Remote 2"])
        // After that, whatever they say, they keep their place.
        #expect(list(50, 60, working: ["1", "2"]) == ["Remote 1", "Remote 2"])
        #expect(list(50, 60, working: ["1"]) == ["Remote 2", "Remote 1"])
        #expect(list(70, 60, working: ["1"]) == ["Remote 2", "Remote 1"])
        #expect(list(70, 60, working: []) == ["Remote 1", "Remote 2"])
    }

    @Test func searchesTitlesAndPlaces() {
        let conversations = [conversation("A", at: 30), conversation("B", at: 10)]
        #expect(titles(chatListItems(conversations: conversations, connections: [([chat("1", at: 20)], true)], query: " b")) == ["B"])
        #expect(titles(chatListItems(conversations: conversations, connections: [([chat("1", at: 20)], true)], query: "MY-PC")) == ["Remote 1"])
    }

    @Test func archivedChatsLeaveTheListUntilTheyChange() {
        let a = conversation("A", at: 30)
        var archived = ArchivedChats()
        archived.archive(.remote(chat("1", at: 20)), now: Date(timeIntervalSince1970: 25))
        archived.archive(.conversation(a), now: Date(timeIntervalSince1970: 25))
        let list = { (remoteAt: Double, inArchive: Bool, query: String) in
            titles(chatListItems(conversations: [a], connections: [([chat("1", at: remoteAt)], false)], query: query, archived: archived, inArchive: inArchive))
        }
        // Archived before its last change, the conversation was archived as of that change.
        #expect(list(20, false, "") == [])
        #expect(list(20, true, "") == ["A", "Remote 1"])
        #expect(list(20, false, "remote") == ["Remote 1"])
        // The session went on after it was archived.
        #expect(list(40, false, "") == ["Remote 1"])
        #expect(list(40, true, "") == ["A"])
        archived.unarchive(id: a.id.uuidString)
        #expect(list(20, false, "") == ["A"])
    }

    @Test func unreadChats() {
        var summary = conversation("A", at: 30)
        let a = ChatListItem.conversation(summary)
        var read = ReadChats(since: Date(timeIntervalSince1970: 20))
        // Changed since the list started keeping track, and never opened.
        #expect(read.isUnread(a))
        #expect(!read.isUnread(.remote(chat("1", at: 10))))
        read.read(a, now: Date(timeIntervalSince1970: 35))
        #expect(!read.isUnread(a))
        // A reply after the user left.
        summary.updatedAt = Date(timeIntervalSince1970: 40)
        let replied = ChatListItem.conversation(summary)
        #expect(read.isUnread(replied))
        // A connection's clock ahead of this one: read as of its date, not before.
        let ahead = ChatListItem.remote(chat("2", at: 100))
        read.read(ahead, now: Date(timeIntervalSince1970: 50))
        #expect(!read.isUnread(ahead))
        read.read(id: ahead.id, now: Date(timeIntervalSince1970: 60))
        #expect(!read.isUnread(ahead))
        read.forget(id: a.id)
        #expect(read.isUnread(replied))
    }

    @Test func readChatsSyncAcrossDevices() {
        let local = ChatListItem.conversation(conversation("A", at: 30))
        let remote = ChatListItem.remote(chat("1", at: 30))
        var phone = ReadChats(since: Date(timeIntervalSince1970: 20))
        var iPad = ReadChats(since: Date(timeIntervalSince1970: 20))
        phone.read(local, now: Date(timeIntervalSince1970: 40))
        phone.read(remote, now: Date(timeIntervalSince1970: 40))
        // Only chats on connections: the other device doesn't have this one's conversations.
        #expect(Array(phone.synced().keys) == [remote.id])
        iPad.merge(phone.synced())
        #expect(!iPad.isUnread(remote))
        // An earlier read from elsewhere doesn't undo a later one here.
        iPad.read(id: remote.id, now: Date(timeIntervalSince1970: 50))
        iPad.merge([remote.id: Date(timeIntervalSince1970: 35)])
        #expect(iPad.dates[remote.id] == Date(timeIntervalSince1970: 50))
        // The most recent reads when there are too many.
        var many = ReadChats()
        for index in 0..<5 { many.read(id: "c \(index)", now: Date(timeIntervalSince1970: Double(index))) }
        #expect(Set(many.synced(limit: 2).keys) == ["c 3", "c 4"])
    }

    @Test func activeSection() {
        let items = [ChatListItem.remote(chat("1", at: 30)), .remote(chat("2", at: 20)), .remote(chat("3", at: 10))]
        let sections = chatListSections(items) { $0.id != "c 2" }
        #expect(titles(sections.active) == ["Remote 1", "Remote 3"])
        #expect(titles(sections.others) == ["Remote 2"])
    }

    @Test func previews() {
        #expect(chat("1", at: 1).titlePrefix == "app")
        let untitled = ProjectsPastSession(agent: .claude, id: "1", title: "app", preview: "", path: "/p", project: "app", updatedAt: 1)
        #expect(RemoteChat(connectionId: "c", connectionName: "my-pc", session: untitled).titlePrefix == nil)
        #expect(chat("1", at: 1).preview.isEmpty)
        #expect(chat("1", at: 1, preview: "**done**").preview == "done")
    }

    @Test func sessionsPage() async throws {
        let host = "history.example.com"
        OAuthMockProtocol.enqueue(host, [(200, #"{"sessions":[{"agent":"opencode","id":"ses_1","title":"T","preview":"","path":"/a+b","project":"a+b","updatedAt":1760000000000}],"next":"1_x"}"#)])
        let client = ProjectsClient(base: URL(string: "https://\(host)")!, token: "t", session: OAuthMockProtocol.session())
        let page = try await client.sessions(path: "/a+b c", cursor: "2_y")
        #expect(page.sessions.map(\.id) == ["ses_1"])
        #expect(page.next == "1_x")
        let url = try #require(OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host]?.first?.url })
        #expect(url.query(percentEncoded: true) == "path=/a%2Bb%20c&cursor=2_y")
    }

    @Test func imagesTheAgentReads() {
        func call(_ id: String, _ path: String) -> AssistantContent { .toolCall(ToolCall(id: id, name: "read", arguments: ["path": .string(path)])) }
        func result(_ id: String, image: Bool) -> AgentMessage {
            .llm(.toolResult(ToolResultMessage(toolCallId: id, toolName: "read", content: image ? [.image(ImageContent(data: "", mimeType: "image/png"))] : [.text(TextContent(text: "x"))], isError: false)))
        }
        let messages: [AgentMessage] = [
            .llm(.assistant(AssistantMessage(content: [call("1", "a.png"), call("2", "b.txt"), call("3", "c.png")], api: "a", provider: "p", model: "m", stopReason: .stop))),
            result("1", image: true), result("2", image: false), result("3", image: true),
            .llm(.assistant(AssistantMessage(content: [call("4", "d.txt"), .text(TextContent(text: "Done"))], api: "a", provider: "p", model: "m", stopReason: .stop))),
            result("4", image: false),
        ]
        let entries = chatEntries(messages: messages, streaming: nil, runningToolCalls: [], isRunning: false)
        #expect(entries.map(\.kind) == [.steps, .agent, .steps, .agent])
        #expect(entries.map(\.files) == [[], ["a.png", "c.png"], [], []])
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @Test func imagesToolsReturn() {
        func call(_ id: String, _ name: String) -> AssistantContent { .toolCall(ToolCall(id: id, name: name, arguments: [:])) }
        func result(_ id: String, _ name: String, images: Int) -> AgentMessage {
            let content: [UserContent] = [.text(TextContent(text: "snapshot"))] + (0..<images).map { _ in .image(ImageContent(data: "AAAA", mimeType: "image/jpeg")) }
            return .llm(.toolResult(ToolResultMessage(toolCallId: id, toolName: name, content: content, isError: false)))
        }
        let messages: [AgentMessage] = [
            .llm(.assistant(AssistantMessage(content: [call("v", useViewToolName), call("b", browserToolName), call("s", useViewToolName)], api: "a", provider: "p", model: "m", stopReason: .stop))),
            result("v", useViewToolName, images: 1), result("b", browserToolName, images: 1), result("s", useViewToolName, images: 0),
        ]
        let entries = chatEntries(messages: messages, streaming: nil, runningToolCalls: [], isRunning: false)
        #expect(entries.map(\.kind) == [.steps, .agent])
        // The id names the call and the image's place in its result, after the text.
        #expect(entries.last?.toolImages.map(\.id) == ["v-1", "b-1"])
        #expect(entries.last?.files == [])
    }
}
