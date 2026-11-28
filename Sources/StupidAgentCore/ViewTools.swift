import Foundation
import PiAgent
import PiAI
import PiTools

/// Builds and shows a saved view: runs `views/<name>.js` in the script runtime, which returns a UIKit view controller,
/// and presents it over the app. The app implements it (`ViewHost`); tests use a fake.
public protocol ViewPresenter: Sendable {
    /// Runs `source` (the file's contents) and shows the result. Returns once the view is on screen, or throws when
    /// the script failed; the run's log and error say why, for the agent to fix.
    @MainActor func show(name: String, source: String) async throws -> ScriptRun
}

/// The name of the tool that shows a saved view.
public let showViewToolName = "show_view"

/// A saved view: `views/<name>.js` in the workspace. Its optional first line, `// view: <title>`, names it in the
/// Views list.
public struct SavedView: Identifiable, Sendable, Equatable {
    public var name: String
    public var title: String
    public var id: String { name }

    public static let titlePrefix = "// view:"

    /// View names, like saved tool names: lowercase letters, digits and underscores, starting with a letter.
    public static func isValidName(_ name: String) -> Bool {
        name.range(of: "^[a-z][a-z0-9_]{0,63}$", options: .regularExpression) != nil
    }

    /// The path of a view's script, relative to the workspace.
    public static func path(for name: String) -> String {
        "\(AgentFiles.viewsDirectory)/\(name).js"
    }

    /// The path of the data a view keeps with `ui.load` and `ui.save`, relative to the workspace.
    public static func dataPath(for name: String) -> String {
        "\(AgentFiles.viewDataDirectory)/\(name).json"
    }

    /// The title from the first line, else the name with spaces.
    public static func title(name: String, source: String) -> String {
        let first = source.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        if first.hasPrefix(titlePrefix) {
            let title = first.dropFirst(titlePrefix.count).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { return title }
        }
        return name.replacingOccurrences(of: "_", with: " ")
    }

    /// The saved views, sorted by title.
    public static func list(workspace: Workspace) -> [SavedView] {
        guard
            let directory = try? workspace.resolve(AgentFiles.viewsDirectory),
            let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        return files.filter { $0.hasSuffix(".js") }.compactMap { file -> SavedView? in
            let name = String(file.dropLast(3))
            guard isValidName(name) else { return nil }
            let source = (try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)) ?? ""
            return SavedView(name: name, title: title(name: name, source: source))
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// A view's script, or why it can't be shown.
    public static func source(name: String, workspace: Workspace) throws -> String {
        guard isValidName(name) else {
            throw WorkspaceError("\(name) isn't a view name: lowercase letters, digits and underscores, starting with a letter")
        }
        let url = try workspace.resolve(path(for: name))
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError("\(path(for: name)) doesn't exist; write it first")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Deletes a view and its data.
    public static func delete(name: String, workspace: Workspace) throws {
        for relative in [path(for: name), dataPath(for: name)] {
            let url = try workspace.resolve(relative)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}

/// `show_view`: shows `views/<name>.js` to the user. The script was approved when it was saved, since changes under
/// `views/` always ask, so showing it doesn't.
public func showViewTool(workspace: Workspace, presenter: any ViewPresenter) -> AgentTool {
    AgentTool(
        name: showViewToolName,
        label: "Show View",
        description: showViewDescription,
        parameters: ["type": "object", "properties": [
            "name": ["type": "string", "description": "The view's name: views/<name>.js"],
        ], "required": ["name"]]
    ) { _, arguments, _ in
        let name = arguments["name"]?.stringValue ?? ""
        let source = try SavedView.source(name: name, workspace: workspace)
        let run = try await presenter.show(name: name, source: source)
        var sections: [String] = []
        if !run.logs.isEmpty { sections.append("Log:\n" + run.logs.joined(separator: "\n")) }
        if run.ok {
            sections.append("Showing \(SavedView.path(for: name)). The user sees it now and can open it again from the chat or Settings → Views.")
        } else {
            sections.append("Error: " + run.json)
        }
        let (text, truncated) = truncateForModel(sections.joined(separator: "\n\n"))
        return AgentToolResult(text: truncated ? text + "\n\n[Output truncated.]" : text, isError: !run.ok)
    }
}

/// The tool's description: how to write a view, the `ui` helpers and an example.
let showViewDescription = """
    Show a native view to the user: an interactive screen built with UIKit that the user keeps and can open again. \
    Write the script to views/<name>.js first (lowercase, digits, underscores; saving asks the user), then call this \
    with its name. After you change the file, call this again to show the new version. If the script fails, the error \
    comes back: fix the file and show it again.

    The script runs like the ios tool's code (NativeScript, the whole iOS SDK, host.log, host.workspace) as the body \
    of an async function, and returns the view: return ui.screen(title, children). The first line may be \
    // view: <title>, which names it in the user's list. Build it with ui; drop to raw UIKit (any view can be a \
    child) only for what ui lacks. Handlers run whenever the user acts, so change views in them directly \
    (label.text = ...). Keep everything in the script: there is no shared state between views.

    ui:
    - ui.screen(title, children, {spacing}) → the view controller to return; children scroll in a column on the grouped background
    - ui.vstack(children, {spacing, align: "fill"|"leading"|"center"|"trailing"}), ui.hstack(children, {spacing, align: "center"|"top"|"bottom"|"fill"})
    - ui.card(children, {spacing}): a rounded group on the background, for related controls
    - ui.label(text, {style: "largeTitle"|"title"|"title2"|"title3"|"headline"|"body"|"callout"|"subheadline"|"footnote"|"caption", color, align: "center"|"right", lines, monospacedDigits})
    - ui.image(symbolName, {size, color}): an SF Symbol
    - ui.button(title, onTap, {style: "filled"|"tinted"|"gray"|"plain", size: "large"|"medium"|"small", image, color}); ui.setTitle(button, title)
    - ui.toggle(isOn, onChange), ui.slider(value, {min, max, onChange}), ui.stepper(value, {min, max, step, onChange}), ui.picker(options, selectedIndex, onChange) (segmented)
    - ui.field(placeholder, {text, onChange, onSubmit, keyboard: "number"|"decimal"|"email"|"url"}); read field.text
    - ui.list(sections) → {view, update(sections)}: grouped rows. A section is {title, rows}; a row is {title, subtitle, detail, image, color, accessory: "chevron"|"check", onTap}. Put list.view in children and call list.update(...) to redraw
    - ui.spacer(height): fixed space, or flexible in an hstack without a height; ui.divider()
    - ui.timer(seconds, fn, {repeats = true}) → {stop()}: stops when the view closes; ui.onClose(fn)
    - ui.alert(title, message); await ui.confirm(title, message, actionTitle) → true or false
    - await ui.load(fallback) and await ui.save(value): JSON the view keeps between openings
    - await ui.tool(name, args): run a tool saved in tools/ and get its result
    - ui.color(name): label, secondary, tertiary, tint, red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray, or #RRGGBB
    - ui.keep(object): keep a native object (a delegate, a manager) alive until the view closes
    - ui.vc: the view controller, once ui.screen made it

    Colors in options take the same names. Use system styles rather than fixed sizes, and no monospaced fonts.

    Example, views/counter.js:
    // view: Counter
    let state = await ui.load({ count: 0 });
    const value = ui.label(String(state.count), { style: "largeTitle", align: "center", monospacedDigits: true });
    const change = async (by) => {
      state.count += by;
      value.text = String(state.count);
      await ui.save(state);
    };
    return ui.screen("Counter", [
      ui.card([
        value,
        ui.hstack([
          ui.button("−", () => change(-1), { style: "gray", size: "large" }),
          ui.button("+", () => change(1), { style: "filled", size: "large" }),
        ], { spacing: 12, align: "fill" }),
      ]),
      ui.button("Reset", async () => {
        if (await ui.confirm("Reset the count?", "It goes back to zero.", "Reset")) change(-state.count);
      }, { style: "plain", color: "red" }),
    ]);
    """
