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
