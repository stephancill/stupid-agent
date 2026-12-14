// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import PiTools
import StupidAgentCore
import StupidAgentNative
import SwiftUI
import UIKit

/// Shows saved views (`views/<name>.js`): runs the script in the NativeScript runtime and presents the controller it
/// returns in a sheet over whatever is on screen, the chat or Settings. Presented with UIKit rather than a SwiftUI
/// sheet, because a SwiftUI sheet can't appear over another one. When the sheet goes away the script is told, so its
/// timers stop.
@MainActor
final class ViewHost: NSObject, ViewPresenter, UIAdaptivePresentationControllerDelegate {
    private let runtime: NativeScriptRuntime
    private let workspace: Workspace
    /// The view on screen, the script run that built it, its name and the Close button the host added.
    private var presented: (navigation: UINavigationController, id: String, name: String, close: UIBarButtonItem)?
    /// Reads and operates the view on screen for the agent's `use_view`.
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

    /// For the agent's `show_view`: the result says whether it worked, with the script's log.
    func show(name: String, source: String) async throws -> ScriptRun {
        _ = runtime.takeLogs()
        let view = try await runtime.makeView(source: source, name: name, timeout: .seconds(30))
        guard let controller = view.controller else { return view.run }
        present(controller, id: view.id, name: name)
        return view.run
    }

    /// For the agent's `use_view`: acts on the view on screen, lets it settle, and reads it again.
    func perform(_ action: ViewAction) async throws -> ViewResult {
        guard let current = presented, current.navigation.viewIfLoaded?.window != nil || current.navigation.isBeingPresented else {
            throw AssistantError("No view is open: the user closed it, or none was shown. Show one with \(showViewToolName).")
        }
        // Wait out the sheet's animation, so the snapshot and screenshot see the view in place.
        for _ in 0..<20 where current.navigation.isBeingPresented || current.navigation.viewIfLoaded?.window == nil {
            try await Task.sleep(for: .milliseconds(50))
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
            dismissCurrent()
            return ViewResult(name: current.name, note: "Closed the view.", logs: runtime.takeLogs())
        }
        if action != .snapshot && action != .screenshot { try await Task.sleep(for: Self.settle) }
        // A handler may have closed the view.
        guard let after = presented, after.id == current.id else {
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
                    case let .text(block): block.text
                    case let .image(image): "[image \(image.data.count) base64 characters]"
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
                let run = try await show(name: name, source: source)
                if !run.ok { showError(Self.message(from: run)) }
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    private func present(_ controller: UIViewController, id: String, name: String) {
        dismissCurrent()
        let navigation = UINavigationController(rootViewController: controller)
        navigation.navigationBar.prefersLargeTitles = false
        let done = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.dismissCurrent() })
        if controller.navigationItem.rightBarButtonItem == nil {
            controller.navigationItem.rightBarButtonItem = done
        } else {
            controller.navigationItem.leftBarButtonItem = done
        }
        navigation.presentationController?.delegate = self
        presented = (navigation, id, name, done)
        Self.topController()?.present(navigation, animated: true)
    }

    private func dismissCurrent() {
        guard let current = presented else { return }
        presented = nil
        inspector.reset()
        current.navigation.dismiss(animated: true)
        runtime.closeView(id: current.id)
    }

    nonisolated func presentationControllerDidDismiss(_: UIPresentationController) {
        MainActor.assumeIsolated {
            guard let current = presented else { return }
            presented = nil
            inspector.reset()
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
