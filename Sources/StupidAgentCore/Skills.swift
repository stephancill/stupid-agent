import Foundation
import PiAgent
import PiAI
import PiTools

/// Instructions for one kind of work, loaded when the work comes up rather than sent with every request. The prompt
/// lists each skill's name and description; the `skill` tool returns the rest.
public struct Skill: Sendable, Equatable {
    public var name: String
    /// When to load it, in a line: this is all the model sees until it does.
    public var description: String
    public var body: String
    /// The skill's folder in the workspace, for one the user or the agent saved; nil for a built-in.
    public var directory: String?

    public init(name: String, description: String, body: String, directory: String? = nil) {
        self.name = name
        self.description = description
        self.body = body
        self.directory = directory
    }

    /// Reads `skills/<name>/SKILL.md`: front matter with `name` and `description`, then the instructions (the Agent
    /// Skills format).
    public static func parse(name: String, source: String) throws -> Skill {
        let file = "\(AgentFiles.skillsDirectory)/\(name)/\(AgentFiles.skillFile)"
        guard name.range(of: "^[a-z][a-z0-9_-]{0,63}$", options: .regularExpression) != nil else {
            throw WorkspaceError("\(file): skill names are lowercase letters, digits, - and _, starting with a letter")
        }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else {
            throw WorkspaceError("\(file): it must start with front matter between --- lines, with name and description")
        }
        var fields: [String: String] = [:]
        for line in lines[1 ..< end] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            fields[key] = value
        }
        guard let description = fields["description"], !description.isEmpty else {
            throw WorkspaceError("\(file): the front matter needs a description saying when to use the skill")
        }
        if let declared = fields["name"], declared != name {
            throw WorkspaceError("\(file): the front matter's name is \(declared), but the folder is \(name)")
        }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return Skill(name: name, description: description, body: body, directory: "\(AgentFiles.skillsDirectory)/\(name)")
    }
}

public enum Skills {
    /// The skills the app ships: how to write the files that extend it. `scripts`, `views` and `widgets` say whether
    /// the app can run saved commands, show views and run widgets.
    public static func builtIn(scripts: Bool, views: Bool, widgets: Bool = false, ssh: Bool) -> [Skill] {
        var skills: [Skill] = []
        if scripts { skills.append(commands(ssh: ssh)) }
        if views { skills.append(self.views) }
        if widgets { skills.append(self.widgets) }
        return skills
    }

    /// The built-in skills, then the ones saved in the workspace's `skills/` folder, sorted by name. One that doesn't
    /// parse, or that takes a built-in's name, is reported in `problems` so the agent can fix it.
    public static func load(workspace: Workspace, builtIn: [Skill]) -> (skills: [Skill], problems: [String]) {
        var skills = builtIn
        var problems: [String] = []
        guard
            let directory = try? workspace.resolve(AgentFiles.skillsDirectory),
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return (skills, problems) }
        let reserved = Set(builtIn.map(\.name))
        for name in names.sorted() {
            let file = directory.appendingPathComponent(name).appendingPathComponent(AgentFiles.skillFile)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do {
                guard !reserved.contains(name) else {
                    throw WorkspaceError("\(AgentFiles.skillsDirectory)/\(name): \(name) is a built-in skill's name; rename the folder")
                }
                skills.append(try Skill.parse(name: name, source: try String(contentsOf: file, encoding: .utf8)))
            } catch {
                problems.append(error.localizedDescription)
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
    public static func section(_ skills: [Skill], canSave: Bool) -> String? {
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
                "When the user teaches you a procedure worth keeping, save it as \(AgentFiles.skillsDirectory)/<name>/\(AgentFiles.skillFile): "
                    + "front matter between --- lines with name and description (when to use it), then the steps. Saving one asks the user.")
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

/// `skill`: returns a skill's instructions. Workspace skills are read when called, so an edit applies at once.
public func skillTool(workspace: Workspace, builtIn: [Skill]) -> AgentTool {
    AgentTool(
        name: skillToolName,
        label: "Load Skill",
        description: "Load a skill's instructions by name, before doing the work it covers. The skills are listed in the system prompt.",
        parameters: ["type": "object", "properties": [
            "name": ["type": "string", "description": "The skill's name"],
        ], "required": ["name"]]
    ) { _, arguments, _ in
        let name = arguments["name"]?.stringValue ?? ""
        let (skills, _) = Skills.load(workspace: workspace, builtIn: builtIn)
        guard let skill = skills.first(where: { $0.name == name }) else {
            let known = skills.map(\.name).joined(separator: ", ")
            throw WorkspaceError("There's no skill named \(name). The skills are: \(known.isEmpty ? "none" : known).")
        }
        var text = skill.body
        if let directory = skill.directory {
            text += "\n\n[This skill is \(directory)/\(AgentFiles.skillFile); files it mentions are in \(directory)/.]"
        }
        let (output, truncated) = truncateForModel(text)
        return AgentToolResult(text: truncated ? output + "\n\n[The skill was cut here. Read its file for the rest.]" : output)
    }
}
