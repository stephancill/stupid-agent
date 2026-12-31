// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Foundation
import AVFoundation
import ImageIO
import Observation
import StupidAgentCore
import StupidChatKit
import SwiftUI

extension ChatNetwork {
    static let agent = ChatNetwork(rawValue: "agent")
}

/// One agent conversation as a stupid chatkit chat: translates the session's entries to chat messages and sends
/// through the session. The session pushes changes, so there is no polling.
///
/// The kit draws chats from its store of records. The session is the source of truth, so the adapter keeps the
/// messages it last made (`catalog`) and writes a record for each one that is new, changed or moved; a record is the
/// message's id, and `render` looks it up. Messages that no longer exist (a streaming placeholder, a queued message
/// the agent took in) leave the catalog and so aren't drawn, though their records stay stored.
@MainActor
final class AgentChatAdapter: ChatAdapter, ChatLiveUpdating, ChatTyping, ChatButtonPressing, ChatStoppable, ChatAlbumSending, ChatVideoSending, ChatVoiceSending, ChatReadOnlyAccess, ChatEditing, ChatForking, ChatMessageActing, ChatSendActing, ChatDeleting {
    let session: AgentSession
    let app: AppModel
    let network = ChatNetwork.agent
    let canReply = false
    /// Photos, videos and files: saved in the workspace for the agent, images sent to the model too when it takes them.
    var acceptsAttachments: Bool { !isReadOnly }
    /// A subagent's chat: only the agent that started it talks to it.
    let isReadOnly: Bool
    let pollInterval: Duration? = nil
    var onChange: (() -> Void)?
    var onConnectionLost: ((Error?) -> Void)?
    var onError: ((Error) -> Void)?
    var onCatchUp: (() -> Void)?
    /// Set by the kit after `init`; the first write after it stores every message, since what the session added while
    /// the chat was closed isn't in the store.
    var history: ChatHistory? {
        didSet { storedAll = false }
    }
    /// Shows a chat forked from this one.
    var openFork: (UUID) -> Void

    private var storedAll = false
    /// The messages the session shows now, in order, by id with their position.
    private var catalog: [String: (message: ChatMessage, position: Int)] = [:]
    private var order: [String] = []
    private var following = false
    /// The session's `rewinds` when the messages were last made.
    private var rewinds = 0

    static let agentUser = ChatUser(id: "agent", name: "stupid agent", avatarURL: AgentAvatar.url())
    static let user = ChatUser(id: "you", name: "You", avatarURL: nil)
    static let system = ChatUser(id: "system", name: nil, avatarURL: nil, isSystem: true)
    static let sendNowAction = ChatMessageAction(id: "send-now", title: "Send Now", systemImage: "arrow.up.circle")
    static let sendNowChoice = ChatSendAction(id: "send-now", title: "Send Now", systemImage: "arrow.up.circle")
    static let retryButton = ChatMessageButton(id: "retry", title: "Retry", action: .press)

    init(session: AgentSession, app: AppModel, isReadOnly: Bool = false, openFork: @escaping (UUID) -> Void = { _ in }) {
        self.session = session
        self.openFork = openFork
        self.isReadOnly = isReadOnly
        self.app = app
        rewinds = session.rewinds
        refresh()
    }

    var key: String {
        "agent:\(session.conversation.id.uuidString)"
    }

    var info: ChatInfo {
        var info = ChatInfo(title: session.conversation.title, subtitle: modelDisplayName(session.modelId), showsSenderNames: false)
        info.avatarUserId = Self.agentUser.id
        info.avatarURL = Self.agentUser.avatarURL
        return info
    }

    var typingNames: [String] {
        // The agent "types" while it works, except while a step row glimmers: replies arrive whole, so typing stands in
        // for the text being written.
        guard session.isRunning, session.entries.last?.hasStepInProgress != true else { return [] }
        // The final reply lands a moment before the run ends: typing ends with it, so the kit swaps the typing row for
        // the reply instead of inserting the reply above it and then taking the row away.
        if session.streamingMessage == nil, let last = session.messages.last?.assistant, last.stopReason == .stop { return [] }
        return [Self.agentUser.name ?? "stupid agent"]
    }

    /// While the agent is working, the composer's send button becomes a stop button. `observe()` already tracks
    /// `session.isRunning`, so a change here reaches the composer through `onChange`.
    var isBusy: Bool {
        session.isRunning && !isReadOnly
    }

    func stop() {
        session.stop()
    }

    func draftDidChange(_: String) {}

    /// The agent's avatar on the typing row before its first reply, when no message of its own names it yet.
    func typingUser(named name: String) -> ChatUser? {
        name == Self.agentUser.name ? Self.agentUser : nil
    }

    /// Every message, as one page: the conversation is all on the device.
    func fetch(_: ChatPageRequest) async throws -> ChatPage {
        refresh(writing: false)
        return page
    }

    private var page: ChatPage {
        ChatPage(records: order.compactMap { id in catalog[id].map { record(id: id, position: $0.position) } }, earlier: nil)
    }

    func render(_ records: [ChatRecord]) -> ChatRendering {
        ChatRendering(messages: records.compactMap { catalog[$0.id]?.message })
    }

    /// A voice message goes as what was said.
    func send(voice: ChatVoiceNote, replyToId: String?) async throws -> String? {
        let text = try await VoiceTranscriber.transcribe(voice.fileURL)
        return try await send(ChatOutgoing(text: text, attachments: [], replyToId: replyToId))
    }

    func send(_ message: ChatOutgoing) async throws -> String? {
        // Every file of the composer comes in one message (`ChatAlbumSending`), so the agent gets them together.
        let attachments = message.attachments.map {
            MessageAttachment(data: $0.data, mimeType: $0.mimeType, filename: $0.filename, isImage: $0.isImage)
        }
        let id = try session.send(message.text, attachments: attachments)
        refresh()
        // The session's row for the message, which keeps this id once the agent takes it in; the kit swaps its sending
        // copy for it in place.
        return id
    }

    // MARK: Editing, forking and sending now

    func editableText(of message: ChatMessage) -> String? {
        session.editableText(message.id)
    }

    /// Sending a message again as it was gets another answer.
    let savesUnchangedEdits = true

    /// The message and everything after it make way for the new text.
    func edit(_ messageId: String, text: String) async throws {
        try session.edit(messageId, text: text)
        refresh()
    }

    func forkableText(of message: ChatMessage) -> String? {
        session.editableText(message.id)
    }

    func fork(_ messageId: String, text: String) async throws {
        openFork(try app.fork(session, at: messageId, text: text))
    }

    /// A message waiting for the agent can interrupt it.
    func actions(on message: ChatMessage) -> [ChatMessageAction] {
        session.canSendNow(message.id) ? [Self.sendNowAction] : []
    }

    /// Holding the send button while the agent works offers sending the message at once, as Send Now on it would once
    /// sent.
    var sendActions: [ChatSendAction] {
        isBusy ? [Self.sendNowChoice] : []
    }

    func send(_ message: ChatOutgoing, with choice: ChatSendChoice) async throws -> String? {
        let id = try await send(message)
        if choice.action == Self.sendNowChoice, let id {
            session.sendNow(id)
            refresh()
        }
        return id
    }

    /// A message waiting for the agent can be taken back before the agent reads it.
    func canDelete(_ message: ChatMessage) -> Bool {
        session.canDeleteQueued(message.id)
    }

    func delete(_ messageId: String) async throws {
        session.deleteQueued(messageId)
        refresh()
    }

    func perform(_ action: ChatMessageAction, on messageId: String) async throws {
        guard action == Self.sendNowAction else { return }
        session.sendNow(messageId)
        refresh()
    }

    func isAfterReadPosition(_: ChatMessage) -> Bool {
        false
    }

    func markRead(upTo _: ChatMessage) -> (@MainActor () async throws -> Void)? {
        nil
    }

    func reactors(of _: String, on _: String) -> [ChatReactor] {
        []
    }

    func state() -> Data? {
        nil
    }

    func restore(state _: Data) {}

    func startFollowing() async {
        following = true
        // Stores what the session has that the store may not (the kit skips the fetch when the store looks current).
        refresh()
        observe()
    }

    func stopFollowing() {
        following = false
    }

    func press(_ button: ChatMessageButton, on _: String) async throws -> ChatButtonAnswer? {
        if button.id == Self.retryButton.id { session.retry() }
        return nil
    }

    /// Re-reads the session whenever what the chat shows of it changes.
    private func observe() {
        guard following else { return }
        withObservationTracking {
            _ = session.entries
            _ = session.isRunning
            _ = session.subagents.map(session.isWorking)
            _ = session.conversation.title
            _ = session.settings
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.refresh()
                self?.observe()
            }
        }
    }

    /// Rebuilds the messages from the session and, with `writing`, stores the records of those that changed.
    private func refresh(writing: Bool = true) {
        let entries = session.entries
        // A subagent goes on when the agent that started it says so.
        let lastErrorId = session.canRetry && !isReadOnly ? entries.last(where: \.isError)?.id : nil
        let messages = entries.flatMap { messages(for: $0, offersRetry: $0.id == lastErrorId) }
        var changed: [ChatRecord] = []
        var next: [String: (message: ChatMessage, position: Int)] = [:]
        for (position, message) in messages.enumerated() {
            next[message.id] = (message, position)
            if storedAll, let old = catalog[message.id], old.message == message, old.position == position { continue }
            changed.append(record(id: message.id, position: position))
        }
        // After an edit, records of the messages it dropped would count as history past the new end.
        let dropped = session.rewinds == rewinds ? [] : catalog.keys.filter { next[$0] == nil }
        catalog = next
        order = messages.map(\.id)
        if writing, let history, !changed.isEmpty || !dropped.isEmpty {
            do {
                if dropped.isEmpty {
                    try history.write(changed)
                } else {
                    try history.delete(ids: dropped)
                    try history.apply(newest: page)
                }
                rewinds = session.rewinds
                storedAll = true
            } catch {
                onError?(error)
            }
        }
        // Busy, typing and the title (with the model) aren't in the records.
        onChange?()
    }

    /// A message's record: its id, ordered by its place in the conversation. Version 0, so every write replaces the
    /// stored copy, including after a relaunch.
    private func record(id: String, position: Int) -> ChatRecord {
        ChatRecord(id: id, sortKey: Int64(position), version: 0, data: Data(id.utf8))
    }

    private func messages(for entry: ChatEntry, offersRetry: Bool) -> [ChatMessage] {
        let message = message(for: entry, offersRetry: offersRetry)
        // Another chat's agent wrote it, not the user.
        guard let sender = entry.sender else { return [message] }
        let caption = ChatMessage(
            id: "\(entry.id)-from", sender: Self.system, timestamp: entry.timestamp, text: "From the chat \u{201C}\(sender.title)\u{201D}",
            isOwn: false, isNotice: true)
        return [caption, message]
    }

    private func message(for entry: ChatEntry, offersRetry: Bool) -> ChatMessage {
        switch entry.kind {
        case .user:
            return ChatMessage(id: entry.id, sender: Self.user, timestamp: entry.timestamp, text: entry.text?.isEmpty == false ? entry.text : nil, embeds: entry.files.map(embed(for:)), isOwn: true, isSending: entry.isSending)
        case .agent:
            let embeds = entry.files.map(embed(for:)) + entry.toolImages.compactMap(embed(for:))
            return ChatMessage(id: entry.id, sender: Self.agentUser, timestamp: entry.timestamp, text: entry.text, isMarkdown: true, embeds: embeds, isOwn: false)
        case .steps:
            // Activities only, so the kit draws them without a bubble.
            return ChatMessage(id: entry.id, sender: Self.agentUser, timestamp: entry.timestamp, text: nil, embeds: [.activity(group(for: entry.steps))], isOwn: false)
        case .notice where entry.isError:
            // A bubble from the agent, since the kit draws system captions without their buttons.
            return ChatMessage(id: entry.id, sender: Self.agentUser, timestamp: entry.timestamp, text: entry.text, isOwn: false, isNotice: true, buttons: offersRetry ? [[Self.retryButton]] : [])
        case .notice:
            return ChatMessage(id: entry.id, sender: Self.system, timestamp: entry.timestamp, text: entry.text, isOwn: false, isNotice: true)
        }
    }

    /// A file from the workspace. A file deleted since shows as a file row, which says it can't be opened when tapped.
    private func embed(for path: String) -> ChatEmbed {
        let url = (try? app.workspace.resolve(path)) ?? app.workspace.root.appending(path: path)
        return Self.embed(for: url, name: url.lastPathComponent)
    }

    /// An image a tool returned, such as a screenshot. Written to the caches folder the first time it's shown, and
    /// again if iOS has cleared it since: the transcript keeps the data.
    private func embed(for image: ToolImage) -> ChatEmbed? {
        Self.url(for: image, conversation: session.conversation.id).map { Self.embed(for: $0, name: "Screenshot") }
    }

    /// A tool image's file in the caches folder, written when it isn't there.
    static func url(for image: ToolImage, conversation: UUID) -> URL? {
        let url = toolImagesFolder(conversation: conversation)
            .appending(path: fileName(for: image.id) + (image.mimeType == "image/png" ? ".png" : ".jpg"))
        if !FileManager.default.fileExists(atPath: url.path) {
            guard let data = Data(base64Encoded: image.data) else { return nil }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        }
        return url
    }

    /// Where a conversation's tool images are cached; deleting the conversation deletes it.
    static func toolImagesFolder(conversation: UUID) -> URL {
        URL.cachesDirectory.appending(path: "tool-images/\(conversation.uuidString)", directoryHint: .isDirectory)
    }

    /// A tool call id as a file name: providers' ids can hold characters a path can't.
    private static func fileName(for id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    /// A file on the phone: an image shows itself and opens full screen, a video shows its first frame and plays full
    /// screen, anything else is a file row that opens in Quick Look.
    static func embed(for url: URL, name: String) -> ChatEmbed {
        let pathExtension = url.pathExtension.lowercased()
        if imageExtensions.contains(pathExtension), let size = imageSize(at: url) {
            return .image(url: url, aspectRatio: size.width / size.height, alt: name, link: nil, opensViewer: true)
        }
        if videoExtensions.contains(pathExtension), let video = VideoInfo.read(at: url) {
            return .video(url: url, posterURL: nil, aspectRatio: video.aspectRatio, duration: video.duration, isGIF: false)
        }
        return .file(url: url, filename: name, subtitle: fileSize(at: url), thumbnailURL: nil)
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"]
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    private static var imageSizes: [URL: CGSize] = [:]

    /// The image's size in pixels, read from its header once.
    static func imageSize(at url: URL) -> CGSize? {
        if let size = imageSizes[url] { return size }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double, width > 0, height > 0
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        // Orientations 5 to 8 are rotated a quarter turn.
        let size = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        imageSizes[url] = size
        return size
    }

    /// A video's shape and length, read once.
    struct VideoInfo: Sendable {
        var aspectRatio: Double?
        var duration: String?

        @MainActor private static var cache: [URL: VideoInfo] = [:]

        /// Waits for AVFoundation's asynchronous load, which for a file on the phone takes a few milliseconds, since
        /// the chat's messages are made synchronously. Nil when the file isn't a video AVFoundation can read.
        @MainActor
        static func read(at url: URL) -> VideoInfo? {
            if let info = cache[url] { return info }
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var info: VideoInfo?
            Task.detached {
                info = await load(url)
                done.signal()
            }
            done.wait()
            if let info { cache[url] = info }
            return info
        }

        private static func load(_ url: URL) async -> VideoInfo? {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
            else { return nil }
            let shown = size.applying(transform)
            let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
            let total = seconds.isFinite ? Int(seconds.rounded()) : 0
            let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
            return VideoInfo(
                aspectRatio: shown.height == 0 ? nil : abs(shown.width / shown.height),
                duration: total == 0 ? nil : hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest),
            )
        }
    }

    static func fileSize(at url: URL) -> String? {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// One step as its own row; several as a row that sums them up and opens to list them. While one runs, the row
    /// shows it, so the user sees what is happening without opening the group.
    private func group(for steps: [ChatStep]) -> ChatActivity {
        let activities = steps.map { activity(for: $0) }
        if activities.count == 1 { return activities[0] }
        if let running = activities.last(where: { $0.state == .running }) {
            return ChatActivity(title: running.title, systemImage: running.systemImage, state: .running, steps: activities)
        }
        let failed = activities.contains { $0.state == .failed }
        return ChatActivity(title: stepsSummary(steps), systemImage: "list.bullet", state: failed ? .failed : .done, steps: activities)
    }

    private func activity(for step: ChatStep) -> ChatActivity {
        switch step {
        case let .thinking(text, isActive):
            return ChatActivity(title: isActive ? "Thinking…" : "Thought", systemImage: "brain", detail: text.isEmpty ? nil : text, state: isActive ? .running : .done)
        case let .tool(call):
            // A shown view opens again from its chip.
            if call.name == showViewToolName, call.status == .succeeded, let link = ViewHost.link(for: call.summary) {
                let title = (try? SavedView.source(name: call.summary, workspace: app.workspace))
                    .map { SavedView.title(name: call.summary, source: $0) } ?? call.summary
                return ChatActivity(title: "Open \(title)", systemImage: Self.symbol(for: call), link: link)
            }
            // An agent's step opens its chat, also while it works.
            if call.name == subagentToolName, let agent = session.subagent(forCall: call.id) {
                let state: ChatActivity.State = switch call.status {
                // Results arrive once every call of the response is done; this agent may have finished before.
                case .preparing, .running: session.isWorking(agent) ? .running : .done
                case .succeeded: .done
                case .failed, .interrupted: .failed
                }
                return ChatActivity(
                    title: Self.title(for: call), systemImage: Self.symbol(for: call), state: state,
                    link: RemoteChatRoute.subagentLink(id: agent.id.uuidString, title: agent.title))
            }
            let state: ChatActivity.State = switch call.status {
            case .preparing, .running: .running
            case .succeeded: .done
            case .failed, .interrupted: .failed
            }
            return ChatActivity(title: Self.title(for: call), systemImage: Self.symbol(for: call), detail: state == .running ? nil : body(for: call), state: state)
        }
    }

    private static func symbol(for call: ToolCallItem) -> String {
        if call.name == "write" || call.name == "edit", WritePolicy(path: call.summary) == .memory { return "bookmark" }
        return switch call.name {
        case "read": "doc.text"
        case "write": "square.and.pencil"
        case "edit": "pencil"
        case "ls": "folder"
        case "find": "magnifyingglass"
        case "grep": "text.magnifyingglass"
        case "web_search": "globe"
        case "web_fetch": "arrow.down.doc"
        case "javascript": "curlybraces"
        case shellToolName: "terminal"
        case "sqlite": "cylinder"
        case "apps": "square.grid.2x2"
        case iosToolName, "ios_api": "iphone"
        case showViewToolName: "rectangle.portrait.on.rectangle.portrait"
        case useViewToolName: "hand.tap"
        case browserToolName: "safari"
        case subagentToolName: "person.2"
        case chatsToolName: "bubble.left.and.bubble.right"
        default: "wrench.and.screwdriver"
        }
    }

    private static func title(for call: ToolCallItem) -> String {
        switch call.status {
        // A failed row has a warning beside its title.
        case .preparing, .running, .succeeded, .failed: call.title
        case .interrupted: "\(call.title) · Stopped"
        }
    }

    /// Evaluated scripts' details by call, with the output each was made from: a chat can hold hundreds, and every
    /// change to it makes all its messages again.
    private var evaluations: [String: (output: String, detail: String)] = [:]

    private func evaluationDetail(for call: ToolCallItem, script: String) -> String {
        let output = call.output ?? ""
        if let made = evaluations[call.id], made.output == output { return made.detail }
        let detail = browserEvaluationDetail(script: script, output: output, failed: call.status == .failed)
        evaluations[call.id] = (output, detail)
        return detail
    }

    private func body(for call: ToolCallItem) -> String {
        if call.name == browserToolName, call.status == .succeeded || call.status == .failed,
           call.arguments["action"]?.stringValue == "evaluate", let script = call.arguments["script"]?.stringValue {
            return evaluationDetail(for: call, script: script)
        }
        switch call.status {
        case .preparing: return "Preparing…"
        case .running: return "Running…"
        case .succeeded where call.name == browserToolName:
            // Where the browser is; the snapshot is for the model.
            let lines = (call.output ?? "").split(separator: "\n", omittingEmptySubsequences: false).prefix(2)
            return lines.map { $0.replacingOccurrences(of: "URL: ", with: "").replacingOccurrences(of: "Title: ", with: "") }
                .filter { !$0.isEmpty }.reversed().joined(separator: "\n")
        case .succeeded, .failed, .interrupted:
            let output = (call.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if output.isEmpty { return call.status == .interrupted ? "The run ended before this finished." : "No output" }
            return output.count > 4000 ? String(output.prefix(4000)) + "…" : output
        }
    }
}
#endif
