import Foundation
import PiAgent
import PiAI
import PiTools

/// Instructions for one kind of work, loaded when the work comes up rather than sent with every request, in the Agent
/// Skills format (agentskills.io/specification). The prompt lists each skill's name and description, the `skill` tool
/// returns the instructions with a list of the skill's other files, and those are read or run only when needed.
public struct Skill: Sendable, Equatable {
    public var name: String
    /// When to load it, in a line: this is all the model sees until it does.
    public var description: String
    public var body: String
    /// What the skill needs, such as a program or a network connection, when it says.
    public var compatibility: String?
    public var license: String?
    /// The skill's folder in the workspace, for one the user or the agent saved; nil for a built-in.
    public var directory: String?
    /// A built-in's other files by path. A saved skill's are in its folder.
    var builtInFiles: [String: String]

    public init(
        name: String, description: String, body: String, compatibility: String? = nil, license: String? = nil, directory: String? = nil,
        builtInFiles: [String: String] = [:]
    ) {
        self.name = name
        self.description = description
        self.body = body
        self.compatibility = compatibility
        self.license = license
        self.directory = directory
        self.builtInFiles = builtInFiles
    }

    /// The specification's names, and `_`, which this app also allows.
    static func isName(_ name: String) -> Bool {
        name.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$", options: .regularExpression) != nil
    }

    /// Reads `skills/<name>/SKILL.md`: front matter with `name` and `description`, then the instructions. `prefix` is
    /// where the skills folder is, as the model names it: empty for the workspace's, `AgentFiles.computerPrefix` on a
    /// computer.
    public static func parse(name: String, source: String, prefix: String = "") throws -> Skill {
        let file = "\(prefix)\(AgentFiles.skillsDirectory)/\(name)/\(AgentFiles.skillFile)"
        guard isName(name) else {
            throw WorkspaceError("\(file): skill names are lowercase letters, digits, - and _, starting with a letter or digit")
        }
        guard let (fields, body) = FrontMatter.parse(source) else {
            throw WorkspaceError("\(file): it must start with front matter between --- lines, with name and description")
        }
        guard let description = fields["description"], !description.isEmpty else {
            throw WorkspaceError("\(file): the front matter needs a description saying when to use the skill")
        }
        if let declared = fields["name"], declared != name {
            throw WorkspaceError("\(file): the front matter's name is \(declared), but the folder is \(name)")
        }
        return Skill(
            name: name, description: description, body: body,
            compatibility: fields["compatibility"].flatMap { $0.isEmpty ? nil : $0 },
            license: fields["license"].flatMap { $0.isEmpty ? nil : $0 },
            directory: "\(prefix)\(AgentFiles.skillsDirectory)/\(name)")
    }

    /// At most this many of a skill's files are listed.
    static let fileLimit = 100

    /// The skill's other files (scripts, references, assets), as paths in its folder, without hidden ones.
    public func files(workspace: Workspace) -> [String] {
        guard let directory else { return builtInFiles.keys.sorted() }
        guard let root = try? workspace.resolve(directory) else { return [] }
        func list(_ folder: URL, prefix: String) -> [String] {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
            return entries.flatMap { entry in
                let path = prefix + entry.lastPathComponent
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                return isDirectory ? list(entry, prefix: path + "/") : [path]
            }
        }
        return list(root, prefix: "").filter { $0 != AgentFiles.skillFile }.sorted()
    }
}

/// The YAML between `---` lines that starts a `SKILL.md`: as much of YAML as skills use. Values are read as text: plain,
/// quoted, or a `|` or `>` block, over one or more lines. A nested one (`metadata`) isn't taken apart. A plain value
/// may hold a colon, which YAML forbids but skills written for other agents have.
enum FrontMatter {
    static func parse(_ source: String) -> (fields: [String: String], body: String)? {
        // Files from other systems: Swift reads "\r\n" as one character, which isn't "\n".
        var text = source.replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func isMark(_ line: String) -> Bool { line.hasPrefix("---") && line.trimmingCharacters(in: .whitespaces) == "---" }
        guard let first = lines.first, isMark(first), let end = lines.dropFirst().firstIndex(where: isMark) else { return nil }

        var fields: [String: String] = [:]
        var index = 1
        while index < end {
            let line = lines[index]
            index += 1
            guard !isIndented(line), !line.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // The value goes on over the indented and empty lines after it.
            var more: [String] = []
            while index < end, isIndented(lines[index]) || lines[index].allSatisfy(\.isWhitespace) {
                more.append(lines[index])
                index += 1
            }
            fields[key] = scalar(value, more: more)
        }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (fields, body)
    }

    private static func isIndented(_ line: String) -> Bool { line.hasPrefix(" ") || line.hasPrefix("\t") }

    private static func scalar(_ value: String, more: [String]) -> String {
        // `|`, `>-` and so on, perhaps with a comment.
        if value.range(of: #"^[|>][-+0-9]*(\s+#.*)?$"#, options: .regularExpression) != nil {
            let indent = more.filter { !$0.allSatisfy(\.isWhitespace) }.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
            let block = more.map { String($0.dropFirst(indent)) }
            return (value.hasPrefix("|") ? block.joined(separator: "\n") : folded(block)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let text = folded(([value] + more).map { $0.trimmingCharacters(in: .whitespaces) }).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, let quote = text.first, text.last == quote else { return text }
        let inner = String(text.dropFirst().dropLast())
        switch quote {
        case "'": return inner.replacingOccurrences(of: "''", with: "'")
        case "\"": return unescaped(inner)
        default: return text
        }
    }

    /// Lines joined with spaces; an empty line is a line break.
    private static func folded(_ lines: [String]) -> String {
        var text = ""
        for line in lines {
            if line.allSatisfy(\.isWhitespace) {
                text += "\n"
            } else {
                text += (text.isEmpty || text.hasSuffix("\n") ? "" : " ") + line
            }
        }
        return text
    }

    private static func unescaped(_ text: String) -> String {
        var result = ""
        var escaping = false
        for character in text {
            if escaping {
                switch character {
                case "n": result += "\n"
                case "t": result += "\t"
                case "\"", "\\", "/": result.append(character)
                default: result += "\\" + String(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        return escaping ? result + "\\" : result
    }
}

public enum Skills {
    /// The skills the app ships: how to write the files that extend it, skills included. `scripts`, `views` and `widgets` say whether
    /// the app can run saved commands, show views and run widgets.
    public static func builtIn(scripts: Bool, views: Bool, widgets: Bool = false, ssh: Bool) -> [Skill] {
        var skills: [Skill] = []
        if scripts { skills.append(commands(ssh: ssh)) }
        if views { skills.append(self.views) }
        if widgets { skills.append(self.widgets) }
        skills.append(skillCreator)
        return skills
    }

    /// The built-in skills, then the ones saved in the workspace's `skills/` folder, sorted by name, then on a computer
    /// the ones in each `shared` folder's `skills/` (`AgentFiles.sharedPrefix`). One that doesn't parse, or that takes a
    /// built-in's name, is reported in `problems` so the agent can fix it. A shared one whose name is already taken isn't
    /// loaded, and is reported too: those folders are other tools' as well, so the agent doesn't rename it.
    public static func load(
        workspace: Workspace, builtIn: [Skill], prefix: String = "", shared: [String] = []
    ) -> (skills: [Skill], problems: [String]) {
        var skills = builtIn
        var problems: [String] = []
        let reserved = Set(builtIn.map(\.name))
        for (folder, isShared) in [(prefix, false)] + shared.map({ ($0, true) }) {
            guard
                let directory = try? workspace.resolve(folder + AgentFiles.skillsDirectory),
                let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            else { continue }
            for name in names.sorted() {
                let file = directory.appendingPathComponent(name).appendingPathComponent(AgentFiles.skillFile)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let path = "\(folder)\(AgentFiles.skillsDirectory)/\(name)"
                do {
                    if isShared, let taken = skills.first(where: { $0.name == name }) {
                        problems.append("\(path) isn't loaded: \(taken.directory.map { "\($0) has" } ?? "a built-in skill has") the same name")
                        continue
                    }
                    guard !reserved.contains(name) else {
                        throw WorkspaceError("\(path): \(name) is a built-in skill's name; rename the folder")
                    }
                    skills.append(try Skill.parse(name: name, source: try String(contentsOf: file, encoding: .utf8), prefix: folder))
                } catch {
                    problems.append(error.localizedDescription)
                }
            }
        }
        return (skills, problems)
    }

    /// Only the skills saved in the workspace, for Settings, with what `load` reports about the ones it can't use. The
    /// app has every built-in skill, so all their names are taken.
    public static func saved(workspace: Workspace) -> (skills: [Skill], problems: [String]) {
        let loaded = load(workspace: workspace, builtIn: builtIn(scripts: true, views: true, widgets: true, ssh: true))
        return (loaded.skills.filter { $0.directory != nil }, loaded.problems)
    }

    /// Deletes a saved skill: its whole folder, with any files its instructions use.
    public static func delete(name: String, workspace: Workspace) throws {
        let url = try workspace.resolve("\(AgentFiles.skillsDirectory)/\(name)")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    /// The prompt section listing the skills, or nil when there are none.
    public static func section(_ skills: [Skill], canSave: Bool, prefix: String = "") -> String? {
        guard !skills.isEmpty || canSave else { return nil }
        var lines = ["# Skills", ""]
        if skills.isEmpty {
            lines.append("None saved yet.")
        } else {
            lines.append("Instructions for particular kinds of work. Before you do work a skill covers, load it with the \(skillToolName) tool and follow it.")
            lines += skills.map { "- \($0.name): \($0.description)" }
        }
        if canSave {
            lines.append("")
            lines.append(
                "When the user teaches you a procedure worth keeping, save it as \(prefix)\(AgentFiles.skillsDirectory)/<name>/\(AgentFiles.skillFile): "
                    + "front matter between --- lines with name and description (when to use it), then the steps. For one with scripts or "
                    + "other files, or to test or improve one, load \(skillCreator.name) first. Saving one is checked for safety.")
        }
        return lines.joined(separator: "\n")
    }

    static func commands(ssh: Bool) -> Skill {
        let sshFunctions = ssh
            ? ", host.ssh.run(destination, command) for {stdout, stderr, exitCode}, host.ssh.download(destination, remotePath, path), host.ssh.upload(path, destination, remotePath)"
            : ""
        return Skill(
            name: "commands",
            description: "Save a program for the shell tool in commands/, for command-line work or an iOS script the user will want again.",
            body: """
            commands/ holds programs you wrote for the shell tool. For work the user will want again (a deploy, a \
            backup, a status check across computers, an iOS script that worked), save commands/<name>.js (lowercase \
            letters, digits, - and _).

            The first line is // command: {"description": "...", "usage": "<name> <args>"}. The rest is the body of \
            an async function that reads argv (an array of strings) and returns stdout as a string, or \
            {stdout, stderr, exitCode}, or nothing. A throw prints the error and exits 1; host.log lines go to stderr.

            The body runs like the ios tool's code: the whole iOS SDK through NativeScript, plus \
            host.download(url, {path, method, headers, body}) (without path it returns the text)\(sshFunctions) and \
            host.exec(commandLine) for the shell's built-in programs. Never write a credential into a command: use \
            {{secret:name}} in host.download, host.ssh.run or host.exec, as the shell tool describes. A command can't run another saved command: the \
            runtime runs one script at a time.

            It is a shell program from your next step: run it with the shell tool as <name> <args>. Saving or \
            changing one is checked for safety, because it then runs on its own. Views run one with \
            await ui.command(name, argv).

            Example, commands/battery.js:
            // command: {"description": "Print the battery level", "usage": "battery"}
            UIDevice.currentDevice.batteryMonitoringEnabled = true;
            return Math.round(UIDevice.currentDevice.batteryLevel * 100) + "%";
            """)
    }

    static let views = Skill(
        name: "views",
        description: "Build or change a view: a native, interactive screen the user keeps (a tracker, a timer, a form, a dashboard).",
        body: viewsSkillBody)

    static let widgets = Skill(
        name: "widgets",
        description: "Build or change a Home Screen widget: live data or a glanceable value on the user's Home Screen.",
        body: widgetsSkillBody)
}

public let skillToolName = "skill"

/// `skill`: returns a skill's instructions and lists its other files, or returns one of a built-in's files. Workspace
/// skills are read when called, so an edit applies at once.
public func skillTool(workspace: Workspace, builtIn: [Skill], prefix: String = "", shared: [String] = []) -> AgentTool {
    AgentTool(
        name: skillToolName,
        label: "Load Skill",
        description: "Load a skill's instructions by name, before doing the work it covers. The skills are listed in the system prompt.",
        parameters: ["type": "object", "properties": [
            "name": ["type": "string", "description": "The skill's name"],
            "file": ["type": "string", "description": "One of a built-in skill's files to read instead, as its instructions name it"],
        ], "required": ["name"]]
    ) { _, arguments, _ in
        let name = arguments["name"]?.stringValue ?? ""
        let (skills, _) = Skills.load(workspace: workspace, builtIn: builtIn, prefix: prefix, shared: shared)
        guard let skill = skills.first(where: { $0.name == name }) else {
            let known = skills.map(\.name).joined(separator: ", ")
            throw WorkspaceError("There's no skill named \(name). The skills are: \(known.isEmpty ? "none" : known).")
        }
        let files = skill.files(workspace: workspace)
        if let file = arguments["file"]?.stringValue, !file.isEmpty {
            if let directory = skill.directory { throw WorkspaceError("Read \(directory)/\(file) with the read tool.") }
            guard let text = skill.builtInFiles[file] else {
                throw WorkspaceError("\(name) has no file \(file). Its files are: \(files.isEmpty ? "none" : files.joined(separator: ", ")).")
            }
            return AgentToolResult(text: text)
        }
        let (output, truncated) = truncateForModel(skill.body)
        var parts = [truncated ? output + "\n\n[The skill was cut here. Read its file for the rest.]" : output]
        if let compatibility = skill.compatibility { parts.append("[It says it needs: \(compatibility)]") }
        parts.append(contentsOf: skillFilesNote(skill, files: files, onComputer: !prefix.isEmpty))
        return AgentToolResult(text: parts.joined(separator: "\n\n"))
    }
}

/// Where a skill's files are and how to use them, for the end of its instructions.
private func skillFilesNote(_ skill: Skill, files: [String], onComputer: Bool) -> [String] {
    var note: String
    if let directory = skill.directory {
        note = "[This skill is \(directory)/\(AgentFiles.skillFile). Paths in it are from \(directory)/."
        if files.isEmpty { return [note + "]"] }
        note += " Read a file with the read tool when the instructions need it, and run a script "
            + (onComputer ? "with the shell, by its path in \(directory)/." : "with the shell's \(runSkillProgramName) \(skill.name) <file> [args].")
            + " Its files:"
    } else {
        if files.isEmpty { return [] }
        note = "[Read one of this skill's files by calling \(skillToolName) again with its name and file, when the instructions need it. Its files:"
    }
    note += files.prefix(Skill.fileLimit).map { "\n- \($0)" }.joined()
    if files.count > Skill.fileLimit { note += "\n… and \(files.count - Skill.fileLimit) more" }
    return [note + "]"]
}
