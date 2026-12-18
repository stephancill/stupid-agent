import Foundation
import PiAI
@testable import StupidAgentCore
import Testing

/// Answers requests with queued responses, per host, and records them.
final class OAuthMockProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: [(Int, String)]] = [:]
    nonisolated(unsafe) static var requests: [String: [URLRequest]] = [:]
    static let lock = NSLock()

    static func enqueue(_ host: String, _ responses: [(Int, String)]) {
        lock.withLock { self.responses[host] = responses }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthMockProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(buffer, maxLength: 4096)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            buffer.deallocate()
            stream.close()
            request.httpBody = data
        }
        let host = request.url?.host ?? ""
        let (status, body) = Self.lock.withLock { () -> (Int, String) in
            Self.requests[host, default: []].append(request)
            guard var queue = Self.responses[host], !queue.isEmpty else { return (500, "nothing queued") }
            let next = queue.removeFirst()
            Self.responses[host] = queue
            return next
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func form(_ request: URLRequest?) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in String(decoding: request?.httpBody ?? Data(), as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            fields[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        return fields
    }
}

/// An unsigned JWT with these claims.
func jwt(_ claims: JSONValue) -> String {
    let encode = { (value: JSONValue) in base64URL(Data(value.jsonString().utf8)) }
    return "\(encode(["alg": "none"])).\(encode(claims)).sig"
}

func tokenResponse(clientID: String, nonce: String?, access: String = "at1", refresh: String = "rt1") -> String {
    var claims: JSONObject = ["iss": .string(ChatGPTAuth.issuer), "aud": .string(clientID), "email": "a@example.com"]
    if let nonce { claims["nonce"] = .string(nonce) }
    let body: JSONValue = ["access_token": .string(access), "refresh_token": .string(refresh), "id_token": .string(jwt(.object(claims))), "expires_in": 3600, "token_type": "Bearer"]
    return body.jsonString()
}

@Suite(.serialized) struct SignInTests {
    @Test func pkceChallengeIsTheVerifiersSHA256() {
        // Checked with `printf %s <verifier> | openssl dgst -sha256 -binary | base64url`.
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mJ92K9xMJ_2YTKm-W2ZmzbPRd9gGGq")
        #expect(pkce.challenge == "XQsqQcGh9oxyGpE7ab2hHcMLrjsakJZkzkKPw_Zwraw")
        #expect(PKCE().verifier.count >= 43)
    }

    @Test func registersOnFirstChatGPTSignIn() throws {
        let attempt = ChatGPTAuth.start(port: 1455, clientID: nil, hostID: "urn:uuid:abc")
        let items = queryItems(attempt.url)
        #expect(attempt.url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
        #expect(items["client_id"] == "dynamic_agent_client")
        #expect(items["agent_name_hint"] == "stupid agent")
        #expect(items["ext_agent_host_id"] == "urn:uuid:abc")
        #expect(items["redirect_uri"] == "http://127.0.0.1:1455/auth/callback")
        #expect(items["scope"] == ChatGPTAuth.scope)
        #expect(items["resource"] == "https://api.openai.com/v1")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["state"] == attempt.state)

        let callback = try #require(URL(string: "http://127.0.0.1:1455/auth/callback?code=c1&state=\(attempt.state)&client_id=oaiapp_1"))
        let result = try ChatGPTAuth.parseCallback(callback, attempt: attempt)
        #expect(result.code == "c1")
        #expect(result.clientID == "oaiapp_1")
        // A registration callback without an issued id isn't finished.
        let missing = try #require(URL(string: "http://127.0.0.1:1455/auth/callback?code=c1&state=\(attempt.state)"))
        #expect(throws: OAuthError.self) { try ChatGPTAuth.parseCallback(missing, attempt: attempt) }
        let wrongState = try #require(URL(string: "http://127.0.0.1:1455/auth/callback?code=c1&state=other&client_id=oaiapp_1"))
        #expect(throws: OAuthError.self) { try ChatGPTAuth.parseCallback(wrongState, attempt: attempt) }
    }

    @Test func reusesTheIssuedClientID() throws {
        let attempt = ChatGPTAuth.start(port: 1456, clientID: "oaiapp_1", hostID: "urn:uuid:abc")
        let items = queryItems(attempt.url)
        #expect(items["client_id"] == "oaiapp_1")
        #expect(items["agent_name_hint"] == nil)
        let same = try #require(URL(string: "http://127.0.0.1:1456/auth/callback?code=c&state=\(attempt.state)"))
        #expect(try ChatGPTAuth.parseCallback(same, attempt: attempt).clientID == "oaiapp_1")
        let different = try #require(URL(string: "http://127.0.0.1:1456/auth/callback?code=c&state=\(attempt.state)&client_id=oaiapp_2"))
        #expect(throws: OAuthError.self) { try ChatGPTAuth.parseCallback(different, attempt: attempt) }
    }

    @Test func exchangesTheCodeAndChecksTheIDToken() async throws {
        let attempt = ChatGPTAuth.start(port: 1455, clientID: nil, hostID: "urn:uuid:abc")
        OAuthMockProtocol.enqueue("auth.openai.com", [(200, tokenResponse(clientID: "oaiapp_1", nonce: attempt.nonce))])
        let now = Date(timeIntervalSince1970: 1_000_000)
        let tokens = try await ChatGPTAuth.exchange(code: "c1", clientID: "oaiapp_1", attempt: attempt, session: OAuthMockProtocol.session(), now: now)
        #expect(tokens.accessToken == "at1")
        #expect(tokens.email == "a@example.com")
        #expect(tokens.expiresAt == now.addingTimeInterval(3600))
        let form = OAuthMockProtocol.form(OAuthMockProtocol.requests["auth.openai.com"]?.last)
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code_verifier"] == attempt.pkce.verifier)
        #expect(form["redirect_uri"] == "http://127.0.0.1:1455/auth/callback")
        #expect(form["resource"] == "https://api.openai.com/v1")

        // A token for another client, or another sign-in's nonce, is refused.
        OAuthMockProtocol.enqueue("auth.openai.com", [(200, tokenResponse(clientID: "oaiapp_1", nonce: "other"))])
        await #expect(throws: OAuthError.self) {
            _ = try await ChatGPTAuth.exchange(code: "c1", clientID: "oaiapp_1", attempt: attempt, session: OAuthMockProtocol.session())
        }
    }

    @Test func credentialsRefreshExpiringChatGPTTokens() async throws {
        let store = SettingsStore(defaults: try #require(UserDefaults(suiteName: "signin-\(UUID().uuidString)")), keychain: Keychain(service: "test-\(UUID().uuidString)"), secretsInDefaults: true)
        let old = ChatGPTTokens(accessToken: "old", refreshToken: "rt0", idToken: nil, expiresAt: Date().addingTimeInterval(60), clientID: "oaiapp_1", email: "a@example.com")
        try store.setChatGPTTokens(old)
        #expect(store.chatGPTClientID() == "oaiapp_1")
        OAuthMockProtocol.enqueue("auth.openai.com", [(200, tokenResponse(clientID: "oaiapp_1", nonce: nil, access: "new", refresh: "rt1"))])
        let credentials = Credentials(store: store, session: OAuthMockProtocol.session())
        #expect(try await credentials.bearer(for: .chatGPT) == "new")
        #expect(store.chatGPTTokens()?.refreshToken == "rt1")
        // Fresh tokens are used as they are.
        #expect(try await credentials.bearer(for: .chatGPT) == "new")
        let form = OAuthMockProtocol.form(OAuthMockProtocol.requests["auth.openai.com"]?.last)
        #expect(form["grant_type"] == "refresh_token")
        #expect(form["refresh_token"] == "rt0")
        #expect(form["client_id"] == "oaiapp_1")
    }

    @Test func anEndedChatGPTSessionSignsOut() async throws {
        let store = SettingsStore(defaults: try #require(UserDefaults(suiteName: "signin-\(UUID().uuidString)")), keychain: Keychain(service: "test-\(UUID().uuidString)"), secretsInDefaults: true)
        try store.setChatGPTTokens(ChatGPTTokens(accessToken: "old", refreshToken: "rt0", idToken: nil, expiresAt: Date(), clientID: "oaiapp_1", email: nil))
        OAuthMockProtocol.enqueue("auth.openai.com", [(400, #"{"error":"refresh_token_reused"}"#)])
        let credentials = Credentials(store: store, session: OAuthMockProtocol.session())
        await #expect(throws: AssistantError.self) { _ = try await credentials.bearer(for: .chatGPT) }
        #expect(store.chatGPTTokens() == nil)
        // The issued client id stays for the next sign-in.
        #expect(store.chatGPTClientID() == "oaiapp_1")
    }

    @Test func authorizedRequestsCarryTheBearerAndDropRejectedFields() async throws {
        let store = SettingsStore(defaults: try #require(UserDefaults(suiteName: "signin-\(UUID().uuidString)")), keychain: Keychain(service: "test-\(UUID().uuidString)"), secretsInDefaults: true)
        try store.setChatGPTTokens(ChatGPTTokens(accessToken: "at", refreshToken: "rt", idToken: nil, expiresAt: Date().addingTimeInterval(3600), clientID: "c", email: nil))
        let seen = OptionsBox()
        let base: StreamFunction = { model, _, options in
            await seen.set(options)
            let stream = AssistantMessageEventStream()
            stream.push(.done(reason: .stop, message: AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .stop)))
            stream.end()
            return stream
        }
        let stream = authorizing(base, credentials: Credentials(store: store), account: { .chatGPT })
        let model = ModelSettings(account: .chatGPT, modelId: "gpt").model
        _ = await stream(model, TranscriptContext(transcript: []), StreamOptions(temperature: 0.5, maxTokens: 200)).result()
        let options = try #require(await seen.options)
        #expect(options.apiKey == "at")
        #expect(options.temperature == nil)
        #expect(options.maxTokens == nil)

        // Signed out: the request fails with a message saying what to do.
        let signedOut = authorizing(base, credentials: Credentials(store: store), account: { .openRouter })
        let message = await signedOut(model, TranscriptContext(transcript: []), StreamOptions()).result()
        #expect(message.stopReason == .error)
        #expect(message.errorMessage?.contains("OpenRouter") == true)
    }

    @Test func listsChatGPTModelsByVisibility() async throws {
        OAuthMockProtocol.enqueue("api.openai.com", [(200, #"{"data":[{"slug":"gpt-b","visibility":"list"},{"slug":"gpt-hidden","visibility":"hide"},{"slug":"gpt-a","visibility":"list"}]}"#)])
        let models = try await fetchModels(settings: ModelSettings(account: .chatGPT), account: .chatGPT, bearer: "at", session: OAuthMockProtocol.session())
        #expect(models.map(\.id) == ["gpt-a", "gpt-b"])
        #expect(OAuthMockProtocol.requests["api.openai.com"]?.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at")
    }

    @Test func anthropicUsesTheMessagesAPIAndItsKeyHeader() async throws {
        let settings = ModelSettings.onServer(.anthropic, modelId: "claude-opus-5-5")
        #expect(settings.model.api == AnthropicMessages.api)
        #expect(settings.model.baseURL == "https://api.anthropic.com/v1")
        #expect(settings.assistantModel.id == "claude-haiku-5-5")
        #expect(settings.requestHeaders(conversation: UUID()) == nil)
        #expect(ModelSettings.onServer(.groq, modelId: "m").model.api == OpenAICompletions.api)

        OAuthMockProtocol.enqueue("api.anthropic.com", [(200, #"{"data":[{"id":"claude-opus-5-5","type":"model"},{"id":"claude-haiku-5-5","type":"model"}]}"#)])
        let models = try await fetchModels(settings: settings, account: settings.account, bearer: "sk-ant-1", session: OAuthMockProtocol.session())
        #expect(models.map(\.id) == ["claude-haiku-5-5", "claude-opus-5-5"])
        let request = try #require(OAuthMockProtocol.requests["api.anthropic.com"]?.last)
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-1")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == AnthropicMessages.apiVersion)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func openCodeGoSendsTheConversationAndListsOnlyItsChatModels() async throws {
        let settings = ModelSettings.onServer(.openCodeGo, modelId: "glm-5.3")
        #expect(settings.model.api == OpenAICompletions.api)
        #expect(settings.model.baseURL == "https://opencode.ai/inference/go/openai/v1")
        #expect(settings.assistantModel.id == "deepseek-v4.1-flash")
        let conversation = try #require(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        let headers = try #require(settings.requestHeaders(conversation: conversation))
        #expect(headers["x-opencode-session"] == "ses_6f9619ff8b86d011b42d00c04fc964ff")
        #expect(headers["User-Agent"]?.hasPrefix("stupid-agent/") == true)

        let list = #"""
        {"data":[
          {"id":"kimi-k3.1-pro","type":"chat","modalities":{"input":["text","image/png"]},"capabilities":{"reasoning":{"supported":true}},"limit":{"context":262144},"go":{"monthly_usage":{"go":60}}},
          {"id":"glm-5.3","type":"chat","modalities":{"input":["text"]},"capabilities":{"reasoning":{"supported":true}},"limit":{"context":200000},"go":{"monthly_usage":{"go":200}}},
          {"id":"beam-contributor","type":"chat","go":{"monthly_usage":null}},
          {"id":"text-embedding-3-small","type":"embedding","go":{"monthly_usage":{"go":1}}},
          {"id":"gemini-decision-1","type":"decision"}
        ]}
        """#
        OAuthMockProtocol.enqueue("opencode.ai", [(200, list)])
        let models = try await fetchModels(settings: settings, account: settings.account, bearer: "oc_sk_1", session: OAuthMockProtocol.session())
        #expect(models == [
            ListedModel(id: "glm-5.3", reasoning: true, acceptsImages: false, contextWindow: 200_000),
            ListedModel(id: "kimi-k3.1-pro", reasoning: true, acceptsImages: true, contextWindow: 262_144),
        ])
        #expect(OAuthMockProtocol.requests["opencode.ai"]?.last?.value(forHTTPHeaderField: "Authorization") == "Bearer oc_sk_1")
    }

    @Test func openCodeSignsInWithADeviceCodeAndRefreshes() async throws {
        OAuthMockProtocol.enqueue("opencode.ai", [
            (200, #"{"device_code":"dc","user_code":"ABCD-EFGH","verification_uri":"/console/device","verification_uri_complete":"/console/device?user_code=ABCD-EFGH&client_id=stupid-agent","expires_in":600,"interval":0}"#),
            (400, #"{"error":"authorization_pending"}"#),
            (200, #"{"access_token":"at1","refresh_token":"rt1","expires_in":60}"#),
            (200, #"{"access_token":"at2","refresh_token":"rt2","expires_in":3600}"#),
        ])
        let session = OAuthMockProtocol.session()
        let authorization = try await OpenCodeAuth.start(session: session)
        #expect(authorization.userCode == "ABCD-EFGH")
        #expect(authorization.verificationURL.absoluteString == "https://opencode.ai/console/device?user_code=ABCD-EFGH&client_id=stupid-agent")
        let tokens = try await OpenCodeAuth.poll(authorization, session: session)
        #expect(tokens.accessToken == "at1")
        #expect(tokens.needsRefresh())

        // An expiring token is refreshed before the request, and the new pair is kept.
        let store = SettingsStore(defaults: try #require(UserDefaults(suiteName: "signin-\(UUID().uuidString)")), keychain: Keychain(service: "test-\(UUID().uuidString)"), secretsInDefaults: true)
        try store.setOpenCodeTokens(tokens)
        #expect(store.hasCredential(for: .openCodeGo))
        let bearer = try await Credentials(store: store, session: session).bearer(for: .openCodeGo)
        #expect(bearer == "at2")
        #expect(store.openCodeTokens()?.refreshToken == "rt2")

        let requests = OAuthMockProtocol.requests["opencode.ai"] ?? []
        let bodies = requests.suffix(4).map { try? JSONValue.parse(String(decoding: $0.httpBody ?? Data(), as: UTF8.self)) }
        #expect(bodies.allSatisfy { $0?["client_id"]?.stringValue == "stupid-agent" })
        #expect(bodies.first??["supports_org_scope"]?.boolValue == true)
        #expect(bodies.last??["grant_type"]?.stringValue == "refresh_token")

        // Signed in, the account sends to Go with the conversation and lists like the key preset.
        let settings = ModelSettings(account: .openCodeGo, modelId: "glm-5.3")
        #expect(settings.model.baseURL == "https://opencode.ai/inference/go/openai/v1")
        #expect(settings.assistantModel.id == "deepseek-v4.1-flash")
        #expect(settings.requestHeaders(conversation: UUID())?["x-opencode-session"]?.hasPrefix("ses_") == true)
        #expect(settings.isComplete(hasCredential: true))
    }

    @Test func openCodeSignInStopsWhenDenied() async throws {
        OAuthMockProtocol.enqueue("opencode.ai", [(400, #"{"error":"access_denied"}"#)])
        let authorization = OpenCodeAuth.DeviceAuthorization(
            deviceCode: "dc", userCode: "X", verificationURL: OpenCodeAuth.consoleURL, expiresAt: Date().addingTimeInterval(60), interval: 0)
        await #expect(throws: OAuthError.self) { try await OpenCodeAuth.poll(authorization, session: OAuthMockProtocol.session()) }
    }

    @Test func openRouterExchangesTheCodeForAKey() async throws {
        let attempt = OpenRouterAuth.start(port: 3000)
        let items = queryItems(attempt.url)
        #expect(items["callback_url"] == "http://localhost:3000/openrouter/callback")
        #expect(items["code_challenge"] == attempt.pkce.challenge)
        let callback = try #require(URL(string: "http://localhost:3000/openrouter/callback?code=or1&state=\(attempt.state)"))
        let code = try OpenRouterAuth.parseCallback(callback, attempt: attempt)
        OAuthMockProtocol.enqueue("openrouter.ai", [(200, #"{"key":"sk-or-1","user_id":"u"}"#)])
        let key = try await OpenRouterAuth.exchange(code: code, attempt: attempt, session: OAuthMockProtocol.session())
        #expect(key == "sk-or-1")
        let body = try JSONValue.parse(String(decoding: OAuthMockProtocol.requests["openrouter.ai"]?.last?.httpBody ?? Data(), as: UTF8.self))
        #expect(body["code_verifier"]?.stringValue == attempt.pkce.verifier)
    }
}

private actor OptionsBox {
    var options: StreamOptions?
    func set(_ options: StreamOptions) { self.options = options }
}
