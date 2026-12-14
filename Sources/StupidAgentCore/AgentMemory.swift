import Foundation
import PiAI
import PiTools

/// The workspace files that shape the agent: its instructions, its memory, its skills and the commands it saved. They are
/// plain files the user also sees in the Files app, and the agent changes them with its file tools.
public enum AgentFiles {
    /// Instructions for every conversation, written by the user or the agent.
    public static let instructions = "AGENTS.md"
    /// One line per memory; each memory is its own file in `memoryDirectory`.
    public static let memoryIndex = "memory/MEMORY.md"
    public static let memoryDirectory = "memory"
    /// Where saved script tools lived before they became saved commands. Files left there are reported to the agent.
    public static let legacyToolsDirectory = "tools"
    /// Skills the user or the agent saved, each `skills/<name>/SKILL.md` (`Skills.swift`).
    public static let skillsDirectory = "skills"
    public static let skillFile = "SKILL.md"
    /// Saved commands, each one a program for the shell tool (`SavedCommands.swift`).
    public static let commandsDirectory = "commands"
    /// Saved views, each one a script that builds a screen (`ViewTools.swift`).
    public static let viewsDirectory = "views"
    /// What saved views keep between openings (`ui.save`), one JSON file per view.
    public static let viewDataDirectory = "view-data"
    /// Home Screen widgets, each one a Scriptable-style script (`WidgetTools.swift`).
    public static let widgetsDirectory = "widgets"

    /// The system prompt sections these files become, read again before every request.
    public static let contextFiles = [
        ContextFile(section: "instructions", path: instructions, heading: "# Instructions (AGENTS.md)"),
        ContextFile(section: "memory", path: memoryIndex, heading: "# Memory index (memory/MEMORY.md)"),
    ]

    /// The sections `contextFiles` own; `systemSectionUpdate` leaves every other section alone.
    public static let sectionNames = Set(contextFiles.map(\.section))

    /// What `AGENTS.md` holds when the app creates it.
    public static let starterInstructions = """
    # Instructions

    Write here how you want stupid agent to work: your preferences, what to call you, rules to follow. \
    The agent reads this file at the start of every request and can update it when you ask.
    """
}

/// How a change to a workspace path is approved.
public enum WritePolicy: Equatable, Sendable {
    /// Memory: written without asking. The tool card in the chat says what was saved.
    case memory
    /// Instructions, skills and saved commands: always asks, whatever the setting, because they steer every later
    /// conversation and saved commands run code with access to the device.
    case alwaysAsk
    /// Saved views: always asks, like saved commands, since a view runs code with access to the device. The user can
    /// allow view changes for the rest of a conversation, because building a view takes a few tries.
    case view
    /// Widgets: always asks, like views, since a widget runs code on the Home Screen that reaches the internet. Allowed
    /// for the rest of a conversation along with views.
    case widget
    /// Everything else: asks when "Ask Before Changing Files" is on.
    case setting

    public init(path: String) {
        let normalized = Self.normalize(path)
        if normalized == AgentFiles.instructions.lowercased()
            || normalized.hasPrefix(AgentFiles.skillsDirectory + "/")
            || normalized.hasPrefix(AgentFiles.commandsDirectory + "/")
        {
            self = .alwaysAsk
        } else if normalized.hasPrefix(AgentFiles.viewsDirectory + "/") {
            self = .view
        } else if normalized.hasPrefix(AgentFiles.widgetsDirectory + "/") {
            self = .widget
        } else if normalized.hasPrefix(AgentFiles.memoryDirectory + "/") {
            self = .memory
        } else {
            self = .setting
        }
    }

    /// Lowercased, without a leading `./` or `/`, so `./AGENTS.md` and `agents.md` match: the workspace may be on a
    /// case-insensitive file system.
    private static func normalize(_ path: String) -> String {
        var value = path.trimmingCharacters(in: .whitespaces).lowercased()
        while value.hasPrefix("./") { value.removeFirst(2) }
        while value.hasPrefix("/") { value.removeFirst() }
        return value
    }
}

/// One memory file, as the Memory screen lists it.
public struct MemoryEntry: Identifiable, Sendable, Equatable {
    /// The file name in `memory/`, such as `user.md`.
    public var file: String
    /// The title from its index line, else the file name without `.md`.
    public var title: String
    /// The index line's description, else the file's first line of text.
    public var summary: String
    public var content: String

    public var id: String { file }
}

/// Reads and changes the agent's memory and instructions for the Memory screen, keeping `memory/MEMORY.md` in step
/// with the memory files: deleting a memory removes its index line, so the agent stops seeing it.
public struct MemoryStore: Sendable {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    private var directory: URL { workspace.root.appendingPathComponent(AgentFiles.memoryDirectory, isDirectory: true) }
    private var indexURL: URL { workspace.root.appendingPathComponent(AgentFiles.memoryIndex) }
    private var instructionsURL: URL { workspace.root.appendingPathComponent(AgentFiles.instructions) }
    private static let indexFile = (AgentFiles.memoryIndex as NSString).lastPathComponent

    /// Every memory file, sorted by title. The index itself isn't a memory.
    public func entries() throws -> [MemoryEntry] {
        let lines = indexLines()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".md") && $0 != Self.indexFile }
        return try files.map { file in
            let content = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            let link = lines.lazy.compactMap(Self.parseIndexLine).first { $0.file == file }
            let firstLine = content.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("---") } ?? ""
            return MemoryEntry(
                file: file,
                title: link?.title ?? String(file.dropLast(3)).replacingOccurrences(of: "_", with: " "),
                summary: link.map(\.summary).flatMap { $0.isEmpty ? nil : $0 } ?? firstLine,
                content: content)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public func save(_ content: String, file: String) throws {
        try Data(content.utf8).write(to: try url(for: file), options: .atomic)
    }

    /// Deletes a memory and its index line.
    public func delete(file: String) throws {
        let url = try url(for: file)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try writeIndex(indexLines().filter { Self.parseIndexLine($0)?.file != file })
    }

    /// Deletes every memory and the index.
    public func deleteAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    /// Drops index lines whose file is gone, such as a memory deleted in the Files app.
    public func pruneIndex() throws {
        let lines = indexLines()
        let kept = lines.filter { line in
            guard let link = Self.parseIndexLine(line) else { return true }
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(link.file).path)
        }
        if kept != lines { try writeIndex(kept) }
    }

    public func instructions() -> String {
        (try? String(contentsOf: instructionsURL, encoding: .utf8)) ?? ""
    }

    public func saveInstructions(_ text: String) throws {
        try Data(text.utf8).write(to: instructionsURL, options: .atomic)
    }

    /// `- [Title](file.md): summary` → its parts. Other lines (headings, notes) aren't links.
    static func parseIndexLine(_ line: String) -> (title: String, file: String, summary: String)? {
        let pattern = #"^\s*[-*]\s*\[([^\]]+)\]\(([^)\s]+\.md)\)\s*(?:[:—–-]\s*(.*))?$"#
        guard
            let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
        else { return nil }
        func group(_ index: Int) -> String {
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
        let file = (group(2) as NSString).lastPathComponent
        return (group(1), file, group(3).trimmingCharacters(in: .whitespaces))
    }

    private func indexLines() -> [String] {
        ((try? String(contentsOf: indexURL, encoding: .utf8)) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private func writeIndex(_ lines: [String]) throws {
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if FileManager.default.fileExists(atPath: indexURL.path) { try FileManager.default.removeItem(at: indexURL) }
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data((text + "\n").utf8).write(to: indexURL, options: .atomic)
        }
    }

    /// A memory file's URL; names can't leave `memory/`.
    private func url(for file: String) throws -> URL {
        guard !file.isEmpty, !file.contains("/"), file != Self.indexFile, file.hasSuffix(".md") else {
            throw WorkspaceError("\(file) isn't a memory file name.")
        }
        return directory.appendingPathComponent(file)
    }
}
