import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAgent
import PiAI
import PiTools
@testable import StupidAgentCore
import Testing

/// Answers every search with one text and keeps the keys sent.
private final class ExaProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var reply = ""
    nonisolated(unsafe) static var keys: [String?] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.keys.append(request.value(forHTTPHeaderField: "x-api-key"))
        let body: JSONValue = ["jsonrpc": "2.0", "id": 1, "result": ["content": [["type": "text", "text": .string(Self.reply)]]]]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.jsonString().utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Saved: @unchecked Sendable {
    var text: String?
    var store: SecretStore { SecretStore(read: { self.text }, write: { self.text = $0 }) }
}

@Suite(.serialized) struct WebSearchTests {
    private let store = Saved().store
    private let tool: AgentTool

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExaProtocol.self]
        tool = searchTool(provider: .exa, secrets: store, configuration: configuration)
        ExaProtocol.reply = "Title: Swift\nURL: https://swift.org"
        ExaProtocol.keys = []
    }

    private func search() async throws -> AgentToolResult {
        try await tool.execute("1", ["query": "swift"]) { _ in }
    }

    private func failure() async -> String? {
        do {
            _ = try await search()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @Test func sendsTheKeyOnceItIsSaved() async throws {
        _ = try await search()
        try ExaKey.save("exa-key-12345", in: store)
        let result = try await search()
        #expect(ExaProtocol.keys == [nil, "exa-key-12345"])
        #expect(result.content == [.text(TextContent(text: ExaProtocol.reply))])
        try store.delete(name: ExaKey.secretName)
        _ = try await search()
        #expect(ExaProtocol.keys.last == .some(nil))
    }

    @Test func failsAtTheFreeLimit() async throws {
        ExaProtocol.reply = "You've hit Exa's free MCP rate limit. Sign in to a free Exa account for dedicated rate limits."
        #expect(await failure()?.contains("Settings → Tools") == true)
    }

    @Test func failsWhenExaRefusesTheKey() async throws {
        try ExaKey.save("exa-key-12345", in: store)
        ExaProtocol.reply = "web_search_exa error (401): Invalid API key."
        #expect(await failure()?.contains("refused the saved API key") == true)
        ExaProtocol.reply = "web_search_exa error (500): Broken."
        #expect(await failure() == ExaProtocol.reply)
    }

    @Test func resultsThatMentionTheLimitAreResults() {
        #expect(exaProblem(in: "Title: You've hit Exa's free MCP rate limit", hasKey: false) == nil)
    }
}
