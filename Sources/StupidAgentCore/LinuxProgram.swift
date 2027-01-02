import Foundation

/// A Linux machine on the iPhone, for the shell's `linux` command. The app supplies one (`StupidAgentLinux`) in builds
/// made with it; without one there is no `linux` command.
public protocol LinuxMachine: Sendable {
    /// Runs a command in root's shell, in the folder shared with the workspace, starting the machine first when it
    /// isn't running. `notes` receives what the user should know, such as the machine being set up.
    func run(_ command: String, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult
    /// Deletes the machine's disk. The next command sets up a new one. Files in the shared folder stay.
    func reset() async throws
}

public enum LinuxFolder {
    /// The one workspace folder Linux sees. Not the whole workspace: a program there could then change AGENTS.md,
    /// skills/ and commands/ without the review those get.
    public static let name = "projects"
    /// Where it is in Linux.
    public static let guestPath = "/root/projects"
}

/// Secrets in a `linux` command, as `NAME={{secret:name}}`. Programs in Linux can read the value and send it anywhere,
/// so a secret's hosts aren't checked: every saved one works there.
enum LinuxSecrets {
    static func fill(_ command: String, store: SecretStore?) throws -> String {
        let names = SecretReference.names(in: command)
        guard !names.isEmpty else { return command }
        // Only as a variable's value, which keeps it out of a program's arguments and off by-the-way uses.
        var assigned = 0
        var rest = command[...]
        while let match = rest.range(of: #"(^|[\s;&|(])[A-Za-z_][A-Za-z0-9_]*=["']?\{\{secret:[^{}]*\}\}"#, options: .regularExpression) {
            assigned += 1
            rest = rest[match.upperBound...]
        }
        guard assigned == names.count else {
            throw ShellError("linux: a secret can only be a variable's value, such as linux 'TOKEN={{secret:name}} npm publish'.")
        }
        let use = try SecretUse(names: names, host: nil, store: store)
        try use.requireShellSafe(for: "a linux command")
        return use.fill(command)
    }
}

func linuxProgram(machine: any LinuxMachine, secrets: SecretStore? = nil) -> ShellProgram {
    ShellProgram(
        name: "linux", usage: "linux 'command' | linux --reset",
        summary: "run a command as root in an Alpine Linux machine on this \(ThisDevice.name), with pipes, variables and real "
            + "programs: install them with apk add (git, nodejs, npm, python3, build-base). It starts in "
            + "\(LinuxFolder.guestPath), which is the workspace's \(LinuxFolder.name)/ folder and the only part of the "
            + "workspace it sees. It's slow, so raise timeout for installs and builds. Start a server with "
            + "nohup … > server.log 2>&1 & and open http://localhost:port in the browser. --reset deletes the "
            + "machine's disk, but not \(LinuxFolder.name)/"
    ) { invocation in
        let arguments = invocation.arguments
        if arguments == ["--reset"] {
            try await machine.reset()
            return ShellOutput(stdout: Data("Deleted the Linux machine. The next linux command sets up a new one.\n".utf8))
        }
        let command = arguments.joined(separator: " ")
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShellError("linux: give a command in quotes, such as linux 'uname -a'.")
        }
        let filled = try LinuxSecrets.fill(command, store: secrets)
        let notes = LinuxNotes()
        let result = try await machine.run(filled) { notes.add($0) }
        return try linuxOutput(result, notes: notes, secrets: secrets)
    }
}

/// A finished Linux command as a program's output, with saved credentials hidden.
func linuxOutput(_ result: RemoteCommandResult, notes: LinuxNotes, secrets: SecretStore?) throws -> ShellOutput {
    let stderr = notes.text + String(decoding: result.stderr, as: UTF8.self)
    return ShellOutput(
        stdout: try secrets?.redact(result.stdout) ?? result.stdout,
        stderr: try secrets?.redact(stderr) ?? stderr,
        exitCode: result.exitCode)
}

final class LinuxNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines = ""

    func add(_ line: String) { lock.withLock { lines += line + "\n" } }
    var text: String { lock.withLock { lines } }
}
