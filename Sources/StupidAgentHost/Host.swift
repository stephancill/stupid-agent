#if os(macOS)
import Foundation
import Observation
import SystemConfiguration
import UniformTypeIdentifiers
import PiAI
import PiTools
import StupidAgentCore

/// The agent's sessions on this Mac, with the accounts, servers and secrets synced from the user's iPhone through iCloud
/// Keychain. Each chat works in a folder of its own, such as a project; the agent's instructions, memory and skills are
/// in `~/.stupid-agent`, the same for every chat. Sessions stay open, and their runs go on, until the host exits.
@MainActor
final class Host {
    /// `~/Library/Application Support/stupid agent`: the chats, out of the agent's reach, as on the iPhone.
    static var defaultHome: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("stupid agent", isDirectory: true)
    }

    let home: URL
    let userHome = FileManager.default.homeDirectoryForCurrentUser
    /// `~/.stupid-agent`: the agent's instructions, memory and skills.
    var agentHome: URL { userHome.appendingPathComponent(AgentFiles.computerHome, isDirectory: true) }
    /// `~/.agents`: instructions and skills every agent on this Mac reads.
    var sharedHome: URL { userHome.appendingPathComponent(AgentFiles.sharedHome, isDirectory: true) }

    /// `~/.agents` and the folders its links lead to (`AGENTS.md`, `skills/` and each skill in it are often links to
    /// another tool's files): the workspace only reaches a linked file when its target's folder is one of its roots.
    var sharedRoots: [URL] {
        let fileManager = FileManager.default
        let skills = sharedHome.appendingPathComponent(AgentFiles.skillsDirectory, isDirectory: true)
        let entries = [sharedHome.appendingPathComponent(AgentFiles.instructions), skills]
            + ((try? fileManager.contentsOfDirectory(at: skills, includingPropertiesForKeys: nil)) ?? [])
        var roots = [sharedHome]
        for entry in entries where (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            let target = entry.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: target.path, isDirectory: &isDirectory) else { continue }
            roots.append(isDirectory.boolValue ? target : target.deletingLastPathComponent())
        }
        return roots
    }
    /// This Mac's name, as the agent is told it.
    let computerName: String
    let store: ConversationStore
    let settingsStore: SettingsStore
    let credentials: Credentials
    private(set) var settings: ModelSettings
    private var sessions: [UUID: AgentSession] = [:]
    /// Runs ended per session since launch: a session's `turn`.
    private var turnsEnded: [UUID: Int] = [:]
    /// Sessions with a change not yet announced; changes within a moment go out as one event.
    private var changed: Set<UUID> = []
    private var listedModels: [ModelAccount: [ListedModel]] = [:]
    /// Lists being fetched, and when an account's list last failed.
    private var listings: [ModelAccount: Task<[ListedModel], Error>] = [:]
    private var failedListings: [ModelAccount: Date] = [:]
    /// Accounts whose running fetch was already waited for in vain: later asks don't wait for it again.
    private var slowListings: Set<ModelAccount> = []
    private let catalogStore: ModelCatalogStore

    init(home: URL) {
        self.home = home
        computerName = SCDynamicStoreCopyComputerName(nil, nil).map { $0 as String } ?? ProcessInfo.processInfo.hostName
        do {
            settingsStore = try SettingsStore.shared()
            try settingsStore.syncSecrets()
            try SSHIdentity.syncKey()
            settings = try settingsStore.refreshServers()
        } catch {
            log("Couldn't read the synced accounts: \(error.localizedDescription)")
            exit(1)
        }
        store = ConversationStore(directory: home.appendingPathComponent("Conversations", isDirectory: true))
        catalogStore = ModelCatalogStore(file: home.appendingPathComponent("models.dev.json"))
        credentials = Credentials(store: settingsStore)
        seedAgentFiles()
    }

    /// The instructions file and memory folder, as the app makes them. Never overwrites.
    private func seedAgentFiles() {
        do {
            try FileManager.default.createDirectory(
                at: agentHome.appendingPathComponent(AgentFiles.memoryDirectory), withIntermediateDirectories: true)
        } catch {
            log("Couldn't make \(agentHome.path): \(error.localizedDescription)")
            exit(1)
        }
        try? Data(AgentFiles.starterInstructions.utf8)
            .write(to: agentHome.appendingPathComponent(AgentFiles.instructions), options: .withoutOverwriting)
    }

    /// Where a chat works: its folder, which can also reach the agent's own files, with `~` the user's home.
    private func workspace(for conversation: Conversation) throws -> Workspace {
        guard let folder = conversation.folder else { throw HostError("This chat has no folder") }
        return Workspace(
            root: URL(fileURLWithPath: folder, isDirectory: true), additionalRoots: [agentHome] + sharedRoots, homeDirectory: userHome)
    }

    /// A folder for a new chat: an absolute path to a directory that exists.
    private static func folder(_ path: String) throws -> String {
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw HostError("No folder at \(path)")
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    // MARK: Requests

    /// Reads requests from stdin until it closes, then exits.
    func serve() {
        prefetchModels()
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                guard !line.isEmpty else { continue }
                // In the order they arrived.
                DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(line) } }
            }
            DispatchQueue.main.async { exit(0) }
        }
    }

    private func handle(_ line: String) {
        let request: HostRequest
        do {
            request = try JSONDecoder().decode(HostRequest.self, from: Data(line.utf8))
        } catch {
            log("Not a request: \(error.localizedDescription)")
            return
        }
        let params = request.params ?? .object([:])
        do {
            switch request.method {
            case "sessions": Output.reply(request.id, sessionList())
            case "messages": Output.reply(request.id, try messages(id: try sessionId(params), cursor: params["cursor"]?.stringValue))
            case "state": Output.reply(request.id, try state(id: try sessionId(params)))
            case "send":
                Task {
                    do { Output.reply(request.id, try await send(params)) } catch { Output.fail(request.id, error) }
                }
            case "stop":
                try session(try sessionId(params)).stop()
                Output.reply(request.id, true)
            case "answer":
                try answer(id: try sessionId(params), request: params["request"]?.stringValue ?? "", choice: params["choice"]?.stringValue ?? "")
                Output.reply(request.id, true)
            case "models":
                Task {
                    do { Output.reply(request.id, try await models(id: params["id"]?.stringValue.flatMap(UUID.init(uuidString:)))) } catch { Output.fail(request.id, error) }
                }
            case "delete":
                try delete(try sessionId(params))
                Output.reply(request.id, true)
            default:
                throw HostError("Unknown method \(request.method)")
            }
        } catch {
            Output.fail(request.id, error)
        }
    }

    private func sessionId(_ params: JSONValue) throws -> UUID {
        guard let raw = params["id"]?.stringValue, let id = UUID(uuidString: raw) else { throw HostError("Invalid id") }
        return id
    }

    // MARK: Sessions

    private func session(_ id: UUID) throws -> AgentSession {
        if let session = sessions[id] { return session }
        let conversation: Conversation
        do {
            conversation = try store.load(id)
        } catch {
            throw HostError("No such chat")
        }
        return try open(conversation)
    }

    private func open(_ conversation: Conversation) throws -> AgentSession {
        let requestSettings = SessionSettings()
        let credentials = credentials
        let session = AgentSession(
            conversation: conversation, settings: settings, workspace: try workspace(for: conversation), store: store,
            computer: computerName,
            secrets: .standard,
            requestSettings: requestSettings,
            // The account is read per request, so a session follows its model as it changes.
            streamFunction: authorizing(credentials: credentials, account: { requestSettings.value.account }),
            accountStreamFunction: { account in authorizing(credentials: credentials, account: { account }) })
        let id = conversation.id
        sessions[id] = session
        session.onActivity = { [weak self] activity in
            guard let self else { return }
            if case .ended = activity { turnsEnded[id, default: 0] += 1 }
            if activity != .progressed { Output.event("sessions") }
        }
        observe(session, id: id)
        return session
    }

    /// Announces each change to what a session shows, until it's closed.
    private func observe(_ session: AgentSession, id: UUID) {
        withObservationTracking {
            _ = session.entries
            _ = session.pendingApproval
            _ = session.notice
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let session = self.sessions[id] else { return }
                self.announce(id)
                self.observe(session, id: id)
            }
        }
    }

    private func announce(_ id: UUID) {
        guard changed.insert(id).inserted else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            changed.remove(id)
            Output.event("changed", session: id.uuidString)
        }
    }

    private func sessionList() -> [SessionSummary] {
        store.list().map { summary in
            SessionSummary(
                id: summary.id.uuidString, title: summary.title, preview: summary.preview, folder: summary.folder,
                updatedAt: Int64(summary.updatedAt.timeIntervalSince1970 * 1000),
                status: sessions[summary.id].map(status) ?? "idle")
        }
    }

    private func status(_ session: AgentSession) -> String {
        guard session.isRunning else { return "idle" }
        return session.pendingApproval == nil ? "running" : "waiting"
    }

    // MARK: Rows

    private static let pageSize = 60

    /// A page of the rows before `cursor` (a row count), oldest first, without the turn in progress.
    private func messages(id: UUID, cursor: String?) throws -> Page {
        let stored = rows(of: try session(id)).stored
        var end = stored.count
        if let cursor {
            guard let value = Int(cursor), (0...stored.count).contains(value) else { throw HostError("Invalid cursor") }
            end = value
        }
        let start = max(0, end - Self.pageSize)
        return Page(entries: Array(stored[start..<end]), next: start > 0 ? String(start) : nil)
    }

    private func state(id: UUID) throws -> SessionState {
        let session = try session(id)
        let approval = session.pendingApproval
        return SessionState(
            status: status(session),
            entries: rows(of: session).live,
            request: approval.map { approval in
                PermissionRequest(
                    id: approval.id.uuidString, title: approval.title,
                    detail: ([approval.purpose].compactMap(\.self) + approval.parts.map { "\($0.label)\n\($0.text)" }).joined(separator: "\n\n"),
                    choices: Self.choices)
            },
            error: session.notice,
            turn: String(turnsEnded[id] ?? 0),
            context: ContextUse(used: session.contextTokens, window: session.settings.contextWindow))
    }

    private static let choices = ["Allow", "Deny"]

    /// The session's rows: those stored, and the turn in progress's, which come after the message that started it.
    private func rows(of session: AgentSession) -> (stored: [Row], live: [Row]) {
        let entries = session.entries
        let rows = entries.enumerated().map { row($1, order: $0) }
        guard session.isRunning else { return (rows, []) }
        let start = entries.lastIndex { $0.kind == .user && !$0.isSending }.map { $0 + 1 } ?? rows.count
        return (Array(rows[..<start]), Array(rows[start...]))
    }

    private func row(_ entry: ChatEntry, order: Int) -> Row {
        let kind = switch entry.kind {
        case .user: "user"
        case .agent: entry.isError ? "notice" : "agent"
        case .steps: "steps"
        case .notice: "notice"
        }
        let steps = entry.steps.map { step -> Step in
            switch step {
            case let .thinking(text, isActive):
                Step(title: "Thinking", detail: text.isEmpty ? nil : text, state: isActive ? "running" : "done")
            case let .tool(item):
                Step(title: item.title, detail: item.output.map { String($0.prefix(Self.detailLimit)) }, state: Self.state(item.status))
            }
        }
        return Row(
            id: entry.id, order: Int64(order), kind: kind, text: entry.text, steps: steps.isEmpty ? nil : steps,
            at: Int64(entry.timestamp.timeIntervalSince1970 * 1000))
    }

    private static let detailLimit = 4000

    private static func state(_ status: ToolCallItem.Status) -> String {
        switch status {
        case .preparing, .running: "running"
        case .succeeded: "done"
        case .failed, .interrupted: "failed"
        }
    }

    // MARK: Sending

    private func send(_ params: JSONValue) async throws -> Sent {
        let text = params["text"]?.stringValue ?? ""
        let model = params["model"]?.stringValue
        let session: AgentSession
        if let raw = params["id"]?.stringValue, !raw.isEmpty {
            guard let id = UUID(uuidString: raw) else { throw HostError("Invalid id") }
            session = try self.session(id)
        } else {
            guard let folder = params["folder"]?.stringValue else { throw HostError("A new chat needs a folder") }
            session = try open(Conversation(folder: try Self.folder(folder)))
        }
        if let model, !model.isEmpty { try await use(model: model, in: session) }
        let attachments = try (params["files"]?.arrayValue ?? []).map(Self.attachment)
        guard let entryId = try session.send(text, attachments: attachments) else {
            throw HostError(session.notice ?? "Expected a message")
        }
        guard let entry = session.entries.enumerated().first(where: { $1.id == entryId }) else {
            throw HostError("The message didn't show in the chat")
        }
        return Sent(id: session.conversation.id.uuidString, entry: row(entry.element, order: entry.offset))
    }

    /// A file sent with a message, `{path, name}`: saved in the chat's folder's `attachments` as on the iPhone, and
    /// given to the model too when it's an image the model takes.
    private static func attachment(_ file: JSONValue) throws -> MessageAttachment {
        guard let path = file["path"]?.stringValue, path.hasPrefix("/") else { throw HostError("A file needs an absolute path") }
        let name = file["name"]?.stringValue ?? URL(fileURLWithPath: path).lastPathComponent
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw HostError("Couldn't read \(name): \(error.localizedDescription)")
        }
        let image = MessageAttachment.imageType(of: name)
        let type = image ?? UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return MessageAttachment(data: data, mimeType: type, filename: name, isImage: image != nil)
    }

    private func answer(id: UUID, request: String, choice: String) throws {
        let session = try session(id)
        guard let approval = session.pendingApproval, approval.id.uuidString == request else { throw HostError("Nothing is waiting for that answer") }
        guard Self.choices.contains(choice) else { throw HostError("Invalid choice") }
        session.answerApproval(approval.id, allowed: choice == "Allow")
    }

    private func delete(_ id: UUID) throws {
        if let session = sessions[id] {
            guard !session.isRunning else { throw HostError("This chat is working. Stop it first.") }
            session.discard()
            sessions[id] = nil
        }
        try store.delete(id)
        Output.event("sessions")
    }

    // MARK: Models

    /// The accounts that can run models: signed in, or a server with its key when it needs one.
    private var accounts: [ModelAccount] {
        var accounts: [ModelAccount] = []
        if settingsStore.chatGPTTokens() != nil { accounts.append(.chatGPT) }
        if settingsStore.hasCredential(for: .openRouter) { accounts.append(.openRouter) }
        if settingsStore.hasCredential(for: .openCodeGo) { accounts.append(.openCodeGo) }
        for server in settings.servers where server.hasValidURL && (!server.preset.needsAPIKey || settingsStore.hasCredential(for: server.account)) {
            accounts.append(server.account)
        }
        return accounts
    }

    /// An account's models: from this launch's list, else fetched once however many ask meanwhile.
    private func listed(on account: ModelAccount) async throws -> [ListedModel] {
        if let listed = listedModels[account] { return listed }
        return try await listing(account).value
    }

    /// The fetch of an account's list, started unless one is running. It keeps the list when it arrives, however
    /// late, and remembers a failure, so a server that doesn't answer is tried again only after `retryAfter`.
    private func listing(_ account: ModelAccount) -> Task<[ListedModel], Error> {
        if let running = listings[account] { return running }
        let task = Task { [settings, credentials] in
            defer {
                listings[account] = nil
                slowListings.remove(account)
            }
            do {
                let listed = try await fetchModels(settings: settings, account: account, bearer: try await credentials.bearer(for: account))
                listedModels[account] = listed
                failedListings[account] = nil
                return listed
            } catch {
                failedListings[account] = Date()
                log("Couldn't list \(settings.name(of: account))'s models: \(error.localizedDescription)")
                throw error
            }
        }
        listings[account] = task
        return task
    }

    /// How long a list's slowest account is waited for when the models are asked for, and how long an account whose
    /// list failed is left out.
    private static let listWait = Duration.seconds(5)
    private static let retryAfter: TimeInterval = 5 * 60

    /// models.dev's catalog, kept on disk for a day; nil when it can't be had, and the lists' own say stands.
    private func modelCatalog() async -> ModelCatalog? {
        do {
            return try await catalogStore.catalog()
        } catch {
            log("Couldn't read models.dev's catalog: \(error.localizedDescription)")
            return nil
        }
    }

    /// Starts fetching every account's list, so the first to ask doesn't wait.
    func prefetchModels() {
        for account in accounts where listedModels[account] == nil { _ = listing(account) }
    }

    /// An account's list if it comes within `listWait`; nil when it doesn't, or failed lately.
    private func listedInTime(_ account: ModelAccount) async -> [ListedModel]? {
        if let listed = listedModels[account] { return listed }
        if let failed = failedListings[account], Date().timeIntervalSince(failed) < Self.retryAfter { return nil }
        if listings[account] != nil, slowListings.contains(account) { return nil }
        let task = listing(account)
        // Whichever comes first: the list, or the end of the wait. The fetch goes on either way, to keep its list.
        let listed: [ListedModel]? = await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            Task { answer.give(try? await task.value) }
            Task {
                try? await Task.sleep(for: Self.listWait)
                answer.give(nil)
            }
        }
        if listed == nil, listings[account] != nil { slowListings.insert(account) }
        return listed
    }

    /// Every account's models, with the session's model or, without one, the one new chats start with. An account whose
    /// list is slow or failed lately is left out rather than holding up the rest.
    private func models(id: UUID?) async throws -> ModelList {
        let accounts = accounts
        var lists: [Int: [ListedModel]] = [:]
        await withTaskGroup(of: (Int, [ListedModel]?).self) { group in
            for (index, account) in accounts.enumerated() {
                group.addTask { (index, await self.listedInTime(account)) }
            }
            for await (index, list) in group { lists[index] = list }
        }
        // What a list doesn't say comes from models.dev's catalog, as in Choose Model… on the iPhone.
        let needsCatalog = lists.values.contains { $0.contains { $0.reasoning == nil || $0.acceptsImages == nil } }
        let catalog = needsCatalog ? await modelCatalog() : nil
        let models = accounts.enumerated().flatMap { index, account in
            let group = settings.name(of: account)
            let provider = ModelCatalog.provider(for: account, settings: settings)
            return (lists[index] ?? []).map { listed in
                let choice = listed.choice(on: account, catalog: catalog?.entry(provider: provider, modelId: listed.id))
                let name = shortModelName(listed.id)
                return ModelList.Model(
                    id: Self.modelId(account: account, model: listed.id), name: name, detail: name == listed.id ? nil : listed.id,
                    group: group, reasoning: choice.reasoning, images: choice.acceptsImages)
            }
        }
        let current = try id.map { try session($0).settings } ?? settings
        return ModelList(models: models, current: current.modelId.isEmpty ? nil : Self.modelId(account: current.account, model: current.modelId))
    }

    /// `<account>/<model>`, such as `openRouter/anthropic/claude-sonnet-5-6`.
    private static func modelId(account: ModelAccount, model: String) -> String {
        "\(account.id)/\(model)"
    }

    /// Switches a session to a model, and new chats with it, as choosing one in the app does.
    private func use(model: String, in session: AgentSession) async throws {
        let (rawAccount, modelId) = model.split(separator: "/", maxSplits: 1).map(String.init).pair
        guard let rawAccount, let modelId, let data = try? JSONEncoder().encode(rawAccount),
              let account = try? JSONDecoder().decode(ModelAccount.self, from: data), accounts.contains(account)
        else { throw HostError("Unknown model \(model)") }
        guard let listed = try await listed(on: account).first(where: { $0.id == modelId }) else { throw HostError("Unknown model \(model)") }
        let choice: ModelChoice
        if listed.reasoning == nil || listed.acceptsImages == nil || listed.contextWindow == nil {
            let catalog = try await catalogStore.catalog()
            choice = listed.choice(on: account, catalog: catalog.entry(provider: ModelCatalog.provider(for: account, settings: settings), modelId: listed.id))
        } else {
            choice = listed.choice(on: account, catalog: nil)
        }
        settings.select(choice)
        try settingsStore.save(settings)
        session.use(ChatModel(choice: choice, thinkingLevel: session.settings.thinkingLevel), settings: settings)
    }

    // MARK: Check

    /// What the host can use, without any secret: for setting up a Mac.
    func check() {
        print("Computer: \(computerName)")
        print("Agent's files: \(agentHome.path)")
        let workspace = Workspace(root: agentHome, additionalRoots: [agentHome] + sharedRoots, homeDirectory: userHome)
        let skills = Skills.load(
            workspace: workspace, builtIn: Skills.builtIn(scripts: false, views: false, ssh: false),
            prefix: AgentFiles.computerPrefix, shared: [AgentFiles.sharedPrefix])
        let sharedInstructions = (try? workspace.resolve(AgentFiles.sharedInstructions.path)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        print("Every agent's files: \(sharedHome.path) (instructions \(sharedInstructions ? "found" : "missing"))")
        print("Skills: \(skills.skills.filter { $0.directory != nil }.map(\.name).joined(separator: ", "))")
        for problem in skills.problems { print("Skill not loaded: \(problem)") }
        print("Chats: \(home.path)")
        print("Accounts: \(accounts.map { settings.name(of: $0) }.joined(separator: ", "))")
        print("Model for new chats: \(settings.modelId.isEmpty ? "none" : Self.modelId(account: settings.account, model: settings.modelId))")
        print("Saved chats: \(store.list().count)")
    }
}

/// Resumes a continuation with the first value given, and ignores the rest.
private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func give(_ value: Value) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}

private extension Array {
    var pair: (Element?, Element?) { (first, count > 1 ? self[1] : nil) }
}
#endif
