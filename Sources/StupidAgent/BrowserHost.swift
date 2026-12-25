// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import Observation
import StupidAgentCore
import SwiftUI
import UIKit
import WebKit

/// The in-app browser the agent drives (`browser` tool). Tabs belong to a conversation (`BrowserTabs`): each has its
/// own, and they show only in its chat. Logins are shared by all of them.
///
/// While the agent uses the browser in the chat on screen, it shows in a sheet that stops at half height without
/// dimming the chat, so the user sees both and can step in, such as to sign in. In a chat that isn't on screen the
/// agent's pages run without the sheet.
///
/// Closing the sheet (its button or a swipe down) minimizes the browser, as Telegram does its in-app browser: a bar at
/// the bottom of the chat shows the page; the page keeps running, and the agent keeps using it without bringing the
/// sheet back. Tapping the bar opens the sheet again; its × ends the session (every tab closes, logins stay), and the
/// agent's next action opens the sheet again. Leaving the chat puts the sheet and the bar away; coming back to a chat
/// with pages open shows its bar.
@MainActor
final class BrowserHost: NSObject, UISheetPresentationControllerDelegate {
    private var sessions: [UUID: BrowserTabs] = [:]
    /// The conversation whose chat is on screen, which the sheet and the bar belong to.
    private(set) var visible: UUID?
    private var navigation: UINavigationController?
    /// What the minimized bar shows; the app's root view draws it (`BrowserBarView`).
    let bar = BrowserBarState()
    private var barObservations: [NSKeyValueObservation] = []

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

    /// The chat on screen changed (nil: no conversation's chat, such as the Chats list). The sheet and the bar of the
    /// chat that was showing go, its pages keep running, and a chat with pages open shows its bar.
    func setVisibleChat(_ conversation: UUID?) {
        guard conversation != visible else { return }
        collapsing = false
        if let navigation, navigation.presentingViewController != nil {
            shown?.minimized = shown?.hasPages ?? false
            navigation.dismiss(animated: false)
        }
        navigation = nil
        hideBar(animated: true)
        visible = conversation
        if let tabs = shown, tabs.hasPages {
            tabs.minimized = true
            bar.card = nil
            bar.isRevealed = true
            showBar()
        }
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
    }

    /// The sheet and the bar follow the current tab of the chat on screen.
    fileprivate func currentTabChanged(in tabs: BrowserTabs) {
        guard tabs.conversation == visible else { return }
        browserController?.display(tabs.webView)
        if !barObservations.isEmpty { observeBar() }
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
                let result = try await browserTool(driver: driver, acceptsImages: true).execute("test", arguments) { _ in }
                text = result.content.map { content -> String in
                    switch content {
                    case let .text(block): block.text
                    case let .image(image): "[image \(image.data.count) base64 characters]"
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
            navigation?.dismiss(animated: true)
            navigation = nil
            end()
        }
    }

    // MARK: Sheet

    /// The sheet's smallest height: the bar's, which it collapses to when minimized before the bar takes its place.
    private static let minimizedDetent = UISheetPresentationController.Detent.Identifier("minimized")

    /// Shows the browser if it isn't showing; does nothing while the app is in the background. `completion` runs once
    /// the sheet is up, or at once when it isn't shown. `minimized` presents it, without animation, at the bar's
    /// height, for `expand` to grow it from there.
    private func show(minimized collapsed: Bool = false, completion: (() -> Void)? = nil) {
        if let navigation, navigation.presentingViewController != nil { completion?(); return }
        guard let tabs = shown, UIApplication.shared.applicationState != .background, let top = ViewHost.topController() else { completion?(); return }
        let controller = BrowserViewController(
            webView: tabs.webView,
            onMinimize: { [weak self] in self?.minimizeFromButton() },
            tabs: { [weak self] in self?.shown?.menuTabs() ?? [] },
            onSelectTab: { [weak self] in self?.shown?.select(id: $0) },
            onCloseTab: { [weak self] in self?.closeFromMenu() })
        let navigation = UINavigationController(rootViewController: controller)
        // A swipe down stops at the bar's height, which minimizes, rather than dismissing.
        navigation.isModalInPresentation = true
        if let sheet = navigation.sheetPresentationController {
            sheet.delegate = self
            sheet.detents = [.custom(identifier: Self.minimizedDetent) { _ in BrowserBarView.height }, .medium(), .large()]
            sheet.selectedDetentIdentifier = collapsed ? Self.minimizedDetent : .medium
            sheet.largestUndimmedDetentIdentifier = .medium
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        self.navigation = navigation
        // The chat's keyboard would cover the half-height sheet: put it away first.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        top.present(navigation, animated: !collapsed, completion: completion)
    }

    /// A swipe down to the smallest height minimizes, as the chevron does; a drag back up from it while it's still
    /// settling keeps the sheet.
    func sheetPresentationControllerDidChangeSelectedDetentIdentifier(_ sheet: UISheetPresentationController) {
        if sheet.selectedDetentIdentifier == Self.minimizedDetent {
            beginMinimizing()
        } else if collapsing {
            collapsing = false
            shown?.minimized = false
            hideBar(animated: true)
        }
    }

    func presentationControllerDidDismiss(_: UIPresentationController) {
        navigation = nil
    }

    // MARK: Minimized

    /// How the bar comes and goes, and the screen above makes room for it: about as long as the sheet takes to move.
    private static let barAnimation = Animation.smooth(duration: 0.35)
    /// The sheet is collapsing into the bar.
    private var collapsing = false

    /// The sheet's chevron: the sheet collapses to the bar's height and the bar takes its place.
    private func minimizeFromButton() {
        guard let sheet = navigation?.sheetPresentationController else { return }
        sheet.animateChanges { sheet.selectedDetentIdentifier = Self.minimizedDetent }
        beginMinimizing()
    }

    /// While the sheet collapses, the bar comes in under it and the screen above eases up to make room; once the sheet
    /// has settled at the bar's height, it fades out over the bar and goes. Before, the sheet slid off the screen past
    /// a bar that was already there.
    private func beginMinimizing() {
        guard !collapsing else { return }
        guard let tabs = shown, tabs.hasPages else {
            // No page to come back to: just close.
            navigation?.dismiss(animated: true)
            return
        }
        tabs.minimized = true
        collapsing = true
        bar.card = nil
        bar.isRevealed = false
        showBar()
        Task { await finishMinimizing() }
    }

    /// Waits for the sheet to stop moving at the bar's height, puts the bar in its place as a card, fades the sheet
    /// out over it and docks the bar.
    private func finishMinimizing() async {
        var lastFrame: CGRect?
        var still = 0
        let deadline = ContinuousClock.now + .seconds(2)
        while collapsing, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(16))
            let frame = navigation?.presentationController?.presentedView?.frame
            still = frame == lastFrame ? still + 1 : 0
            lastFrame = frame
            if still >= 3 { break }
        }
        guard collapsing, let navigation else { return }
        collapsing = false
        let sheetView = navigation.presentationController?.presentedView
        if let sheetView, let card = Self.card(for: sheetView) {
            bar.card = card
        }
        bar.isRevealed = true
        // A frame for the card to draw under the sheet before the sheet fades.
        try? await Task.sleep(for: .milliseconds(30))
        UIView.animate(withDuration: 0.15, animations: { sheetView?.alpha = 0 }) { [weak self] _ in
            navigation.dismiss(animated: false) {
                sheetView?.alpha = 1
                if self?.navigation === navigation { self?.navigation = nil }
            }
            withAnimation(Self.dockAnimation) { self?.bar.card = nil }
        }
    }

    /// How the bar moves between the sheet's card and the dock.
    private static let dockAnimation = Animation.smooth(duration: 0.3)

    /// The sheet's floating card, measured from its view: inset from the sides, lifted off the bottom, and its
    /// corner radius (on the view or the container around it).
    private static func card(for sheetView: UIView) -> BrowserBarCard? {
        guard let window = sheetView.window else { return nil }
        let frame = sheetView.convert(sheetView.bounds, to: nil)
        var radius: CGFloat = 0
        var view: UIView? = sheetView
        while let current = view, current !== window {
            radius = max(radius, current.layer.cornerRadius)
            view = current.superview
        }
        return BrowserBarCard(frame: frame, radius: radius > 0 ? radius : 32)
    }

    /// Opens the sheet again from the bar: the sheet takes the bar's place at the bar's height, which it nearly
    /// covers, and grows at once, while the screen above eases back down. (Fading the
    /// sheet in over the bar left the screen blank for a moment: iOS draws the sheet's glass background outside the
    /// view that fades.)
    func expand() {
        shown?.minimized = false
        collapsing = false
        show(minimized: true)
        // From the next frame, when the sheet is on screen over the bar: hide the bar at once (it would show sliding
        // away under the floating sheet, and a frame earlier the screen under it shows), let the screen above ease
        // back down, and grow the sheet, rather than after its presentation completes, which held it at the bar's
        // height for a moment.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            bar.isRevealed = false
            hideBar(animated: true)
            guard let sheet = navigation?.sheetPresentationController else { return }
            sheet.animateChanges { sheet.selectedDetentIdentifier = .medium }
        }
    }

    /// The bar's ×: the chat's tabs close and the bar goes; cookies and logins stay. The next action starts at tab 1.
    func end() {
        hideBar(animated: true)
        shown?.minimized = false
        shown?.closeAll()
    }

    private func showBar() {
        observeBar()
        withAnimation(Self.barAnimation) { bar.isShown = true }
    }

    /// Follows the current tab's title and loading in the bar.
    private func observeBar() {
        guard let webView = shown?.openWebView else { return }
        barObservations = [
            webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshBar() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshBar() } },
            webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshBar() } },
        ]
        refreshBar()
    }

    private func hideBar(animated: Bool) {
        if animated {
            withAnimation(Self.barAnimation) { bar.isShown = false }
        } else {
            bar.isShown = false
        }
        // The card and reveal stay as they are while the bar leaves; minimizing sets them again.
        barObservations = []
    }

    private func refreshBar() {
        // Nothing to show once the tabs are gone, as the bar leaves.
        guard let webView = shown?.openWebView else { return }
        bar.title = BrowserTabs.title(of: webView)
        bar.isLoading = webView.isLoading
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
private final class BrowserTabs: NSObject, WKNavigationDelegate, WKUIDelegate {
    let conversation: UUID
    private unowned let host: BrowserHost
    private let world = WKContentWorld.world(name: "stupidagent")
    /// The open tabs, in the order they were opened.
    private var tabs: [Tab] = []
    private var currentID = 0
    private var nextTabID = 1
    /// A tab a page opened (a link or script that opens a new window), reported with the next result.
    private var openedTab: Int?
    /// The user minimized the browser, or came back to the chat with pages open: actions run without the sheet, and
    /// the bar shows instead.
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

        init(id: Int, webView: WKWebView) {
            self.id = id
            self.webView = webView
        }

        var hasPage: Bool { webView.url.map { $0.absoluteString != "about:blank" } == true }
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
        var note: String?
        switch action {
        case let .open(url):
            current.loadError = nil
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
            note = try await call("return __sa.type(ref, text, submit);", ["ref": ref, "text": text, "submit": submit])
            try await settle(navigating: false)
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
            let value = try await webView.callAsyncJavaScript(
                BrowserScripts.evaluation(script), arguments: [:], in: nil, contentWorld: .page)
            return try await result(note: "Result: \(value as? String ?? "null")", snapshot: false)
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

    /// Makes a tab the current one: the sheet shows its page, and the bar its title.
    private func select(_ tab: Tab) {
        currentID = tab.id
        host.currentTabChanged(in: self)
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

    /// Waits for a load the action started, or for one a click may start, then a moment for scripts to draw.
    private func settle(navigating: Bool) async throws {
        try await Task.sleep(for: .milliseconds(navigating ? 150 : 350))
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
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
            })
    }

    /// What the browser shows, 800 points wide at most, as a JPEG.
    private func screenshot() async throws -> Data {
        let image = try await webView.takeSnapshot(configuration: nil)
        let width = min(image.size.width, 800)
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
        if (error as NSError).code != NSURLErrorCancelled { tab(for: webView)?.loadError = error.localizedDescription }
    }

    func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { tab(for: webView)?.loadError = error.localizedDescription }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
        tab(for: webView)?.loadError = nil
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
        let tab = addTab(configuration: configuration)
        openedTab = tab.id
        return tab.webView
    }

    /// A page closed its window (`window.close()`): its tab goes.
    func webViewDidClose(_ webView: WKWebView) {
        if let tab = tab(for: webView) { close(tab) }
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

/// What the minimized browser's bar shows.
@MainActor @Observable
final class BrowserBarState {
    var isShown = false
    var title = ""
    var isLoading = false
    /// Hidden while the sheet collapses over it: the screen above already makes room, and the bar shows once it's
    /// in the card's place under the sheet.
    var isRevealed = true
    /// Where the minimized sheet floats, while the bar takes its place: the bar draws as that card, then docks.
    var card: BrowserBarCard?
}

/// The minimized sheet's card, in window coordinates: iOS 26 floats a small sheet inset from the sides and lifted off
/// the bottom with all its corners rounded.
struct BrowserBarCard: Equatable {
    var frame: CGRect
    var radius: CGFloat
}

/// The minimized browser, as Telegram shows its in-app browser: the page's title with a × that ends the session, at
/// the bottom of its chat. Tapping it opens the browser again. The app's root view places it with `safeAreaInset`, and
/// tells the chat, which is full-bleed, its height.
///
/// It has two looks, and animates between them:
/// - docked: full width at the bottom edge, its background running under the home indicator;
/// - as the minimized sheet's card (`BrowserBarCard`), while it takes the sheet's place, drawn at the sheet's frame.
struct BrowserBarView: View {
    let host: BrowserHost
    static let height: CGFloat = 52

    /// The top of the row where it's laid out, before the card's offset moves it, and the home indicator's height
    /// under it.
    @State private var rowTop: CGFloat = 0
    @State private var safeBottom: CGFloat = 0

    var body: some View {
        let card = host.bar.card
        let inset = card.map { max(0, $0.frame.minX) } ?? 0
        // How far the background reaches below the row: to the card's bottom, under the home indicator when docked.
        let below = card.map { max(0, $0.frame.height - Self.height) } ?? safeBottom
        let offset = card.map { $0.frame.minY - rowTop } ?? 0
        let topRadius = card?.radius ?? 20
        let bottomRadius = card?.radius ?? 0
        row
            .background {
                let shape = UnevenRoundedRectangle(
                    topLeadingRadius: topRadius, bottomLeadingRadius: bottomRadius,
                    bottomTrailingRadius: bottomRadius, topTrailingRadius: topRadius, style: .continuous)
                ZStack {
                    shape.fill(.bar)
                    // As a card it looks like the sheet it replaces.
                    shape.fill(Color(.systemBackground)).opacity(card != nil ? 1 : 0)
                }
                .shadow(color: .black.opacity(card != nil ? 0.12 : 0), radius: 16, y: 4)
                .padding(.bottom, -below)
            }
            .padding(.horizontal, inset)
            .offset(y: offset)
            // Measured outside the offset, which comes from it: inside, each changed the other without end, and a
            // layout that waits for it to settle (the keyboard coming up over the sheet) froze the app.
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { rowTop = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { safeBottom = $0 }
            .opacity(host.bar.isRevealed ? 1 : 0)
    }

    private var row: some View {
        HStack(spacing: 8) {
            Button {
                host.end()
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
            }
            .tint(.primary)
            .accessibilityLabel("Close Browser")
            Text(host.bar.title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Browser, \(host.bar.title)")
                .accessibilityHint("Opens the browser.")
                .accessibilityAddTraits(.isButton)
            if host.bar.isLoading {
                ProgressView()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .contentShape(Rectangle())
        .onTapGesture { host.expand() }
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
        // The host dismisses the sheet, so the bar can rise as it goes.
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
