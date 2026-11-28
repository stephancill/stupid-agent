import CryptoKit
import Foundation
import PiAI

/// A PKCE verifier and its S256 challenge.
public struct PKCE: Sendable, Hashable {
    public let verifier: String
    public let challenge: String

    public init(verifier: String = randomURLSafeString(byteCount: 48)) {
        self.verifier = verifier
        challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

/// Random bytes as unpadded base64url, for verifiers, `state` and `nonce`.
public func randomURLSafeString(byteCount: Int = 32) -> String {
    var generator = SystemRandomNumberGenerator()
    return base64URL(Data((0 ..< byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

public struct OAuthError: Error, LocalizedError, Equatable {
    public let message: String
    /// The OAuth `error` code, such as `invalid_grant`, when the server sent one.
    public let code: String?

    public init(_ message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }

    public var errorDescription: String? { message }
}

/// The query items of a callback URL.
func queryItems(_ url: URL) -> [String: String] {
    var items: [String: String] = [:]
    for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
        items[item.name] = item.value ?? ""
    }
    return items
}

// MARK: - Sign in with ChatGPT

/// Sign in with ChatGPT for open-source and locally hosted apps (developers.openai.com/siwc): Authorization Code with
/// PKCE and OpenID Connect, a public client registered on first sign-in, and a loopback callback on 127.0.0.1. The
/// access token is used on the public Responses API and draws on the user's ChatGPT plan.
public enum ChatGPTAuth {
    public static let issuer = "https://auth.openai.com"
    public static let authorizeURL = URL(string: "\(issuer)/api/accounts/authorize")!
    public static let tokenURL = URL(string: "\(issuer)/api/accounts/oauth/token")!
    public static let revokeURL = URL(string: "\(issuer)/api/accounts/oauth/revoke")!
    /// The API the token is for, sent as `resource`.
    public static let resource = "https://api.openai.com/v1"
    public static let baseURL = resource
    /// The first-registration client id. Never saved: the callback issues the app's own client id.
    public static let registrationClientID = "dynamic_agent_client"
    public static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    public static let appName = "stupid agent"
    /// The callback path; only the port may change between sign-ins.
    public static let callbackPath = "/auth/callback"
    public static let defaultPort: UInt16 = 1455

    public static func redirectURI(port: UInt16) -> String {
        "http://127.0.0.1:\(port)\(callbackPath)"
    }

    /// One sign-in attempt's secrets, kept until its callback arrives.
    public struct Attempt: Sendable {
        public let pkce: PKCE
        public let state: String
        public let nonce: String
        public let redirectURI: String
        /// The issued client id when this install registered before; nil registers it.
        public let clientID: String?
        public let hostID: String
        public let url: URL
    }

    /// The authorize request. `clientID` is the issued id from an earlier sign-in, or nil to register.
    public static func start(port: UInt16, clientID: String?, hostID: String, loginHint: String? = nil) -> Attempt {
        let pkce = PKCE()
        let state = randomURLSafeString()
        let nonce = randomURLSafeString()
        let redirect = redirectURI(port: port)
        var items = [
            URLQueryItem(name: "client_id", value: clientID ?? registrationClientID),
            URLQueryItem(name: "ext_agent_host_id", value: hostID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "resource", value: resource),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        if clientID == nil {
            items.append(URLQueryItem(name: "agent_name_hint", value: appName))
        } else if let loginHint {
            items.append(URLQueryItem(name: "login_hint", value: loginHint))
        }
        var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = items
        // `+` is a space in form-encoded queries; encode it so the scope survives.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return Attempt(pkce: pkce, state: state, nonce: nonce, redirectURI: redirect, clientID: clientID, hostID: hostID, url: components.url!)
    }

    /// A new install's host id: stable per install, never the user's identity.
    public static func makeHostID() -> String {
        "urn:uuid:\(UUID().uuidString.lowercased())"
    }

    /// The callback's code and the client id to use from now on.
    public static func parseCallback(_ url: URL, attempt: Attempt) throws -> (code: String, clientID: String) {
        let items = queryItems(url)
        guard items["state"] == attempt.state else { throw OAuthError("The sign-in response didn't match this attempt. Try again.") }
        if let error = items["error"] {
            throw OAuthError(items["error_description"] ?? "Sign in failed: \(error)", code: error)
        }
        guard let code = items["code"], !code.isEmpty else { throw OAuthError("The sign-in response had no authorization code.") }
        let issued = items["client_id"].flatMap { $0.isEmpty ? nil : $0 }
        if let saved = attempt.clientID {
            if let issued, issued != saved { throw OAuthError("ChatGPT answered for a different app registration. Try again.") }
            return (code, saved)
        }
        guard let issued, issued != registrationClientID else {
            throw OAuthError("ChatGPT didn't finish registering stupid agent. Try again.")
        }
        return (code, issued)
    }

    /// Exchanges the callback's code for tokens.
    public static func exchange(code: String, clientID: String, attempt: Attempt, session: URLSession = .shared, now: Date = Date()) async throws -> ChatGPTTokens {
        let json = try await postForm(tokenURL, [
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "code_verifier": attempt.pkce.verifier,
            "redirect_uri": attempt.redirectURI,
            "resource": resource,
        ], session: session)
        return try tokens(from: json, clientID: clientID, previous: nil, nonce: attempt.nonce, now: now)
    }

    /// Fresh tokens. Refresh tokens rotate: the returned refresh token replaces the old one.
    public static func refresh(_ tokens: ChatGPTTokens, session: URLSession = .shared, now: Date = Date()) async throws -> ChatGPTTokens {
        let json = try await postForm(tokenURL, [
            "grant_type": "refresh_token",
            "client_id": tokens.clientID,
            "refresh_token": tokens.refreshToken,
            "resource": resource,
        ], session: session)
        return try ChatGPTAuth.tokens(from: json, clientID: tokens.clientID, previous: tokens, nonce: nil, now: now)
    }

    /// Revokes the refresh token, which ends the session at OpenAI.
    public static func revoke(_ tokens: ChatGPTTokens, session: URLSession = .shared) async throws {
        _ = try await postForm(revokeURL, [
            "token": tokens.refreshToken,
            "token_type_hint": "refresh_token",
            "client_id": tokens.clientID,
        ], session: session, expectJSON: false)
    }

    /// Refresh errors that mean the session is over and the user must sign in again.
    public static let signInAgainCodes: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
    ]

    static func tokens(from json: JSONValue, clientID: String, previous: ChatGPTTokens?, nonce: String?, now: Date) throws -> ChatGPTTokens {
        guard let access = json["access_token"]?.stringValue, !access.isEmpty else { throw OAuthError("ChatGPT sent no access token.") }
        guard let refresh = json["refresh_token"]?.stringValue ?? previous?.refreshToken else { throw OAuthError("ChatGPT sent no refresh token.") }
        let idToken = json["id_token"]?.stringValue ?? previous?.idToken
        var email = previous?.email
        if let idToken {
            let claims = try IDToken(idToken)
            // The token comes straight from OpenAI's token endpoint over TLS; these checks catch a mixed-up response.
            guard claims.issuer == issuer else { throw OAuthError("The ID token is from \(claims.issuer ?? "an unknown issuer").") }
            guard claims.audience.contains(clientID) else { throw OAuthError("The ID token isn't for this app.") }
            if let nonce, claims.nonce != nonce { throw OAuthError("The ID token's nonce doesn't match this sign-in.") }
            email = claims.email ?? email
        }
        let expiresIn = json["expires_in"]?.doubleValue ?? 3600
        return ChatGPTTokens(
            accessToken: access,
            refreshToken: refresh,
            idToken: idToken,
            expiresAt: now.addingTimeInterval(expiresIn),
            clientID: clientID,
            email: email
        )
    }

    /// POSTs a form and returns the JSON answer, throwing the OAuth error when it isn't a 2xx.
    static func postForm(_ url: URL, _ fields: [String: String], session: URLSession, expectJSON: Bool = true) async throws -> JSONValue {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(formEncode(fields).utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(decoding: data, as: UTF8.self)
        let json = try? JSONValue.parse(text)
        guard (200 ..< 300).contains(status) else {
            let code = json?["error"]?.stringValue ?? json?["error"]?["code"]?.stringValue
            let description = json?["error_description"]?.stringValue ?? json?["error"]?["message"]?.stringValue ?? json?["detail"]?.stringValue
            throw OAuthError("ChatGPT sign-in failed (\(status)): \(description ?? code ?? String(text.prefix(300)))", code: code)
        }
        guard expectJSON else { return .null }
        guard let json else { throw OAuthError("ChatGPT answered with something other than JSON.") }
        return json
    }

    static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
    }
}

/// A signed-in ChatGPT session, stored in the Keychain as JSON.
public struct ChatGPTTokens: Codable, Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String
    public var idToken: String?
    public var expiresAt: Date
    /// The issued client id these tokens belong to.
    public var clientID: String
    public var email: String?

    public init(accessToken: String, refreshToken: String, idToken: String?, expiresAt: Date, clientID: String, email: String?) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.idToken = idToken
        self.expiresAt = expiresAt
        self.clientID = clientID
        self.email = email
    }

    /// Refreshes this long before expiry, so a request never starts with a token about to lapse.
    public static let refreshMargin: TimeInterval = 5 * 60

    public func needsRefresh(now: Date = Date()) -> Bool {
        expiresAt.timeIntervalSince(now) < Self.refreshMargin
    }
}

/// The claims stupid agent reads from an ID token. The signature isn't checked: the token comes from the token
/// endpoint over TLS, and only the email is shown.
struct IDToken {
    let issuer: String?
    let audience: [String]
    let nonce: String?
    let email: String?

    init(_ jwt: String) throws {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { throw OAuthError("The ID token isn't a JWT.") }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload), let json = try? JSONValue.parse(String(decoding: data, as: UTF8.self)) else {
            throw OAuthError("The ID token's claims can't be read.")
        }
        issuer = json["iss"]?.stringValue
        if let single = json["aud"]?.stringValue {
            audience = [single]
        } else {
            audience = (json["aud"]?.arrayValue ?? []).compactMap(\.stringValue)
        }
        nonce = json["nonce"]?.stringValue
        email = json["email"]?.stringValue
    }
}

// MARK: - OpenRouter

/// OpenRouter's OAuth PKCE flow (openrouter.ai/docs/use-cases/oauth-pkce): the user approves the app and the code is
/// exchanged for an API key on their own account, billed to their credits.
public enum OpenRouterAuth {
    public static let authURL = URL(string: "https://openrouter.ai/auth")!
    public static let keysURL = URL(string: "https://openrouter.ai/api/v1/auth/keys")!
    public static let callbackPath = "/openrouter/callback"
    public static let defaultPort: UInt16 = 3000

    public static func callbackURL(port: UInt16) -> String {
        "http://localhost:\(port)\(callbackPath)"
    }

    public struct Attempt: Sendable {
        public let pkce: PKCE
        public let state: String
        public let url: URL
    }

    public static func start(port: UInt16) -> Attempt {
        let pkce = PKCE()
        let state = randomURLSafeString()
        var components = URLComponents(url: authURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "callback_url", value: callbackURL(port: port)),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "key_label", value: "stupid agent"),
        ]
        return Attempt(pkce: pkce, state: state, url: components.url!)
    }

    public static func parseCallback(_ url: URL, attempt: Attempt) throws -> String {
        let items = queryItems(url)
        // OpenRouter returns `state` unchanged.
        guard items["state"] == attempt.state else { throw OAuthError("The sign-in response didn't match this attempt. Try again.") }
        if let error = items["error"] { throw OAuthError(items["error_description"] ?? "Sign in failed: \(error)", code: error) }
        guard let code = items["code"], !code.isEmpty else { throw OAuthError("The sign-in response had no authorization code.") }
        return code
    }

    /// Exchanges the code for the user's API key.
    public static func exchange(code: String, attempt: Attempt, session: URLSession = .shared) async throws -> String {
        var request = URLRequest(url: keysURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: JSONValue = ["code": .string(code), "code_verifier": .string(attempt.pkce.verifier), "code_challenge_method": "S256"]
        request.httpBody = Data(body.jsonString().utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONValue.parse(String(decoding: data, as: UTF8.self))
        guard (200 ..< 300).contains(status) else {
            let message = json?["error"]?["message"]?.stringValue ?? json?["message"]?.stringValue ?? String(decoding: data, as: UTF8.self).prefix(300).description
            throw OAuthError("OpenRouter sign-in failed (\(status)): \(message)")
        }
        guard let key = json?["key"]?.stringValue, !key.isEmpty else { throw OAuthError("OpenRouter sent no API key.") }
        return key
    }
}
