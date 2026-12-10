import Foundation

/// A stupid projects instance (github.com/stephancill/stupid-projects) this app is connected to: a computer's web app.
/// Its token is kept apart, in the Keychain.
public struct ProjectsConnection: Codable, Identifiable, Hashable, Sendable {
    public let base: URL
    /// The computer's own name and platform, once it has been online.
    public var name: String?
    public var platform: String?
    /// For waking it while it sleeps.
    public var wakeMAC: String?
    /// The agents it has; nil from a version that doesn't say, which has the coding ones.
    public var agents: [String]?
    /// Which of the avatar colors is its own.
    public var color: Int?

    public var hasHermes: Bool { agents?.contains(ProjectsAgent.hermes.rawValue) == true }
    public var hasCodingAgents: Bool { availableAgents.contains { $0 != .hermes } }
    public var availableAgents: [ProjectsAgent] { agents.map { agents in ProjectsAgent.allCases.filter { agents.contains($0.rawValue) } } ?? ProjectsAgent.coding }

    public init(base: URL, name: String? = nil, platform: String? = nil, wakeMAC: String? = nil) {
        self.base = base
        self.name = name
        self.platform = platform
        self.wakeMAC = wakeMAC
    }

    public var id: String { base.absoluteString }
    public var host: String { base.host() ?? base.absoluteString }
    public var displayName: String { name ?? host }
}

public extension [ProjectsConnection] {
    /// Gives each connection without a color one that no other has, while there are any left. It starts from the
    /// address, and is kept, so adding or removing others never changes it.
    mutating func assignColors(count: Int) {
        for index in indices where self[index].color.map({ !(0 ..< count).contains($0) }) ?? true {
            let used = Set(enumerated().compactMap { $0.offset == index ? nil : $0.element.color })
            // FNV-1a, since Swift's own hashes differ on every launch.
            let hash = self[index].id.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
            let first = Int(hash % UInt32(count))
            self[index].color = (0 ..< count).map { (first + $0) % count }.first { !used.contains($0) } ?? first
        }
    }
}

public struct ProjectsError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The address typed into Add Connection.
public enum ProjectsAddress {
    public enum Parsed: Equatable, Sendable {
        case base(URL)
        /// A single name such as `my-pc`, whose HTTPS address the computer has to be asked for.
        case shortName(String)
    }

    private static let example = "Enter the computer's address, like my-pc.example.com."

    public static func parse(_ input: String) throws -> Parsed {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasScheme = text.contains("://")
        guard let typed = URLComponents(string: hasScheme ? text : "https://\(text)"),
              let scheme = typed.scheme, ["https", "http"].contains(scheme),
              let host = typed.host, host.wholeMatch(of: /[a-z0-9\-]+(\.[a-z0-9\-]+)*/) != nil,
              typed.user == nil, typed.password == nil
        else { throw ProjectsError(example) }
        let isSingleName = !host.contains(".")
        let isIP = host.wholeMatch(of: /[0-9.]+/) != nil
        if !hasScheme, typed.port == nil {
            if isSingleName { return .shortName(host) }
            // Certificates are for names, so a bare IP address can't be HTTPS.
            if isIP { throw ProjectsError(example) }
        }
        // The token is sent with every request, so unencrypted addresses are only for the local network or a VPN.
        guard scheme == "https" || isSingleName || isIP || host.hasSuffix(".local") else {
            throw ProjectsError("Use an address that starts with https://.")
        }
        var base = URLComponents()
        base.scheme = scheme
        base.host = host
        base.port = typed.port == (scheme == "https" ? 443 : 80) ? nil : typed.port
        guard let url = base.url else { throw ProjectsError(example) }
        return .base(url)
    }

    /// Asks a computer known by a single name for its HTTPS address.
    public static func resolve(shortName: String, session: URLSession = .shared) async throws -> URL {
        struct Auth: Decodable { let httpsURL: URL? }
        let hint = ProjectsError("Couldn't find \(shortName). Enter its full address, like \(shortName).example.com.")
        let request = URLRequest(url: URL(string: "http://\(shortName):7447/api/auth")!, timeoutInterval: 8)
        do {
            let (data, response) = try await session.data(for: request)
            // That request isn't encrypted, so the answer must at least be a name the user typed the start of.
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let url = try JSONDecoder().decode(Auth.self, from: data).httpsURL, url.scheme == "https",
                  case let .base(base) = try parse(url.absoluteString), base.host()?.hasPrefix("\(shortName).") == true
            else { throw hint }
            return base
        } catch {
            try Task.checkCancellation()
            throw hint
        }
    }
}

/// The approval page opened to connect, and the app link it answers with.
public enum ProjectsSignIn {
    static let callback = "stupidagent://connect"

    public static func url(base: URL) -> URL {
        URL(string: "\(base.absoluteString)/#connect=\(callback)")!
    }

    public static func token(from url: URL) throws -> String {
        var components = URLComponents()
        components.percentEncodedQuery = url.fragment(percentEncoded: true)
        guard url.scheme == "stupidagent", url.host() == "connect",
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value, !token.isEmpty
        else { throw ProjectsError("The connection was not approved.") }
        return token
    }
}

/// Where a new session on a computer works.
public enum ProjectChoice: Hashable, Sendable {
    /// The computer's scratch folder.
    case none
    case existing(path: String, name: String)
    case new(name: String)

    /// Nil for none.
    public var name: String? {
        switch self {
        case .none: nil
        case let .existing(_, name), let .new(name): name
        }
    }

    public static let nameRule = "Use letters, numbers, dots, dashes and underscores, starting with a letter or number."

    /// Whether the name can be a new project's folder, as the computer decides it.
    public static func isValidName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\-]{0,99}/) != nil
    }
}

public enum ProjectsAgent: String, CaseIterable, Decodable, Sendable {
    case claude, opencode, hermes

    /// The agents that work in a project's folder.
    public static let coding: [ProjectsAgent] = [.claude, .opencode]

    /// Whether its chats are in this app, rather than in an app of its own.
    public var chatsHere: Bool { self != .opencode }

    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .opencode: "OpenCode"
        case .hermes: "Hermes"
        }
    }
}

/// What an instance reports, pushed whole whenever it changes.
public struct ProjectsState: Decodable, Equatable, Sendable {
    public struct Host: Decodable, Equatable, Sendable {
        public let name: String
        public let platform: String?
        public let wakeMACs: [String]?
        public let agents: [String]?
    }

    public struct Project: Decodable, Equatable, Identifiable, Sendable {
        public let path: String
        public let name: String
        /// Unix milliseconds.
        public let lastOpenedAt: Double?
        public var id: String { path }
        public var lastOpened: Date? { lastOpenedAt.map { Date(timeIntervalSince1970: $0 / 1000) } }
    }

    public struct Session: Decodable, Equatable, Identifiable, Sendable {
        /// What stopping takes; interactive Claude Code sessions have none.
        public let stopId: String?
        public let sessionId: String?
        public let pid: Int?
        public let kind: String
        public let name: String?
        public let cwd: String
        /// Unix milliseconds.
        public let startedAt: Double?
        public let status: String?
        public let state: String?
        public let remoteURL: URL?

        enum CodingKeys: String, CodingKey {
            case stopId = "id"
            case sessionId, pid, kind, name, cwd, startedAt, status, state, remoteURL
        }

        public var id: String { stopId ?? sessionId ?? pid.map(String.init) ?? cwd }
        public var agent: ProjectsAgent { kind == "opencode" ? .opencode : .claude }
        public var started: Date? { startedAt.map { Date(timeIntervalSince1970: $0 / 1000) } }
        /// The folder's name, on macOS or Windows.
        public var folder: String { cwd.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? cwd }
        public var title: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? folder }

        /// What it's doing, in words for a row; nil when there's nothing worth saying.
        public var activity: String? {
            switch status ?? state {
            case "working", "busy", "running": "Working"
            case "blocked", "waiting": "Needs your reply"
            case "failed": "Failed"
            case "done", "completed", "stopped": "Finished"
            default: nil
            }
        }

        /// Claude background sessions stop; a running OpenCode session has its current turn interrupted.
        public var canStop: Bool {
            guard stopId != nil else { return false }
            return kind == "background" || (agent == .opencode && status == "running")
        }
    }

    /// A session in the middle of a turn.
    public struct Working: Decodable, Equatable, Identifiable, Sendable {
        public enum Status: String, Decodable, Sendable { case running, waiting }
        /// A `ProjectsPastSession`'s.
        public let id: String
        public let status: Status
        /// Its latest step or words, or empty.
        public let doing: String

        public var work: ChatWork { status == .waiting ? .waiting : .running(plainText(markdown: doing)) }
    }

    public let host: Host
    public let projects: [Project]
    public let sessions: [Session]
    /// Nil from a version that doesn't say, or while it's finding out.
    public let working: [Working]?
    public let error: String?
    public let openCodeError: String?
}

/// A session on a computer, running or not.
public struct ProjectsPastSession: Decodable, Hashable, Identifiable, Sendable {
    public let agent: ProjectsAgent
    public let id: String
    public let title: String
    /// The last thing said, or empty.
    public let preview: String
    public let path: String
    public let project: String
    /// Unix milliseconds.
    public let updatedAt: Double
    public var updated: Date { Date(timeIntervalSince1970: updatedAt / 1000) }
}

/// Calls one instance's API with its token.
public struct ProjectsClient: Sendable {
    /// The computer asks before doing something; sending it again with consent goes ahead.
    public struct NeedsConsent: Error, Equatable {
        public let message: String
    }

    public struct Unauthorized: Error, LocalizedError {
        public init() {}
        public var errorDescription: String? { "Sign in again." }
    }

    public struct Started: Decodable, Sendable {
        public let path: String
        /// Where to open the session, when it has a link yet.
        public let url: URL?
    }

    private let base: URL
    private let token: String
    private let session: URLSession

    public init(base: URL, token: String, session: URLSession = .shared) {
        self.base = base
        self.token = token
        self.session = session
    }

    public struct SessionsPage: Decodable, Sendable {
        public let sessions: [ProjectsPastSession]
        /// The next page's cursor; nil on the last one.
        public let next: String?

        private enum CodingKeys: CodingKey { case sessions, next }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // An agent this version doesn't know is left out.
            sessions = try container.decode([Lossy<ProjectsPastSession>].self, forKey: .sessions).compactMap(\.value)
            next = try container.decodeIfPresent(String.self, forKey: .next)
        }

        private struct Lossy<Value: Decodable>: Decodable {
            let value: Value?
            init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
        }
    }

    /// A page of a project's sessions, newest first, or of every project's without a path.
    public func sessions(path: String? = nil, cursor: String? = nil) async throws -> SessionsPage {
        try await get("/api/sessions", ["path": path, "cursor": cursor], timeout: 30)
    }

    func url(_ path: String, _ query: [String: String?]) -> URL {
        var url = base.appending(path: path)
        let items = query.sorted { $0.key > $1.key }.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        if !items.isEmpty { url.append(queryItems: items) }
        // URLs keep `+` as it is in a query, where the server reads it as a space.
        if let query = url.query(percentEncoded: true), query.contains("+"), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
            url = components.url ?? url
        }
        return url
    }

    func upload(_ url: URL, data: Data) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = data
        let (answer, response) = try await session.data(for: request)
        try await Self.check(response) { answer }
        return answer
    }

    func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        try await Self.check(response) { data }
        return data
    }

    func get<Answer: Decodable>(_ path: String, _ query: [String: String?], timeout: TimeInterval) async throws -> Answer {
        var request = URLRequest(url: url(path, query), timeoutInterval: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        try await Self.check(response) { data }
        return try JSONDecoder().decode(Answer.self, from: data)
    }

    /// Continues a session in the background on the computer.
    public func resume(id: String, agent: ProjectsAgent) async throws -> Started {
        try await post("/api/sessions/resume", ["id": id, "agent": agent.rawValue])
    }

    private struct Start: Encodable {
        var path: String?
        var name: String?
        let agent: String
        let text: String
        /// Answers once the session has its link.
        var wait = true
    }

    /// Starts a session on its first message.
    public func start(_ project: ProjectChoice, agent: ProjectsAgent, text: String) async throws -> Started {
        switch project {
        case .none: try await post("/api/sessions", Start(agent: agent.rawValue, text: text))
        case let .existing(path, _): try await post("/api/sessions", Start(path: path, agent: agent.rawValue, text: text))
        case let .new(name): try await post("/api/projects", Start(name: name, agent: agent.rawValue, text: text))
        }
    }

    public func stop(id: String, agent: ProjectsAgent) async throws {
        struct Stopped: Decodable {}
        let _: Stopped = try await post("/api/sessions/stop", ["id": id, "agent": agent.rawValue])
    }

    /// Sends a Wake-on-LAN packet from this instance's network.
    public func wake(mac: String) async throws {
        struct Woken: Decodable {}
        let _: Woken = try await post("/api/wake", ["mac": mac])
    }

    /// The instance's state now and on every change, until it goes quiet: it pings every 15 seconds, so 40 without a
    /// byte means it's gone, such as asleep.
    public func states(onConnect: @escaping @Sendable () async -> Void) -> AsyncThrowingStream<ProjectsState, Error> {
        events(base.appending(path: "/events"), onConnect: onConnect)
    }

    func events<Event: Decodable & Sendable>(_ url: URL, onConnect: @escaping @Sendable () async -> Void) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // An unreachable computer fails here, sooner than the stream's own timeout.
                    _ = try await session.data(for: URLRequest(url: base.appending(path: "/api/auth"), timeoutInterval: 8))
                    var request = URLRequest(url: url, timeoutInterval: 40)
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    let (bytes, response) = try await session.bytes(for: request)
                    try await Self.check(response) {
                        var body = Data()
                        for try await byte in bytes.prefix(4096) { body.append(byte) }
                        return body
                    }
                    await onConnect()
                    // Each state is one `data: ` line.
                    for try await line in bytes.lines where line.hasPrefix("data: ") {
                        continuation.yield(try JSONDecoder().decode(Event.self, from: Data(line.dropFirst(6).utf8)))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func post<Answer: Decodable>(_ path: String, _ body: some Encodable) async throws -> Answer {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        try await Self.check(response) { data }
        return try JSONDecoder().decode(Answer.self, from: data)
    }

    private static func check(_ response: URLResponse, body: () async throws -> Data) async throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 401 else { throw Unauthorized() }
        guard (200 ..< 300).contains(status) else {
            let message = String(decoding: try await body(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if status == 428 { throw NeedsConsent(message: message) }
            throw ProjectsError(message.isEmpty ? "The computer couldn't do that. Try again." : message)
        }
    }
}
