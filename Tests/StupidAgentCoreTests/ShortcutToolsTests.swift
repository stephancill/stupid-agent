import Foundation
import PiAI
@testable import StupidAgentCore
import Testing

@MainActor private final class FakeOpener: AppLinkOpener {
    var outcome: ShortcutOutcome
    var canOpen: Bool
    private(set) var runs: [(url: URL, token: String)] = []
    private(set) var opened: [URL] = []

    init(outcome: ShortcutOutcome = .finished(output: nil), canOpen: Bool = true) {
        self.outcome = outcome
        self.canOpen = canOpen
    }

    func runShortcut(_ url: URL, token: String) async throws -> ShortcutOutcome {
        runs.append((url, token))
        return outcome
    }

    func open(_ url: URL) async -> Bool {
        opened.append(url)
        return canOpen
    }
}

@Suite struct ShortcutToolsTests {
    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func buildsARunLinkWithInputAndCallbacks() {
        let url = ShortcutLink.runURL(name: "Log Water & Tea", input: #"{"ml": 250, "note": "a+b=c?"}"#, token: "abc")
        #expect(url.absoluteString.hasPrefix("shortcuts://x-callback-url/run-shortcut?"))
        // Separators inside values are encoded, so Shortcuts reads them back intact.
        #expect(!url.absoluteString.contains("Water & Tea"))
        let items = query(url)
        #expect(items["name"] == "Log Water & Tea")
        #expect(items["input"] == "text")
        #expect(items["text"] == #"{"ml": 250, "note": "a+b=c?"}"#)
        #expect(items["x-success"] == "stupidagent://shortcut/abc/success")
        #expect(items["x-error"] == "stupidagent://shortcut/abc/error")
        #expect(items["x-cancel"] == "stupidagent://shortcut/abc/cancel")
    }

    @Test func leavesInputOutWhenThereIsNone() {
        let items = query(ShortcutLink.runURL(name: "Lights Off", input: nil, token: "t"))
        #expect(items["input"] == nil)
        #expect(items["text"] == nil)
    }

    @Test func parsesCallbacks() {
        let success = ShortcutLink.callback(in: URL(string: "stupidagent://shortcut/abc/success?result=22%C2%B0C%20and%20sunny")!)
        #expect(success?.token == "abc")
        #expect(success?.outcome == .finished(output: "22°C and sunny"))
        #expect(ShortcutLink.callback(in: URL(string: "stupidagent://shortcut/abc/success")!)?.outcome == .finished(output: nil))
        #expect(ShortcutLink.callback(in: URL(string: "stupidagent://shortcut/abc/error?errorMessage=Not%20found")!)?.outcome == .failed(message: "Not found"))
        #expect(ShortcutLink.callback(in: URL(string: "stupidagent://shortcut/abc/cancel")!)?.outcome == .cancelled)
        #expect(ShortcutLink.callback(in: URL(string: "stupidagent://view/water")!) == nil)
        #expect(ShortcutLink.callback(in: URL(string: "stupidagent://shortcut/abc/other")!) == nil)
    }

    @Test func returnsTheShortcutsOutput() async throws {
        let opener = await FakeOpener(outcome: .finished(output: "Logged 250 ml"))
        let result = try await runShortcutTool(opener: opener).execute("t", ["name": "Log Water", "input": "250"]) { _ in }
        #expect(contentText(result.content) == "Logged 250 ml")
        let runs = await opener.runs
        #expect(runs.count == 1)
        #expect(runs.first.map { query($0.url)["x-success"] } == "stupidagent://shortcut/\(runs.first?.token ?? "")/success")
    }

    @Test func reportsFailuresAndCancellations() async throws {
        let opener = await FakeOpener(outcome: .failed(message: "The shortcut couldn't be found."))
        let tool = runShortcutTool(opener: opener)
        await #expect(throws: AssistantError.self) { _ = try await tool.execute("t", ["name": "Nope"]) { _ in } }
        await MainActor.run { opener.outcome = .cancelled }
        await #expect(throws: AssistantError.self) { _ = try await tool.execute("t", ["name": "Nope"]) { _ in } }
        await #expect(throws: AssistantError.self) { _ = try await tool.execute("t", ["name": " "]) { _ in } }
        #expect(await opener.runs.count == 2)
    }

    @Test func opensLinksButNotShortcutsOrItsOwn() async throws {
        let opener = await FakeOpener()
        let tool = openURLTool(opener: opener)
        _ = try await tool.execute("t", ["url": "maps://?q=coffee"]) { _ in }
        #expect(await opener.opened == [URL(string: "maps://?q=coffee")!])
        for url in ["shortcuts://run-shortcut?name=x", "stupidagent://view/x", "no scheme"] {
            await #expect(throws: AssistantError.self) { _ = try await tool.execute("t", ["url": .string(url)]) { _ in } }
        }
        await MainActor.run { opener.canOpen = false }
        await #expect(throws: AssistantError.self) { _ = try await tool.execute("t", ["url": "nothing://here"]) { _ in } }
    }

    @Test func asksBeforeAShortcutRun() {
        let request = ApprovalRequest.shortcutRun(name: "Log Water", input: "250")
        #expect(request.title == "Run “Log Water”?")
        #expect(request.message.contains("250"))
        #expect(request.offersAllowForChat)
    }
}
