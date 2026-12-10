import Foundation
@testable import StupidAgentCore
import Testing

@Suite struct ProjectsClientTests {
    @Test(arguments: [
        ("My-PC.example.com ", "https://my-pc.example.com"),
        ("https://my-pc.tail12.ts.net/x?y#z", "https://my-pc.tail12.ts.net"),
        ("my-pc.example.com:8443", "https://my-pc.example.com:8443"),
        ("https://my-pc.example.com:443", "https://my-pc.example.com"),
        ("http://localhost:7447", "http://localhost:7447"),
        ("http://100.64.0.1:7447", "http://100.64.0.1:7447"),
        ("http://my-pc.local", "http://my-pc.local"),
    ])
    func addresses(input: String, base: String) throws {
        #expect(try ProjectsAddress.parse(input) == .base(URL(string: base)!))
    }

    @Test(arguments: ["", "a b", "100.64.0.1", "http://example.com", "ftp://my-pc", "user@my-pc.example.com", "https://"])
    func rejectedAddresses(input: String) {
        #expect(throws: ProjectsError.self) { try ProjectsAddress.parse(input) }
    }

    @Test func shortNames() async throws {
        #expect(try ProjectsAddress.parse(" My-PC ") == .shortName("my-pc"))
        OAuthMockProtocol.enqueue("my-pc", [(200, #"{"passkeys":true,"httpsURL":"https://my-pc.example.com"}"#), (200, #"{"httpsURL":"https://other.example.com"}"#), (200, #"{"httpsURL":null}"#)])
        let session = OAuthMockProtocol.session()
        #expect(try await ProjectsAddress.resolve(shortName: "my-pc", session: session).absoluteString == "https://my-pc.example.com")
        for _ in 0 ..< 2 {
            await #expect(throws: ProjectsError.self) { try await ProjectsAddress.resolve(shortName: "my-pc", session: session) }
        }
    }

    @Test func signInCallback() throws {
        #expect(ProjectsSignIn.url(base: URL(string: "https://a.b.ts.net")!).absoluteString == "https://a.b.ts.net/#connect=stupidagent://connect")
        #expect(try ProjectsSignIn.token(from: URL(string: "stupidagent://connect#token=abc")!) == "abc")
        for bad in ["stupidagent://connect#error=denied", "stupidagent://connect#token=", "stupidagent://view#token=abc"] {
            #expect(throws: ProjectsError.self) { try ProjectsSignIn.token(from: URL(string: bad)!) }
        }
    }

    @Test func state() throws {
        let json = #"""
        {"host":{"name":"PC","platform":"Windows","wakeMACs":["aa:bb:cc:dd:ee:ff"]},
         "projects":[{"path":"C:\\code\\app","name":"app","lastOpenedAt":1760000000000},{"path":"/new","name":"new"}],
         "sessions":[
          {"id":"ab12","kind":"background","name":"app","cwd":"C:\\code\\app","startedAt":1760000000000,"state":"blocked","remoteURL":null,"sessionId":"x"},
          {"pid":42,"kind":"interactive","cwd":"/new","startedAt":1,"status":"busy"},
          {"id":"ses_1","kind":"opencode","name":"","cwd":"/new","startedAt":1.5,"status":"idle","remoteURL":"http://100.64.0.1/x"}],
         "working":[{"id":"x","status":"running","doing":"Run **tests**"},{"id":"y","status":"waiting","doing":""},{"id":"ses_1","status":"running","doing":""}]}
        """#
        let state = try JSONDecoder().decode(ProjectsState.self, from: Data(json.utf8))
        #expect(state.sessions.map(\.id) == ["ab12", "42", "ses_1"])
        #expect(state.sessions.map(\.canStop) == [true, false, false])
        #expect(state.sessions.map(\.title) == ["app", "new", "new"])
        #expect(state.sessions.map(\.activity) == ["Needs your reply", "Working", nil])
        #expect(state.sessions[0].folder == "app")
        #expect(state.sessions[2].agent == .opencode)
        #expect(state.working?.map(\.work.text) == ["Run tests", "Needs your reply", "Working…"])
    }

    @Test func requests() async throws {
        let host = "projects.tail12.ts.net"
        OAuthMockProtocol.enqueue(host, [(200, #"{"id":"ab","path":"/p"}"#), (401, "Log in first"), (409, "/p already exists")])
        let client = ProjectsClient(base: URL(string: "https://\(host)")!, token: "secret", session: OAuthMockProtocol.session())
        #expect(try await client.start(.existing(path: "/p", name: "p"), agent: .claude, text: "hi").path == "/p")
        await #expect(throws: ProjectsClient.Unauthorized.self) { try await client.stop(id: "ab", agent: .claude) }
        await #expect(throws: ProjectsError("/p already exists")) { try await client.start(.new(name: "p"), agent: .opencode, text: "hi") }
        let first = try #require(OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host]?.first })
        #expect(first.url?.path() == "/api/sessions")
        #expect(first.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(first.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(try Self.body(first) == #"{"agent":"claude","path":"\/p","text":"hi","wait":true}"#)
    }

    private static func body(_ request: URLRequest) throws -> String {
        let object = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    }

    @Test func startsSessions() async throws {
        let host = "start.example.com"
        OAuthMockProtocol.enqueue(host, Array(repeating: (200, #"{"id":"ab","path":"/p","url":"https://claude.ai/code/session_1"}"#), count: 3))
        let client = ProjectsClient(base: URL(string: "https://\(host)")!, token: "t", session: OAuthMockProtocol.session())
        for project in [ProjectChoice.none, .existing(path: "/p", name: "p"), .new(name: "new")] {
            #expect(try await client.start(project, agent: .opencode, text: "hi").url != nil)
        }
        let requests = try #require(OAuthMockProtocol.lock.withLock { OAuthMockProtocol.requests[host] })
        #expect(requests.map { $0.url?.path() } == ["/api/sessions", "/api/sessions", "/api/projects"])
        #expect(try requests.map(Self.body) == [
            #"{"agent":"opencode","text":"hi","wait":true}"#, #"{"agent":"opencode","path":"\/p","text":"hi","wait":true}"#, #"{"agent":"opencode","name":"new","text":"hi","wait":true}"#,
        ])
    }

    @Test func projectNames() {
        #expect(["app", "My.app_2-x", "1"].allSatisfy(ProjectChoice.isValidName))
        #expect(["", ".hidden", "a b", "a/b", "../x", String(repeating: "a", count: 101)].allSatisfy { !ProjectChoice.isValidName($0) })
    }
}
