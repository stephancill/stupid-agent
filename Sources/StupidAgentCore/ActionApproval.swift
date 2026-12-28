import Foundation
import PiAI
import PiTools

/// Who decides about the actions that are reviewed: code, commands, messages to other chats, and changes to
/// what steers the agent.
public enum ActionReviewMode: String, Codable, CaseIterable, Sendable {
    /// A model (`ActionReviewer`).
    case automatic
    /// The user, asked about each one (`ActionApproval`).
    case manual

    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .manual: "Manual"
        }
    }
}

/// An action waiting for the user's answer in manual review, with everything it would do in full: what the user
/// can't see they can't judge.
public struct ActionApproval: Identifiable, Equatable, Sendable {
    /// A labelled part of the action, such as the code or the text an edit adds.
    public struct Part: Equatable, Sendable {
        public var label: String
        public var text: String
    }

    public let id = UUID()
    /// Short, since it's between two buttons; what it's about is in `parts`.
    public var title: String
    /// What the agent says the action is for. Its own words, so shown as that.
    public var purpose: String?
    public var parts: [Part]
    /// The title of the subagent that wants to take it; nil for the main agent.
    public var subagent: String?
    /// Whether the conversation read text from the web or another computer, which can try to steer the agent.
    public var readUntrusted: Bool

    /// `chat` is the title of the chat an action is about, whose id says nothing to the user.
    public init(_ action: ReviewedAction, purpose: String? = nil, subagent: String? = nil, readUntrusted: Bool = false, chat: String? = nil) {
        let arguments = action.arguments
        func text(_ key: String) -> String { arguments[key]?.stringValue ?? "" }
        var parts: [Part]
        switch action.tool {
        case iosToolName:
            title = "Run Code?"
            parts = [Part(label: "Code", text: text("code"))]
        case shellToolName:
            title = "Run Command?"
            parts = [Part(label: "Command", text: text("command"))]
            parts += action.files.sorted { $0.key < $1.key }.map { Part(label: $0.key, text: $0.value) }
        case "write":
            title = action.files.isEmpty ? "Create File?" : "Replace File?"
            parts = [Part(label: "File", text: text("path")), Part(label: "New Contents", text: text("content"))]
            parts += action.files.values.map { Part(label: "Current Contents", text: $0) }
        case "edit":
            title = "Edit File?"
            parts = [Part(label: "File", text: text("path"))]
            parts += (arguments["edits"]?.arrayValue ?? []).flatMap { edit in
                [Part(label: "Replace", text: edit["oldText"]?.stringValue ?? ""), Part(label: "With", text: edit["newText"]?.stringValue ?? "")]
            }
        case browserToolName:
            title = text("action") == "upload" ? "Upload File?" : "Read Clipboard?"
            parts = action.files.map { Part(label: $0.key.capitalized, text: $0.value) }
        case chatsToolName:
            title = switch text("action") {
            case "start": "Start Chat?"
            case "send": "Send Message?"
            case "answer": "Answer Request?"
            case "stop": "Stop Chat?"
            default: "Use Chats?"
            }
            parts = chat.map { [Part(label: "Chat", text: $0)] } ?? []
        default:
            title = "Allow \(action.tool)?"
            parts = []
        }
        // Whatever the cases above don't show, so nothing the call does is left out.
        let shown: Set<String> = switch action.tool {
        case iosToolName: ["code"]
        case shellToolName: ["command"]
        case "write": ["path", "content"]
        case "edit": ["path", "edits"]
        default: []
        }
        parts += arguments.filter { !shown.contains($0.key) }.sorted { $0.key < $1.key }.map {
            Part(label: $0.key.replacingOccurrences(of: "_", with: " ").capitalized, text: Self.describe($0.value))
        }
        self.parts = parts
        self.purpose = purpose?.isEmpty == false ? purpose : nil
        self.subagent = subagent
        self.readUntrusted = readUntrusted
    }

    private static func describe(_ value: JSONValue) -> String {
        if let string = value.stringValue { return string }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
