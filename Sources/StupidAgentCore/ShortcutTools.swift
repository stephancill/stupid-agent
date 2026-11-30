import Foundation
import PiAgent
import PiAI
import PiTools

/// How a shortcut run ended, as the Shortcuts app reports it through its x-callback-url.
public enum ShortcutOutcome: Sendable, Equatable {
    /// The shortcut finished; `output` is its result as text, when it had one.
    case finished(output: String?)
    /// The shortcut failed, or Shortcuts couldn't run it (such as an unknown name).
    case failed(message: String)
    /// The user cancelled the run.
    case cancelled
}

/// Hands work to other apps: runs the user's shortcuts in the Shortcuts app and opens links in the apps that handle
/// them. The app implements it with `UIApplication.open` (`AppLinkHost`); tests use a fake.
public protocol AppLinkOpener: Sendable {
    /// Opens `url` (a Shortcuts run built by `ShortcutLink.runURL`) and returns once Shortcuts calls back.
    @MainActor func runShortcut(_ url: URL, token: String) async throws -> ShortcutOutcome
    /// Opens `url` in the app that handles it. False when no installed app does.
    @MainActor func open(_ url: URL) async -> Bool
}

/// The Shortcuts app's x-callback-url and the app's callback links for it.
public enum ShortcutLink {
    /// The callback links' host: `stupidagent://shortcut/<token>/<success|error|cancel>`.
    public static let callbackHost = "shortcut"

    /// The link that runs `name` with `input` as text, calling back to this app with `token`.
    public static func runURL(name: String, input: String?, token: String) -> URL {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "x-callback-url"
        components.path = "/run-shortcut"
        let callback = "stupidagent://\(callbackHost)/\(token)/"
        var items = [URLQueryItem(name: "name", value: name)]
        if let input {
            items += [URLQueryItem(name: "input", value: "text"), URLQueryItem(name: "text", value: input)]
        }
        items += [
            URLQueryItem(name: "x-success", value: callback + "success"),
            URLQueryItem(name: "x-error", value: callback + "error"),
            URLQueryItem(name: "x-cancel", value: callback + "cancel"),
        ]
        components.queryItems = items
        // URLComponents leaves "&", "=" and "+" in query values alone; Shortcuts would read them as separators.
        components.percentEncodedQueryItems = components.queryItems?.map {
            URLQueryItem(name: $0.name, value: $0.value?.addingPercentEncoding(withAllowedCharacters: queryValueCharacters))
        }
        return components.url!
    }

    private static let queryValueCharacters = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?/:#"))

    /// The token and outcome a callback link carries, or nil for any other link.
    public static func callback(in url: URL) -> (token: String, outcome: ShortcutOutcome)? {
        guard url.scheme == "stupidagent", url.host() == callbackHost else { return nil }
        let parts = url.path().split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let outcome: ShortcutOutcome
        switch parts[1] {
        case "success":
            outcome = .finished(output: value("result").flatMap { $0.isEmpty ? nil : $0 })
        case "error":
            outcome = .failed(message: value("errorMessage") ?? "Shortcuts reported an error without a message.")
        case "cancel":
            outcome = .cancelled
        default:
            return nil
        }
        return (parts[0], outcome)
    }
}

public let runShortcutToolName = "run_shortcut"
public let openURLToolName = "open_url"

/// `run_shortcut`: runs one of the user's shortcuts in the Shortcuts app and returns its output. The app leaves the
/// screen while it runs and comes back when the shortcut ends.
public func runShortcutTool(opener: any AppLinkOpener) -> AgentTool {
    AgentTool(
        name: runShortcutToolName,
        label: "Run Shortcut",
        description: """
        Run one of the user's shortcuts in the Shortcuts app and get its output as text. Shortcuts reach other apps' \
        actions (App Intents), HomeKit, Focus, messages, files and more, so prefer one over driving an app by hand. \
        The Shortcuts app comes to the front while it runs and returns here when it ends; it may ask the user to \
        allow something.

        name is the shortcut's exact name, as the user sees it in the Shortcuts app. There's no way to list the \
        user's shortcuts: if you don't know the name, ask the user, and save names they tell you as a memory. \
        input is passed to the shortcut as text (its Shortcut Input); send JSON for structured input. A shortcut \
        returns output only if it ends with Stop and Output (or its last action has a result).
        """,
        parameters: ["type": "object", "properties": [
            "name": ["type": "string", "description": "The shortcut's exact name"],
            "input": ["type": "string", "description": "Text to pass as the shortcut's input"],
        ], "required": ["name"]]
    ) { _, arguments, _ in
        let name = (arguments["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AssistantError("run_shortcut needs name, the shortcut's exact name.") }
        let token = UUID().uuidString.lowercased()
        let url = ShortcutLink.runURL(name: name, input: arguments["input"]?.stringValue, token: token)
        let outcome = try await opener.runShortcut(url, token: token)
        switch outcome {
        case let .finished(output):
            let (text, _) = truncateForModel(output ?? "The shortcut finished without output.")
            return AgentToolResult(content: [.text(TextContent(text: text))])
        case let .failed(message):
            throw AssistantError("The shortcut \"\(name)\" failed: \(message)")
        case .cancelled:
            throw AssistantError("The shortcut \"\(name)\" was cancelled.")
        }
    }
}

/// `open_url`: opens a link in the app that handles it, such as a deep link, a universal link, a phone number or a
/// map search.
public func openURLTool(opener: any AppLinkOpener) -> AgentTool {
    AgentTool(
        name: openURLToolName,
        label: "Open Link",
        description: """
        Open a link in the app that handles it, leaving this app: an app's URL scheme or deep link (maps://?q=coffee, \
        music://, prefs:, mailto:, sms:12345, tel:12345, facetime:), or a universal link (an https link an installed \
        app claims, such as a YouTube or Spotify link; otherwise it opens in Safari). Use it to take the user \
        somewhere or start something they finish themselves, like a message or a call; nothing comes back but \
        whether an app opened it. To read or use a web page yourself, use the browser instead; to run a shortcut, \
        use run_shortcut.
        """,
        parameters: ["type": "object", "properties": [
            "url": ["type": "string"],
        ], "required": ["url"]]
    ) { _, arguments, _ in
        let url = try openableURL(arguments["url"]?.stringValue ?? "")
        guard await opener.open(url) else {
            throw AssistantError("No app on this iPhone opens \(url.absoluteString).")
        }
        return AgentToolResult(content: [.text(TextContent(text: "Opened \(url.absoluteString). This app is now in the background; the user is in the other app."))])
    }
}

/// A link `open_url` may open, or why it can't.
func openableURL(_ raw: String) throws -> URL {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
        throw AssistantError("open_url needs a URL with a scheme, such as maps://?q=coffee or https://….")
    }
    // Runs go through run_shortcut, which asks first and returns the output; this app's own links aren't for the agent.
    if scheme == "shortcuts" || scheme == "workflow" {
        throw AssistantError("Use run_shortcut to run a shortcut.")
    }
    if scheme == "stupidagent" { throw AssistantError("That's this app's own link.") }
    return url
}
