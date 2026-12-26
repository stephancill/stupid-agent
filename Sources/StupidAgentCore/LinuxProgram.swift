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

func linuxProgram(machine: any LinuxMachine) -> ShellProgram {
    ShellProgram(
        name: "linux", usage: "linux 'command' | linux --reset",
        summary: "run a command as root in an Alpine Linux machine on this iPhone, with pipes, variables and real "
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
        guard !command.contains("{{secret:") else {
            throw ShellError("linux: secrets can't be used here, since any program in Linux could read them. Use curl for the request that needs one.")
        }
        let notes = LinuxNotes()
        let result = try await machine.run(command) { notes.add($0) }
        return ShellOutput(
            stdout: result.stdout,
            stderr: notes.text + String(decoding: result.stderr, as: UTF8.self),
            exitCode: result.exitCode)
    }
}

private final class LinuxNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines = ""

    func add(_ line: String) { lock.withLock { lines += line + "\n" } }
    var text: String { lock.withLock { lines } }
}
