// iOS-only: UIKit and JavaScriptCore's iOS bridge; `swift test` builds the package on macOS.
#if os(iOS)
import Foundation
import UIKit

/// Where widgets live for the widget extension: the app copies the workspace's `widgets/*.js` into the App Group
/// container, which the extension can read and the app's Documents folder isn't.
public enum WidgetScriptStorage {
  public static let appGroupID = "group.net.stupidtech.StupidAgent"

  private static var container: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
  }

  /// The widgets' scripts, `<name>.js`, copied from the workspace.
  public static var scriptsDirectory: URL? {
    directory(named: "Widgets")
  }

  /// `FileManager.local()` for widget scripts, shared by the app's previews and the Home Screen, so a cache a
  /// script writes in one is there in the other.
  public static var filesDirectory: URL? {
    directory(named: "WidgetFiles")
  }

  private static func directory(named name: String) -> URL? {
    guard let container else { return nil }
    let directory = container.appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  /// The widgets the extension can run, sorted by title.
  public static func availableScripts() throws -> [WidgetScript] {
    guard let directory = scriptsDirectory else {
      throw WidgetScriptError("The App Group \(appGroupID) isn't available; check the entitlements.")
    }
    return try FileManager.default
      .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "js" }
      .map { url in
        let source = try String(contentsOf: url, encoding: .utf8)
        let name = url.deletingPathExtension().lastPathComponent
        return WidgetScript(name: name, title: WidgetScript.title(name: name, source: source), source: source)
      }
      .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
  }
}

public struct WidgetScriptError: LocalizedError {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

/// A widget: `widgets/<name>.js`. Its optional first line, `// widget: <title>`, names it in the widget gallery and
/// in Settings.
public struct WidgetScript: Sendable, Identifiable, Equatable {
  public let name: String
  public let title: String
  public let source: String
  public var id: String { name }

  public static let titlePrefix = "// widget:"

  public init(name: String, title: String, source: String) {
    self.name = name
    self.title = title
    self.source = source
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
}

/// What running a widget's script gave: the widget it built, or why it built none, and what it logged.
public struct WidgetScriptRun: Sendable {
  public let snapshot: ScriptWidgetSnapshot?
  public let logs: [String]
  /// Why there's no widget: the script threw, timed out or never called `Script.setWidget`.
  public let error: String?
}

public enum ScriptWidgetRunner {
  /// How long a script may take before the run gives up, as the Home Screen would.
  public static let timeout: Duration = .seconds(20)

  /// Runs a widget's script as the Home Screen does (`config.runsInWidget` is true) for one family: `small`,
  /// `medium`, `large` or `extraLarge`.
  @MainActor
  public static func run(script: WidgetScript, family: String = "medium") async -> WidgetScriptRun {
    guard let scripts = WidgetScriptStorage.scriptsDirectory, WidgetScriptStorage.filesDirectory != nil else {
      return WidgetScriptRun(
        snapshot: nil, logs: [],
        error: "The App Group \(WidgetScriptStorage.appGroupID) isn't available; check the entitlements.")
    }
    let runtime = JSRuntime(moduleSearchDirectories: [scripts])
    runtime.installScriptableAPI(scriptName: script.name, runsInWidget: true, widgetFamily: family)
    runtime.evaluate(script.source)

    let deadline = ContinuousClock.now + timeout
    while !runtime.completed, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    // A script that presents its widget (`presentMedium()`) instead of setting it still built one.
    let widget = runtime.scriptWidget ?? runtime.activePreview?.widget
    let logs = runtime.consoleLines
    guard let widget else {
      let error: String
      if !runtime.completed {
        error = "The script didn't finish within \(timeout.components.seconds) seconds: call Script.complete() at the end."
      } else if let last = logs.last(where: { $0.hasPrefix("Error: ") }) {
        error = String(last.dropFirst("Error: ".count))
      } else {
        error = "The script didn't set a widget: call Script.setWidget(widget)."
      }
      return WidgetScriptRun(snapshot: nil, logs: logs, error: error)
    }
    return WidgetScriptRun(snapshot: snapshot(widget: widget), logs: logs, error: nil)
  }

  @MainActor
  static func snapshot(widget: ListWidgetModel) -> ScriptWidgetSnapshot {
    ScriptWidgetSnapshot(
      background: background(widget),
      spacing: widget.spacing,
      padding: padding(widget),
      refreshAfterDate: widget.refreshAfterDate,
      elements: widget.children.compactMap(element)
    )
  }

  @MainActor
  private static func padding(_ widget: ListWidgetModel) -> ScriptWidgetInsets {
    guard let padding = widget.padding else {
      return ScriptWidgetInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
    }
    return ScriptWidgetInsets(
      top: CGFloat(padding.top),
      leading: CGFloat(padding.leading),
      bottom: CGFloat(padding.bottom),
      trailing: CGFloat(padding.trailing)
    )
  }

  @MainActor
  private static func background(_ widget: ListWidgetModel) -> ScriptWidgetBackground {
    if let gradient = widget.backgroundGradient, !gradient.colors.isEmpty {
      return .gradient(
        ScriptWidgetGradient(
          colors: gradient.colors.compactMap(color),
          locations: gradient.locations,
          startX: gradient.startPoint.x,
          startY: gradient.startPoint.y,
          endX: gradient.endPoint.x,
          endY: gradient.endPoint.y
        ))
    }
    if let image = widget.backgroundImage?.image, let data = image.pngData() {
      return .image(data)
    }
    return .color(
      color(widget.backgroundColor)
        ?? ScriptWidgetColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
  }

  @MainActor
  private static func element(_ object: JSObject) -> ScriptWidgetElement? {
    switch object {
    case let text as WidgetTextModel:
      return .text(
        .init(
          text: text.text,
          color: color(text.textColor) ?? .white,
          font: ScriptWidgetFont(
            font: text.font?.font,
            systemWeight: text.font?.systemWeight.map { Double($0.rawValue) },
            isMonospaced: text.font?.isMonospaced,
            isRounded: text.font?.isRounded,
            isItalic: text.font?.isItalic
          ),
          opacity: CGFloat(text.textOpacity),
          lineLimit: text.lineLimit,
          minimumScaleFactor: CGFloat(text.minimumScaleFactor),
          alignment: alignment(text.alignment)
        ))
    case let date as WidgetDateModel:
      return .text(
        .init(
          text: dateLabel(date),
          color: color(date.textColor) ?? .white,
          font: ScriptWidgetFont(
            font: date.font?.font,
            systemWeight: date.font?.systemWeight.map { Double($0.rawValue) },
            isMonospaced: date.font?.isMonospaced,
            isRounded: date.font?.isRounded,
            isItalic: date.font?.isItalic
          ),
          opacity: CGFloat(date.textOpacity),
          lineLimit: date.lineLimit,
          minimumScaleFactor: CGFloat(date.minimumScaleFactor),
          alignment: alignment(date.alignment)
        ))
    case let image as WidgetImageModel:
      guard let data = image.image?.image?.pngData() else { return nil }
      return .image(
        .init(
          data: data,
          width: image.imageSize.map { CGFloat($0.width) },
          height: image.imageSize.map { CGFloat($0.height) },
          opacity: CGFloat(image.imageOpacity),
          cornerRadius: CGFloat(image.cornerRadius),
          fills: image.contentMode == .fill,
          alignment: alignment(image.alignment)
        ))
    case let spacer as WidgetSpacerModel:
      return .spacer(spacer.length)
    case let stack as WidgetStackModel:
      return .stack(
        .init(
          horizontal: stack.layout == .horizontal,
          spacing: CGFloat(stack.spacing),
          elements: stack.children.compactMap(element)
        ))
    default:
      return nil
    }
  }

  @MainActor
  private static func dateLabel(_ date: WidgetDateModel) -> String {
    if date.isRelative {
      return RelativeDateTimeFormatter().localizedString(for: date.date, relativeTo: Date())
    }
    if date.isOffset || date.isTimer {
      let comps = Calendar.current.dateComponents(
        [.hour, .minute, .second], from: Date(), to: date.date)
      let format = date.isTimer ? "%02d:%02d:%02d" : "%d:%02d:%02d"
      return String(
        format: format, abs(comps.hour ?? 0), abs(comps.minute ?? 0), abs(comps.second ?? 0))
    }
    let formatter = DateFormatter()
    formatter.dateStyle = date.dateStyle
    formatter.timeStyle = date.timeStyle
    return formatter.string(from: date.date)
  }

  @MainActor
  private static func color(_ model: ColorModel?) -> ScriptWidgetColor? {
    guard let model else { return nil }
    return ScriptWidgetColor(
      red: model.red, green: model.green, blue: model.blue, alpha: model.alpha)
  }

  @MainActor
  private static func alignment(_ value: TextAlignment) -> ScriptWidgetAlignment {
    switch value {
    case .left: .left
    case .center: .center
    case .right: .right
    }
  }
}

extension ScriptWidgetFont {
  @MainActor
  public init(
    font: UIFont?, systemWeight: Double? = nil, isMonospaced: Bool? = nil,
    isRounded: Bool? = nil, isItalic: Bool? = nil
  ) {
    let font = font ?? UIFont.systemFont(ofSize: 17)
    let traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
    self.init(
      name: font.fontName,
      size: Double(font.pointSize),
      weight: systemWeight ?? (traits?[.weight] as? NSNumber)?.doubleValue ?? 0,
      italic: isItalic ?? font.fontDescriptor.symbolicTraits.contains(.traitItalic),
      monospaced: isMonospaced ?? font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace),
      rounded: isRounded ?? font.fontName.contains("Rounded"),
      system: font.fontName.hasPrefix(".")
    )
  }
}
#endif
