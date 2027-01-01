#if os(macOS)
import Foundation
import PiAI

// What stupid projects and the host say to each other, one JSON object a line:
// - a request: {"id": 1, "method": "send", "params": {...}}
// - its reply: {"id": 1, "result": ...} or {"id": 1, "error": "..."}
// - an event: {"event": "changed", "session": "<id>"} when a session's state or messages change, and
//   {"event": "sessions"} when the list of sessions does.
// Rows, states and requests have the shapes of stupid projects' chat API (`server/chat.go`), so it passes them on.

struct HostRequest: Decodable {
    let id: Int
    let method: String
    let params: JSONValue?
}

/// A row of a chat.
struct Row: Encodable, Equatable {
    let id: String
    let order: Int64
    let kind: String // user, agent, steps or notice
    let text: String?
    let steps: [Step]?
    let at: Int64 // Unix milliseconds
}

struct Step: Encodable, Equatable {
    let title: String
    let detail: String?
    let state: String // running, done or failed
}

/// The turn in progress: its rows so far, which `messages` leaves out until it ends. `turn` changes when one ends.
struct SessionState: Encodable {
    let status: String // idle, running or waiting
    let entries: [Row]
    let request: PermissionRequest?
    let error: String?
    let turn: String
    let context: ContextUse?
}

/// An action waiting for the user's answer, in manual review.
struct PermissionRequest: Encodable {
    let id: String
    let title: String
    let detail: String
    let choices: [String]
}

struct ContextUse: Encodable {
    let used: Int
    let window: Int?
}

struct Page: Encodable {
    let entries: [Row]
    let next: String?
}

struct SessionSummary: Encodable {
    let id: String
    let title: String
    let preview: String?
    /// The folder it works in.
    let folder: String?
    let updatedAt: Int64
    let status: String
}

struct Sent: Encodable {
    let id: String
    let entry: Row
}

struct ModelList: Encodable {
    struct Model: Encodable {
        let id: String
        let name: String
        /// The full id under a shortened name.
        let detail: String?
        let group: String
        /// What it supports, from the account's list or models.dev's catalog.
        let reasoning: Bool
        let images: Bool
    }

    let models: [Model]
    let current: String?
}

struct HostError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct Reply<Result: Encodable>: Encodable {
    let id: Int
    let result: Result
}

private struct Failure: Encodable {
    let id: Int
    let error: String
}

private struct Event: Encodable {
    let event: String
    let session: String?
}

/// Writes replies and events to stdout, a line each. Only from the main actor, so lines never interleave.
@MainActor
enum Output {
    private static let encoder = JSONEncoder()

    static func reply(_ id: Int, _ result: some Encodable) { write(Reply(id: id, result: result)) }
    static func fail(_ id: Int, _ error: Error) { write(Failure(id: id, error: error.localizedDescription)) }
    static func event(_ event: String, session: String? = nil) { write(Event(event: event, session: session)) }

    private static func write(_ value: some Encodable) {
        do {
            var data = try encoder.encode(value)
            data.append(0x0A)
            FileHandle.standardOutput.write(data)
        } catch {
            log("Couldn't encode a reply: \(error)")
        }
    }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}
#endif
