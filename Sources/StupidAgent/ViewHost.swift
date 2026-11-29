// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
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
    /// The view on screen and the script run that built it.
    private var presented: (navigation: UINavigationController, id: String)?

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
        let view = try await runtime.makeView(source: source, name: name, timeout: .seconds(30))
        guard let controller = view.controller else { return view.run }
        present(controller, id: view.id)
        return view.run
    }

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

    private func present(_ controller: UIViewController, id: String) {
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
        presented = (navigation, id)
        Self.topController()?.present(navigation, animated: true)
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

/// The saved views, for Settings: tap to open one, swipe to delete it with its data.
struct ViewsListView: View {
    @Environment(AppModel.self) private var app
    @State private var views: [SavedView] = []
    @State private var deleting: SavedView?
    @State private var error: String?

    var body: some View {
        List {
            if views.isEmpty {
                Text("No views yet. Ask the agent to build one, such as a habit tracker or a timer.")
                    .foregroundStyle(.secondary)
            }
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
