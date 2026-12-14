import Foundation
import PiAgent
import PiAI
import PiTools

/// A Home Screen widget: `widgets/<name>.js` in the workspace, a Scriptable-style script that builds a `ListWidget`.
/// The app copies the folder to the App Group for the widget extension (`WidgetMirror`). Its optional first line,
/// `// widget: <title>`, names it in the widget's settings and the Widgets list.
public struct SavedWidget: Identifiable, Sendable, Equatable {
    public var name: String
    public var title: String
    public var id: String { name }

    public static let titlePrefix = "// widget:"

    /// The sizes a widget comes in on the Home Screen, as scripts see them in `config.widgetFamily`.
    public static let families = ["small", "medium", "large"]

    /// Widget names, like view names: lowercase letters, digits and underscores, starting with a letter.
    public static func isValidName(_ name: String) -> Bool {
        SavedView.isValidName(name)
    }

    /// The path of a widget's script, relative to the workspace.
    public static func path(for name: String) -> String {
        "\(AgentFiles.widgetsDirectory)/\(name).js"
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

    /// The workspace's widgets, sorted by title.
    public static func list(workspace: Workspace) -> [SavedWidget] {
        scripts(workspace: workspace)
            .map { SavedWidget(name: $0.name, title: title(name: $0.name, source: $0.source)) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// A widget's script, or why it can't be run.
    public static func source(name: String, workspace: Workspace) throws -> String {
        guard isValidName(name) else {
            throw WorkspaceError("\(name) isn't a widget name: lowercase letters, digits and underscores, starting with a letter")
        }
        let url = try workspace.resolve(path(for: name))
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError("\(path(for: name)) doesn't exist; write it first")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Deletes a widget's script.
    public static func delete(name: String, workspace: Workspace) throws {
        let url = try workspace.resolve(path(for: name))
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    /// The scripts in `widgets/` with valid names, unsorted.
    static func scripts(workspace: Workspace) -> [(name: String, source: String)] {
        guard
            let directory = try? workspace.resolve(AgentFiles.widgetsDirectory),
            let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        return files.filter { $0.hasSuffix(".js") }.compactMap { file in
            let name = String(file.dropLast(3))
            guard isValidName(name),
                  let source = try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            else { return nil }
            return (name, source)
        }
    }
}

/// Copies the workspace's widgets to the folder the widget extension reads, so the Home Screen runs what the agent
/// and the user last saved.
public enum WidgetMirror {
    /// Makes `destination` hold exactly the workspace's widgets (`<name>.js`). Returns whether anything changed, so
    /// the app only reloads the Home Screen's widgets when it must.
    @discardableResult
    public static func sync(workspace: Workspace, to destination: URL) throws -> Bool {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        let scripts = SavedWidget.scripts(workspace: workspace)
        var changed = false
        for script in scripts {
            let url = destination.appendingPathComponent("\(script.name).js")
            if (try? String(contentsOf: url, encoding: .utf8)) == script.source { continue }
            try script.source.write(to: url, atomically: true, encoding: .utf8)
            changed = true
        }
        let kept = Set(scripts.map { "\($0.name).js" })
        for file in try fileManager.contentsOfDirectory(atPath: destination.path) where !kept.contains(file) {
            try fileManager.removeItem(at: destination.appendingPathComponent(file))
            changed = true
        }
        return changed
    }
}

/// Runs a widget the way the Home Screen does and shows the result. The app implements it with the widget runtime;
/// tests use a fake.
public protocol WidgetPreviewer: Sendable {
    /// Runs `source` for one family (`small`, `medium` or `large`) and returns what it built.
    @MainActor func preview(name: String, source: String, family: String) async -> WidgetPreview
}

/// What a widget's run gave.
public struct WidgetPreview: Sendable, Equatable {
    /// What the script logged, including its errors.
    public var logs: [String]
    /// Why there's no widget, when the script failed.
    public var error: String?
    /// The widget as text: its elements in order, for models that can't see the image.
    public var outline: String?
    /// A PNG of the widget at its Home Screen size.
    public var image: Data?

    public init(logs: [String], error: String? = nil, outline: String? = nil, image: Data? = nil) {
        self.logs = logs
        self.error = error
        self.outline = outline
        self.image = image
    }
}

/// The name of the tool that runs a widget.
public let previewWidgetToolName = "preview_widget"

/// `preview_widget`: runs `widgets/<name>.js` as the Home Screen would and returns its log, the widget as text and, for
/// models that take images, a picture of it. The script was approved when it was saved, so running it doesn't ask.
public func previewWidgetTool(workspace: Workspace, previewer: any WidgetPreviewer, acceptsImages: Bool) -> AgentTool {
    AgentTool(
        name: previewWidgetToolName,
        label: "Preview Widget",
        description: """
        Run a Home Screen widget saved in widgets/<name>.js the way the Home Screen does, and see the result: what \
        it logged, its elements as text\(acceptsImages ? " and a picture of it" : ""). Load the widgets skill before \
        you write or change a widget. After every change, preview it and fix what's wrong before you tell the user \
        it's done. Previewing also updates the user's Home Screen.
        """,
        parameters: ["type": "object", "properties": [
            "name": ["type": "string", "description": "The widget's name: widgets/<name>.js"],
            "family": ["type": "string", "enum": ["small", "medium", "large"], "description": "The size to run it at; medium if left out"],
        ], "required": ["name"]]
    ) { _, arguments, _ in
        let name = arguments["name"]?.stringValue ?? ""
        let family = arguments["family"]?.stringValue ?? "medium"
        guard SavedWidget.families.contains(family) else {
            throw WorkspaceError("family is one of \(SavedWidget.families.joined(separator: ", ")).")
        }
        let source = try SavedWidget.source(name: name, workspace: workspace)
        let preview = await previewer.preview(name: name, source: source, family: family)
        return widgetToolResult(name: name, family: family, preview: preview, acceptsImages: acceptsImages)
    }
}

/// The result as the model sees it: the widget, its log, the error or its outline, then the image.
func widgetToolResult(name: String, family: String, preview: WidgetPreview, acceptsImages: Bool) -> AgentToolResult {
    var sections = ["Widget: \(SavedWidget.path(for: name)), \(family)"]
    if !preview.logs.isEmpty { sections.append("Log:\n" + preview.logs.joined(separator: "\n")) }
    if let error = preview.error {
        sections.append("Error: \(error)")
    } else if let outline = preview.outline {
        sections.append(outline.isEmpty ? "(The widget has no elements.)" : outline)
    }
    let (text, _) = truncateForModel(sections.joined(separator: "\n\n"))
    var content: [UserContent] = [.text(TextContent(text: text))]
    if acceptsImages, preview.error == nil, let image = preview.image {
        content.append(.image(ImageContent(data: image.base64EncodedString(), mimeType: "image/png")))
    }
    return AgentToolResult(content: content, isError: preview.error != nil)
}

/// The `widgets` skill: how to write a widget, the API the runtime implements and how to lay one out.
let widgetsSkillBody = """
    A widget is widgets/<name>.js (lowercase, digits, underscores; saving asks the user): a Scriptable-style script \
    that builds a ListWidget for the user's Home Screen. Write the file, run it with preview_widget at the sizes the \
    user wants, and fix what's wrong before you tell the user it's done. To show it, the user long-presses the Home \
    Screen, adds the stupid agent widget in the size they want, then picks this widget in Edit Widget. Update an \
    existing widget rather than making another.

    The first line may be // widget: <title>, which names it where the user picks it. The script runs in JavaScriptCore \
    (not NativeScript: no iOS SDK) as the body of an async function, so top-level await works. Widgets run in the \
    background with little time and memory: keep them fast, at most a few requests.

    Every widget:
    ```
    // widget: Hello
    const widget = new ListWidget();
    widget.setPadding(16, 16, 16, 16);
    const title = widget.addText("Hello");
    title.font = Font.boldSystemFont(16);
    title.textColor = Color.white();
    Script.setWidget(widget);
    Script.complete();
    ```
    Script.setWidget(widget) and Script.complete() must be reached on every path, errors included: a run that \
    doesn't complete within 20 seconds shows nothing. config.widgetFamily is "small", "medium" or "large"; lay out \
    for it.

    Live data: wrap each fetch so a failure shows a short message or partial data instead of nothing:
    ```
    async function fetchJSON(url) { const r = new Request(url); r.timeoutInterval = 10; return await r.loadJSON(); }
    const settle = (p) => p.then((value) => ({ ok: true, value }), (error) => ({ ok: false, error: error.message || String(error) }));
    const [prices, news] = await Promise.all([settle(fetchJSON(a)), settle(fetchJSON(b))]);
    ```
    widget.refreshAfterDate = new Date(Date.now() + 15 * 60 * 1000) hints the next refresh; iOS decides the actual \
    cadence (often 15 to 60 minutes).

    API (only these exist):
    - ListWidget: spacing, refreshAfterDate, backgroundColor, backgroundImage, backgroundGradient; addText(text), \
    addDate(date), addImage(image), addSpacer(length?) (no length: expands), addStack(), setPadding(top, leading, \
    bottom, trailing), useDefaultPadding(). Children go top to bottom.
    - WidgetStack (addStack()): spacing; layoutHorizontally() (the default), layoutVertically(), topAlignContent(), \
    centerAlignContent(), bottomAlignContent(), and the same add* methods. Stacks render only layout, spacing and \
    children: backgrounds, size, cornerRadius and borders on a stack do nothing, so put them on the ListWidget.
    - WidgetText (addText): text, textColor, font, textOpacity, lineLimit (0: unlimited), minimumScaleFactor; \
    leftAlignText(), centerAlignText(), rightAlignText().
    - WidgetDate (addDate): the same as WidgetText, plus applyTimeStyle(), applyDateStyle(), applyRelativeStyle(), \
    applyOffsetStyle(), applyTimerStyle(). Dates render once per refresh, not live.
    - WidgetImage (addImage): image, imageSize (new Size(w, h)), imageOpacity, cornerRadius; \
    applyFittingContentMode(), applyFillingContentMode(), left/center/rightAlignImage(). Tint and borders do nothing.
    - LinearGradient: colors, locations (0 to 1, one per color), startPoint and endPoint (new Point(x, y), 0 to 1). \
    Assign to widget.backgroundGradient.
    - Color: new Color("#RRGGBB", alpha?), new Color(r, g, b, a) (0 to 1), Color.white(), black(), gray(), red(), \
    and the other UIKit names, clear(). Color.dynamic doesn't work: pick one color.
    - Font: Font.systemFont(size), the weights ultraLight, thin, light, regular, medium, semibold, bold, heavy, black \
    (Font.boldSystemFont(size)), their Rounded and Monospaced forms (Font.semiboldRoundedSystemFont(size)), \
    italicSystemFont(size), new Font(name, size).
    - Request: new Request(url) (https only); method, headers, body, timeoutInterval (seconds); await load() (Data), \
    loadString(), loadJSON(), loadImage(); response.statusCode and headers after loading.
    - Image.fromData(data), Image.fromFile(path); Data.fromString, fromBase64String, fromFile; toRawString(), \
    toBase64String().
    - FileManager.local(): a folder the widget keeps between runs, for caching (documentsDirectory(), joinPath, \
    readString, writeString, fileExists, remove).
    - Keychain.set/get/contains/remove(key) for secrets the widget needs; Device (name, systemVersion, batteryLevel, \
    screenSize); DateFormatter, RelativeDateTimeFormatter; importModule(name) loads another file in widgets/ \
    (module.exports); console.log and console.error go to the preview's log.

    Not available: tapping (url) does nothing yet, and Calendar, Reminders, Location, Contacts, Photos, WebView, \
    DrawContext, SFSymbol images and the other Scriptable types are missing. Don't use them.

    Layout, in points: small is 155 × 155, medium 329 × 155, large 329 × 345, with 14 of padding unless setPadding \
    changes it. Small holds one idea (a big number and a label), medium two columns or a value with context, large \
    a header, a few rows and a footer. Set lineLimit and minimumScaleFactor on text that may be long, so it shrinks \
    instead of clipping. Use system fonts in two or three sizes, no monospaced fonts, and a background color or \
    gradient that keeps text readable.
    """
