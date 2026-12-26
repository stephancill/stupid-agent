import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAI
import PiTools

/// A command the agent saved in `commands/<name>.js`: a shell program written in JavaScript, run in the app's script
/// runtime (the `ios` tool's) without a review of its own, because changes under `commands/` are always reviewed.
///
/// The first line declares it: `// command: {"description": "...", "usage": "name <args>"}`. The rest is the body of
/// an async function that reads its arguments from `argv` (an array of strings) and returns its output: a string
/// (stdout), `{stdout, stderr, exitCode}`, or nothing. A throw prints the error and exits 1; `host.log` lines go to
/// stderr.
public struct SavedCommand: Sendable, Equatable {
    public var name: String
    public var description: String
    public var usage: String
    public var body: String

    public static let headerPrefix = "// command:"

    public static func parse(name: String, source: String) throws -> SavedCommand {
        let file = "\(AgentFiles.commandsDirectory)/\(name).js"
        guard name.range(of: "^[a-z][a-z0-9_-]{0,63}$", options: .regularExpression) != nil else {
            throw WorkspaceError("\(file): command names are lowercase letters, digits, - and _, starting with a letter")
        }
        let lines = source.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix(headerPrefix) else {
            throw WorkspaceError("\(file): the first line must be \(headerPrefix) {\"description\": ..., \"usage\": ...}")
        }
        guard
            let object = try? JSONSerialization.jsonObject(with: Data(first.dropFirst(headerPrefix.count).utf8)) as? [String: Any],
            let description = object["description"] as? String, !description.isEmpty
        else {
            throw WorkspaceError("\(file): the \(headerPrefix) line isn't JSON with a description")
        }
        let usage = (object["usage"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
        return SavedCommand(name: name, description: description, usage: usage, body: lines.count > 1 ? String(lines[1]) : "")
    }

    /// The source a run executes: the arguments as `argv`, then the body.
    public func source(arguments: [String]) throws -> String {
        let data = try JSONEncoder().encode(arguments)
        return "const argv = \(String(decoding: data, as: UTF8.self));\n\(body)"
    }

    /// A finished run as a program's output.
    static func output(of run: ScriptRun) -> ShellOutput {
        let logs = run.logs.map { $0 + "\n" }.joined()
        let value = try? JSONDecoder().decode(JSONValue.self, from: Data(run.json.utf8))
        guard run.ok else {
            let message = value?.objectValue?["message"]?.stringValue ?? run.json
            return .failure(logs + message, exitCode: 1)
        }
        switch value {
        case nil, .null?:
            return ShellOutput(stderr: logs)
        case let .string(text)?:
            return ShellOutput(stdout: Data(text.utf8), stderr: logs)
        case let .object(object)? where object.keys.contains("stdout") || object.keys.contains("stderr") || object.keys.contains("exitCode"):
            var stdout = object["stdout"]?.stringValue ?? ""
            if !stdout.isEmpty, !stdout.hasSuffix("\n") { stdout += "\n" }
            var stderr = logs + (object["stderr"]?.stringValue ?? "")
            if !stderr.isEmpty, !stderr.hasSuffix("\n") { stderr += "\n" }
            return ShellOutput(stdout: Data(stdout.utf8), stderr: stderr, exitCode: object["exitCode"]?.intValue ?? 0)
        default:
            return ShellOutput(stdout: Data((run.json + "\n").utf8), stderr: logs)
        }
    }
}

/// The commands saved in the workspace's `commands/` folder, sorted by name. One that doesn't parse, or whose name is
/// a built-in program's, is reported in `problems` so the agent can fix it.
func savedCommands(workspace: Workspace, runtime: any ScriptRuntime, reservedNames: Set<String>) -> (programs: [ShellProgram], problems: [String]) {
    guard
        let directory = try? workspace.resolve(AgentFiles.commandsDirectory),
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
    else { return ([], []) }
    var programs: [ShellProgram] = []
    var problems: [String] = []
    for file in names.sorted() where file.hasSuffix(".js") {
        let name = String(file.dropLast(3))
        do {
            guard !reservedNames.contains(name) else {
                throw WorkspaceError("\(AgentFiles.commandsDirectory)/\(file): \(name) is a built-in program's name; rename the file")
            }
            let source = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            let command = try SavedCommand.parse(name: name, source: source)
            programs.append(ShellProgram(
                name: command.name, usage: command.usage,
                summary: "\(command.description) (saved command \(AgentFiles.commandsDirectory)/\(file))"
            ) { invocation in
                let run = try await runtime.run(source: try command.source(arguments: invocation.arguments), timeout: .seconds(invocation.timeout))
                return SavedCommand.output(of: run)
            })
        } catch {
            problems.append(error.localizedDescription)
        }
    }
    return (programs, problems)
}

/// A function scripts call with `host.call(name, params)`, answered by the app.
public typealias ScriptHostFunction = @Sendable (JSONValue) async throws -> JSONValue

/// What scripts get beyond the iOS SDK: SSH with the app's key, downloads into the workspace, and the shell itself, so
/// a saved command can build on the others. `shell` has no script runtime: the runtime runs one script at a time, so
/// a script can't run a saved command (it would wait for itself).
public func scriptHostFunctions(shell: ShellHost) -> [String: ScriptHostFunction] {
    @Sendable func string(_ params: JSONValue, _ key: String) throws -> String {
        guard let value = params.objectValue?[key]?.stringValue, !value.isEmpty else { throw ShellError("\(key) is missing.") }
        return value
    }
    @Sendable func destination(_ params: JSONValue) throws -> SSHDestination {
        try SSHDestination.parse(string(params, "destination"), port: params.objectValue?["port"]?.intValue, user: nil)
    }
    @Sendable func remote() throws -> any RemoteShell {
        guard let remote = shell.remote else { throw ShellError("SSH isn't available in this app.") }
        return remote
    }
    let workspace = shell.workspace
    let builtins = BuiltinPrograms(workspace: workspace, remote: shell.remote, secrets: shell.secrets, session: shell.session)

    return [
        "exec": { params in
            let timeout = min(max(1, params.objectValue?["timeout"]?.intValue ?? ShellRunner.defaultTimeout), ShellRunner.maximumTimeout)
            let (output, exitCode) = try await shell.run(try string(params, "command"), timeout: timeout)
            return ["output": .string(output), "exitCode": .number(Double(exitCode))]
        },
        "ssh.run": { params in
            let notes = Notes()
            let destination = try destination(params)
            let command = try builtins.remoteCommand(try string(params, "command"), on: destination)
            let result: RemoteCommandResult
            do {
                result = try await remote().run(command, on: destination, notes: notes.add)
            } catch let error where !(error is CancellationError) {
                throw ShellError(try shell.secrets?.redact(error.localizedDescription) ?? error.localizedDescription)
            }
            let output = try builtins.redacted(ShellOutput(
                stdout: result.stdout, stderr: notes.text + String(decoding: result.stderr, as: UTF8.self), exitCode: result.exitCode))
            return [
                "stdout": .string(String(decoding: output.stdout, as: UTF8.self)),
                "stderr": .string(output.stderr),
                "exitCode": .number(Double(output.exitCode)),
            ]
        },
        "ssh.download": { params in
            let local = try builtins.writableURL(try string(params, "path"))
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("scp-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            let bytes = try await remote().download(try string(params, "remotePath"), from: try destination(params), to: temporary, notes: { _ in })
            try builtins.place(temporary, at: local)
            return ["path": .string(workspace.relativePath(local)), "bytes": .number(Double(bytes))]
        },
        "ssh.upload": { params in
            let local = try workspace.resolve(try string(params, "path"))
            guard FileManager.default.fileExists(atPath: local.path) else { throw ShellError("\(try string(params, "path")): no such file.") }
            let remotePath = params.objectValue?["remotePath"]?.stringValue ?? ""
            let written = try await remote().upload(local, to: remotePath, on: try destination(params), notes: { _ in })
            return ["remotePath": .string(written)]
        },
        "download": { params in
            let raw = try string(params, "url")
            let object = params.objectValue ?? [:]
            let headerValues = object["headers"]?.objectValue ?? [:]
            let use = try SecretUse(
                headerValues.values.compactMap(\.stringValue) + [object["body"]?.stringValue ?? ""], url: raw, program: "download", store: shell.secrets)
            let captures = try object["secret"]?.stringValue.map { [try SecretCapture(parsing: $0)] } ?? []
            var request = URLRequest(url: try BuiltinPrograms.url(from: use.fill(raw, as: .url), program: "download"))
            if let method = object["method"]?.stringValue { request.httpMethod = method.uppercased() }
            for (name, value) in headerValues {
                if let value = value.stringValue { request.setValue(try use.header(value), forHTTPHeaderField: name) }
            }
            if let body = object["body"]?.stringValue {
                let json = request.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("json") == true
                request.httpBody = Data(use.fill(body, as: json ? .json : .plain).utf8)
            }
            let (temporary, response): (URL, URLResponse)
            do {
                (temporary, response) = try await shell.session.download(for: request, delegate: SecretRedirectGuard(use))
            } catch let error where !use.secrets.isEmpty && !(error is CancellationError) {
                throw ShellError(try shell.secrets?.redact(error.localizedDescription) ?? error.localizedDescription)
            }
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse else { throw ShellError("\(raw) didn't answer over HTTP.") }
            var headers: JSONObject = [:]
            for (name, value) in http.allHeaderFields { headers["\(name)".lowercased()] = .string(try shell.secrets?.redact("\(value)") ?? "\(value)") }
            if let stopped = BuiltinPrograms.stoppedRedirect(http, use: use) { throw ShellError(stopped) }
            if !captures.isEmpty {
                try SecretCapture.apply(captures, to: try Data(contentsOf: temporary), response: http, store: shell.secrets).body.write(to: temporary)
            }
            try shell.secrets?.redact(file: temporary)
            var result: JSONObject = ["status": .number(Double(http.statusCode)), "headers": .object(headers)]
            if let path = object["path"]?.stringValue {
                let local = try builtins.writableURL(path)
                try builtins.place(temporary, at: local)
                let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64) ?? 0
                result["path"] = .string(workspace.relativePath(local))
                result["bytes"] = .number(Double(size))
            } else {
                result["text"] = .string(String(decoding: (try? Data(contentsOf: temporary)) ?? Data(), as: UTF8.self))
            }
            return .object(result)
        },
    ]
}
