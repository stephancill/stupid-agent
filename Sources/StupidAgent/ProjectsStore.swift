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

/// One connected computer and what it last reported.
@MainActor @Observable
final class ProjectsComputer: Identifiable {
    enum Status: Equatable { case connecting, live, offline, signedOut }

    fileprivate(set) var connection: ProjectsConnection
    fileprivate(set) var status = Status.connecting
    fileprivate(set) var state: ProjectsState?
    fileprivate(set) var lastSeen: Date?
    /// Its sessions loaded for the chat list, newest first, and the cursor of the rest.
    fileprivate(set) var sessions: [ProjectsPastSession] = []
    fileprivate(set) var moreSessions: String?
    fileprivate var token: String?
    fileprivate var task: Task<Void, Never>?

    nonisolated let id: String

    fileprivate init(connection: ProjectsConnection) {
        self.connection = connection
        id = connection.id
    }

    /// Whether `state` is from the stream running now, rather than an earlier one.
    fileprivate(set) var hasCurrentState = false

    /// What the agent is doing in a session now; nil when it isn't, or the computer can't say.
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
    private(set) var computers: [ProjectsComputer]
    /// Why the sign-ins couldn't be read, when they couldn't.
    private(set) var tokensError: String?
    /// The screens showing the computers' state.
    private var followers: Set<UUID> = []

    private static let key = "projectsConnections"
    private static let signIn = BrowserSignIn()

    init() {
        var saved = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([ProjectsConnection].self, from: $0) } ?? []
        saved.assignColors(count: ChatAvatar.colors.count)
        computers = saved.map(ProjectsComputer.init)
        ProjectsTokens.removeFaceIDItem()
        do {
            let tokens = try ProjectsTokens.load()
            for computer in computers { computer.token = tokens[computer.id] }
        } catch {
            tokensError = error.localizedDescription
        }
    }

    private var tokens: [String: String] {
        Dictionary(uniqueKeysWithValues: computers.compactMap { computer in computer.token.map { (computer.id, $0) } })
    }

    // MARK: Connecting

    func start(for follower: UUID) {
        followers.insert(follower)
        follow()
    }

    private func follow() {
        guard !followers.isEmpty else { return }
        for computer in computers where computer.task == nil { follow(computer) }
    }

    func stop(for follower: UUID) {
        guard followers.remove(follower) != nil, followers.isEmpty else { return }
        for computer in computers {
            computer.task?.cancel()
            computer.task = nil
            // What it last said is out of date: until the next stream's state, its chats hold their places.
            computer.hasCurrentState = false
        }
    }

    private func follow(_ computer: ProjectsComputer) {
        computer.task?.cancel()
        computer.hasCurrentState = false
        guard let token = computer.token else {
            computer.status = .signedOut
            return
        }
        computer.status = .connecting
        let client = ProjectsClient(base: computer.connection.base, token: token)
        computer.task = Task { [weak self, weak computer] in
            while !Task.isCancelled {
                do {
                    let states = client.states { [weak computer] in
                        await MainActor.run { computer?.status = .live }
                    }
                    for try await state in states { self?.receive(state, from: computer) }
                } catch is ProjectsClient.Unauthorized {
                    guard !Task.isCancelled else { return }
                    computer?.status = .signedOut
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    log.error("The stream ended: \(error)")
                }
                guard !Task.isCancelled else { return }
                computer?.status = .offline
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func receive(_ state: ProjectsState, from computer: ProjectsComputer?) {
        guard let computer, !Task.isCancelled else { return }
        // A session that starts working, finishes or waits for the user says something new, and may move up the list.
        if let known = computer.state?.working, let working = state.working, Self.running(known) != Self.running(working) {
            Task { await refreshSessions(of: computer) }
        }
        computer.state = state
        computer.hasCurrentState = true
        computer.lastSeen = Date()
        var connection = computer.connection
        connection.name = state.host.name
        connection.platform = state.host.platform
        connection.agents = state.host.agents
        connection.wakeMAC = state.host.wakeMACs?.first ?? connection.wakeMAC
        guard connection != computer.connection else { return }
        computer.connection = connection
        saveConnections()
    }

    private static func running(_ working: [ProjectsState.Working]) -> Set<String> {
        Set(working.filter { $0.status == .running }.map(\.id))
    }

    private func saveConnections() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(computers.map(\.connection)), forKey: Self.key)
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

    /// Opens the computer's page to sign in and approve, for a new connection or one that was signed out.
    func signIn(base: URL) async throws {
        // Saving writes every token, so the others must have been read.
        if let tokensError { throw ProjectsError(tokensError) }
        let token = try ProjectsSignIn.token(from: await Self.signIn.run(url: ProjectsSignIn.url(base: base)))
        let existing = computers.first { $0.connection.base == base }
        var connections = computers.map(\.connection) + [ProjectsConnection(base: base)]
        connections.assignColors(count: ChatAvatar.colors.count)
        let computer = existing ?? ProjectsComputer(connection: connections[connections.count - 1])
        var saved = tokens
        saved[computer.id] = token
        try ProjectsTokens.save(saved)
        computer.token = token
        if existing == nil { computers.append(computer) }
        saveConnections()
        if !followers.isEmpty { follow(computer) }
    }

    func remove(_ computer: ProjectsComputer) async throws {
        if let tokensError { throw ProjectsError(tokensError) }
        var saved = tokens
        saved[computer.id] = nil
        try ProjectsTokens.save(saved)
        computer.task?.cancel()
        computers.removeAll { $0.id == computer.id }
        saveConnections()
    }

    // MARK: Sessions

    /// Loads each computer's newest sessions for the chat list.
    func refreshSessions() async {
        await withTaskGroup(of: Void.self) { group in
            for computer in computers where computer.token != nil {
                group.addTask { await self.refreshSessions(of: computer) }
            }
        }
    }

    private func refreshSessions(of computer: ProjectsComputer) async {
        do {
            let page = try await client(for: computer).sessions()
            let known = Set(page.sessions.map(\.id))
            // Pages loaded further down stay, so the list keeps its place, unless sessions are missing in between.
            let overlaps = computer.sessions.contains { known.contains($0.id) }
            let older = page.next == nil || !overlaps ? [] : computer.sessions.filter { session in
                !known.contains(session.id) && session.updatedAt < (page.sessions.last?.updatedAt ?? 0)
            }
            computer.sessions = page.sessions + older
            if older.isEmpty { computer.moreSessions = page.next }
        } catch {
            log.error("Loading sessions failed: \(error)")
        }
    }

    /// Deletes a session on its computer, for good, and takes it out of the list.
    func delete(_ session: ProjectsPastSession, on computerId: String) async throws {
        guard let computer = computers.first(where: { $0.id == computerId }) else { throw ProjectsError("That connection was removed.") }
        try await client(for: computer).deleteChat(session.agent, id: session.id)
        computer.sessions.removeAll { $0.id == session.id }
    }

    /// Loads the next page of every computer with more.
    func loadMoreSessions() async {
        await withTaskGroup(of: Void.self) { group in
            for computer in computers where computer.moreSessions != nil {
                group.addTask { await self.loadMoreSessions(of: computer) }
            }
        }
    }

    private func loadMoreSessions(of computer: ProjectsComputer) async {
        guard let cursor = computer.moreSessions else { return }
        do {
            let page = try await client(for: computer).sessions(cursor: cursor)
            guard computer.moreSessions == cursor else { return }
            let known = Set(computer.sessions.map(\.id))
            computer.sessions += page.sessions.filter { !known.contains($0.id) }
            computer.moreSessions = page.next
        } catch {
            guard !Task.isCancelled else { return }
            log.error("Loading more sessions failed: \(error)")
            // Pulling to refresh starts over.
            computer.moreSessions = nil
        }
    }

    // MARK: Requests

    func client(for computer: ProjectsComputer) throws -> ProjectsClient {
        guard let token = computer.token else { throw ProjectsClient.Unauthorized() }
        return ProjectsClient(base: computer.connection.base, token: token)
    }

    /// The connections as the agent's `computers` tool sees them.
    var directory: any ComputerDirectory { Directory(store: self) }

    private struct Directory: ComputerDirectory {
        let store: ProjectsStore

        @MainActor var computers: [ConnectedComputer] {
            store.computers.map { computer in
                ConnectedComputer(connection: computer.connection, client: computer.isSignedIn ? try? store.client(for: computer) : nil)
            }
        }
    }

    /// Whether another computer can wake this one: an online one, which must be on its network.
    func canWake(_ computer: ProjectsComputer) -> Bool {
        computer.status == .offline && computer.connection.wakeMAC != nil && computers.contains { $0.status == .live }
    }

    /// Asks every online computer, since the app doesn't know which shares the sleeping one's network.
    func wake(_ computer: ProjectsComputer) async throws {
        guard let mac = computer.connection.wakeMAC else { return }
        var sent = false
        var failure: Error?
        for other in computers where other.status == .live {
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
