#if os(macOS)
import Foundation
import PiAgent
import PiAI
import PiTools

/// The shell on a computer: zsh with the user's login environment, starting in the chat's folder. Like the iPhone's,
/// every command is reviewed before it runs (`ActionReviewer`).
public func computerShellTool(workspace: Workspace) -> AgentTool {
    AgentTool(
        name: shellToolName,
        label: "Run command",
        description: """
            Run a command line with zsh on this computer, starting in the project folder, with the user's login \
            environment (zsh -lc). Pipes, variables, globs and every installed program work. Nothing is typed into it, \
            so don't start interactive programs. The output (stdout and stderr together) is limited to the last \
            \(ShellRunner.outputLimit / 1024)KB.
            """,
        parameters: [
            "type": "object",
            "properties": .object([
                "command": ["type": "string", "description": "The command line to run"],
                "timeout": ["type": "number", "description": .string("Seconds before the command is stopped (default \(ShellRunner.defaultTimeout), at most \(ShellRunner.maximumTimeout))")],
            ]),
            "required": .array(["command"]),
        ]
    ) { _, arguments, _ in
        let command = arguments["command"]?.stringValue ?? ""
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ShellError("Give a command to run.") }
        // Secrets are filled in by the iPhone's programs, only for their hosts; nothing here would keep them to theirs.
        guard !command.contains("{{secret:") else { throw ShellError("Saved secrets can't be used in this computer's shell yet.") }
        let timeout = min(max(1, arguments["timeout"]?.intValue ?? ShellRunner.defaultTimeout), ShellRunner.maximumTimeout)
        let (output, status) = try await runZsh(command, in: workspace.root, timeout: timeout)
        var text = output.isEmpty ? "(no output)" : output
        if status != 0 { text += "\n\n[exit code \(status)]" }
        return AgentToolResult(text: text, isError: status != 0)
    }
}

/// Runs a command line with `zsh -lc` in `folder`, stopping it after `timeout` seconds or when the caller is cancelled.
/// Returns the output's last `ShellRunner.outputLimit` bytes and the exit status.
func runZsh(_ command: String, in folder: URL, timeout: Int) async throws -> (output: String, status: Int32) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-lc", command]
    process.currentDirectoryURL = folder
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let output = OutputTail(limit: ShellRunner.outputLimit)
    pipe.fileHandleForReading.readabilityHandler = { handle in output.append(handle.availableData) }
    let stop = StopReason()

    let status: Int32 = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: ShellError("Couldn't start zsh: \(error.localizedDescription)"))
                return
            }
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                guard process.isRunning else { return }
                stop.set("The command was stopped after \(timeout) seconds. Raise timeout if it needs longer.")
                terminate(process)
            }
        }
    } onCancel: {
        stop.set("Stopped.")
        terminate(process)
    }
    pipe.fileHandleForReading.readabilityHandler = nil
    output.append(pipe.fileHandleForReading.readDataToEndOfFile())
    if let reason = stop.reason { throw ShellError(output.text.isEmpty ? reason : "\(reason) Its output so far:\n\(output.text)") }
    return (output.text, status)
}

/// Asks the process to end, and kills it if it hasn't a moment later.
private func terminate(_ process: Process) {
    guard process.isRunning else { return }
    process.terminate()
    let pid = process.processIdentifier
    Task {
        try? await Task.sleep(for: .seconds(2))
        if process.isRunning { kill(pid, SIGKILL) }
    }
}

/// The last `limit` bytes of output, with a note when the start was dropped.
private final class OutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var dropped = false

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.withLock {
            data.append(chunk)
            if data.count > limit {
                data = Data(data.suffix(limit))
                dropped = true
            }
        }
    }

    var text: String {
        lock.withLock {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            return dropped ? "[Earlier output was cut. Only the last \(limit / 1024)KB is shown.]\n" + text : text
        }
    }
}

/// Why a command was stopped, when it was.
private final class StopReason: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func set(_ reason: String) { lock.withLock { if value == nil { value = reason } } }
    var reason: String? { lock.withLock { value } }
}
#endif
