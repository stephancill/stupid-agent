// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import Observation
import StupidAgentCore
import SwiftUI
import UIKit
import WebKit

/// The in-app browser the agent drives (`browser` tool): one `WKWebView` for the app's life, with the default website
/// data store so logins persist. While the agent uses it, it shows in a sheet that stops at half height without
/// dimming the chat, so the user sees both and can step in, such as to sign in.
///
/// Closing the sheet (its button or a swipe down) minimizes the browser, as Telegram does its in-app browser: a bar at
/// the bottom of the app shows the page and stays across screens; the page keeps running, and the agent keeps using it
/// without bringing the sheet back. Tapping the bar opens the sheet again; its × ends the session (the page stops,
/// logins stay), and the agent's next action opens the sheet again.
///
/// Page scripts run in their own content world (`BrowserScripts`); `evaluate` runs in the page's.
@MainActor
final class BrowserHost: NSObject, BrowserDriver, WKNavigationDelegate, WKUIDelegate, UIAdaptivePresentationControllerDelegate {
    private let world = WKContentWorld.world(name: "stupidagent")
    private lazy var webView: WKWebView = makeWebView()
    private var navigation: UINavigationController?
    /// The user minimized the browser: actions run without the sheet, and the bar shows instead.
    private var minimized = false
    /// What the minimized bar shows; the app's root view draws it (`BrowserBarView`).
    let bar = BrowserBarState()
    private var barObservations: [NSKeyValueObservation] = []
    /// Why the last load failed, reported with the next result.
    private var loadError: String?

    func perform(_ action: BrowserAction) async throws -> BrowserResult {
        if !minimized { show() }
        var note: String?
        switch action {
        case let .open(url):
            loadError = nil
            webView.load(URLRequest(url: url))
            try await settle(navigating: true)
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
        if let error = loadError {
            note = [note, "The page didn't load: \(error)"].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")
        }
        return try await result(note: note, snapshot: true)
    }

    #if targetEnvironment(simulator)
    /// Simulator test hook: `stupidagent://browser-test?args=<JSON tool arguments>` runs the browser tool as the
    /// agent would and writes what the model would see to `browser-test.txt` in the workspace. Device builds don't
    /// have it.
    func runTestLink(_ url: URL, workspace: Workspace) {
        guard url.scheme == "stupidagent", url.host() == "browser-test",
              let json = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "args" })?.value,
              let arguments = try? JSONDecoder().decode(JSONObject.self, from: Data(json.utf8)) else { return }
        let output = workspace.root.appendingPathComponent("browser-test.txt")
        Task {
            var text: String
            do {
                let result = try await browserTool(driver: self, acceptsImages: true).execute("test", arguments) { _ in }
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

    // MARK: Pages

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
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
        BrowserResult(
            url: webView.url?.absoluteString ?? "about:blank",
            title: webView.title ?? "",
            snapshot: snapshot && webView.url != nil ? try await call("return __sa.snapshot();", [:]) : nil,
            note: note,
            image: image)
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

    // MARK: Sheet

    /// Shows the browser if it isn't showing; does nothing while the app is in the background.
    private func show() {
        if let navigation, navigation.presentingViewController != nil { return }
        guard UIApplication.shared.applicationState != .background, let top = ViewHost.topController() else { return }
        let controller = BrowserViewController(webView: webView) { [weak self] in self?.minimize() }
        let navigation = UINavigationController(rootViewController: controller)
        navigation.presentationController?.delegate = self
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.largestUndimmedDetentIdentifier = .medium
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        self.navigation = navigation
        // The chat's keyboard would cover the half-height sheet: put it away first.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        top.present(navigation, animated: true)
    }

    /// A swipe down minimizes, as the sheet's button does.
    func presentationControllerDidDismiss(_: UIPresentationController) {
        minimize()
    }

    // MARK: Minimized

    /// Hides the sheet and shows the bar, while a page is open.
    private func minimize() {
        navigation = nil
        guard webView.url.map({ $0.absoluteString != "about:blank" }) == true else { return }
        minimized = true
        showBar()
    }

    /// Opens the sheet again from the bar.
    func expand() {
        minimized = false
        hideBar()
        show()
    }

    /// The bar's ×: the page stops and the bar goes; cookies and logins stay.
    func end() {
        minimized = false
        hideBar()
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    private func showBar() {
        barObservations = [
            webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshBar() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshBar() } },
            webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.refreshBar() } },
        ]
        refreshBar()
        bar.isShown = true
    }

    private func hideBar() {
        bar.isShown = false
        barObservations = []
    }

    private func refreshBar() {
        bar.title = webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? webView.url?.host() ?? "Browser"
        bar.isLoading = webView.isLoading
    }

    // MARK: WKNavigationDelegate, WKUIDelegate

    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { loadError = error.localizedDescription }
    }

    func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { loadError = error.localizedDescription }
    }

    func webView(_: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
        loadError = nil
    }

    /// Links that open a new window load in the one tab.
    func webView(_ webView: WKWebView, createWebViewWith _: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures _: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    func webView(_: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame _: WKFrameInfo) async {
        await present(alert: message, cancellable: false)
    }

    func webView(_: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame _: WKFrameInfo) async -> Bool {
        await present(alert: message, cancellable: true)
    }

    /// A page's alert or confirm, for the user to answer.
    private func present(alert message: String, cancellable: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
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
}

/// The minimized browser, as Telegram shows its in-app browser: the page's title with a × that ends the session, at
/// the bottom of the app over every screen. Tapping it opens the browser again. The app's root view places it with
/// `safeAreaInset`, so the screens above it, the chat's composer included, end where it starts.
struct BrowserBarView: View {
    let host: BrowserHost
    static let height: CGFloat = 52

    var body: some View {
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
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20)
                .fill(.bar)
                .ignoresSafeArea(edges: .bottom)
        }
    }
}

/// The browser sheet: the page under a bar with its title, back, forward and a button that minimizes it.
private final class BrowserViewController: UIViewController {
    private let webView: WKWebView
    private let progress = UIProgressView(progressViewStyle: .bar)
    private var observations: [NSKeyValueObservation] = []
    private var back: UIBarButtonItem?
    private var forward: UIBarButtonItem?
    private let onMinimize: () -> Void

    init(webView: WKWebView, onMinimize: @escaping () -> Void) {
        self.webView = webView
        self.onMinimize = onMinimize
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        webView.removeFromSuperview()
        for subview in [webView, progress] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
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
            self?.dismiss(animated: true) { self?.onMinimize() }
        })
        minimize.accessibilityLabel = "Minimize"
        navigationItem.rightBarButtonItem = minimize
        observations = [
            webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.estimatedProgress) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            webView.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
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
