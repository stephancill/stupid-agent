#if canImport(WebKit)
import Foundation
import PiAI
import PiTools
@testable import StupidAgentCore
import Testing
import WebKit

/// Runs the browser scripts in a real WebKit view on the Mac, against a small form page.
@MainActor @Suite(.serialized) struct BrowserScriptsTests {
    private static let page = """
        <!doctype html><html><head><title>Order</title></head><body>
        <h1>Coffee order</h1>
        <p>Pick a <b>size</b> and add your name.</p>
        <nav><a href="/menu">Menu</a> <a href="https://example.org/about">About</a></nav>
        <form id="f" onsubmit="event.preventDefault(); document.getElementById('out').textContent = 'Ordered ' + this.size.value + ' for ' + this.name.value;">
          <label for="name">Name</label><input id="name" name="name" placeholder="Your name">
          <select name="size"><option value="s">Small</option><option value="l">Large</option></select>
          <label><input type="checkbox" name="milk"> Milk</label>
          <button type="submit">Order</button>
        </form>
        <div style="cursor:pointer" onclick="document.getElementById('out').textContent = 'card'">A clickable card</div>
        <div style="display:none"><button>Hidden</button></div>
        <p id="out"></p>
        <img alt="A latte" src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" width="10" height="10">
        </body></html>
        """

    private let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    private let world = WKContentWorld.world(name: "stupidagent-test")

    private func load() async throws {
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://shop.test/order"))
        let deadline = Date().addingTimeInterval(10)
        repeat {
            try await Task.sleep(for: .milliseconds(50))
        } while webView.isLoading && Date() < deadline
        try await Task.sleep(for: .milliseconds(100))
    }

    private func call(_ body: String, _ arguments: [String: Any] = [:]) async throws -> String {
        let result = try await webView.callAsyncJavaScript(
            BrowserScripts.library + "\n" + body, arguments: arguments, in: nil, contentWorld: world)
        return result as? String ?? ""
    }

    @Test func snapshotsTextAndControlsWithRefs() async throws {
        try await load()
        let snapshot = try await call("return __sa.snapshot();")
        let expected = """
            # Coffee order
            Pick a size and add your name.
            [1] link "Menu" → /menu
            [2] link "About" → example.org/about
            Name
            [3] textbox "Name"
            [4] combobox "size" value="Small" options=["Small","Large"]
            [5] checkbox "Milk" unchecked
            Milk
            [6] button "Order"
            [7] button "A clickable card"
            [image: A latte]
            """
        #expect(snapshot == expected)
    }

    @Test func typesSelectsAndSubmits() async throws {
        try await load()
        _ = try await call("return __sa.snapshot();")
        _ = try await call("return __sa.type(ref, text, false);", ["ref": 3, "text": "Ada"])
        _ = try await call("return __sa.select(ref, option);", ["ref": 4, "option": "large"])
        _ = try await call("return __sa.click(ref);", ["ref": 5])
        let after = try await call("return __sa.snapshot();")
        #expect(after.contains(#"[3] textbox "Name" value="Ada""#))
        #expect(after.contains(#"[4] combobox "size" value="Large""#))
        #expect(after.contains(#"[5] checkbox "Milk" checked"#))
        _ = try await call("return __sa.type(ref, text, true);", ["ref": 3, "text": "Grace"])
        #expect(try await call("return __sa.snapshot();").contains("Ordered l for Grace"))
    }

    @Test func clicksDivButtonsAndRejectsStaleRefs() async throws {
        try await load()
        _ = try await call("return __sa.snapshot();")
        _ = try await call("return __sa.click(ref);", ["ref": 7])
        #expect(try await call("return __sa.snapshot();").contains("\ncard"))
        await #expect(throws: (any Error).self) { _ = try await call("return __sa.click(ref);", ["ref": 40]) }
    }

    @Test func usesControlsInsideFrames() async throws {
        try await load()
        _ = try await call("""
            const frame = document.createElement("iframe");
            frame.title = "Console";
            document.body.append(frame);
            frame.contentDocument.body.innerHTML = '<p>Inside</p><input aria-label="CIDR"><textarea aria-label="Terminal"></textarea><input type="file" aria-label="Key">';
            return "";
            """)
        let snapshot = try await call("return __sa.snapshot();")
        #expect(snapshot.contains("""
            Frame "Console":
            Inside
            [8] textbox "CIDR"
            [9] textbox "Terminal"
            [10] file "Key"
            (end of frame "Console")
            """))
        _ = try await call("return __sa.type(ref, text, false);", ["ref": 8, "text": "0.0.0.0/0"])
        _ = try await call("return __sa.click(ref);", ["ref": 9])
        _ = try await call("return __sa.type(0, text, true);", ["text": "ls"])
        _ = try await call("return __sa.press(0, key);", ["key": "Backspace"])
        #expect(try await call("return __sa.upload(0, 'id.pub', 'text/plain', 'a2V5');").contains("3 bytes"))
        let after = try await call("return __sa.snapshot();")
        #expect(after.contains(#"[8] textbox "CIDR" value="0.0.0.0/0""#))
        #expect(after.contains(#"[9] textbox "Terminal" value="ls""#))
    }

    @Test func evaluatesInThePage() async throws {
        try await load()
        let result = try await webView.callAsyncJavaScript(
            BrowserScripts.evaluation("return { title: document.title, links: document.links.length };"),
            arguments: [:], in: nil, contentWorld: .page)
        #expect(result as? String == #"{"title":"Order","links":2}"#)
    }
}
#endif

/// Records actions and returns a canned page.
@MainActor fileprivate final class FakeBrowser: BrowserDriver {
    var actions: [BrowserAction] = []
    var tabs: [BrowserTab] = []

    func perform(_ action: BrowserAction) async throws -> BrowserResult {
        actions.append(action)
        return BrowserResult(url: "https://shop.test/", title: "Shop", snapshot: "[1] button \"Buy\"", note: "Clicked", image: Data([1, 2]), tabs: tabs)
    }
}

@Suite struct BrowserToolTests {
    private let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("browser-\(UUID().uuidString)"))

    @Test func parsesKeysClipboardAndUploads() throws {
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try Data("key".utf8).write(to: workspace.root.appendingPathComponent("id.pub"))
        func action(_ arguments: JSONObject) throws -> BrowserAction {
            try browserAction(from: arguments, workspace: workspace, acceptsImages: true)
        }
        #expect(try action(["action": "type", "text": "ls"]) == .type(ref: nil, text: "ls", submit: false))
        #expect(try action(["action": "press_key", "key": "Control+c"]) == .press(ref: nil, key: "Control+c"))
        #expect(try action(["action": "press_key", "key": "Enter", "ref": 4]) == .press(ref: 4, key: "Enter"))
        #expect(try action(["action": "upload", "path": "id.pub"]) == .upload(ref: nil, file: workspace.resolve("id.pub")))
        #expect(try action(["action": "download", "url": "example.com/a.pdf"]) == .download(.url(URL(string: "https://example.com/a.pdf")!)))
        #expect(try action(["action": "download", "ref": 4]) == .download(.ref(4)))
        #expect(try action(["action": "download", "url": ""]) == .download(.page))
        #expect(throws: AssistantError.self) { try action(["action": "download", "url": "file:///etc/passwd"]) }
        #expect(try action(["action": "read_clipboard"]) == .readClipboard)
        #expect(try action(["action": "write_clipboard", "text": "hi"]) == .writeClipboard("hi"))
        #expect(throws: AssistantError.self) { try action(["action": "press_key"]) }
        #expect(throws: AssistantError.self) { try action(["action": "upload", "path": "missing"]) }
        #expect(throws: AssistantError.self) { try action(["action": "upload", "path": "."]) }
        #expect(throws: (any Error).self) { try action(["action": "upload", "path": "../../etc/passwd"]) }
    }

    @Test func parsesActions() throws {
        func action(_ arguments: JSONObject, images: Bool = true) throws -> BrowserAction {
            try browserAction(from: arguments, workspace: workspace, acceptsImages: images)
        }
        #expect(try action(["action": "open", "url": "example.com/menu"]) == .open(URL(string: "https://example.com/menu")!))
        #expect(try action(["action": "click", "ref": 3]) == .click(ref: 3))
        #expect(try action(["action": "click", "ref": "[12]"]) == .click(ref: 12))
        #expect(try action(["action": "type", "ref": 2, "text": "hi", "submit": true]) == .type(ref: 2, text: "hi", submit: true))
        #expect(try action(["action": "scroll", "ref": 5]) == .scrollTo(ref: 5))
        #expect(try action(["action": "scroll", "direction": "up"]) == .scroll(.up))
        #expect(try action(["action": "wait", "seconds": 90]) == .wait(seconds: 30, text: nil))
        #expect(throws: AssistantError.self) { try action(["action": "open", "url": "file:///etc/passwd"]) }
        #expect(throws: AssistantError.self) { try action(["action": "open", "url": "javascript:alert(1)"]) }
        #expect(throws: AssistantError.self) { try action(["action": "click"]) }
        #expect(throws: AssistantError.self) { try action(["action": "screenshot"], images: false) }
        #expect(throws: AssistantError.self) { try action(["action": "hover"]) }
    }

    @Test func parsesTabActions() throws {
        func action(_ arguments: JSONObject) throws -> BrowserAction {
            try browserAction(from: arguments, workspace: workspace, acceptsImages: true)
        }
        #expect(try action(["action": "tabs"]) == .tabs)
        #expect(try action(["action": "new_tab"]) == .newTab(nil))
        #expect(try action(["action": "new_tab", "url": ""]) == .newTab(nil))
        #expect(try action(["action": "new_tab", "url": "example.com"]) == .newTab(URL(string: "https://example.com")!))
        #expect(try action(["action": "switch_tab", "tab": 2]) == .switchTab(id: 2))
        #expect(try action(["action": "switch_tab", "tab": "3"]) == .switchTab(id: 3))
        #expect(try action(["action": "close_tab"]) == .closeTab(id: nil))
        #expect(try action(["action": "close_tab", "tab": 2]) == .closeTab(id: 2))
        #expect(throws: AssistantError.self) { try action(["action": "new_tab", "url": "file:///etc/passwd"]) }
        #expect(throws: AssistantError.self) { try action(["action": "switch_tab"]) }
        #expect(throws: AssistantError.self) { try action(["action": "switch_tab", "tab": 0]) }
        #expect(throws: AssistantError.self) { try action(["action": "close_tab", "tab": "first"]) }
    }

    @Test func listsTabsWhenThereIsMoreThanOne() async throws {
        let browser = await FakeBrowser()
        let tool = browserTool(driver: browser, workspace: workspace, acceptsImages: true)
        let shop = BrowserTab(id: 1, url: "https://shop.test/", title: "Shop", isCurrent: true)
        // One tab: only the tabs action lists it.
        await MainActor.run { browser.tabs = [shop] }
        let one = try await tool.execute("t", ["action": "snapshot"]) { _ in }
        #expect(!contentText(one.content).contains("Tabs:"))
        let listed = try await tool.execute("t", ["action": "tabs"]) { _ in }
        #expect(contentText(listed.content).contains("Tabs:\n* 1: Shop (https://shop.test/)"))
        await MainActor.run { browser.tabs = [shop, BrowserTab(id: 3, url: "about:blank", title: "", isCurrent: false)] }
        let two = try await tool.execute("t", ["action": "snapshot"]) { _ in }
        #expect(contentText(two.content).hasPrefix("URL: https://shop.test/\nTitle: Shop\n\nTabs:\n* 1: Shop (https://shop.test/)\n  3: (no title) (about:blank)\n\nClicked"))
    }

    @Test func reportsDownloads() {
        let result = BrowserResult(url: "https://shop.test/", title: "Shop", snapshot: "[1] button \"Buy\"", note: "Clicked", downloads: [
            BrowserDownload(path: "downloads/a.zip", state: .finished(bytes: 10)),
            BrowserDownload(path: "downloads/b.zip", state: .running(received: 10, total: 20)),
            BrowserDownload(state: .failed("HTTP 404")),
        ])
        let text = contentText(browserToolResult(result).content)
        #expect(text.contains("Clicked\n\nDownloads:\ndownloads/a.zip: saved, "))
        #expect(text.contains("\ndownloads/b.zip: still downloading, "))
        #expect(text.contains("\nA file: didn't download: HTTP 404\n\n[1] button"))
    }

    @Test func downloadsNeverReplaceFilesOrLeaveTheirFolder() throws {
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        func path(_ filename: String, taken: [String] = []) throws -> String {
            workspace.relativePath(try browserDownloadDestination(filename: filename, workspace: workspace, taken: taken))
        }
        #expect(try path("report.pdf") == "downloads/report.pdf")
        // Another download has the name but no file yet.
        #expect(try path("report.pdf", taken: ["downloads/report.pdf"]) == "downloads/report 2.pdf")
        try Data("x".utf8).write(to: workspace.root.appending(path: "downloads/report.pdf"))
        #expect(try path("report.pdf") == "downloads/report 2.pdf")
        #expect(try path("../../AGENTS.md") == "downloads/-..-AGENTS.md")
    }

    @Test func returnsThePageWithItsImage() async throws {
        let browser = await FakeBrowser()
        let result = try await browserTool(driver: browser, workspace: workspace, acceptsImages: true).execute("t", ["action": "click", "ref": 1]) { _ in }
        #expect(contentText(result.content) == "URL: https://shop.test/\nTitle: Shop\n\nClicked\n\n[1] button \"Buy\"")
        #expect(result.content.contains { if case .image = $0 { true } else { false } })
        #expect(await browser.actions == [.click(ref: 1)])
    }

    @Test func summarizesCallsForTheChat() {
        #expect(toolSummary(name: browserToolName, arguments: ["action": "open", "url": "https://example.com/menu?x=1"]) == "open example.com/menu")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "click", "ref": 4]) == "click 4")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "snapshot"]) == "snapshot")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "new_tab", "url": "example.com/menu"]) == "new tab example.com/menu")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "new_tab"]) == "new tab")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "download", "url": "example.com/a.pdf"]) == "download example.com/a.pdf")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "switch_tab", "tab": 2]) == "switch tab 2")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "close_tab"]) == "close tab")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "evaluate", "script": "1", "purpose": "list the\nfields"]) == "list the fields")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "evaluate", "script": "1"]) == "evaluate")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "press_key", "key": "Enter"]) == "press Enter")
        #expect(toolSummary(name: browserToolName, arguments: ["action": "upload", "path": "keys/id.pub", "ref": 3]) == "upload id.pub")
    }

    @Test func showsWhatAScriptReturned() {
        func detail(_ value: String, failed: Bool = false) -> String {
            browserEvaluationDetail(script: " return x; ", output: failed ? value : "URL: https://a.test/\nTitle: A\n\nResult: \(value)", failed: failed)
        }
        #expect(detail("3") == "Result\n3\n\nScript\nreturn x;")
        #expect(detail("\"two\\nlines\"") == "Result\ntwo\nlines\n\nScript\nreturn x;")
        // An object, and text made of one with JSON.stringify, read the same.
        #expect(detail("{\"url\":\"/a\"}") == "Result\n{\n  \"url\" : \"/a\"\n}\n\nScript\nreturn x;")
        #expect(detail("\"{\\\"url\\\":\\\"/a\\\"}\"") == detail("{\"url\":\"/a\"}"))
        #expect(detail("undefined") == "Result\nundefined\n\nScript\nreturn x;")
        #expect(detail("ins is undefined", failed: true) == "Error\nins is undefined\n\nScript\nreturn x;")
    }
}
