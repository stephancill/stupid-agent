import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAgent
import PiAI
import PiTools

public let shellToolName = "shell"

/// Fails loudly with what to do, for the shell's own errors (not a command's exit code).
public struct ShellError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// A program the shell can run: a built-in (curl, ssh, …) or a command the agent saved in `commands/`.
public struct ShellProgram: Sendable {
    public var name: String
    /// How to call it, such as `ssh [-p port] user@host 'command'`.
    public var usage: String
    /// What it does, in a line.
    public var summary: String
    public var run: @Sendable (ShellInvocation) async throws -> ShellOutput

    public init(name: String, usage: String, summary: String, run: @escaping @Sendable (ShellInvocation) async throws -> ShellOutput) {
        self.name = name
        self.usage = usage
        self.summary = summary
        self.run = run
    }
}

/// One call of a program.
public struct ShellInvocation: Sendable {
    /// The words after the program's name.
    public var arguments: [String]
    /// Where the command line sends stdout, for a program that writes the file itself (`curl URL > file`).
    public var stdout: ShellScript.OutputRedirect?
    /// Seconds the whole command line may take.
    public var timeout: Int

    public init(arguments: [String], stdout: ShellScript.OutputRedirect? = nil, timeout: Int = ShellRunner.defaultTimeout) {
        self.arguments = arguments
        self.stdout = stdout
        self.timeout = timeout
    }
}

/// What a program produced.
public struct ShellOutput: Sendable {
    public var stdout: Data
    public var stderr: String
    public var exitCode: Int
    /// The program wrote its `> file` redirect itself, as `curl URL > file` does.
    public var wroteRedirect: Bool

    public init(stdout: Data = Data(), stderr: String = "", exitCode: Int = 0, wroteRedirect: Bool = false) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.wroteRedirect = wroteRedirect
    }

    static func failure(_ message: String, exitCode: Int) -> ShellOutput {
        ShellOutput(stderr: message.isEmpty || message.hasSuffix("\n") ? message : message + "\n", exitCode: exitCode)
    }
}

/// Everything the shell can run: the built-in programs, then the commands saved in `commands/` when there's a script
/// runtime to run them.
public struct ShellHost: Sendable {
    public let workspace: Workspace
    public let remote: (any RemoteShell)?
    /// Linux on the iPhone, in builds that have it.
    public let linux: (any LinuxMachine)?
    public let runtime: (any ScriptRuntime)?
    /// Where `{{secret:name}}` finds its value; without one, references fail.
    public let secrets: SecretStore?
    public let session: URLSession

    public init(workspace: Workspace, remote: (any RemoteShell)?, linux: (any LinuxMachine)? = nil, runtime: (any ScriptRuntime)?, secrets: SecretStore? = nil, session: URLSession = .shared) {
        self.workspace = workspace
        self.remote = remote
        self.linux = linux
        self.runtime = runtime
        self.secrets = secrets
        self.session = session
    }

    /// The programs every shell has, whatever was saved in `commands/`.
    static let builtInNames: Set<String> = ["curl", "ssh", "scp", "linux", runSkillProgramName, "secret", "echo", "true", "false", "help"]

    /// The programs by name, with `help` listing them. `problems` says which saved commands couldn't be loaded.
    public func programs() -> (programs: [ShellProgram], problems: [String]) {
        var programs = BuiltinPrograms(workspace: workspace, remote: remote, secrets: secrets, session: session).programs
        if let linux { programs.append(linuxProgram(machine: linux, secrets: secrets)) }
        if runtime != nil || linux != nil {
            programs.append(runSkillProgram(workspace: workspace, runtime: runtime, linux: linux, secrets: secrets))
        }
        var problems: [String] = []
        if let runtime {
            let saved = savedCommands(workspace: workspace, runtime: runtime, reservedNames: Set(programs.map(\.name) + ["help"]))
            programs += saved.programs
            problems = saved.problems
        }
        let listing = programs.map { "\($0.usage)\n    \($0.summary)" }.joined(separator: "\n")
        programs.append(ShellProgram(name: "help", usage: "help", summary: "list the programs") { _ in
            ShellOutput(stdout: Data((listing + "\n").utf8))
        })
        return (programs, problems)
    }

    /// Runs a command line, returning its output as the model sees it and the last command's exit code.
    public func run(_ text: String, timeout: Int = ShellRunner.defaultTimeout) async throws -> (output: String, exitCode: Int) {
        let script = try ShellScript(parsing: text)
        let runner = ShellRunner(workspace: workspace, programs: programs().programs)
        return try await withTimeout(seconds: timeout) {
            try await runner.run(script, timeout: timeout)
        }
    }
}

/// A command line on the iPhone, running `programs`.
public func shellTool(workspace: Workspace, programs: [ShellProgram]) -> AgentTool {
    AgentTool(
        name: shellToolName,
        label: "Run command",
        description: shellToolDescription(programs: programs),
        parameters: [
            "type": "object",
            "properties": .object([
                "command": ["type": "string", "description": "The command line to run"],
                "timeout": ["type": "number", "description": .string("Seconds before the command is stopped (default \(ShellRunner.defaultTimeout), at most \(ShellRunner.maximumTimeout))")],
            ]),
            "required": .array(["command"]),
        ]
    ) { _, arguments, _ in
        let script = try ShellScript(parsing: arguments["command"]?.stringValue ?? "")
        let timeout = min(max(1, arguments["timeout"]?.intValue ?? ShellRunner.defaultTimeout), ShellRunner.maximumTimeout)
        let runner = ShellRunner(workspace: workspace, programs: programs)
        let (output, exitCode) = try await withTimeout(seconds: timeout) {
            try await runner.run(script, timeout: timeout)
        }
        return AgentToolResult(text: output, isError: exitCode != 0)
    }
}

func shellToolDescription(programs: [ShellProgram]) -> String {
    let remote = programs.contains { $0.name == "ssh" }
    let linux = programs.contains { $0.name == "linux" }
    let listing = programs.map { "- \($0.usage): \($0.summary)" }.joined(separator: "\n")
    let secrets = programs.contains { $0.name == "secret" } ? "\n" + """
        Credentials stay out of this conversation. Write {{secret:name}} where a saved one belongs, in curl's URL, \
        headers, -d, --json or -u\(remote ? ", or in a command for ssh" : "")\(linux ? ", or as a variable in linux 'TOKEN={{secret:name}} …'" : ""): the app fills it in as it's sent, only for \
        the hosts the secret is for\(linux ? " (in Linux any secret works, so give it only to a program that needs it)" : ""), and output shows the reference instead of the value. When a response will contain \
        a credential (a sign-in's token, a new key), add --secret name=field to curl to save that field of the JSON \
        instead of printing it. For a credential the user has, ask them to add it in Settings → Secrets, never to \
        send it in the chat.
        """ : ""
    return """
        Run a command line on the \(ThisDevice.name). Only these programs exist:
        \(listing)
        Commands can be joined with ;, && and ||, and output redirected with > file, >> file, 2>&1 and > /dev/null. \
        There are no pipes, variables, globs or other programs here\(remote ? ", but anything inside quotes after ssh runs in the remote computer's shell" : "")\(linux ? ", and anything inside quotes after linux runs in Linux's shell" : ""). \
        Paths are in the workspace. Output is limited to \(ShellRunner.outputLimit / 1024)KB.\(secrets)
        """
}

/// Runs `body`, failing when it takes longer than `seconds` or the caller is cancelled. The body is cancelled then,
/// but not waited for: work that ignores cancellation (a network future, a script) mustn't hold the command up.
func withTimeout<T: Sendable>(seconds: Int, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task { try await body() }
    let outcome = Outcome<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            outcome.wait(continuation)
            Task { outcome.finish(await task.result) }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                outcome.finish(.failure(ShellError("The command was stopped after \(seconds) seconds. Raise timeout if it needs longer.")))
                task.cancel()
            }
        }
    } onCancel: {
        outcome.finish(.failure(CancellationError()))
        task.cancel()
    }
}

/// The first of several results, delivered once.
private final class Outcome<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?

    func wait(_ continuation: CheckedContinuation<T, Error>) {
        lock.withLock {
            if let result { continuation.resume(with: result) } else { self.continuation = continuation }
        }
    }

    func finish(_ result: Result<T, Error>) {
        lock.withLock {
            guard self.result == nil else { return }
            self.result = result
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}

/// A workspace file the shell may write: AGENTS.md, skills/, commands/, views/ and memory/ go through write and edit,
/// which review or label the change as they should.
func shellWritableURL(_ path: String, in workspace: Workspace) throws -> URL {
    let url = try workspace.resolve(path)
    let relative = workspace.relativePath(url)
    // Not the agent's own files in another folder, on a computer: those are changed with write and edit too.
    guard Workspace(root: workspace.root).contains(url) else {
        throw ShellError("The shell can't write \(relative): it writes only in the workspace.")
    }
    guard WritePolicy(path: relative) == .ordinary else {
        throw ShellError("The shell can't write \(relative): change AGENTS.md, skills/, commands/, views/ and memory/ with write or edit.")
    }
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
        throw ShellError("\(relative) is a directory. Name the file to write.")
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return url
}

/// Runs a parsed command line with a set of programs.
public struct ShellRunner: Sendable {
    public static let outputLimit = 48 * 1024
    public static let defaultTimeout = 120
    public static let maximumTimeout = 1800

    let workspace: Workspace
    let programs: [String: ShellProgram]

    init(workspace: Workspace, programs: [ShellProgram]) {
        self.workspace = workspace
        self.programs = Dictionary(programs.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The commands' output, in order, and the last command's exit code.
    func run(_ script: ShellScript, timeout: Int) async throws -> (String, Int) {
        var text = ""
        var lastExit = 0
        var ran = 0
        for step in script.steps {
            switch step.condition {
            case .always: break
            case .ifSucceeded: guard lastExit == 0 else { continue }
            case .ifFailed: guard lastExit != 0 else { continue }
            }
            try Task.checkCancellation()
            let command = step.command
            var output = try await program(named: command.name).run(
                ShellInvocation(arguments: command.arguments, stdout: command.stdout, timeout: timeout))
            ran += 1
            if output.wroteRedirect {
                output.stdout = Data()
            } else if case let .file(path, append) = command.stdout {
                try save(output.stdout, to: path, append: append)
                output.stdout = Data()
            } else if command.stdout == .discard {
                output.stdout = Data()
            }
            switch command.stderr {
            case .discard: output.stderr = ""
            case .toStdout, nil: break
            }
            text += Self.describe(output.stdout)
            if !output.stderr.isEmpty {
                if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
                text += output.stderr
            }
            lastExit = output.exitCode
        }
        var result = Self.limited(text.trimmingCharacters(in: .newlines))
        if lastExit != 0 { result += (result.isEmpty ? "" : "\n\n") + "[exit code \(lastExit)]" }
        if result.isEmpty { result = ran == 0 ? "(nothing ran)" : "(no output)" }
        return (result, lastExit)
    }

    private func program(named name: String) throws -> ShellProgram {
        if let program = programs[name] { return program }
        let available = programs.keys.sorted().joined(separator: ", ")
        let hint = switch name {
        case "sh", "bash", "zsh", "sudo", "cd", "export":
            programs["linux"] != nil ? " Run it in Linux with linux '…'."
                : programs["ssh"] != nil ? " The \(ThisDevice.name) has no shell: run it on a computer with ssh user@host '…'." : " The \(ThisDevice.name) has no shell."
        case "cat", "ls", "mkdir", "rm", "mv", "cp", "head", "tail", "grep", "find", "touch":
            " Use the file tools (read, write, edit, ls, find, grep) for workspace files."
        default:
            programs["linux"] != nil ? " Run it in Linux with linux '…', installing it with apk add if it's missing."
                : " Use javascript for processing data, or save a command in commands/ for work you'll repeat."
        }
        throw ShellError("\(name) isn't available. The programs here are: \(available).\(hint)")
    }

    private func save(_ data: Data, to path: String, append: Bool) throws {
        let url = try shellWritableURL(path, in: workspace)
        if append, let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url)
        }
    }

    /// Text as it is; anything else said in a line, since the model can't read bytes.
    static func describe(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let text = String(data: data, encoding: .utf8), !text.contains("\u{0}") { return text }
        return "[\(data.count) bytes of binary output: save it to a file with -o or >]\n"
    }

    /// The start and end of long output, which hold the most useful lines.
    static func limited(_ text: String) -> String {
        let bytes = text.utf8.count
        guard bytes > outputLimit else { return text }
        let half = outputLimit / 2
        let head = String(decoding: text.utf8.prefix(half), as: UTF8.self)
        let tail = String(decoding: text.utf8.suffix(half), as: UTF8.self)
        return "\(head)\n\n[… \(bytes - outputLimit) bytes cut. Save the output to a file with > and read parts of it, or narrow the command.]\n\n\(tail)"
    }
}
