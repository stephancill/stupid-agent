// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Observation
import OSLog
import PiTools
import StupidAgentCore
import StupidAgentWidgetScripts
import SwiftUI
import WidgetKit

private let log = Logger(subsystem: "net.stupidtech.StupidAgent", category: "widgets")

/// Runs widgets for the agent's preview_widget and Settings → Widgets, and keeps the Home Screen's copy of
/// `widgets/` current.
@MainActor @Observable
final class WidgetHost: WidgetPreviewer {
    @ObservationIgnored let workspace: Workspace
    /// Why the last copy to the widget extension failed, shown in Settings → Widgets.
    private(set) var syncError: String?

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    /// Copies `widgets/` to the App Group and reloads the Home Screen's widgets when anything changed: when the app
    /// comes and goes (the agent or the Files app may have changed one) and before every preview.
    func sync() {
        do {
            guard let destination = WidgetScriptStorage.scriptsDirectory else {
                throw WidgetScriptError("The App Group \(WidgetScriptStorage.appGroupID) isn't available; check the entitlements.")
            }
            if try WidgetMirror.sync(workspace: workspace, to: destination) {
                WidgetCenter.shared.reloadAllTimelines()
            }
            syncError = nil
        } catch {
            log.error("couldn't copy widgets: \(error.localizedDescription, privacy: .public)")
            syncError = error.localizedDescription
        }
    }

    func preview(name: String, source: String, family: String) async -> WidgetPreview {
        sync()
        if let syncError {
            return WidgetPreview(logs: [], error: "Couldn't update the Home Screen's widgets: \(syncError)")
        }
        let script = WidgetScript(name: name, title: SavedWidget.title(name: name, source: source), source: source)
        let run = await ScriptWidgetRunner.run(script: script, family: family)
        guard let snapshot = run.snapshot else {
            return WidgetPreview(logs: run.logs, error: run.error ?? "The widget didn't show anything.")
        }
        return WidgetPreview(logs: run.logs, outline: snapshot.outline, image: Self.image(of: snapshot, family: family))
    }

    /// A widget's size on the Home Screen, in points, for a 6.1-inch iPhone.
    static func size(of family: String) -> CGSize {
        switch family {
        case "small": CGSize(width: 158, height: 158)
        case "large": CGSize(width: 338, height: 354)
        default: CGSize(width: 338, height: 158)
        }
    }

    /// The widget as it looks on the Home Screen, as a PNG.
    static func image(of snapshot: ScriptWidgetSnapshot, family: String) -> Data? {
        let renderer = ImageRenderer(content: WidgetFrame(snapshot: snapshot, family: family))
        renderer.scale = 2
        return renderer.uiImage?.pngData()
    }
}

/// A widget at its Home Screen size and shape.
struct WidgetFrame: View {
    let snapshot: ScriptWidgetSnapshot
    let family: String

    var body: some View {
        let size = WidgetHost.size(of: family)
        ScriptWidgetSnapshotView(snapshot: snapshot)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// The widgets, for Settings: tap one to see it, swipe to delete it.
struct WidgetsListView: View {
    @Environment(AppModel.self) private var app
    @State private var widgets: [SavedWidget] = []
    @State private var deleting: SavedWidget?
    @State private var error: String?

    var body: some View {
        List {
            if !widgets.isEmpty {
            Section {
                ForEach(widgets) { widget in
                    NavigationLink {
                        WidgetDetailView(widget: widget)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(widget.title)
                            Text(SavedWidget.path(for: widget.name)).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { deleting = widget }
                    }
                }
            } footer: {
                if let syncError = app.widgetHost.syncError {
                    Text("Couldn't update your Home Screen: \(syncError)")
                } else {
                    Text("To add one to your Home Screen, touch and hold it, tap Edit, then Add Widget, and choose stupid agent. Touch and hold the widget and tap Edit Widget to pick which one it shows.")
                }
            }
            }
        }
        .navigationTitle("Widgets")
        .overlay {
            if widgets.isEmpty {
                ContentUnavailableView(
                    "No Widgets", systemImage: "square.grid.2x2",
                    description: Text("Ask the agent in a chat to make one, such as the weather or a countdown."))
            }
        }
        .onAppear { reload() }
        .refreshable { reload() }
        .alert(
            "Delete \(deleting?.title ?? "")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Delete", role: .destructive) {
                guard let widget = deleting else { return }
                do {
                    try SavedWidget.delete(name: widget.name, workspace: app.workspace)
                } catch {
                    self.error = error.localizedDescription
                }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It's removed from your Home Screen too.")
        }
        .alert("Couldn't Delete", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() {
        app.widgetHost.sync()
        widgets = SavedWidget.list(workspace: app.workspace)
    }
}

/// One widget at each size, with what it logged.
struct WidgetDetailView: View {
    @Environment(AppModel.self) private var app
    let widget: SavedWidget
    @State private var family = "medium"
    @State private var run: WidgetScriptRun?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Picker("Size", selection: $family) {
                    Text("Small").tag("small")
                    Text("Medium").tag("medium")
                    Text("Large").tag("large")
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                Group {
                    if let snapshot = run?.snapshot {
                        WidgetFrame(snapshot: snapshot, family: family)
                    } else if let message = error ?? run?.error {
                        Text(message).foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, minHeight: WidgetHost.size(of: family).height)
                .listRowBackground(Color.clear)
            }
            if let logs = run?.logs, !logs.isEmpty {
                Section("Log") {
                    ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.subheadline).textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle(widget.title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: family) { await load() }
    }

    private func load() async {
        run = nil
        error = nil
        do {
            let source = try SavedWidget.source(name: widget.name, workspace: app.workspace)
            let script = WidgetScript(name: widget.name, title: widget.title, source: source)
            run = await ScriptWidgetRunner.run(script: script, family: family)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
#endif
