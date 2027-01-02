import Foundation
import PiAgent
import PiAI

/// One row of a conversation as the chat shows it: what the user sent, a piece of the agent's reply text, a run of
/// the agent's steps (thinking and tool calls) between its texts, or a notice such as an error. A response's blocks
/// keep their order, so text written between tool calls stands on its own. The chat screen maps these to chat kit
/// messages.
public struct ChatEntry: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case user
        /// Reply text.
        case agent
        /// Thinking and tool calls with no text between them, across responses.
        case steps
        case notice
    }

    public var id: String
    public var kind: Kind
    public var text: String?
    /// The workspace paths of the files a user message carries, or of images the agent looked at.
    public var files: [String]
    /// Images tools returned, such as screenshots of a view or a page, shown after the steps that took them.
    public var toolImages: [ToolImage]
    public var steps: [ChatStep]
    public var timestamp: Date
    /// A user message the agent hasn't taken in yet.
    public var isSending: Bool
    /// An agent response still streaming.
    public var isStreaming: Bool
    /// A notice for a failed response, which can be retried.
    public var isError: Bool
    /// The chat whose agent sent a user message; nil when the user wrote it.
    public var sender: ChatSender?

    public init(id: String, kind: Kind, text: String? = nil, files: [String] = [], toolImages: [ToolImage] = [], steps: [ChatStep] = [], timestamp: Date, isSending: Bool = false, isStreaming: Bool = false, isError: Bool = false, sender: ChatSender? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.files = files
        self.toolImages = toolImages
        self.steps = steps
        self.timestamp = timestamp
        self.isSending = isSending
        self.isStreaming = isStreaming
        self.isError = isError
        self.sender = sender
    }
}

/// An image a tool returned, kept in the transcript as base64. Compared by id alone: a tool result never changes, and
/// comparing the data would cost a pass over it on every update.
public struct ToolImage: Hashable, Sendable {
    /// Unique within the conversation: the tool call's id and the image's place in its result.
    public var id: String
    public var data: String
    public var mimeType: String

    public init(id: String, data: String, mimeType: String) {
        self.id = id
        self.data = data
        self.mimeType = mimeType
    }

    public static func == (lhs: ToolImage, rhs: ToolImage) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// One step of the agent's work.
public enum ChatStep: Hashable, Sendable {
    /// Reasoning; `isActive` while the model is still writing it.
    case thinking(String, isActive: Bool)
    case tool(ToolCallItem)
}

public struct ToolCallItem: Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        /// The model is still writing the arguments.
        case preparing
        case running
        case succeeded
        case failed
        /// The run ended before the tool reported a result.
        case interrupted
    }

    public var id: String
    public var name: String
    /// What the call works on, such as the path a file tool uses.
    public var summary: String
    public var arguments: JSONObject
    public var status: Status
    public var output: String?

    /// "Read notes.md"
    public var title: String {
        // Nobody confirms a memory save, so their cards say plainly what was remembered.
        if name == "write" || name == "edit", WritePolicy(path: summary) == .memory {
            // On a computer the path starts from the agent's home folder.
            let path = summary.hasPrefix(AgentFiles.computerPrefix) ? summary.dropFirst(AgentFiles.computerPrefix.count) : Substring(summary)
            return "\(name == "write" ? "Save memory" : "Update memory") \(path.dropFirst(AgentFiles.memoryDirectory.count + 1))"
        }
        let verb = switch name {
        case "read": "Read"
        case "write": "Write"
        case "edit": "Edit"
        case "ls": "List"
        case "find": "Find"
        case "grep": "Search"
        case "web_search": "Search the web for"
        case "web_fetch": "Fetch"
        case "javascript": "Run JavaScript"
        case shellToolName: "Run"
        case iosToolName: "Run on \(ThisDevice.name):"
        case showViewToolName: "Show view"
        case useViewToolName: "View:"
        case previewWidgetToolName: "Preview widget"
        case browserToolName: "Browser:"
        case skillToolName: "Load skill"
        case subagentToolName: "Agent:"
        case conversationsToolName: "Search conversations"
        case chatsToolName: Self.chatsVerb(arguments["action"]?.stringValue ?? "")
        case "create_reminder": "Add reminder"
        case "list_reminders": "List reminders"
        case "create_event": "Add event"
        case "list_events": "List events"
        case "set_alarm": "Set alarm"
        case "set_timer": "Set timer"
        case "list_alarms": "List alarms"
        case "cancel_alarm": "Cancel alarm"
        default: name
        }
        return summary.isEmpty ? verb : "\(verb) \(summary)"
    }

    private static func chatsVerb(_ action: String) -> String {
        switch action {
        case "list": "List chats"
        case "read": "Read chat"
        case "start": "Start chat:"
        case "send": "Message chat:"
        case "wait": "Wait for chat"
        case "answer": "Answer chat:"
        case "stop": "Stop chat"
        case "models": "List models"
        default: "Chats"
        }
    }
}

/// The entries for a transcript, the response streaming now, and the messages still queued.
public func chatEntries(messages: [AgentMessage], streaming: AssistantMessage?, runningToolCalls: Set<String>, isRunning: Bool, queued: [QueuedMessage] = [], queuedIds: [Int: UUID] = [:]) -> [ChatEntry] {
    var results: [String: ToolResultMessage] = [:]
    for case let .llm(.toolResult(result)) in messages {
        results[result.toolCallId] = result
    }

    var entries: [ChatEntry] = []
    func date(_ timestamp: Timestamp) -> Date {
        Date(timeIntervalSince1970: Double(timestamp) / 1000)
    }

    /// Adds steps to the run of steps that ends the entries, or starts one.
    func appendSteps(_ steps: [ChatStep], id: String, timestamp: Date, streaming: Bool) {
        if var last = entries.last, last.kind == .steps {
            last.steps += steps
            last.isStreaming = streaming
            entries[entries.count - 1] = last
        } else {
            entries.append(ChatEntry(id: id, kind: .steps, steps: steps, timestamp: timestamp, isStreaming: streaming))
        }
    }

    func appendAssistant(_ message: AssistantMessage, id: String, streaming: Bool) {
        let timestamp = date(message.timestamp)
        var steps: [ChatStep] = []
        // A run of steps is named by its first block, so its id holds while the response streams.
        var stepsStart = 0
        // Images the steps read, shown after them.
        var images: [String] = []
        // Images tools returned, shown the same way.
        var toolImages: [ToolImage] = []
        func flushSteps(streaming: Bool) {
            if !steps.isEmpty { appendSteps(steps, id: "\(id)-s\(stepsStart)", timestamp: timestamp, streaming: streaming) }
            if !images.isEmpty || !toolImages.isEmpty {
                entries.append(ChatEntry(id: "\(id)-i\(stepsStart)", kind: .agent, files: images, toolImages: toolImages, timestamp: timestamp))
            }
            steps = []
            images = []
            toolImages = []
        }
        func addStep(_ step: ChatStep, at index: Int) {
            if steps.isEmpty { stepsStart = index }
            steps.append(step)
        }
        for (index, block) in message.content.enumerated() {
            switch block {
            case let .thinking(block):
                let text = block.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                let isActive = streaming && index == message.content.count - 1
                if !text.isEmpty || isActive { addStep(.thinking(text, isActive: isActive), at: index) }
            case let .text(block):
                let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Text isn't shown as it streams: it arrives whole once the model moves past it (a later block, or the
                // response's end), and the chat shows typing meanwhile.
                let isBeingWritten = streaming && index == message.content.count - 1
                guard !text.isEmpty, !isBeingWritten else { continue }
                flushSteps(streaming: streaming)
                entries.append(ChatEntry(id: "\(id)-t\(index)", kind: .agent, text: text, timestamp: timestamp, isStreaming: streaming))
            case let .toolCall(call):
                let result = results[call.id]
                let status: ToolCallItem.Status = if let result {
                    result.isError ? .failed : .succeeded
                } else if streaming {
                    .preparing
                } else if runningToolCalls.contains(call.id) || isRunning {
                    .running
                } else {
                    .interrupted
                }
                addStep(.tool(ToolCallItem(
                    id: call.id,
                    name: call.name,
                    summary: toolSummary(name: call.name, arguments: call.arguments),
                    arguments: call.arguments,
                    status: status,
                    output: result.map { contentText($0.content) }
                )), at: index)
                if call.name == "read", let result, !result.isError, let path = call.arguments["path"]?.stringValue,
                   result.content.contains(where: { if case .image = $0 { true } else { false } }), !images.contains(path) {
                    images.append(path)
                } else if call.name != "read", let result {
                    // read's image is a workspace file, shown by its path above; other tools' exist only in the result.
                    for (position, content) in result.content.enumerated() {
                        if case let .image(image) = content {
                            toolImages.append(ToolImage(id: "\(call.id)-\(position)", data: image.data, mimeType: image.mimeType))
                        }
                    }
                }
            }
        }
        flushSteps(streaming: streaming)
        if message.stopReason == .error {
            entries.append(ChatEntry(id: id + "-error", kind: .notice, text: message.errorMessage ?? "The response failed.", timestamp: timestamp, isError: true))
        } else if message.stopReason == .aborted {
            entries.append(ChatEntry(id: id + "-stopped", kind: .notice, text: "Stopped", timestamp: timestamp))
        }
    }

    for (index, message) in messages.enumerated() {
        switch message {
        case let .llm(.user(user)):
            let sent = SentMessage(user.content)
            let id = userEntryId(user, at: index, queuedIds: queuedIds)
            entries.append(ChatEntry(id: id, kind: .user, text: sent.text, files: sent.files, timestamp: date(user.timestamp), sender: sent.sender))
        case let .llm(.assistant(assistant)):
            appendAssistant(assistant, id: "a\(index)-\(assistant.timestamp)", streaming: false)
        // The model now sees a summary of what's above; the chat still shows all of it.
        case let .custom(custom) where custom.kind == compactionMessageKind:
            entries.append(ChatEntry(id: "c\(index)-\(custom.timestamp)", kind: .notice, text: "Earlier messages summarized", timestamp: date(custom.timestamp)))
        default:
            break
        }
    }
    if let streaming {
        appendAssistant(streaming, id: "a\(messages.count)-\(streaming.timestamp)", streaming: true)
    }
    for message in queued {
        entries.append(ChatEntry(id: message.entryId, kind: .user, text: message.text, files: message.files, timestamp: message.date, isSending: true, sender: message.sender))
    }
    return entries
}

/// The entry id of the user message at an index of the transcript. One sent in this session keeps the id it was queued
/// under.
func userEntryId(_ message: UserMessage, at index: Int, queuedIds: [Int: UUID]) -> String {
    queuedIds[index].map(QueuedMessage.entryId(for:)) ?? "u\(index)-\(message.timestamp)"
}

/// A message the user, or another chat's agent, sent that the agent hasn't taken in yet: a new prompt about to start, or one steering a run
/// that waits for the current tool calls.
public struct QueuedMessage: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let text: String
    /// The workspace paths of the files sent with it.
    public let files: [String]
    public let date: Date
    /// The chat whose agent sent it; nil when the user did.
    public let sender: ChatSender?
    /// Its images, for a model that takes them.
    let images: [ImageContent]

    public init(id: UUID = UUID(), text: String, files: [String] = [], images: [ImageContent] = [], date: Date = Date(), sender: ChatSender? = nil) {
        self.id = id
        self.text = text
        self.files = files
        self.images = images
        self.date = date
        self.sender = sender
    }

    var sent: SentMessage {
        SentMessage(text: text, files: files, sender: sender)
    }

    /// What the agent takes in.
    var prompt: AgentMessage {
        .llm(.user(UserMessage(content: sent.content(images: images), timestamp: Timestamp((date.timeIntervalSince1970 * 1000).rounded()))))
    }

    /// The chat entry id it shows under, while queued and after the agent takes it in.
    public var entryId: String {
        Self.entryId(for: id)
    }

    static func entryId(for id: UUID) -> String {
        "q-\(id)"
    }
}

/// What a tool call works on, in a few words.
public func toolSummary(name: String, arguments: JSONObject) -> String {
    switch name {
    case "read", "write", "edit": arguments["path"]?.stringValue ?? ""
    // The workspace root needs no name: "List", not "List .".
    case "ls": arguments["path"]?.stringValue.flatMap { [".", "./", ""].contains($0) ? nil : $0 } ?? ""
    case "find": arguments["pattern"]?.stringValue ?? ""
    case "grep": [arguments["pattern"]?.stringValue, arguments["path"]?.stringValue].compactMap(\.self).joined(separator: " in ")
    case "web_search": arguments["query"]?.stringValue ?? ""
    // The host and path read better than the whole URL.
    case "web_fetch": arguments["url"]?.stringValue.map { raw in
            guard let url = URL(string: raw), let host = url.host() else { return raw }
            return host + (url.path() == "/" ? "" : url.path())
        } ?? ""
    // The code is the call's content, not its name; the result shows below.
    case "javascript": ""
    case subagentToolName: arguments["description"]?.stringValue ?? ""
    case skillToolName: [arguments["name"]?.stringValue, arguments["file"]?.stringValue].compactMap(\.self).joined(separator: " ")
    case conversationsToolName: arguments["query"]?.stringValue ?? ""
    // What the chat is told; the id says nothing to the user.
    case chatsToolName:
        switch arguments["action"]?.stringValue {
        case "start", "send":
            (arguments["message"]?.stringValue ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case "answer": arguments["choice"]?.stringValue ?? ""
        default: ""
        }
    case "create_reminder", "create_event": arguments["title"]?.stringValue ?? ""
    case "set_alarm", "set_timer": arguments["label"]?.stringValue ?? ""
    // The command itself, on one line.
    case shellToolName: (arguments["command"]?.stringValue ?? "").split(whereSeparator: \.isNewline).joined(separator: "; ")
    // The purpose reads better than the code.
    case iosToolName: arguments["purpose"]?.stringValue ?? ""
    case showViewToolName: arguments["name"]?.stringValue ?? ""
    case previewWidgetToolName: [arguments["name"]?.stringValue, arguments["family"]?.stringValue].compactMap { $0 }.joined(separator: ", ")
    case browserToolName: browserSummary(arguments)
    // The same few words as a browser call: "tap 3", "type 2".
    case useViewToolName: browserSummary(arguments)
    default: arguments.keys.sorted().first.flatMap { arguments[$0]?.stringValue } ?? ""
    }
}

/// A browser call in a few words: "open example.com/menu", "click 12", "type 3", "new tab example.com", "switch tab 2".
func browserSummary(_ arguments: JSONObject) -> String {
    // "new_tab" reads as "new tab".
    let action = (arguments["action"]?.stringValue ?? "").replacingOccurrences(of: "_", with: " ")
    // What a script does reads better than that one ran; older calls and some models don't say.
    if action == "evaluate", let purpose = arguments["purpose"]?.stringValue {
        let line = purpose.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !line.isEmpty { return line }
    }
    if ["open", "new tab", "download"].contains(action), let raw = arguments["url"]?.stringValue, !raw.isEmpty {
        guard let url = URL(string: raw.contains("://") ? raw : "https://" + raw), let host = url.host() else { return "\(action) \(raw)" }
        return "\(action) " + host + (url.path() == "/" ? "" : url.path())
    }
    if action == "press key", let key = arguments["key"]?.stringValue { return "press \(key)" }
    if action == "upload", let path = arguments["path"]?.stringValue { return "upload \((path as NSString).lastPathComponent)" }
    if let tab = arguments["tab"]?.intValue ?? arguments["tab"]?.stringValue.flatMap({ Int($0) }) { return "\(action) \(tab)" }
    if let ref = arguments["ref"]?.intValue ?? arguments["ref"]?.stringValue.flatMap({ Int($0) }) { return "\(action) \(ref)" }
    return action
}

/// A run of steps in a line, the way a collapsed group reads: "Thought, read 2 files, ran code (1 failed)". Kinds keep
/// the order they first appear in.
public func stepsSummary(_ steps: [ChatStep]) -> String {
    var order: [StepKind] = []
    var counts: [StepKind: Int] = [:]
    for step in steps {
        let kind = StepKind(step)
        if counts[kind] == nil { order.append(kind) }
        counts[kind, default: 0] += 1
    }
    let text = order.map { $0.phrase(count: counts[$0] ?? 0) }.joined(separator: ", ")
    let failed = steps.count(where: {
        if case let .tool(call) = $0 { call.status == .failed || call.status == .interrupted } else { false }
    })
    let line = text.prefix(1).uppercased() + text.dropFirst()
    return failed > 0 ? "\(line) (\(failed) failed)" : line
}

private enum StepKind: Hashable {
    case thought, read, change, memory, explore, webSearch, webPage, code, command, apiLookup, browser, query, view, viewUse, widget, subagent, chat, other

    init(_ step: ChatStep) {
        guard case let .tool(call) = step else {
            self = .thought
            return
        }
        self = switch call.name {
        case "read": .read
        case "write", "edit": WritePolicy(path: call.summary) == .memory ? .memory : .change
        case "ls", "find", "grep": .explore
        case "web_search": .webSearch
        case "web_fetch": .webPage
        case "javascript", iosToolName: .code
        case shellToolName: .command
        case "ios_api": .apiLookup
        case browserToolName: .browser
        case "sqlite": .query
        case showViewToolName: .view
        case useViewToolName: .viewUse
        case previewWidgetToolName: .widget
        case subagentToolName: .subagent
        case chatsToolName: .chat
        default: .other
        }
    }

    func phrase(count: Int) -> String {
        let one = count == 1
        return switch self {
        case .thought: "thought"
        case .read: one ? "read a file" : "read \(count) files"
        case .change: one ? "changed a file" : "changed \(count) files"
        case .memory: one ? "saved a memory" : "saved \(count) memories"
        case .explore: "looked through files"
        case .webSearch: one ? "searched the web" : "searched the web \(count) times"
        case .webPage: one ? "read a web page" : "read \(count) web pages"
        case .code: one ? "ran code" : "ran code \(count) times"
        case .command: one ? "ran a command" : "ran \(count) commands"
        case .apiLookup: one ? "looked up an iOS API" : "looked up \(count) iOS APIs"
        case .browser: "used the browser"
        case .query: one ? "queried a database" : "ran \(count) queries"
        case .view: one ? "showed a view" : "showed \(count) views"
        case .viewUse: "tried the view"
        case .widget: one ? "previewed a widget" : "previewed \(count) widgets"
        case .subagent: one ? "used an agent" : "used \(count) agents"
        case .chat: "worked with other chats"
        case .other: one ? "used a tool" : "used \(count) tools"
        }
    }
}

public extension ChatEntry {
    /// A run of steps with one still going: thinking being written, or a tool call being prepared or running.
    var hasStepInProgress: Bool {
        steps.contains { step in
            switch step {
            case let .thinking(_, isActive): isActive
            case let .tool(call): call.status == .preparing || call.status == .running
            }
        }
    }
}
