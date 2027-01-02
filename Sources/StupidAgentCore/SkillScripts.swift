import Foundation
import PiTools

let runSkillProgramName = "run-skill"

/// A script in a saved skill's folder, as `run-skill <skill> <script> [args]` names it.
///
/// JavaScript runs in the app's script runtime, as saved commands do. Anything else needs the Linux machine, which
/// sees only `projects/`: the skill's folder is copied there for the run, so a program in Linux can't change the
/// skill itself, whose files are reviewed when they're written.
struct SkillScript: Equatable {
    enum Interpreter: Equatable {
        /// The `ios` tool's runtime.
        case scriptRuntime
        /// A Linux command the script's path is given to, such as `python3`.
        case linux(String)
    }

    /// The skill's name, which is its folder's.
    var skill: String
    /// The script's path in the workspace, such as `skills/trip/scripts/route.py`.
    var path: String
    var source: String
    var interpreter: Interpreter
    /// The words after the script.
    var arguments: [String]

    /// The skill's folder in the workspace.
    var directory: String { "\(AgentFiles.skillsDirectory)/\(skill)" }

    init(arguments: [String], workspace: Workspace) throws {
        guard arguments.count >= 2 else {
            throw ShellError("\(runSkillProgramName): name the skill and its script, such as \(runSkillProgramName) trip scripts/route.js Paris.")
        }
        let skill = arguments[0]
        guard Skill.isName(skill) else { throw ShellError("\(runSkillProgramName): \(skill) isn't a skill's name.") }
        let directory = "\(AgentFiles.skillsDirectory)/\(skill)"
        let url = try workspace.resolve("\(directory)/\(arguments[1])")
        // After links are followed: what is outside the folder wasn't reviewed as part of a skill.
        let path = workspace.relativePath(url)
        guard path.hasPrefix(directory + "/") else {
            throw ShellError("\(runSkillProgramName): \(arguments[1]) isn't in \(directory)/.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw ShellError("\(runSkillProgramName): there's no file \(path). Give the script's path in the skill's folder, such as scripts/route.js.")
        }
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw ShellError("\(runSkillProgramName): \(path) isn't a text file.")
        }
        self.skill = skill
        self.path = path
        self.source = source
        self.arguments = Array(arguments.dropFirst(2))
        interpreter = try Self.interpreter(path: path, source: source)
    }

    /// The first line's `#!` decides, else the file's extension.
    static func interpreter(path: String, source: String) throws -> Interpreter {
        let first = source.prefix { !$0.isNewline }
        if first.hasPrefix("#!") {
            let command = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
            // It becomes part of a shell command.
            guard command.range(of: "^/[A-Za-z0-9/_.+ -]+$", options: .regularExpression) != nil else {
                throw ShellError("\(runSkillProgramName): \(path) starts with #!\(command), which isn't a program and its options.")
            }
            return .linux(command)
        }
        switch (path as NSString).pathExtension.lowercased() {
        case "js": return .scriptRuntime
        case "py": return .linux("python3")
        case "sh": return .linux("sh")
        default:
            throw ShellError("\(runSkillProgramName): can't tell how to run \(path). Use .js, .py or .sh, or start it with a #! line naming its program.")
        }
    }

    /// What the script runtime runs: the arguments as `argv` and the skill's folder as `skillDirectory`, then the script.
    func scriptSource() throws -> String {
        let command = SavedCommand(name: skill, description: "", usage: "", body: "const skillDirectory = \"\(directory)\";\n\(source)")
        return try command.source(arguments: arguments)
    }

    func run(on machine: any LinuxMachine, interpreter: String, workspace: Workspace, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult {
        // Linux programs can read their arguments, and the reference itself would mean nothing to them.
        guard SecretReference.names(in: arguments.joined(separator: " ")).isEmpty else {
            throw ShellError("\(runSkillProgramName): a script that runs in Linux can't be given a secret. A .js script can use one in host.download.")
        }
        // A new folder each time: Linux can write to projects/, so an earlier copy can't be trusted.
        let copyName = ".skill-\(UUID().uuidString)"
        let copy = try workspace.resolve("\(LinuxFolder.name)/\(copyName)")
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try workspace.resolve(directory), to: copy.appendingPathComponent(skill))
        let script = "\(LinuxFolder.guestPath)/\(copyName)/\(skill)/\(path.dropFirst(directory.count + 1))"
        let words = [interpreter] + ([script] + arguments).map(Self.quoted)
        return try await machine.run(words.joined(separator: " "), notes: notes)
    }

    /// A word a POSIX shell reads as it is.
    static func quoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// `run-skill`: runs a script a saved skill brings. Only listed when something can run one.
func runSkillProgram(workspace: Workspace, runtime: (any ScriptRuntime)?, linux: (any LinuxMachine)?, secrets: SecretStore?) -> ShellProgram {
    let inLinux = linux == nil
        ? "Only .js scripts run here"
        : "A .js script runs like a saved command; others (.py, .sh or a #! line) run in Linux, in \(LinuxFolder.name)/, "
            + "with a temporary copy of the skill, so give paths from there and write results there"
    return ShellProgram(
        name: runSkillProgramName, usage: "\(runSkillProgramName) <skill> scripts/<file> [args]",
        summary: "run a script from a saved skill's folder, when the skill's instructions say to. \(inLinux)"
    ) { invocation in
        let script = try SkillScript(arguments: invocation.arguments, workspace: workspace)
        switch script.interpreter {
        case .scriptRuntime:
            guard let runtime else { throw ShellError("\(runSkillProgramName): a script can't run a .js script of a skill.") }
            return SavedCommand.output(of: try await runtime.run(source: try script.scriptSource(), timeout: .seconds(invocation.timeout)))
        case let .linux(interpreter):
            guard let linux else {
                throw ShellError("\(runSkillProgramName): \(script.path) needs \(interpreter), which this \(ThisDevice.name) doesn't have. "
                    + "Do what it does with your own tools, or copy it to a computer the user reaches with scp and run it there with ssh.")
            }
            let notes = LinuxNotes()
            let result = try await script.run(on: linux, interpreter: interpreter, workspace: workspace) { notes.add($0) }
            return try linuxOutput(result, notes: notes, secrets: secrets)
        }
    }
}
