import Foundation
import PiAgent
import PiAI
import PiTools

/// Builds a saved view for the agent to try: runs `views/<name>.js` in the script runtime, which returns a UIKit view
/// controller, and opens it out of the user's sight. The app implements it (`ViewHost`); tests use a fake.
public protocol ViewPresenter: Sendable {
    /// Runs `source` (the file's contents) and opens the result for the agent. Returns once the view is laid out, or
    /// throws when the script failed; the run's log and error say why, for the agent to fix.
    @MainActor func show(name: String, source: String) async throws -> ScriptRun

    /// Reads or operates the view the agent opened, to check what it built. Throws when no view is open.
    @MainActor func perform(_ action: ViewAction) async throws -> ViewResult
}

/// One thing the agent does in the view it opened, the way the user would.
public enum ViewAction: Sendable, Equatable {
    public enum ScrollDirection: String, Sendable { case up, down }

    case snapshot
    case tap(ref: Int)
    case type(ref: Int, text: String, submit: Bool)
    case set(ref: Int, value: ViewControlValue)
    case scroll(ScrollDirection)
    case scrollTo(ref: Int)
    case wait(seconds: Double)
    case screenshot
    case close
}

/// A value for a control: on or off for a switch, a number for a slider or stepper, an option's index or title for a
/// segmented picker.
public enum ViewControlValue: Sendable, Equatable {
    case bool(Bool)
    case number(Double)
    case text(String)
}

/// What the view shows after an action.
public struct ViewResult: Sendable, Equatable {
    /// The view's name: views/<name>.js.
    public var name: String
    /// The screen as numbered refs and text, when the action reads it.
    public var snapshot: String?
    /// What the action reported, such as why a wait ended.
    public var note: String?
    /// What the view's code logged since the last action, including errors from its handlers.
    public var logs: [String]
    /// A JPEG of the screen, for `screenshot`.
    public var image: Data?

    public init(name: String, snapshot: String? = nil, note: String? = nil, logs: [String] = [], image: Data? = nil) {
        self.name = name
        self.snapshot = snapshot
        self.note = note
        self.logs = logs
        self.image = image
    }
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

/// `show_view`: opens `views/<name>.js` for the agent to try; the user opens it from the chat. The script was reviewed when it was saved, like every change
/// under `views/`, so showing it isn't. A view that opens comes back as a snapshot, so the agent sees what it
/// built without another call.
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
            sections.append("Opened \(SavedView.path(for: name)) for you to try; the user doesn't see it. They open it from the chat or Settings → Views. Check it with \(useViewToolName).")
            // The view is up; what it looks like is part of the answer. A snapshot that fails doesn't fail the show.
            if let result = try? await presenter.perform(.snapshot) {
                if !result.logs.isEmpty { sections.append("Log:\n" + result.logs.joined(separator: "\n")) }
                if let snapshot = result.snapshot { sections.append(snapshot) }
            }
        } else {
            sections.append("Error: " + run.json)
        }
        let (text, truncated) = truncateForModel(sections.joined(separator: "\n\n"))
        return AgentToolResult(text: truncated ? text + "\n\n[Output truncated.]" : text, isError: !run.ok)
    }
}

/// The name of the tool that uses the view show_view opened.
public let useViewToolName = "use_view"

/// `use_view`: reads and operates the view show_view opened the way the user would, so the agent can check a view works:
/// tap its buttons, fill its fields, set its controls, answer its alerts, and see the result.
public func useViewTool(presenter: any ViewPresenter, acceptsImages: Bool) -> AgentTool {
    AgentTool(
        name: useViewToolName,
        label: "Use View",
        description: """
        Use the view show_view opened as the user would, to check that it works: after you build or change a view, \
        show it, then try what you built and fix what's wrong. This runs out of the user's sight; they open the view \
        from the chat.

        Every action returns a snapshot of the screen: text in order, with each control as [ref] role "name" and its \
        state, such as [3] button "Add" or [5] switch on or [7] textbox "Name" value="Milk". Alerts the view shows \
        come last, with their buttons. Act on controls by ref; refs come from the latest snapshot only. What the \
        view logged since the last action (host.log, and errors from its handlers) comes back too.

        Actions:
        - snapshot: read the screen again
        - tap {ref}: a button, a list row or an alert's button
        - type {ref, text, submit}: replace a field's text; submit presses return
        - set {ref, value}: a switch (true/false), slider or stepper (number), or segmented picker (index or title)
        - scroll {direction: "up"|"down"} or scroll {ref}
        - wait {seconds}: let timers or slow work run (at most 30), then read the screen
        - screenshot: \(acceptsImages ? "see the screen as an image, to check layout, colors and images the snapshot can't describe" : "unavailable: this model doesn't accept images")
        - close: close the view

        Actions run the view's real handlers, so they change its saved data as the user's taps would. A view that \
        already holds the user's data: put it back as it was after testing, and ask before anything destructive.
        """,
        parameters: ["type": "object", "properties": [
            "action": ["type": "string", "enum": ["snapshot", "tap", "type", "set", "scroll", "wait", "screenshot", "close"]],
            "ref": ["type": "integer", "description": "A control's number from the latest snapshot"],
            "text": ["type": "string"],
            "submit": ["type": "boolean"],
            "value": ["description": "For set: true or false, a number, or a picker option's title"],
            "direction": ["type": "string", "enum": ["up", "down"]],
            "seconds": ["type": "number"],
        ], "required": ["action"]]
    ) { _, arguments, _ in
        let action = try viewAction(from: arguments, acceptsImages: acceptsImages)
        let result = try await presenter.perform(action)
        return viewToolResult(result)
    }
}

/// The tool's arguments as an action, or why they don't make one.
func viewAction(from arguments: JSONObject, acceptsImages: Bool) throws -> ViewAction {
    func ref() throws -> Int {
        // Models sometimes send the ref as text, as it's printed: "12" or "[12]".
        let value = arguments["ref"]?.intValue
            ?? arguments["ref"]?.stringValue.flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))) }
        guard let value, value >= 1 else {
            throw AssistantError("This action needs ref, a control's number from the latest snapshot.")
        }
        return value
    }
    let name = arguments["action"]?.stringValue ?? ""
    switch name {
    case "snapshot": return .snapshot
    case "tap": return .tap(ref: try ref())
    case "type":
        guard let text = arguments["text"]?.stringValue else { throw AssistantError("type needs text.") }
        return .type(ref: try ref(), text: text, submit: arguments["submit"]?.boolValue ?? false)
    case "set":
        let value: ViewControlValue
        if let bool = arguments["value"]?.boolValue {
            value = .bool(bool)
        } else if let number = arguments["value"]?.doubleValue {
            value = .number(number)
        } else if let text = arguments["value"]?.stringValue {
            // Models send numbers and booleans as text too.
            switch text.lowercased() {
            case "true", "on": value = .bool(true)
            case "false", "off": value = .bool(false)
            default: value = Double(text).map(ViewControlValue.number) ?? .text(text)
            }
        } else {
            throw AssistantError("set needs value: true or false, a number, or a picker option's title.")
        }
        return .set(ref: try ref(), value: value)
    case "scroll":
        if arguments["ref"] != nil { return .scrollTo(ref: try ref()) }
        return .scroll(ViewAction.ScrollDirection(rawValue: arguments["direction"]?.stringValue ?? "down") ?? .down)
    case "wait":
        return .wait(seconds: min(30, max(0.2, arguments["seconds"]?.doubleValue ?? 1)))
    case "screenshot":
        guard acceptsImages else {
            throw AssistantError("This model doesn't accept images; read the screen with snapshot instead.")
        }
        return .screenshot
    case "close": return .close
    default:
        throw AssistantError("Unknown action \(name). Use snapshot, tap, type, set, scroll, wait, screenshot or close.")
    }
}

/// The result as the model sees it: the view, the note, its log, the snapshot, then the image.
func viewToolResult(_ result: ViewResult) -> AgentToolResult {
    var sections = ["View: \(SavedView.path(for: result.name))"]
    if let note = result.note, !note.isEmpty { sections.append(note) }
    if !result.logs.isEmpty { sections.append("Log:\n" + result.logs.joined(separator: "\n")) }
    if let snapshot = result.snapshot { sections.append(snapshot.isEmpty ? "(The screen has no text or controls.)" : snapshot) }
    let (text, _) = truncateForModel(sections.joined(separator: "\n\n"))
    var content: [UserContent] = [.text(TextContent(text: text))]
    if let image = result.image {
        content.append(.image(ImageContent(data: image.base64EncodedString(), mimeType: "image/jpeg")))
    }
    return AgentToolResult(content: content)
}

/// The tool's description. How to write a view is the `views` skill, loaded when one is built.
let showViewDescription = """
    Open a native view to try it: an interactive screen saved in views/<name>.js that the user keeps. It opens out \
    of the user's sight; they open it from its card in the chat or Settings → Views. Load the views skill before you \
    write or change a view. After you change the file, call this again to open the new version. If the script \
    fails, the error comes back: fix the file and show it again. Once it opens, try it with use_view and fix what \
    doesn't work before you tell the user it's done.
    """

/// The `views` skill: how to write a view, the `ui` helpers and an example.
let viewsSkillBody = """
    A view is views/<name>.js (lowercase, digits, underscores; saving asks the user). Write the file, show it with \
    show_view, then try it with use_view: tap what you built, check the result, and fix what doesn't work before you \
    tell the user it's done. Views keep their own data, so update one rather than making another.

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
    - await ui.command(name, argv): run a command saved in commands/ (argv is an array of strings) and get what it returned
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
