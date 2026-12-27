// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import StupidAgentNative
import SwiftUI
import UIKit

/// Shows saved views (`views/<name>.js`): runs the script in the NativeScript runtime and presents the controller it
/// returns. From a chat card or a link they open in a sheet over whatever is on screen, presented with UIKit rather than
/// a SwiftUI sheet, because a SwiftUI sheet can't appear over another one; lists of views push a `SavedViewScreen`
/// instead. The agent's open out of the
/// user's sight, in a window behind the app's, where `use_view` tries them. When a view goes away the script is told,
/// so its timers stop.
@MainActor
final class ViewHost: NSObject, ViewPresenter, UIAdaptivePresentationControllerDelegate {
    /// A shown view: its navigation controller, the script run that built it, its name and the Close button the host
    /// added.
    private struct OpenView {
        let navigation: UINavigationController
        let id: String
        let name: String
        let close: UIBarButtonItem
    }

    private let runtime: NativeScriptRuntime
    private let workspace: Workspace
    /// The view the user opened, in a sheet.
    private var presented: OpenView?
    /// The view the agent opened, and the hidden window it's in.
    private var trial: (view: OpenView, window: UIWindow)?
    /// Reads and operates the agent's view for `use_view`.
    private let inspector = ViewInspector()
    /// How long an action's effects take to show: handlers that await, and alerts animating in.
    private static let settle: Duration = .milliseconds(400)

    /// The link a chat card opens: `stupidagent://view/<name>`.
    static func link(for name: String) -> URL? {
        URL(string: "stupidagent://view/\(name)")
    }

    /// The view a link names, if it's a view link.
    static func viewName(in url: URL) -> String? {
        guard url.scheme == "stupidagent", url.host() == "view" else { return nil }
        let name = url.lastPathComponent
        return SavedView.isValidName(name) ? name : nil
    }

    init(runtime: NativeScriptRuntime, workspace: Workspace) {
        self.runtime = runtime
        self.workspace = workspace
    }

    /// For the agent's `show_view`: opens the view behind the app, at the size of the screen. The result says whether
    /// it worked, with the script's log.
    func show(name: String, source: String) async throws -> ScriptRun {
        _ = runtime.takeLogs()
        let view = try await runtime.makeView(source: source, name: name, timeout: .seconds(30))
        guard let controller = view.controller else { return view.run }
        closeTrial()
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            runtime.closeView(id: view.id)
            throw AssistantError("The app has no window to open the view in.")
        }
        let (navigation, close) = Self.navigation(for: controller) { [weak self] in self?.closeTrial() }
        let window = TrialWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
        trial = (OpenView(navigation: navigation, id: view.id, name: name, close: close), window)
        return view.run
    }

    /// No agent run is going any more: the agent's view closes, so its timers stop.
    func agentFinished() {
        closeTrial()
    }

    private func closeTrial() {
        guard let current = trial else { return }
        trial = nil
        inspector.reset()
        current.window.isHidden = true
        current.window.rootViewController = nil
        runtime.closeView(id: current.view.id)
    }

    /// For the agent's `use_view`: acts on the agent's view, lets it settle, and reads it again.
    func perform(_ action: ViewAction) async throws -> ViewResult {
        guard let current = trial?.view else {
            throw AssistantError("No view is open: none was opened, or it closed when your last turn ended. Open one with \(showViewToolName).")
        }
        let root = current.navigation.view!
        var note: String?
        switch action {
        case .snapshot, .screenshot:
            break
        case let .tap(ref):
            try await inspector.tap(ref: ref)
        case let .type(ref, text, submit):
            try inspector.type(ref: ref, text: text, submit: submit)
        case let .set(ref, value):
            try inspector.set(ref: ref, value: value)
        case let .scroll(direction):
            try inspector.scroll(direction, in: current.navigation.topViewController?.view ?? root)
        case let .scrollTo(ref):
            try inspector.scrollTo(ref: ref)
        case let .wait(seconds):
            try await Task.sleep(for: .seconds(seconds))
            note = "Waited \(seconds.formatted()) s."
        case .close:
            closeTrial()
            return ViewResult(name: current.name, note: "Closed the view.", logs: runtime.takeLogs())
        }
        if action != .snapshot && action != .screenshot { try await Task.sleep(for: Self.settle) }
        // A handler may have closed the view.
        guard let after = trial?.view, after.id == current.id else {
            return ViewResult(name: current.name, note: "The view closed.", logs: runtime.takeLogs())
        }
        let snapshot = inspector.snapshot(of: after.navigation, skipping: after.close)
        let image = action == .screenshot ? try ViewInspector.screenshot(of: root) : nil
        return ViewResult(name: current.name, snapshot: snapshot, note: note, logs: runtime.takeLogs(), image: image)
    }

    #if targetEnvironment(simulator)
    /// For trying the view tools in a simulator without a model: `stupidagent://view-test?tool=show_view&args=<JSON>`
    /// (or `tool=use_view`) runs the tool as the agent would and writes its result to `view-test.txt` in the
    /// workspace. Simulator builds only.
    func runTestLink(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard url.scheme == "stupidagent", url.host() == "view-test",
              let json = items.first(where: { $0.name == "args" })?.value,
              let arguments = try? JSONDecoder().decode(JSONObject.self, from: Data(json.utf8)) else { return }
        let tool = items.first(where: { $0.name == "tool" })?.value == showViewToolName
            ? showViewTool(workspace: workspace, presenter: self)
            : useViewTool(presenter: self, acceptsImages: true)
        let output = workspace.root.appendingPathComponent("view-test.txt")
        Task {
            var text: String
            do {
                let result = try await tool.execute("test", arguments) { _ in }
                text = result.content.map { content -> String in
                    switch content {
                    case let .text(block): return block.text
                    case let .image(image):
                        // Beside the text, to look at.
                        Data(base64Encoded: image.data).map { try? $0.write(to: workspace.root.appendingPathComponent("view-test.jpg")) }
                        return "[image \(image.data.count) base64 characters, in view-test.jpg]"
                    }
                }.joined(separator: "\n")
                if result.isError { text = "Tool error: " + text }
            } catch {
                text = "Error: \(error.localizedDescription)"
            }
            try? Data(text.utf8).write(to: output)
        }
    }
    #endif

    /// Runs a saved view's script for the user: the controller it returned and the id to close it with.
    private func build(name: String) async throws -> (controller: UIViewController, id: String) {
        let source = try SavedView.source(name: name, workspace: workspace)
        _ = runtime.takeLogs()
        let view = try await runtime.makeView(source: source, name: name, timeout: .seconds(30))
        guard let controller = view.controller else {
            runtime.closeView(id: view.id)
            throw AssistantError(Self.message(from: view.run))
        }
        return (controller, view.id)
    }

    /// For a `SavedViewScreen`: the view in a navigation controller of its own, so the title and buttons the script
    /// sets and the screens it pushes work, with a button that goes back in the app.
    fileprivate func makePushed(name: String, back: @escaping () -> Void) async throws -> PushedView {
        let (controller, id) = try await build(name: name)
        let navigation = UINavigationController(rootViewController: controller)
        navigation.navigationBar.prefersLargeTitles = false
        let button = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"), primaryAction: UIAction { _ in back() })
        button.accessibilityLabel = "Back"
        controller.navigationItem.leftBarButtonItems = [button] + (controller.navigationItem.leftBarButtonItems ?? [])
        return PushedView(navigation: navigation) { [runtime] in runtime.closeView(id: id) }
    }

    /// From a chat card or a link: a failure shows in an alert.
    func open(name: String) {
        Task {
            do {
                let (controller, id) = try await build(name: name)
                present(controller, id: id, name: name)
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    private func present(_ controller: UIViewController, id: String, name: String) {
        dismissCurrent()
        let (navigation, close) = Self.navigation(for: controller) { [weak self] in self?.dismissCurrent() }
        navigation.presentationController?.delegate = self
        presented = OpenView(navigation: navigation, id: id, name: name, close: close)
        Self.topController()?.present(navigation, animated: true)
    }

    /// The view in a navigation controller with a Close button, on the right unless the view put its own there.
    private static func navigation(for controller: UIViewController, close: @escaping () -> Void) -> (UINavigationController, UIBarButtonItem) {
        let navigation = UINavigationController(rootViewController: controller)
        navigation.navigationBar.prefersLargeTitles = false
        let done = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { _ in close() })
        if controller.navigationItem.rightBarButtonItem == nil {
            controller.navigationItem.rightBarButtonItem = done
        } else {
            controller.navigationItem.leftBarButtonItem = done
        }
        return (navigation, done)
    }

    private func dismissCurrent() {
        guard let current = presented else { return }
        presented = nil
        current.navigation.dismiss(animated: true)
        runtime.closeView(id: current.id)
    }

    nonisolated func presentationControllerDidDismiss(_: UIPresentationController) {
        MainActor.assumeIsolated {
            guard let current = presented else { return }
            presented = nil
            runtime.closeView(id: current.id)
        }
    }

    private func showError(_ message: String) {
        let alert = UIAlertController(title: "Couldn't Open the View", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        Self.topController()?.present(alert, animated: true)
    }

    private static func message(from run: ScriptRun) -> String {
        let data = Data(run.json.utf8)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let message = object["message"] as? String {
            return message
        }
        return run.json
    }

    /// The controller on top of the key window, which presents sheets: views and the browser.
    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }
}

/// The window the agent's views open in, and the pages of a browser that isn't showing, behind the app's. It never becomes key, so a field the agent types in (or a
/// view that focuses one itself) doesn't bring up the keyboard over the app.
final class TrialWindow: UIWindow {
    override var canBecomeKey: Bool { false }
}

/// A saved view running in a pushed screen.
@MainActor
private final class PushedView {
    let navigation: UINavigationController
    private let onClose: () -> Void

    init(navigation: UINavigationController, onClose: @escaping () -> Void) {
        self.navigation = navigation
        self.onClose = onClose
    }

    /// Stops the script's timers and runs its close handlers.
    func close() { onClose() }
}

/// A saved view as a screen in the app's navigation, for lists of views. The view runs until the screen is popped.
struct SavedViewScreen: View {
    let view: SavedView
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var pushed: PushedView?
    @State private var error: String?

    var body: some View {
        Group {
            if let pushed {
                PushedViewController(pushed: pushed).ignoresSafeArea()
            } else if let error {
                ContentUnavailableView("Couldn't Open the View", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(view.title)
        .navigationBarTitleDisplayMode(.inline)
        // The view's own bar takes its place.
        .toolbar(pushed == nil ? .automatic : .hidden, for: .navigationBar)
        .task {
            guard pushed == nil, error == nil else { return }
            do {
                let built = try await app.viewHost.makePushed(name: view.name) { dismiss() }
                // Popped while the script ran.
                if Task.isCancelled { built.close() } else { pushed = built }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct PushedViewController: UIViewControllerRepresentable {
    let pushed: PushedView

    // `Context` alone is swift pi's.
    typealias ViewContext = UIViewControllerRepresentableContext<Self>

    func makeCoordinator() -> PushedView { pushed }
    func makeUIViewController(context _: ViewContext) -> PushedViewContainer { PushedViewContainer(content: pushed.navigation) }
    func updateUIViewController(_: PushedViewContainer, context _: ViewContext) {}

    /// The screen was popped. Not `onDisappear`, which also runs when the view presents something over itself.
    static func dismantleUIViewController(_: PushedViewContainer, coordinator: PushedView) { coordinator.close() }
}

/// Holds a pushed view's navigation controller, and keeps the app's swipe back working: UIKit's delegate for those
/// gestures refuses them while the app's navigation bar is hidden, so a `BackSwipeDelegate` answers while this is on
/// screen.
private final class PushedViewContainer: UIViewController {
    private let content: UINavigationController
    private var swipes: [(gesture: UIGestureRecognizer, delegate: BackSwipeDelegate)] = []

    init(content: UINavigationController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(content)
        content.view.frame = view.bounds
        content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(content.view)
        content.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard swipes.isEmpty, let navigation = navigationController else { return }
        var gestures = [navigation.interactivePopGestureRecognizer]
        if #available(iOS 26.0, *) { gestures.append(navigation.interactiveContentPopGestureRecognizer) }
        swipes = gestures.compactMap(\.self).map { gesture in
            let delegate = BackSwipeDelegate(system: gesture.delegate, content: content)
            gesture.delegate = delegate
            return (gesture, delegate)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        for swipe in swipes where swipe.gesture.delegate === swipe.delegate {
            swipe.gesture.delegate = swipe.delegate.system
        }
        swipes = []
    }
}

/// Lets a swipe back begin whether or not the navigation bar is hidden. Nothing goes on to UIKit's delegate, which turns
/// the touches themselves away.
private final class BackSwipeDelegate: NSObject, UIGestureRecognizerDelegate {
    private(set) weak var system: (any UIGestureRecognizerDelegate)?
    private weak var content: UINavigationController?

    init(system: (any UIGestureRecognizerDelegate)?, content: UINavigationController) {
        self.system = system
        self.content = content
    }

    /// On a screen the view pushed itself, the swipe goes back within the view.
    func gestureRecognizerShouldBegin(_: UIGestureRecognizer) -> Bool {
        content?.viewControllers.count == 1
    }
}

/// The saved views, for Settings: tap to open one, swipe to delete it with its data.
struct ViewsListView: View {
    @Environment(AppModel.self) private var app
    @State private var views: [SavedView] = []
    @State private var deleting: SavedView?
    @State private var error: String?

    var body: some View {
        List {
            ForEach(views) { view in
                NavigationLink {
                    SavedViewScreen(view: view)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(view.title)
                        Text(SavedView.path(for: view.name)).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { deleting = view }
                }
            }
        }
        .navigationTitle("Views")
        .overlay {
            if views.isEmpty {
                ContentUnavailableView(
                    "No Views", systemImage: "rectangle.portrait.on.rectangle.portrait",
                    description: Text("Ask the agent in a chat to build one, such as a habit tracker or a timer."))
            }
        }
        .onAppear { reload() }
        .refreshable { reload() }
        .alert(
            "Delete \(deleting?.title ?? "")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Delete", role: .destructive) {
                guard let view = deleting else { return }
                do {
                    try SavedView.delete(name: view.name, workspace: app.workspace)
                } catch {
                    self.error = error.localizedDescription
                }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The view and the data it saved are deleted.")
        }
        .alert("Couldn't Delete", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() {
        views = SavedView.list(workspace: app.workspace)
    }
}
#endif
