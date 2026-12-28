// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import Observation
import StupidAgentCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// The in-app browser the agent drives (`browser` tool). Tabs belong to a conversation (`BrowserTabs`): each has its
/// own, and they show only in its chat. Logins are shared by all of them.
///
/// While the agent uses the browser in the chat on screen, it shows in a sheet that stops at half height without
/// dimming the chat, so the user sees both and can step in, such as to sign in. In a chat that isn't on screen the
/// agent's pages run without the sheet.
///
/// Closing the sheet (its button or a swipe down) minimizes the browser to a floating icon (`BrowserIconView`) with the
/// number of tabs: the pages keep running, and the agent keeps using them without bringing the sheet back. Tapping the
/// icon opens the sheet again; Close Browser in its menu ends the session (every tab closes, logins stay), and the
/// agent's next action opens the sheet again. Leaving the chat puts the sheet and the icon away; coming back to a chat
/// with pages open shows its icon.
@MainActor
final class BrowserHost: NSObject, UISheetPresentationControllerDelegate {
    /// Where pages' downloads are saved.
    fileprivate let workspace: Workspace
    private var sessions: [UUID: BrowserTabs] = [:]
    /// The conversation whose chat is on screen, which the sheet and the icon belong to.
    private(set) var visible: UUID?
    private var navigation: UINavigationController?
    /// What the floating icon shows; the app's root view draws it (`BrowserIconView`).
    let icon = BrowserIconState()
    private var pageObservations: [NSKeyValueObservation] = []

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    /// The tabs of the chat on screen, when it has used the browser.
    private var shown: BrowserTabs? { visible.flatMap { sessions[$0] } }

    private func tabs(for conversation: UUID) -> BrowserTabs {
        if let tabs = sessions[conversation] { return tabs }
        let tabs = BrowserTabs(conversation: conversation, host: self)
        sessions[conversation] = tabs
        return tabs
    }

    /// The browser as one conversation's agent drives it: its own tabs.
    func driver(for conversation: UUID) -> any BrowserDriver {
        ConversationBrowser(host: self, conversation: conversation)
    }

    fileprivate func perform(_ action: BrowserAction, in conversation: UUID) async throws -> BrowserResult {
        try await tabs(for: conversation).perform(action)
    }

    /// The chat on screen changed (nil: no conversation's chat, such as the Chats list). The sheet and the icon of the
    /// chat that was showing go, its pages keep running, and a chat with pages open shows its icon.
    func setVisibleChat(_ conversation: UUID?) {
        guard conversation != visible else { return }
        if isPresented {
            shown?.minimized = shown?.hasPages ?? false
            navigation?.dismiss(animated: false)
        }
        navigation = nil
        visible = conversation
        if let tabs = shown, tabs.hasPages { tabs.minimized = true }
        observePage()
    }

    /// A conversation was deleted: its tabs close.
    func close(conversation: UUID) {
        if conversation == visible { setVisibleChat(nil) }
        sessions[conversation]?.closeAll()
        sessions[conversation] = nil
    }

    /// Before an action: the browser shows in its chat unless the user minimized it.
    fileprivate func willAct(_ tabs: BrowserTabs) {
        if tabs.conversation == visible, !tabs.minimized { show() }
        // Only a page in a window draws, which screenshots need, and runs at full speed.
        if !(isPresented && tabs.conversation == visible) { park(tabs.webView) }
    }

    /// Where the page an agent uses is while the sheet doesn't show it: a window behind the app's.
    private var parking: TrialWindow?

    private func park(_ webView: WKWebView) {
        guard webView.window == nil || webView.window !== parking else { return }
        if parking == nil {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
            let window = TrialWindow(windowScene: scene)
            window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
            window.rootViewController = UIViewController()
            window.isHidden = false
            parking = window
        }
        guard let view = parking?.rootViewController?.view else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.frame = view.bounds
        view.addSubview(webView)
    }

    /// No agent run is going any more: pages that aren't showing leave their window, so they stop drawing.
    func agentFinished() {
        parking?.rootViewController?.view.subviews.forEach { $0.removeFromSuperview() }
        parking?.isHidden = true
        parking = nil
    }

    /// The sheet and the icon follow the tabs of the chat on screen.
    fileprivate func tabsChanged(in tabs: BrowserTabs) {
        guard tabs.conversation == visible else { return }
        if let webView = tabs.openWebView { browserController?.display(webView) }
        observePage()
    }

    #if targetEnvironment(simulator)
    /// A stand-in conversation for the test link when no chat is on screen.
    private static let testConversation = UUID()

    /// Simulator test hook: `stupidagent://browser-test?args=<JSON tool arguments>` runs the browser tool as the
    /// agent of the chat on screen would (without one, as a conversation that's never on screen) and writes what
    /// the model would see to `browser-test.txt` in the workspace. Device builds don't have it.
    func runTestLink(_ url: URL, workspace: Workspace) {
        guard url.scheme == "stupidagent", url.host() == "browser-test",
              let json = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "args" })?.value,
              let arguments = try? JSONDecoder().decode(JSONObject.self, from: Data(json.utf8)) else { return }
        let output = workspace.root.appendingPathComponent("browser-test.txt")
        let driver = driver(for: visible ?? Self.testConversation)
        Task {
            var text: String
            do {
                let result = try await browserTool(driver: driver, workspace: workspace, acceptsImages: true).execute("test", arguments) { _ in }
                text = result.content.map { content -> String in
                    switch content {
                    case let .text(block): return block.text
                    case let .image(image):
                        // Beside the text, to look at.
                        Data(base64Encoded: image.data).map { try? $0.write(to: workspace.root.appendingPathComponent("browser-test.jpg")) }
                        return "[image \(image.data.count) base64 characters]"
                    }
                }.joined(separator: "\n")
            } catch {
                text = "Error: \(error.localizedDescription)"
            }
            try? Data(text.utf8).write(to: output)
        }
    }
    #endif

    /// Deletes cookies, storage and caches, which signs the browser out of every site.
    func clearData() async {
        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    private var browserController: BrowserViewController? {
        navigation?.viewControllers.first as? BrowserViewController
    }

    /// The sheet's Close Tab: closes the current tab, and with the last one the browser.
    private func closeFromMenu() {
        guard let tabs = shown else { return }
        if tabs.count > 1 {
            tabs.closeCurrent()
        } else {
            end()
        }
    }

    // MARK: Sheet

    private var isPresented: Bool { navigation?.presentingViewController != nil }

    /// Shows the browser if it isn't showing; does nothing while the app is in the background.
    private func show() {
        guard !isPresented, let tabs = shown, UIApplication.shared.applicationState != .background, let top = ViewHost.topController() else { return }
        let controller = BrowserViewController(
            webView: tabs.webView,
            onMinimize: { [weak self] in self?.minimize() },
            tabs: { [weak self] in self?.shown?.menuTabs() ?? [] },
            onSelectTab: { [weak self] in self?.shown?.select(id: $0) },
            onCloseTab: { [weak self] in self?.closeFromMenu() })
        let navigation = UINavigationController(rootViewController: controller)
        if let sheet = navigation.sheetPresentationController {
            sheet.delegate = self
            sheet.detents = [.medium(), .large()]
            sheet.selectedDetentIdentifier = .medium
            sheet.largestUndimmedDetentIdentifier = .medium
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        self.navigation = navigation
        // The chat's keyboard would cover the half-height sheet: put it away first.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        top.present(navigation, animated: true)
    }

    // MARK: Minimized

    /// The sheet's chevron.
    private func minimize() {
        navigation?.dismiss(animated: true)
        didMinimize()
    }

    /// A swipe down minimizes, as the chevron does.
    func presentationControllerDidDismiss(_: UIPresentationController) {
        didMinimize()
    }

    private func didMinimize() {
        navigation = nil
        // Without a page there's nothing to come back to: it just closes.
        if let tabs = shown { tabs.minimized = tabs.hasPages }
        refreshIcon()
    }

    /// Opens the sheet again from the icon.
    func expand() {
        shown?.minimized = false
        refreshIcon()
        show()
    }

    /// The icon's Close Browser, and closing the last tab in the sheet: the chat's tabs close; cookies and logins
    /// stay. The next action starts at tab 1.
    func end() {
        navigation?.dismiss(animated: true)
        navigation = nil
        shown?.minimized = false
        shown?.closeAll()
        observePage()
    }

    /// Follows the current tab of the chat on screen for the icon.
    private func observePage() {
        pageObservations = shown?.openWebView.map { webView in
            [
                webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshIcon() } },
                webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshIcon() } },
                webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshIcon() } },
            ]
        } ?? []
        refreshIcon()
    }

    private func refreshIcon() {
        let tabs = shown
        if let tabs, let webView = tabs.openWebView {
            icon.title = BrowserTabs.title(of: webView)
            icon.isLoading = webView.isLoading
            icon.tabCount = tabs.count
        }
        let isShown = tabs.map { $0.minimized && $0.hasPages } ?? false
        if icon.isShown != isShown {
            withAnimation(.snappy) { icon.isShown = isShown }
        }
    }
}

/// The browser for one conversation's agent.
private struct ConversationBrowser: BrowserDriver {
    let host: BrowserHost
    let conversation: UUID

    @MainActor func perform(_ action: BrowserAction) async throws -> BrowserResult {
        try await host.perform(action, in: conversation)
    }
}

/// One conversation's tabs: a `WKWebView` each, sharing the default website data store so logins persist. One tab is
/// the current one: actions apply to it, and the sheet shows it while the conversation's chat is on screen.
///
/// Page scripts run in their own content world (`BrowserScripts`); `evaluate` runs in the page's.
@MainActor
private final class BrowserTabs: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let conversation: UUID
    private unowned let host: BrowserHost
    private let world = WKContentWorld.world(name: "stupidagent")
    /// The open tabs, in the order they were opened.
    private var tabs: [Tab] = []
    private var currentID = 0
    private var nextTabID = 1
    /// A tab a page opened (a link or script that opens a new window), reported with the next result.
    private var openedTab: Int?
    /// The downloads in progress, and those that ended and the agent hasn't heard of.
    private var downloads: [Download] = []
    /// The user minimized the browser, or came back to the chat with pages open: actions run without the sheet, and
    /// the icon shows instead.
    var minimized = false

    init(conversation: UUID, host: BrowserHost) {
        self.conversation = conversation
        self.host = host
    }

    /// One tab: its page, and why its last load failed, reported with the next result.
    private final class Tab {
        let id: Int
        let webView: WKWebView
        var loadError: String?
        /// The page it's on, kept because a page that crashes leaves its web view without an address.
        var lastURL: URL?
        /// The tab whose page opened this one.
        var opener: Int?
        /// The pages of closed tabs that this one's page opened only for downloads, kept while it's open: WebKit ends
        /// the process they share with it when they go.
        var emptyPages: [WKWebView] = []
        /// When its page last crashed, until the agent hears of it.
        var crash: Crash?
        var lastCrash: ContinuousClock.Instant?

        init(id: Int, webView: WKWebView) {
            self.id = id
            self.webView = webView
        }

        enum Crash { case reloaded, stopped }

        var hasPage: Bool { webView.url.map { $0.absoluteString != "about:blank" } == true }
    }

    /// One file a page downloads. It goes on when its tab closes.
    private final class Download {
        let download: WKDownload
        var file: URL?
        /// Nil while it runs.
        var end: BrowserDownload.State?
        /// The agent was told it's in progress: actions no longer wait for it.
        var isReported = false

        init(_ download: WKDownload) {
            self.download = download
        }
    }

    /// The tab actions apply to; the first use opens one.
    private var current: Tab {
        tabs.first { $0.id == currentID } ?? addTab()
    }

    var webView: WKWebView { current.webView }

    /// The current tab's page, when there are tabs: asking doesn't open one.
    var openWebView: WKWebView? { tabs.first { $0.id == currentID }?.webView }

    var hasPages: Bool { tabs.contains(where: \.hasPage) }

    var count: Int { tabs.count }

    func perform(_ action: BrowserAction) async throws -> BrowserResult {
        host.willAct(self)
        let tab = current
        do {
            // A page that crashed since the last action may still be loading again.
            if tab.crash == .reloaded { try await settle(navigating: true) }
            return try await run(action)
        } catch {
            // When the page's process ended under the action, WebKit says so just after the action fails.
            try? await Task.sleep(for: .milliseconds(100))
            guard tab.crash != nil else { throw error }
            try await settle(navigating: true)
            throw AssistantError(crashNote(tab))
        }
    }

    /// Tells the agent about a crash, once.
    private func crashNote(_ tab: Tab) -> String {
        defer { tab.crash = nil }
        return tab.crash == .reloaded
            ? "The page crashed and was loaded again, so what was typed or open in it is gone. Take a snapshot to see where it is, and don't repeat what crashed it."
            : "The page crashed again right after it was reloaded, so it was left stopped. Open an address to go on."
    }

    private func run(_ action: BrowserAction) async throws -> BrowserResult {
        var note: String?
        switch action {
        case let .open(url):
            current.loadError = nil
            current.crash = nil
            webView.load(URLRequest(url: url))
            try await settle(navigating: true)
        case .tabs:
            return try await result(note: nil, snapshot: false)
        case let .newTab(url):
            // An empty browser's one tab is the new tab.
            if tabs.count != 1 || current.hasPage {
                guard tabs.count < browserTabLimit else {
                    throw AssistantError("\(browserTabLimit) tabs are open, the most the browser keeps. Close one first.")
                }
                addTab()
            }
            if let url {
                webView.load(URLRequest(url: url))
                try await settle(navigating: true)
            }
        case let .switchTab(id):
            select(try tab(id))
        case let .closeTab(id):
            let tab = try id.map { try tab($0) } ?? current
            close(tab)
            note = "Closed tab \(tab.id)."
        case .snapshot:
            break
        case let .click(ref):
            note = try await call("return __sa.click(ref);", ["ref": ref])
            try await settle(navigating: false)
        case let .type(ref, text, submit):
            note = try await call("return __sa.type(ref, text, submit);", ["ref": ref ?? 0, "text": text, "submit": submit])
            try await settle(navigating: false)
        case let .press(ref, key):
            note = try await call("return __sa.press(ref, key);", ["ref": ref ?? 0, "key": key])
            try await settle(navigating: false)
        case let .upload(ref, file):
            let data = try Data(contentsOf: file)
            let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            note = try await call(
                "return __sa.upload(ref, name, type, data);",
                ["ref": ref ?? 0, "name": file.lastPathComponent, "type": type, "data": data.base64EncodedString()])
            try await settle(navigating: false)
        case let .download(source):
            start(try await webView.startDownload(using: URLRequest(url: address(of: source))), from: webView)
            try await settle(navigating: false)
        case .readClipboard:
            // iOS asks the user when another app copied it.
            let text = UIPasteboard.general.string
            return try await result(note: text.map { "Clipboard: \($0)" } ?? "The clipboard has no text, or the user didn't allow reading it.", snapshot: false)
        case let .writeClipboard(text):
            UIPasteboard.general.string = text
            return try await result(note: "Copied to the clipboard.", snapshot: false)
        case let .select(ref, option):
            note = try await call("return __sa.select(ref, option);", ["ref": ref, "option": option])
            try await settle(navigating: false)
        case let .scroll(direction):
            note = try await call("return __sa.scroll(direction);", ["direction": direction.rawValue])
        case let .scrollTo(ref):
            note = try await call("return __sa.scrollTo(ref);", ["ref": ref])
        case .back:
            guard webView.canGoBack else { throw AssistantError("There's no page to go back to.") }
            webView.goBack()
            try await settle(navigating: true)
        case .forward:
            guard webView.canGoForward else { throw AssistantError("There's no page to go forward to.") }
            webView.goForward()
            try await settle(navigating: true)
        case .reload:
            webView.reload()
            try await settle(navigating: true)
        case let .wait(seconds, text):
            note = try await wait(seconds: seconds, text: text)
        case let .evaluate(script):
            let value: Any?
            do {
                value = try await webView.callAsyncJavaScript(
                    BrowserScripts.evaluation(script), arguments: [:], in: nil, contentWorld: .page)
            } catch {
                throw AssistantError(Self.message(from: error))
            }
            return try await result(note: browserEvaluationPrefix + (value as? String ?? "null"), snapshot: false)
        case .screenshot:
            return try await result(note: nil, snapshot: false, image: screenshot())
        }
        if let error = current.loadError {
            note = [note, "The page didn't load: \(error)"].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")
        }
        return try await result(note: note, snapshot: true)
    }

    // MARK: Tabs

    /// Opens a tab and makes it the current one. A page that opens a window brings its own `configuration`, which
    /// WebKit requires the new web view to have.
    @discardableResult
    private func addTab(configuration: WKWebViewConfiguration? = nil) -> Tab {
        let tab = Tab(id: nextTabID, webView: makeWebView(configuration: configuration))
        nextTabID += 1
        tabs.append(tab)
        select(tab)
        return tab
    }

    private func tab(_ id: Int) throws -> Tab {
        guard let tab = tabs.first(where: { $0.id == id }) else {
            throw AssistantError("There's no tab \(id). Open tabs: \(tabs.map { String($0.id) }.joined(separator: ", ")).")
        }
        return tab
    }

    /// Makes a tab the current one: the sheet shows its page.
    private func select(_ tab: Tab) {
        currentID = tab.id
        host.tabsChanged(in: self)
    }

    /// Closes a tab. When it was the current one, the tab before it (or the next) becomes current; closing the last
    /// leaves an empty tab.
    private func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        if tab.id == currentID {
            if tabs.isEmpty {
                addTab()
            } else {
                select(tabs[max(0, index - 1)])
            }
        } else {
            host.tabsChanged(in: self)
        }
        tab.webView.stopLoading()
        tab.webView.removeFromSuperview()
    }

    private func tab(for webView: WKWebView) -> Tab? {
        tabs.first { $0.webView === webView }
    }

    static func title(of webView: WKWebView) -> String {
        webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? webView.url?.host() ?? "Browser"
    }

    /// The sheet's tabs menu: a tab's row makes it the current one.
    func select(id: Int) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        select(tab)
    }

    /// The sheet's Close Tab.
    func closeCurrent() {
        close(current)
    }

    /// Closes every tab; the next action starts at tab 1.
    func closeAll() {
        for tab in tabs {
            tab.webView.stopLoading()
            tab.webView.removeFromSuperview()
        }
        tabs = []
        currentID = 0
        nextTabID = 1
        openedTab = nil
        for item in downloads where item.end == nil {
            end(item, .failed("The browser was closed."))
            item.download.cancel { _ in }
        }
    }

    /// The tabs for the sheet's menu: `url` is the page's host.
    func menuTabs() -> [BrowserTab] {
        tabs.map { BrowserTab(id: $0.id, url: $0.webView.url?.host() ?? "", title: Self.title(of: $0.webView), isCurrent: $0.id == currentID) }
    }

    // MARK: Pages

    private func makeWebView(configuration given: WKWebViewConfiguration?) -> WKWebView {
        let configuration = given ?? WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        // Sites serve their mobile Safari pages to a user agent that ends like Safari's.
        configuration.applicationNameForUserAgent = "Version/26.0 Mobile/15E148 Safari/604.1"
        let webView = WKWebView(frame: UIScreen.main.bounds, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }

    private func call(_ body: String, _ arguments: [String: Any]) async throws -> String {
        do {
            let value = try await webView.callAsyncJavaScript(
                BrowserScripts.library + "\n" + body, arguments: arguments, in: nil, contentWorld: world)
            return value as? String ?? ""
        } catch {
            throw AssistantError(Self.message(from: error))
        }
    }

    /// Waits for a load or download the action started, or for one a click may start, then a moment for scripts to
    /// draw. A download that takes longer goes on, and the results say how far it is.
    private func settle(navigating: Bool) async throws {
        try await Task.sleep(for: .milliseconds(navigating ? 150 : 350))
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading || downloads.contains(where: { $0.end == nil && !$0.isReported }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(250))
    }

    private func wait(seconds: Double, text: String?) async throws -> String {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        guard let text else {
            try await Task.sleep(until: deadline)
            return "Waited \(seconds) seconds."
        }
        while ContinuousClock.now < deadline {
            if try await call("return __sa.hasText(text) ? \"yes\" : \"\";", ["text": text]) == "yes" {
                return "\"\(text)\" is on the page."
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        return "\"\(text)\" didn't appear within \(seconds) seconds."
    }

    private func result(note: String?, snapshot: Bool, image: Data? = nil) async throws -> BrowserResult {
        var notes = [note].compactMap { $0?.isEmpty == false ? $0 : nil }
        // A crash the action didn't fail on, or between actions.
        if current.crash != nil { notes.insert(crashNote(current), at: 0) }
        current.lastURL = webView.url ?? current.lastURL
        if let opened = openedTab {
            openedTab = nil
            if tabs.contains(where: { $0.id == opened }) {
                notes.append("The page opened tab \(opened)\(opened == currentID ? ", now the current tab" : "").")
            }
        }
        return BrowserResult(
            url: webView.url?.absoluteString ?? "about:blank",
            title: webView.title ?? "",
            snapshot: snapshot && webView.url != nil ? try await call("return __sa.snapshot();", [:]) : nil,
            note: notes.isEmpty ? nil : notes.joined(separator: "\n"),
            image: image,
            tabs: tabs.map {
                BrowserTab(
                    id: $0.id, url: $0.webView.url?.absoluteString ?? "about:blank", title: $0.webView.title ?? "",
                    isCurrent: $0.id == currentID)
            },
            downloads: reportDownloads())
    }

    /// The downloads as the agent hears of them; one that ended is told once.
    private func reportDownloads() -> [BrowserDownload] {
        defer { downloads.removeAll { $0.end != nil } }
        return downloads.map { item in
            item.isReported = true
            let progress = item.download.progress
            return BrowserDownload(
                path: item.file.map { host.workspace.relativePath($0) },
                state: item.end ?? .running(
                    received: progress.completedUnitCount, total: progress.totalUnitCount > 0 ? progress.totalUnitCount : nil))
        }
    }

    /// What the browser shows, 800 points wide at most, as a JPEG.
    private func screenshot() async throws -> Data {
        guard UIApplication.shared.applicationState != .background else {
            throw AssistantError("Pages can't be captured while the app is in the background. Read the page with snapshot instead.")
        }
        // A page that was just put in a window hasn't drawn yet.
        webView.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        guard webView.bounds.width > 0, webView.bounds.height > 0 else { throw AssistantError("The browser has no size to capture.") }
        let configuration = WKSnapshotConfiguration()
        // Captured at the size that's sent: at the screen's scale a heavy page can run out of memory.
        configuration.snapshotWidth = NSNumber(value: min(webView.bounds.width, 800) / webView.traitCollection.displayScale)
        let image: UIImage
        do {
            image = try await webView.takeSnapshot(configuration: configuration)
        } catch {
            // Waiting for the page's next frame fails on pages that never stop drawing: take what's on screen.
            configuration.afterScreenUpdates = false
            do {
                image = try await webView.takeSnapshot(configuration: configuration)
            } catch {
                throw AssistantError("Couldn't capture the page: \(error.localizedDescription)")
            }
        }
        guard image.size.width > 0, image.size.height > 0 else { throw AssistantError("The page came out empty. Read it with snapshot instead.") }
        let width = min(image.size.width * image.scale, 800)
        let size = CGSize(width: width, height: image.size.height * width / image.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let data = scaled.jpegData(compressionQuality: 0.6) else { throw AssistantError("Couldn't capture the page.") }
        return data
    }

    private static func message(from error: Error) -> String {
        let ns = error as NSError
        if let message = ns.userInfo["WKJavaScriptExceptionMessage"] as? String { return message }
        return error.localizedDescription
    }

    // MARK: WKNavigationDelegate, WKUIDelegate

    func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
        loadFailed(in: webView, error)
    }

    func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError error: Error) {
        loadFailed(in: webView, error)
    }

    private func loadFailed(in webView: WKWebView, _ error: Error) {
        let error = error as NSError
        // 102, "frame load interrupted": the load became a download.
        if error.code == NSURLErrorCancelled || (error.domain == "WebKitErrorDomain" && error.code == 102) { return }
        tab(for: webView)?.loadError = error.localizedDescription
    }

    /// What WebKit can't show, and what the site sends as an attachment, downloads.
    func webView(_: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = response.response as? HTTPURLResponse
        // No content: the page stays as it is.
        if let status = http?.statusCode, status == 204 || status == 205 { return .allow }
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")?.trimmingCharacters(in: .whitespaces).lowercased()
        return !response.canShowMIMEType || disposition?.hasPrefix("attachment") == true ? .download : .allow
    }

    func webView(_ webView: WKWebView, navigationResponse _: WKNavigationResponse, didBecome download: WKDownload) {
        start(download, from: webView)
    }

    /// A link with a `download` attribute: WebKit makes it a download itself, as there's no policy method for actions
    /// (having one would also take over what it does with links to other apps).
    func webView(_ webView: WKWebView, navigationAction _: WKNavigationAction, didBecome download: WKDownload) {
        start(download, from: webView)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
        tab(for: webView)?.loadError = nil
    }

    func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
        tab(for: webView)?.lastURL = webView.url
    }

    /// A page's process ended: it ran out of memory or crashed. Its web view is left empty, so the page loads again,
    /// once: one that crashes again within a minute stays stopped.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let tab = tab(for: webView) else { return }
        let again = tab.lastCrash.map { ContinuousClock.now - $0 < .seconds(60) } ?? false
        tab.lastCrash = .now
        if let url = tab.lastURL, !again {
            tab.crash = .reloaded
            webView.load(URLRequest(url: url))
        } else {
            tab.crash = .stopped
        }
    }

    /// A link or script that opens a new window opens a tab, which becomes the current one, as in Safari; the page
    /// that opened it stays in its tab, and the two can reach each other (`window.opener`, as sign-in popups do). At
    /// the tab limit it loads in the tab that asked.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures _: WKWindowFeatures) -> WKWebView? {
        guard action.targetFrame == nil else { return nil }
        guard tabs.count < browserTabLimit else {
            webView.load(action.request)
            return nil
        }
        let opener = self.tab(for: webView)?.id
        let tab = addTab(configuration: configuration)
        tab.opener = opener
        openedTab = tab.id
        return tab.webView
    }

    /// A page closed its window (`window.close()`): its tab goes.
    func webViewDidClose(_ webView: WKWebView) {
        if let tab = tab(for: webView) { close(tab) }
    }

    // MARK: Downloads

    /// What `download` fetches.
    private func address(of source: BrowserAction.DownloadSource) async throws -> URL {
        let url: URL?
        switch source {
        case let .url(address): url = address
        case let .ref(ref): url = URL(string: try await call("return __sa.source(ref);", ["ref": ref]))
        case .page:
            guard current.hasPage else { throw AssistantError("There's no page to download. Give a url.") }
            url = webView.url
        }
        // A file the page made (blob: or data:) can't be fetched from outside it.
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw AssistantError("That isn't an http or https address. If it's a link that downloads, click it.")
        }
        return url
    }

    private func start(_ download: WKDownload, from webView: WKWebView) {
        download.delegate = self
        downloads.append(Download(download))
        // A tab that was opened only for the download has nothing to show: back to the page that opened it.
        guard let tab = tab(for: webView), let opener = tabs.first(where: { $0.id == tab.opener }),
              tab.lastURL.map({ $0.absoluteString == "about:blank" }) ?? true else { return }
        opener.emptyPages.append(webView)
        let wasCurrent = tab.id == currentID
        close(tab)
        if wasCurrent { select(opener) }
    }

    private func item(for download: WKDownload) -> Download? {
        downloads.first { $0.download === download }
    }

    /// Ends a download, once; the part of a failed one that was saved goes.
    private func end(_ item: Download, _ state: BrowserDownload.State) {
        guard item.end == nil else { return }
        item.end = state
        if case .failed = state, let file = item.file { try? FileManager.default.removeItem(at: file) }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let item = item(for: download), item.end == nil else { return nil }
        // A link with a `download` attribute would save the site's error page as the file.
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 {
            end(item, .failed("The site answered HTTP \(status)."))
            return nil
        }
        do {
            let taken = downloads.compactMap { $0.file.map { host.workspace.relativePath($0) } }
            item.file = try browserDownloadDestination(filename: suggestedFilename, workspace: host.workspace, taken: taken)
        } catch {
            end(item, .failed(error.localizedDescription))
        }
        return item.file
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        let size = item.file.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        end(item, .finished(bytes: Int64(size ?? 0)))
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData _: Data?) {
        item(for: download).map { end($0, .failed(error.localizedDescription)) }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame _: WKFrameInfo) async {
        await present(alert: message, from: webView, cancellable: false)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame _: WKFrameInfo) async -> Bool {
        await present(alert: message, from: webView, cancellable: true)
    }

    /// A page's alert or confirm, for the user to answer.
    private func present(alert message: String, from webView: WKWebView, cancellable: Bool) async -> Bool {
        // A page in a chat that isn't on screen has nobody to ask.
        guard host.visible == conversation else { return false }
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: webView.url?.host(), message: message, preferredStyle: .alert)
            if cancellable { alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in continuation.resume(returning: false) }) }
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in continuation.resume(returning: true) })
            guard let top = ViewHost.topController() else { return continuation.resume(returning: false) }
            top.present(alert, animated: true)
        }
    }
}

/// What the minimized browser's floating icon shows, and where it rests.
@MainActor @Observable
final class BrowserIconState {
    var isShown = false
    var title = ""
    var isLoading = false
    var tabCount = 0
    /// The edge it's on, and how far down that edge, from 0 to 1. Kept while the app runs, for every chat.
    var isOnRight = true
    var height: CGFloat = 0.1
}

/// The minimized browser: a floating icon with the number of tabs, over its chat. It can be dragged anywhere and snaps
/// to the nearer side, or the one it's flicked to. Tapping it opens the browser; a long press offers to close it.
struct BrowserIconView: View {
    let host: BrowserHost

    private static let size: CGFloat = 52
    private static let sideMargin: CGFloat = 12
    /// Clear of the navigation bar's buttons and the composer. The space it's in ends at the keyboard.
    private static let topMargin: CGFloat = 56
    private static let bottomMargin: CGFloat = 72

    /// The finger's movement; it springs back to nothing when the drag ends, or is cancelled by the menu.
    @GestureState(resetTransaction: Transaction(animation: Self.snap)) private var drag: CGSize = .zero
    private static let snap = Animation.spring(duration: 0.35, bounce: 0.25)

    var body: some View {
        GeometryReader { proxy in
            if host.icon.isShown {
                let area = Self.area(in: proxy.size)
                let rest = CGPoint(
                    x: host.icon.isOnRight ? area.maxX : area.minX,
                    y: area.minY + area.height * host.icon.height)
                icon
                    .gesture(
                        // Global: the icon moves under the finger, so its own space moves too.
                        DragGesture(minimumDistance: 6, coordinateSpace: .global)
                            .updating($drag) { value, drag, _ in drag = value.translation }
                            .onEnded { value in
                                let end = value.predictedEndTranslation
                                withAnimation(Self.snap) {
                                    host.icon.isOnRight = rest.x + end.width > area.midX
                                    host.icon.height = area.height > 0 ? min(max((rest.y + end.height - area.minY) / area.height, 0), 1) : 0
                                }
                            }
                    )
                    .position(x: rest.x + drag.width, y: rest.y + drag.height)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
    }

    /// Where the icon's center can rest.
    private static func area(in size: CGSize) -> CGRect {
        let x = sideMargin + Self.size / 2
        let top = topMargin + Self.size / 2
        return CGRect(x: x, y: top, width: max(0, size.width - x * 2), height: max(0, size.height - top - bottomMargin - Self.size / 2))
    }

    private var icon: some View {
        let state = host.icon
        return Image(systemName: "safari")
            .font(.title2)
            .symbolEffect(.pulse, isActive: state.isLoading)
            .frame(width: Self.size, height: Self.size)
            .modifier(FloatingCircle())
            .overlay(alignment: .topTrailing) {
                Text("\(state.tabCount)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 20, minHeight: 20)
                    .background(.blue, in: Capsule())
                    .offset(x: 4, y: -4)
            }
            .contentShape(Circle())
            .contentShape(.contextMenuPreview, BadgedCircle())
            .onTapGesture { host.expand() }
            .contextMenu {
                Section(state.title) {
                    Button("Open Browser", systemImage: "safari") { host.expand() }
                    Button("Close Browser", systemImage: "xmark", role: .destructive) { host.end() }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Browser, \(state.title)")
            .accessibilityValue(state.tabCount == 1 ? "1 tab" : "\(state.tabCount) tabs")
            .accessibilityHint("Opens the browser.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { host.expand() }
            .accessibilityAction(named: "Close Browser") { host.end() }
    }
}

/// The icon's outline with its badge, which the menu's lifted preview is cut to. Tab counts are one digit
/// (`browserTabLimit`), so the badge is a circle.
private struct BadgedCircle: Shape {
    func path(in rect: CGRect) -> Path {
        Path(ellipseIn: rect).union(Path(ellipseIn: CGRect(x: rect.maxX - 16, y: rect.minY - 4, width: 20, height: 20)))
    }
}

/// Glass on iOS 26, a material before it.
private struct FloatingCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content
                .background(.regularMaterial, in: Circle())
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        }
    }
}

/// The browser sheet: the current tab's page under a bar with its title, back, forward, the tabs menu and a button
/// that minimizes it.
private final class BrowserViewController: UIViewController {
    private var webView: WKWebView
    private let progress = UIProgressView(progressViewStyle: .bar)
    private var observations: [NSKeyValueObservation] = []
    private var back: UIBarButtonItem?
    private var forward: UIBarButtonItem?
    private let onMinimize: () -> Void
    /// The open tabs, for the menu: `url` is the page's host.
    private let tabs: () -> [BrowserTab]
    private let onSelectTab: (Int) -> Void
    private let onCloseTab: () -> Void

    init(
        webView: WKWebView, onMinimize: @escaping () -> Void, tabs: @escaping () -> [BrowserTab],
        onSelectTab: @escaping (Int) -> Void, onCloseTab: @escaping () -> Void
    ) {
        self.webView = webView
        self.onMinimize = onMinimize
        self.tabs = tabs
        self.onSelectTab = onSelectTab
        self.onCloseTab = onCloseTab
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        progress.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progress)
        NSLayoutConstraint.activate([
            progress.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"), primaryAction: UIAction { [weak self] _ in self?.webView.goBack() })
        let forward = UIBarButtonItem(image: UIImage(systemName: "chevron.forward"), primaryAction: UIAction { [weak self] _ in self?.webView.goForward() })
        back.accessibilityLabel = "Back"
        forward.accessibilityLabel = "Forward"
        navigationItem.leftBarButtonItems = [back, forward]
        self.back = back
        self.forward = forward
        let minimize = UIBarButtonItem(image: UIImage(systemName: "chevron.down"), primaryAction: UIAction { [weak self] _ in
            self?.onMinimize()
        })
        minimize.accessibilityLabel = "Minimize"
        // Built each time it opens, so it lists the tabs as they are.
        let tabsMenu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { return completion([]) }
            let rows = tabs().map { tab in
                UIAction(title: tab.title, subtitle: tab.url.isEmpty ? nil : tab.url, state: tab.isCurrent ? .on : .off) { [weak self] _ in
                    self?.onSelectTab(tab.id)
                }
            }
            let close = UIAction(title: "Close Tab", image: UIImage(systemName: "xmark")) { [weak self] _ in self?.onCloseTab() }
            completion([UIMenu(options: .displayInline, children: rows), close])
        }])
        let tabsButton = UIBarButtonItem(image: UIImage(systemName: "square.on.square"), menu: tabsMenu)
        tabsButton.accessibilityLabel = "Tabs"
        navigationItem.rightBarButtonItems = [minimize, tabsButton]
        attach()
    }

    /// Shows another tab's page in place of this one.
    func display(_ webView: WKWebView) {
        guard webView !== self.webView else { return }
        self.webView.removeFromSuperview()
        self.webView = webView
        if isViewLoaded { attach() }
    }

    /// Puts the page under the bar and follows its title, progress and history.
    private func attach() {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(webView, belowSubview: progress)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        observations = [
            webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.estimatedProgress) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
        ]
        refresh()
    }

    private func refresh() {
        navigationItem.title = webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? webView.url?.host() ?? "Browser"
        back?.isEnabled = webView.canGoBack
        forward?.isEnabled = webView.canGoForward
        progress.progress = Float(webView.estimatedProgress)
        progress.isHidden = !webView.isLoading
    }
}
#endif
