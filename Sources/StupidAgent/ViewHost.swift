// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import StupidAgentNative
import SwiftUI
import UIKit

/// Shows saved views (`views/<name>.js`): runs the script in the NativeScript runtime and presents the controller it
/// returns. The user's views open in a sheet over whatever is on screen, the chat or Settings, presented with UIKit
/// rather than a SwiftUI sheet, because a SwiftUI sheet can't appear over another one. The agent's open out of the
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

    /// From a chat card or the Views list: a failure shows in an alert.
    func open(name: String) {
        Task {
            do {
                let source = try SavedView.source(name: name, workspace: workspace)
                _ = runtime.takeLogs()
                let view = try await runtime.makeView(source: source, name: name, timeout: .seconds(30))
                guard let controller = view.controller else { return showError(Self.message(from: view.run)) }
                present(controller, id: view.id, name: name)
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

/// The saved views, for Settings: tap to open one, swipe to delete it with its data.
struct ViewsListView: View {
    @Environment(AppModel.self) private var app
    @State private var views: [SavedView] = []
    @State private var deleting: SavedView?
    @State private var error: String?

    var body: some View {
        List {
            ForEach(views) { view in
                Button {
                    app.viewHost.open(name: view.name)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(view.title).foregroundStyle(.primary)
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
