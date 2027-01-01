import Foundation
@testable import StupidAgentCore
import Testing

@Suite struct RemoteChatTests {
    @Test func state() throws {
        let json = #"{"status":"waiting","turn":"run_1","request":{"id":"r","title":"Deletes files","detail":"rm x","choices":["once","deny"]},"entries":[{"id":"live-1","order":1125899906842624,"kind":"steps","steps":[{"title":"Run ls","state":"running"}],"at":1796914065099}]}"#
        let state = try JSONDecoder().decode(RemoteChatState.self, from: Data(json.utf8))
        #expect(state.status == .waiting)
        #expect(state.request?.choices == ["once", "deny"])
        #expect(state.entries?.first?.isWorking == true)
        let idle = try JSONDecoder().decode(RemoteChatState.self, from: Data(#"{"status":"idle","entries":null,"request":null,"turn":""}"#.utf8))
        #expect(idle.entries == nil)
        #expect(idle.context == nil)
    }

    @Test func modelsSayWhatTheySupport() throws {
        let json = #"{"models":[{"id":"openRouter/openai/gpt-5-mini","name":"gpt-5-mini","detail":"openai/gpt-5-mini","group":"OpenRouter","reasoning":true,"images":false},{"id":"opus","name":"Opus 5.5"}],"current":"opus"}"#
        let models = try JSONDecoder().decode(RemoteModels.self, from: Data(json.utf8))
        #expect(models.models[0].reasoning == true && models.models[0].images == false)
        // Claude Code's and OpenCode's lists don't say.
        #expect(models.models[1].reasoning == nil && models.models[1].images == nil)
    }

    @Test func context() throws {
        func context(_ json: String) throws -> RemoteChatContext? {
            try JSONDecoder().decode(RemoteChatState.self, from: Data(#"{"status":"idle","turn":"t","context":\#(json)}"#.utf8)).context
        }
        #expect(try context(#"{"used":50000,"window":200000}"#)?.fraction == 0.25)
        #expect(try context(#"{"used":50000}"#) == RemoteChatContext(used: 50000, window: nil))
        #expect(try context(#"{"used":50000}"#)?.fraction == nil)
    }

    @Test func holdsBackTextBeingWritten() throws {
        func written(_ status: String, _ rows: [String]) throws -> [String] {
            let entries = rows.enumerated().map { #"{"id":"\#($0)","order":\#($0),\#($1),"at":1}"# }.joined(separator: ",")
            let json = #"{"status":"\#(status)","turn":"t","entries":[\#(entries)]}"#
            return try JSONDecoder().decode(RemoteChatState.self, from: Data(json.utf8)).writtenEntries.map(\.id)
        }
        let user = #""kind":"user","text":"hi""#, text = #""kind":"agent","text":"Look""#
        let steps = #""kind":"steps","steps":[{"title":"Run ls","state":"done"}]"#
        let image = #""kind":"agent","files":[{"id":"f","name":"a.png"}]"#
        #expect(try written("running", [user, text]) == ["0"])
        #expect(try written("running", [user, text, user]) == ["0", "2"])
        #expect(try written("running", [user, text, steps]) == ["0", "1", "2"])
        #expect(try written("running", [user, text, steps, text]) == ["0", "1", "2"])
        #expect(try written("running", [user, image]) == ["0", "1"])
        #expect(try written("waiting", [user, text]) == ["0", "1"])
        #expect(try written("idle", [user, text]) == ["0", "1"])
    }

    @Test func subagents() throws {
        let json = #"{"status":"idle","turn":"t","entries":[{"id":"l1","order":1,"kind":"steps","steps":[{"title":"Start agent: Look around","state":"done","agent":"s:a1"}],"at":1}],"agents":[{"id":"s:a1","title":"Look around","working":true,"updatedAt":1796914065099}]}"#
        let state = try JSONDecoder().decode(RemoteChatState.self, from: Data(json.utf8))
        #expect(state.agents?.map(\.id) == ["s:a1"])
        #expect(state.agents?.first?.working == true)
        #expect(state.entries?.first?.steps?.first?.agent == "s:a1")
    }

    @Test func requests() async throws {
        let host = "chats.example.com"
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"id":"new","entry":{"id":"live-1","order":1,"kind":"user","text":"hi","at":1}}"#),
            (200, #"{"entries":[],"next":"100"}"#),
            (409, "Hermes isn't working on anything here"),
        ])
        let client = ProjectsClient(base: URL(string: "https://\(host)")!, token: "t", session: OAuthMockProtocol.session())
        #expect(try await client.sendChat(.hermes, id: nil, text: "hi").id == "new")
        #expect(try await client.chatMessages(.hermes, id: "new", cursor: "0").next == "100")
        await #expect(throws: ProjectsError("Hermes isn't working on anything here")) { try await client.stopChat(.hermes, id: "new") }
        let urls = OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host]?.compactMap { $0.url?.absoluteString } }
        #expect(urls == ["https://\(host)/api/chats/hermes/messages", "https://\(host)/api/chats/hermes/messages?id=new&cursor=0", "https://\(host)/api/chats/hermes/stop"])
    }

    @Test func consentAndProjects() async throws {
        let host = "consent.example.com"
        let sent = #"{"id":"s","entry":{"id":"live-1","order":1,"kind":"user","text":"hi","at":1}}"#
        OAuthMockProtocol.enqueue(host, [(428, "Claude is busy."), (200, sent), (200, sent), (200, sent)])
        let client = ProjectsClient(base: URL(string: "https://\(host)")!, token: "t", session: OAuthMockProtocol.session())
        await #expect(throws: ProjectsClient.NeedsConsent(message: "Claude is busy.")) { try await client.sendChat(.claude, id: "s", text: "hi") }
        _ = try await client.sendChat(.claude, id: "s", text: "hi", project: .new(name: "ignored"), consented: true)
        _ = try await client.sendChat(.claude, id: nil, text: "hi", project: .existing(path: "/p", name: "p"))
        _ = try await client.sendChat(.claude, id: nil, text: "hi", project: .new(name: "n"))
        let bodies = try #require(OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host] }).map {
            try #require(JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any])
        }
        #expect(bodies.map { $0["takeOver"] as? Bool } == [nil, true, nil, nil])
        #expect(bodies.map { $0["path"] as? String } == [nil, nil, "/p", nil])
        #expect(bodies.map { $0["name"] as? String } == [nil, nil, nil, "n"])
    }

    @Test func files() async throws {
        let host = "files.example.com"
        OAuthMockProtocol.enqueue(host, [
            (200, #"{"id":"0123456789abcdef/my photo.jpg","name":"my photo.jpg"}"#),
            (200, #"{"id":"s","entry":{"id":"live-1","order":1,"kind":"user","text":"","at":1,"files":[{"id":"0123456789abcdef/my photo.jpg","name":"my photo.jpg"}]}}"#),
            (200, "jpeg"),
            (413, "Files can be up to 25 MB"),
        ])
        let client = ProjectsClient(base: URL(string: "https://\(host)")!, token: "t", session: OAuthMockProtocol.session())
        let file = try await client.uploadChatFile(.hermes, name: "my photo.jpg", data: Data("jpeg".utf8))
        #expect(try await client.sendChat(.hermes, id: "s", text: "", files: [file.id]).entry.files == [file])
        #expect(try await client.chatFile(.hermes, id: file.id) == Data("jpeg".utf8))
        await #expect(throws: ProjectsError("Files can be up to 25 MB")) { try await client.uploadChatFile(.hermes, name: "big", data: Data()) }
        let requests = try #require(OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host] })
        #expect(requests[0].url?.absoluteString == "https://\(host)/api/chats/hermes/upload?name=my%20photo.jpg")
        #expect(requests[0].value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(requests[2].url?.query(percentEncoded: false) == "file=0123456789abcdef/my photo.jpg")
    }

    @Test func sessionsOfUnknownAgentsAreLeftOut() throws {
        func row(_ agent: String) -> String { #"{"agent":"\#(agent)","id":"1","title":"T","preview":"","path":"","project":"Hermes","updatedAt":1}"# }
        let page = try JSONDecoder().decode(ProjectsClient.SessionsPage.self, from: Data(#"{"sessions":[\#(row("hermes")),\#(row("newer"))],"next":null}"#.utf8))
        #expect(page.sessions.map(\.agent) == [.hermes])
    }

    @Test func colors() {
        func connections(_ names: [String]) -> [ProjectsConnection] { names.map { ProjectsConnection(base: URL(string: "https://\($0).example.com")!) } }
        var all = connections((0 ..< 8).map { "pc-\($0)" })
        all.assignColors(count: 8)
        #expect(Set(all.map(\.color)).count == 8)
        // Removing one changes no other, and a new one takes the color it left.
        let freed = all.remove(at: 3).color
        let before = all.map(\.color)
        all += connections(["new"])
        all.assignColors(count: 8)
        #expect(all.dropLast().map(\.color) == before)
        #expect(all.last?.color == freed)
        // More connections than colors share them.
        all += connections(["extra"])
        all.assignColors(count: 8)
        #expect(all.last?.color != nil)
        var one = connections(["pc"]), same = connections(["pc"])
        one.assignColors(count: 8)
        same.assignColors(count: 8)
        #expect(one == same)
    }

    @Test func agents() {
        var connection = ProjectsConnection(base: URL(string: "https://a.example.com")!)
        #expect(connection.hasCodingAgents && !connection.hasHermes)
        connection.agents = ["hermes"]
        #expect(!connection.hasCodingAgents && connection.hasHermes)
    }
}
