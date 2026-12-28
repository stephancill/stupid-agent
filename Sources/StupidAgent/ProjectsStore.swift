// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Foundation
import Observation
import OSLog
import Security
import StupidAgentCore

private let log = Logger(subsystem: "net.stupidtech.StupidAgent", category: "projects")

/// The connections' tokens, as one Keychain item, read without asking, after the iPhone's first unlock since it
/// started.
enum ProjectsTokens {
    private static let service = "net.stupidtech.StupidAgent.projects"
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "connection-tokens"]
    }

    static func load() throws -> [String: String] {
        #if targetEnvironment(simulator)
        // The simulator's builds have no Keychain access (see "Settings" in docs/IMPLEMENTATION.md).
        return UserDefaults.standard.dictionary(forKey: "simulator.projectsTokens") as? [String: String] ?? [:]
        #else
        var query = Self.query
        query[kSecReturnData as String] = true
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = result as? Data else {
            log.error("Reading the tokens failed: \(status)")
            throw ProjectsError("Couldn\u{2019}t read your connections\u{2019} sign-ins.")
        }
        return try JSONDecoder().decode([String: String].self, from: data)
        #endif
    }

    static func save(_ tokens: [String: String]) throws {
        #if targetEnvironment(simulator)
        UserDefaults.standard.set(tokens, forKey: "simulator.projectsTokens")
        #else
        let deleted = SecItemDelete(query as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            log.error("Replacing the tokens failed: \(deleted)")
            throw ProjectsError("Couldn't save the change. Try again.")
        }
        guard !tokens.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = try JSONEncoder().encode(tokens)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            log.error("Saving the tokens failed: \(status)")
            throw ProjectsError("Couldn't save the change. Try again.")
        }
        #endif
    }

    /// Removes the item that took Face ID to read, which builds before 19 kept. Its connections sign in again.
    static func removeFaceIDItem() {
        #if !targetEnvironment(simulator)
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "tokens"] as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound { log.error("Removing the Face ID tokens failed: \(status)") }
        #endif
    }
}

/// A connection and what it last reported.
@MainActor @Observable
final class LiveConnection: Identifiable {
    enum Status: Equatable { case connecting, live, offline, signedOut }

    /// Its address and what it says about itself, as saved.
    fileprivate(set) var info: ProjectsConnection
    fileprivate(set) var status = Status.connecting
    fileprivate(set) var state: ProjectsState?
    fileprivate(set) var lastSeen: Date?
    /// Its sessions loaded for the chat list, newest first, and the cursor of the rest.
    fileprivate(set) var sessions: [ProjectsPastSession] = []
    fileprivate(set) var moreSessions: String?
    fileprivate var token: String?
    fileprivate var task: Task<Void, Never>?

    nonisolated let id: String

    fileprivate init(_ info: ProjectsConnection) {
        self.info = info
        id = info.id
    }

    /// Whether `state` is from the stream running now, rather than an earlier one.
    fileprivate(set) var hasCurrentState = false

    /// What the agent is doing in a session now; nil when it isn't, or the connection can't say.
    func work(in session: ProjectsPastSession) -> ChatWork? {
        guard status == .live else { return nil }
        return state?.working?.first { $0.id == session.id }?.work
    }

    /// Whether it has a sign-in that it hasn't been told is no good.
    var isSignedIn: Bool { token != nil && status != .signedOut }

    var statusText: String {
        switch status {
        case .connecting: "Connecting…"
        case .live:
            switch state?.sessions.count ?? 0 {
            case 0: "Online"
            case 1: "Online · 1 session"
            case let count: "Online · \(count) sessions"
            }
        case .offline: lastSeen.map { "Offline · last seen \($0.formatted(.relative(presentation: .named)))" } ?? "Offline"
        case .signedOut: "Signed out"
        }
    }
}

/// The connected stupid projects instances. Streams run only while a screen that shows their
/// state is open and the app is active.
@MainActor @Observable
final class ProjectsStore {
    private(set) var connections: [LiveConnection]
    /// Why the sign-ins couldn't be read, when they couldn't.
    private(set) var tokensError: String?
    /// The screens showing the connections' state.
    private var followers: Set<UUID> = []

    private static let key = "projectsConnections"
    private static let signIn = BrowserSignIn()

    init() {
        var saved = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([ProjectsConnection].self, from: $0) } ?? []
        saved.assignColors(count: ChatAvatar.colors.count)
        connections = saved.map(LiveConnection.init)
        ProjectsTokens.removeFaceIDItem()
        do {
            let tokens = try ProjectsTokens.load()
            for connection in connections { connection.token = tokens[connection.id] }
        } catch {
            tokensError = error.localizedDescription
        }
    }

    private var tokens: [String: String] {
        Dictionary(uniqueKeysWithValues: connections.compactMap { connection in connection.token.map { (connection.id, $0) } })
    }

    // MARK: Connecting

    func start(for follower: UUID) {
        followers.insert(follower)
        follow()
    }

    private func follow() {
        guard !followers.isEmpty else { return }
        for connection in connections where connection.task == nil { follow(connection) }
    }

    func stop(for follower: UUID) {
        guard followers.remove(follower) != nil, followers.isEmpty else { return }
        for connection in connections {
            connection.task?.cancel()
            connection.task = nil
            // What it last said is out of date: until the next stream's state, its chats hold their places.
            connection.hasCurrentState = false
        }
    }

    private func follow(_ connection: LiveConnection) {
        connection.task?.cancel()
        connection.hasCurrentState = false
        guard let token = connection.token else {
            connection.status = .signedOut
            return
        }
        connection.status = .connecting
        let client = ProjectsClient(base: connection.info.base, token: token)
        connection.task = Task { [weak self, weak connection] in
            while !Task.isCancelled {
                do {
                    let states = client.states { [weak connection] in
                        await MainActor.run { connection?.status = .live }
                    }
                    for try await state in states { self?.receive(state, from: connection) }
                } catch is ProjectsClient.Unauthorized {
                    guard !Task.isCancelled else { return }
                    connection?.status = .signedOut
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    log.error("The stream ended: \(error)")
                }
                guard !Task.isCancelled else { return }
                connection?.status = .offline
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func receive(_ state: ProjectsState, from connection: LiveConnection?) {
        guard let connection, !Task.isCancelled else { return }
        // A session that starts working, finishes or waits for the user says something new, and may move up the list.
        if let known = connection.state?.working, let working = state.working, Self.running(known) != Self.running(working) {
            Task { await refreshSessions(of: connection) }
        }
        connection.state = state
        connection.hasCurrentState = true
        connection.lastSeen = Date()
        var info = connection.info
        info.name = state.host.name
        info.platform = state.host.platform
        info.agents = state.host.agents
        info.wakeMAC = state.host.wakeMACs?.first ?? info.wakeMAC
        guard info != connection.info else { return }
        connection.info = info
        saveConnections()
    }

    private static func running(_ working: [ProjectsState.Working]) -> Set<String> {
        Set(working.filter { $0.status == .running }.map(\.id))
    }

    private func saveConnections() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(connections.map(\.info)), forKey: Self.key)
        } catch {
            preconditionFailure("Encoding the connections failed: \(error)")
        }
    }

    // MARK: Connections

    func add(address: String) async throws {
        switch try ProjectsAddress.parse(address) {
        case let .base(base): try await signIn(base: base)
        case let .shortName(name): try await signIn(base: ProjectsAddress.resolve(shortName: name))
        }
    }

    /// Opens the connection's page to sign in and approve, for a new connection or one that was signed out.
    func signIn(base: URL) async throws {
        // Saving writes every token, so the others must have been read.
        if let tokensError { throw ProjectsError(tokensError) }
        let token = try ProjectsSignIn.token(from: await Self.signIn.run(url: ProjectsSignIn.url(base: base)))
        let existing = connections.first { $0.info.base == base }
        var infos = connections.map(\.info) + [ProjectsConnection(base: base)]
        infos.assignColors(count: ChatAvatar.colors.count)
        let connection = existing ?? LiveConnection(infos[infos.count - 1])
        var saved = tokens
        saved[connection.id] = token
        try ProjectsTokens.save(saved)
        connection.token = token
        if existing == nil { connections.append(connection) }
        saveConnections()
        if !followers.isEmpty { follow(connection) }
    }

    func remove(_ connection: LiveConnection) async throws {
        if let tokensError { throw ProjectsError(tokensError) }
        var saved = tokens
        saved[connection.id] = nil
        try ProjectsTokens.save(saved)
        connection.task?.cancel()
        connections.removeAll { $0.id == connection.id }
        saveConnections()
    }

    // MARK: Sessions

    /// Loads each connection's newest sessions for the chat list.
    func refreshSessions() async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections where connection.token != nil {
                group.addTask { await self.refreshSessions(of: connection) }
            }
        }
    }

    private func refreshSessions(of connection: LiveConnection) async {
        do {
            let page = try await client(for: connection).sessions()
            let known = Set(page.sessions.map(\.id))
            // Pages loaded further down stay, so the list keeps its place, unless sessions are missing in between.
            let overlaps = connection.sessions.contains { known.contains($0.id) }
            let older = page.next == nil || !overlaps ? [] : connection.sessions.filter { session in
                !known.contains(session.id) && session.updatedAt < (page.sessions.last?.updatedAt ?? 0)
            }
            connection.sessions = page.sessions + older
            if older.isEmpty { connection.moreSessions = page.next }
        } catch {
            log.error("Loading sessions failed: \(error)")
        }
    }

    /// Deletes a session on its computer, for good, and takes it out of the list.
    func delete(_ session: ProjectsPastSession, on connectionId: String) async throws {
        guard let connection = connections.first(where: { $0.id == connectionId }) else { throw ProjectsError("That connection was removed.") }
        try await client(for: connection).deleteChat(session.agent, id: session.id)
        connection.sessions.removeAll { $0.id == session.id }
    }

    /// Loads the next page of every connection with more.
    func loadMoreSessions() async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections where connection.moreSessions != nil {
                group.addTask { await self.loadMoreSessions(of: connection) }
            }
        }
    }

    private func loadMoreSessions(of connection: LiveConnection) async {
        guard let cursor = connection.moreSessions else { return }
        do {
            let page = try await client(for: connection).sessions(cursor: cursor)
            guard connection.moreSessions == cursor else { return }
            let known = Set(connection.sessions.map(\.id))
            connection.sessions += page.sessions.filter { !known.contains($0.id) }
            connection.moreSessions = page.next
        } catch {
            guard !Task.isCancelled else { return }
            log.error("Loading more sessions failed: \(error)")
            // Pulling to refresh starts over.
            connection.moreSessions = nil
        }
    }

    // MARK: Requests

    func client(for connection: LiveConnection) throws -> ProjectsClient {
        guard let token = connection.token else { throw ProjectsClient.Unauthorized() }
        return ProjectsClient(base: connection.info.base, token: token)
    }

    /// The connections as the agent's `computers` tool sees them.
    var directory: any ConnectionDirectory { Directory(store: self) }

    private struct Directory: ConnectionDirectory {
        let store: ProjectsStore

        @MainActor var connections: [Connection] {
            store.connections.map { connection in
                Connection(info: connection.info, client: connection.isSignedIn ? try? store.client(for: connection) : nil)
            }
        }
    }

    /// Whether another computer can wake this one: an online one, which must be on its network.
    func canWake(_ connection: LiveConnection) -> Bool {
        connection.status == .offline && connection.info.wakeMAC != nil && connections.contains { $0.status == .live }
    }

    /// Asks every online connection, since the app doesn't know which shares the sleeping one's network.
    func wake(_ connection: LiveConnection) async throws {
        guard let mac = connection.info.wakeMAC else { return }
        var sent = false
        var failure: Error?
        for other in connections where other.status == .live {
            do {
                try await client(for: other).wake(mac: mac)
                sent = true
            } catch {
                failure = error
            }
        }
        if !sent { throw failure ?? ProjectsError("No other connection is online to wake it.") }
    }
}
#endif
