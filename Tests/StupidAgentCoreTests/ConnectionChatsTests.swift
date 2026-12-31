import Foundation
import PiAgent
import PiAI
import PiTools
@testable import StupidAgentCore
import Testing

private struct FixedConnections: ConnectionDirectory {
    let list: [Connection]
    @MainActor var connections: [Connection] { list }
}

private func connection(_ host: String, name: String, signedIn: Bool = true) -> Connection {
    var connection = ProjectsConnection(base: URL(string: "https://\(host)")!, name: name)
    connection.agents = ["claude", "opencode"]
    return Connection(
        info: connection,
        client: signedIn ? ProjectsClient(base: connection.base, token: "t", session: OAuthMockProtocol.session()) : nil)
}

private func temporaryWorkspace() throws -> Workspace {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("connection-chats-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return Workspace(root: root)
}

private func run(_ connections: [Connection], _ arguments: JSONObject, workspace: Workspace? = nil) async throws -> String {
    let workspace = try workspace ?? temporaryWorkspace()
    let result = try await chatsTool(directory: nil, caller: nil, connections: FixedConnections(list: connections), workspace: workspace).execute("call", arguments, { _ in })
    return result.content.compactMap { if case let .text(text) = $0 { text.text } else { nil } }.joined()
}

private func requests(_ host: String) -> [URLRequest] {
    OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host] ?? [] }
}

@Suite(.serialized) struct ConnectionChatsTests {
    @Test func listsConnectionsWithTheirProjectsAndChats() async throws {
        let host = "list-mac.example.com"
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"host":{"name":"Mac","platform":"darwin","agents":["claude","hermes"]},"projects":[{"path":"/p/old","name":"old","lastOpenedAt":1},{"path":"/p/new","name":"new","lastOpenedAt":2}],"sessions":[],"working":[{"id":"s","status":"waiting","doing":""}]}"#),
            (200, #"{"sessions":[{"agent":"claude","id":"s","title":"Fix it","preview":"May I?","path":"/p/new","project":"new","updatedAt":1}],"next":null}"#),
        ])
        OAuthMockProtocol.enqueue("list-pc.example.com", [(502, "Bad gateway")])
        let text = try await run(
            [connection(host, name: "Mac"), connection("list-pc.example.com", name: "PC"), connection("list-pi.example.com", name: "Pi", signedIn: false)],
            ["action": "list"])
        #expect(text.contains("# Mac (darwin)\nOnline. Agents: claude (Claude Code), hermes (Hermes)"))
        #expect(text.contains("Chats: 1 waiting for a reply."))
        #expect(text.contains("- list-mac.example.com/claude/s: Fix it — new ("))
        #expect(text.contains("· waiting for a reply\n  May I?"))
        // Most recently opened first.
        #expect(text.contains("- new: /p/new (opened"))
        #expect(text.range(of: "/p/new")!.lowerBound < text.range(of: "/p/old")!.lowerBound)
        #expect(text.contains("# PC\nOffline or asleep."))
        #expect(text.contains("# Pi\nIt's signed out."))
    }

    @Test func startsAChatAndWaitsForTheReply() async throws {
        let host = "start.example.com"
        let running = #"{"status":"running","turn":"t1","entries":[]}"#
        let idle = #"{"status":"idle","turn":"t2","entries":null}"#
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"id":"s1","entry":{"id":"live-1","order":1,"kind":"user","text":"Fix the build","at":1}}"#),
            (200, "{}"),
            (200, "data: \(running)\n\ndata: \(idle)\n\n"),
            (200, #"{"entries":[{"id":"1","order":1,"kind":"user","text":"Earlier","at":1},{"id":"2","order":2,"kind":"agent","text":"Old","at":2},{"id":"3","order":3,"kind":"user","text":"Fix the build","at":3},{"id":"4","order":4,"kind":"steps","steps":[{"title":"Run swift build","detail":"ok","state":"done"}],"at":4},{"id":"5","order":5,"kind":"agent","text":"Fixed it.","at":5}],"next":null}"#),
        ])
        let text = try await run([connection(host, name: "Mac")], [
            "action": "start", "agent": "claude", "message": "Fix the build", "project": "/p/app",
        ])
        #expect(text.contains("Started a Claude Code chat on Mac in /p/app. Its id is start.example.com/claude/s1."))
        #expect(text.contains("  - Run swift build: ok\n\n[Claude Code]: Fixed it."))
        #expect(!text.contains("Old"))
        let body = try #require(JSONSerialization.jsonObject(with: requests(host).first?.httpBody ?? Data()) as? [String: Any])
        #expect(body["path"] as? String == "/p/app")
        #expect(body["id"] as? String == "")
    }

    @Test func reportsAPermissionRequest() async throws {
        let host = "waiting.example.com"
        let waiting = #"{"status":"waiting","turn":"t","request":{"id":"r1","title":"Run rm -rf build","detail":"rm -rf build","choices":["Allow","Deny"]},"entries":[{"id":"l","order":1,"kind":"steps","steps":[{"title":"Run rm -rf build","state":"running"}],"at":1}]}"#
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"id":"s1","entry":{"id":"live-1","order":1,"kind":"user","text":"Clean","at":1}}"#),
            (200, "{}"),
            (200, "data: \(waiting)\n\n"),
        ])
        let text = try await run([connection(host, name: "Mac")], ["action": "send", "id": .string("\(host)/claude/s1"), "message": "Clean"])
        #expect(text.contains("waiting for permission (request r1): Run rm -rf build"))
        #expect(text.contains("Choices: Allow, Deny"))
    }

    @Test func doesntWaitWhenAskedNotTo() async throws {
        let host = "nowait.example.com"
        OAuthMockProtocol.enqueue(host, [(200, #"{"id":"s1","entry":{"id":"live-1","order":1,"kind":"user","text":"Hi","at":1}}"#)])
        let text = try await run([connection(host, name: "Mac")], ["action": "start", "agent": "opencode", "message": "Hi", "wait": false])
        #expect(text.contains("in a scratch folder. Its id is nowait.example.com/opencode/s1. It's working"))
        #expect(requests(host).count == 1)
    }

    @Test func refusesWhatItCantDo() async throws {
        let mac = connection("refuse.example.com", name: "Mac")
        await #expect(throws: ChatsError("Say which connection: Mac, PC.")) {
            try await run([mac, connection("refuse-pc.example.com", name: "PC")], ["action": "list", "project": "/p"])
        }
        await #expect(throws: ProjectsError("Mac doesn't have Hermes. It has claude, opencode.")) {
            try await run([mac], ["action": "start", "agent": "hermes", "message": "Hi"])
        }
        await #expect(throws: ProjectsError("Pass project or new_project, not both.")) {
            try await run([mac], ["action": "start", "agent": "claude", "message": "Hi", "project": "/p", "new_project": "n"])
        }
        await #expect(throws: ProjectsError("Pi is signed out. The user can sign in again in Settings → Connections.")) {
            try await run([connection("refuse-pi.example.com", name: "Pi", signedIn: false)], ["action": "list", "project": "/p"])
        }
        await #expect(throws: ChatsError("There are no connections. The user can add one in Settings → Connections.")) {
            try await run([], ["action": "models"])
        }
    }

    @Test func waitsForTheFirstOfSeveral() async throws {
        let quick = "first-quick.example.com", slow = "first-slow.example.com"
        OAuthMockProtocol.enqueue(quick, [
            (200, "{}"), (200, "data: {\"status\":\"idle\",\"turn\":\"t\",\"entries\":null}\n\n"),
            (200, #"{"entries":[{"id":"1","order":1,"kind":"user","text":"Go","at":1},{"id":"2","order":2,"kind":"agent","text":"Done first.","at":2}],"next":null}"#),
        ])
        OAuthMockProtocol.enqueue(slow, Array(repeating: [(200, "{}"), (200, "data: {\"status\":\"running\",\"turn\":\"t\",\"entries\":[]}\n\n")], count: 20).flatMap { $0 })
        let text = try await run(
            [connection(quick, name: "Quick"), connection(slow, name: "Slow")],
            ["action": "wait", "ids": [.string("\(slow)/claude/a"), .string("\(quick)/claude/b")]])
        #expect(text.hasPrefix("\(quick)/claude/b:\n\nThe turn ended:\n\n[Claude Code]: Done first."))
        #expect(text.contains("To wait for the next one: \(slow)/claude/a]"))
    }

    @Test func aMessageThatWentIsntReportedAsFailed() async throws {
        let host = "lost-reply.example.com"
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"id":"s1","entry":{"id":"live-1","order":1,"kind":"user","text":"Hi","at":1}}"#), (200, "{}"), (404, "No such chat"),
        ])
        let text = try await run([connection(host, name: "Mac")], ["action": "send", "id": .string("\(host)/claude/s1"), "message": "Hi"])
        #expect(text.contains("Sent.\n\nWaiting for the reply failed: No such chat Don't send it again"))
    }

    @Test func asksTheUserBeforeTakingOver() async throws {
        let host = "takeover.example.com"
        OAuthMockProtocol.enqueue(host, [(428, "Claude is working on this on Mac.")])
        await #expect(throws: ProjectsError("Claude is working on this on Mac. Ask the user whether to go ahead, and only if they agree, send again with take_over: true.")) {
            try await run([connection(host, name: "Mac")], ["action": "send", "id": .string("\(host)/claude/s1"), "message": "Hi"])
        }
    }

    @Test func sendsFilesAndSavesTheReplysFiles() async throws {
        let host = "chat-files.example.com"
        let workspace = try temporaryWorkspace()
        try FileManager.default.createDirectory(at: workspace.root.appending(path: "notes"), withIntermediateDirectories: true)
        try Data("plan".utf8).write(to: workspace.root.appending(path: "notes/plan.md"))
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"id":"0123456789abcdef/plan.md","name":"plan.md"}"#),
            (200, #"{"id":"s1","entry":{"id":"live-1","order":1,"kind":"user","text":"Read it","at":1}}"#),
            (200, "{}"),
            (200, "data: {\"status\":\"idle\",\"turn\":\"t\",\"entries\":null}\n\n"),
            (200, #"{"entries":[{"id":"1","order":1,"kind":"user","text":"Read it","files":[{"id":"0123456789abcdef/plan.md","name":"plan.md"}],"at":1},{"id":"2","order":2,"kind":"agent","text":"Here's the chart.","at":2},{"id":"3","order":3,"kind":"agent","files":[{"id":"disk-ab/chart.png","name":"chart.png"}],"at":3}],"next":null}"#),
        ])
        let text = try await run([connection(host, name: "Mac")], [
            "action": "send", "id": .string("\(host)/claude/s1"), "message": "Read it", "files": ["notes/plan.md"],
        ], workspace: workspace)
        #expect(text.contains("[Claude Code]:  (files: chart.png [disk-ab/chart.png])"))
        let sent = requests(host)
        #expect(sent[0].url?.path == "/api/chats/claude/upload")
        #expect(sent[0].url?.query == "name=plan.md")
        #expect(sent[0].httpBody == Data("plan".utf8))
        let body = try #require(JSONSerialization.jsonObject(with: sent[1].httpBody ?? Data()) as? [String: Any])
        #expect(body["files"] as? [String] == ["0123456789abcdef/plan.md"])

        OAuthMockProtocol.enqueue(host, [(200, "PNG")])
        let saved = try await run([connection(host, name: "Mac")], [
            "action": "save_file", "id": .string("\(host)/claude/s1"), "file": "disk-ab/chart.png",
        ], workspace: workspace)
        #expect(saved == "Saved as attachments/chart.png.")
        #expect(try Data(contentsOf: workspace.root.appending(path: "attachments/chart.png")) == Data("PNG".utf8))
        #expect(requests(host).last?.url?.query == "file=disk-ab/chart.png")

        await #expect(throws: ChatsError("There's no file at missing.txt.")) {
            try await run([connection(host, name: "Mac")], [
                "action": "send", "id": .string("\(host)/claude/s1"), "message": "Hi", "files": ["missing.txt"],
            ], workspace: workspace)
        }
        await #expect { try await run([connection(host, name: "Mac")], [
                "action": "send", "id": .string("\(host)/claude/s1"), "message": "Hi", "files": ["/etc/hosts"],
            ], workspace: workspace)
        } throws: { $0 is WorkspaceError }
    }

    @Test func onlyWithSomewhereToChat() async {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let store = ConversationStore(directory: workspace.root.appendingPathComponent("c"))
        func names(_ list: [Connection]) async -> Bool {
            await MainActor.run {
                AgentSession.toolSet(
                    workspace: workspace, settings: ModelSettings(), scriptRuntime: nil, connections: FixedConnections(list: list),
                    store: store, conversation: UUID()
                ).tools.contains { $0.name == chatsToolName }
            }
        }
        #expect(await names([]) == false)
        #expect(await names([connection("tools.example.com", name: "Mac")]) == true)
    }
}

/// A real model working with a connection: run a stupid projects instance, or a stand-in, at CHATS_LIVE_URL and
/// set CHATS_LIVE=1 and OPENROUTER_API_KEY.
@Suite struct ConnectionChatsLiveTests {
    private static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["CHATS_LIVE"] == "1"), .timeLimit(.minutes(5)))
    @MainActor func startsASessionWhenAsked() async throws {
        let key = try #require(Self.environment["OPENROUTER_API_KEY"])
        let base = try #require(URL(string: Self.environment["CHATS_LIVE_URL"] ?? "http://127.0.0.1:7449"))
        var connection = ProjectsConnection(base: base, name: "Mock")
        connection.agents = ["claude"]
        let connections = FixedConnections(list: [Connection(info: connection, client: ProjectsClient(base: base, token: "t"))])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chats-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var settings = ModelSettings(account: .openRouter, modelId: Self.environment["CHATS_LIVE_MODEL"] ?? KeyboardAssistant.defaultOpenRouterModel)
        settings.assistantModelId = settings.modelId
        let session = AgentSession(
            conversation: Conversation(), settings: settings, workspace: Workspace(root: root),
            store: ConversationStore(directory: root.appendingPathComponent(".conversations")), connections: connections,
            streamFunction: { model, context, options in
                var options = options
                options.apiKey = key
                return await defaultStreamFunction(model, context, options)
            })
        session.send("Start a Claude Code chat on my Mock connection in the notes-app project and ask it to say hi. Tell me its reply.")
        for _ in 0 ..< 1200 where session.isRunning || session.messages.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        for message in session.messages {
            switch message {
            case let .llm(.assistant(assistant)):
                for call in assistant.toolCalls { print("CALL \(call.name) \(call.arguments)") }
                if !assistant.text.isEmpty { print("REPLY \(assistant.text)") }
            case let .llm(.toolResult(result)): print("RESULT \(contentText(result.content))")
            default: break
            }
        }
        #expect(session.messages.last?.assistant?.text.contains("notes app") == true)
    }
}
