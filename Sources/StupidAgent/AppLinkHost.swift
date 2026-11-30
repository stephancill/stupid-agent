#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import UIKit

/// Runs shortcuts and opens links for the agent's `run_shortcut` and `open_url`. A shortcut run opens Shortcuts'
/// x-callback-url and waits for its callback link (`stupidagent://shortcut/…`), which `handle` resumes.
@MainActor
final class AppLinkHost: AppLinkOpener {
    private var waiting: [String: CheckedContinuation<ShortcutOutcome, any Error>] = [:]

    /// Whether a shortcut run is waiting for Shortcuts to call back, so returning to the app keeps the chat on screen.
    var isWaitingForShortcut: Bool { !waiting.isEmpty }

    func runShortcut(_ url: URL, token: String) async throws -> ShortcutOutcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting[token] = continuation
                UIApplication.shared.open(url) { [weak self] opened in
                    guard !opened else { return }
                    self?.finish(token: token, with: .failure(AssistantError("The Shortcuts app isn't installed, so shortcuts can't run.")))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(token: token, with: .failure(CancellationError())) }
        }
    }

    func open(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    /// Resumes the run a callback link answers. True when the link was a shortcut callback.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let (token, outcome) = ShortcutLink.callback(in: url) else { return false }
        finish(token: token, with: .success(outcome))
        return true
    }

    private func finish(token: String, with result: Result<ShortcutOutcome, any Error>) {
        waiting.removeValue(forKey: token)?.resume(with: result)
    }

    #if targetEnvironment(simulator)
    /// Simulator test hook, like the browser's: `stupidagent://app-link-test?tool=<run_shortcut|open_url>&args=<JSON>`
    /// runs the tool as the agent would and writes what the model would see to `app-link-test.txt` in the workspace.
    func runTestLink(_ url: URL, workspace: Workspace) {
        guard url.scheme == "stupidagent", url.host() == "app-link-test" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let name = items.first(where: { $0.name == "tool" })?.value,
              let json = items.first(where: { $0.name == "args" })?.value,
              let arguments = try? JSONDecoder().decode(JSONObject.self, from: Data(json.utf8)) else { return }
        let tool = name == openURLToolName ? openURLTool(opener: self) : runShortcutTool(opener: self)
        let output = workspace.root.appendingPathComponent("app-link-test.txt")
        Task {
            var text: String
            do {
                let result = try await tool.execute("test", arguments) { _ in }
                text = result.content.compactMap { if case let .text(block) = $0 { block.text } else { nil } }.joined(separator: "\n")
            } catch {
                text = "Error: \(error.localizedDescription)"
            }
            try? Data(text.utf8).write(to: output)
        }
    }
    #endif
}
#endif
