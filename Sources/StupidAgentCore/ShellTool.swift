import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAgent
import PiAI
import PiTools

public let shellToolName = "shell"

/// What an `ssh` command printed and how it exited.
public struct RemoteCommandResult: Sendable {
    public var stdout: Data
    public var stderr: Data
    public var exitCode: Int

    public init(stdout: Data, stderr: Data, exitCode: Int) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}

/// Connections to other computers over SSH, with the app's own key. The app supplies one (Citadel, in
/// `StupidAgentSSH`); without it `ssh` and `scp` fail.
public protocol RemoteShell: Sendable {
    /// Runs a command, the way `ssh destination command` does. `notes` receives what the user should know about the
    /// connection, such as a host key seen for the first time.
    func run(_ command: String, on destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult
    /// Copies a remote file to a local file, returning the bytes copied.
    func download(_ remotePath: String, from destination: SSHDestination, to local: URL, notes: @escaping @Sendable (String) -> Void) async throws -> Int64
    /// Copies a local file to a remote path; a path that is a directory (or ends in `/`, or is empty) gets the file's
    /// name. Returns the remote path written.
    func upload(_ local: URL, to remotePath: String, on destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) async throws -> String
}

/// Fails loudly with what to do, for the shell's own errors (not a command's exit code).
public struct ShellError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// A command line on the iPhone with the programs it can run there: curl and wget to download into the workspace,
/// ssh and scp for the user's own computers and servers.
public func shellTool(workspace: Workspace, remote: (any RemoteShell)?, session: URLSession = .shared) -> AgentTool {
    AgentTool(
        name: shellToolName,
        label: "Run command",
        description: shellToolDescription(ssh: remote != nil),
        parameters: [
            "type": "object",
            "properties": .object([
                "command": ["type": "string", "description": "The command line to run"],
                "timeout": ["type": "number", "description": .string("Seconds before the command is stopped (default \(ShellRunner.defaultTimeout), at most \(ShellRunner.maximumTimeout))")],
            ]),
            "required": .array(["command"]),
        ]
    ) { _, arguments, _ in
        let text = arguments["command"]?.stringValue ?? ""
        let script = try ShellScript(parsing: text)
        let timeout = min(max(1, arguments["timeout"]?.intValue ?? ShellRunner.defaultTimeout), ShellRunner.maximumTimeout)
        let runner = ShellRunner(workspace: workspace, remote: remote, session: session)
        let (output, exitCode) = try await withTimeout(seconds: timeout) {
            try await runner.run(script)
        }
        return AgentToolResult(text: output, isError: exitCode != 0)
    }
}

func shellToolDescription(ssh: Bool) -> String {
    let sshLines = ssh ? """

        - ssh user@host 'command': run a command on another computer and print its output. The app logs in with its own \
        key, which the user adds to ~/.ssh/authorized_keys on that computer (Settings → SSH shows it; a refused login \
        prints it). There's no terminal: interactive programs, sudo prompts and -t don't work.
        - scp: copy a file between the workspace and a computer: scp user@host:path local, or scp local user@host:path.
        """ : ""
    let remoteShell = ssh ? ", but anything inside quotes after ssh runs in the remote computer's shell" : ""
    return """
        Run a command line on the iPhone. Only these programs exist:
        - curl and wget: download URLs into the workspace (curl -L -o file URL, wget URL) or print them (curl URL). \
        Common options work: -o, -O, -L, -f, -s, -S, -i, -I, -X, -H, -d (also -d @file), --json, -u, -A, -m; wget -O, -P, -q.\(sshLines)
        Commands can be joined with ;, && and ||, and output redirected with > file, >> file, 2>&1 and > /dev/null. \
        There are no pipes, variables, globs or other programs here\(remoteShell). Paths are in the workspace. Output is limited to \(ShellRunner.outputLimit / 1024)KB.
        """
}

/// Runs `body`, failing when it takes longer than `seconds`. The body is cancelled.
func withTimeout<T: Sendable>(seconds: Int, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else {
            throw ShellError("The command was stopped after \(seconds) seconds. Raise timeout if it needs longer.")
        }
        return value
    }
}

/// Runs a parsed command line.
struct ShellRunner: Sendable {
    static let outputLimit = 48 * 1024
    static let defaultTimeout = 120
    static let maximumTimeout = 1800

    let workspace: Workspace
    let remote: (any RemoteShell)?
    let session: URLSession

    /// What one command produced.
    struct Output {
        var stdout = Data()
        var stderr = ""
        var exitCode = 0
        /// The command wrote its `> file` redirect itself, as `curl URL > file` does.
        var wroteRedirect = false

        static func failure(_ message: String, exitCode: Int) -> Output {
            Output(stderr: message.hasSuffix("\n") ? message : message + "\n", exitCode: exitCode)
        }
    }

    /// The commands' output, in order, and the last command's exit code.
    func run(_ script: ShellScript) async throws -> (String, Int) {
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
            var output = try await execute(step.command)
            ran += 1
            if output.wroteRedirect {
                output.stdout = Data()
            } else if case let .file(path, append) = step.command.stdout {
                try save(output.stdout, to: path, append: append)
                output.stdout = Data()
            } else if step.command.stdout == .discard {
                output.stdout = Data()
            }
            switch step.command.stderr {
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

    private func execute(_ command: ShellScript.Command) async throws -> Output {
        switch command.name {
        case "curl": return try await curl(command)
        case "wget": return try await wget(command.arguments)
        case "ssh": return try await ssh(command.arguments)
        case "scp": return try await scp(command.arguments)
        case "echo": return Output(stdout: Data((command.arguments.joined(separator: " ") + "\n").utf8))
        case "true": return Output()
        case "false": return Output(exitCode: 1)
        case "sh", "bash", "zsh", "sudo", "cd", "export":
            throw ShellError("\(command.name) isn't available: the iPhone has no shell. Run it on a computer with ssh user@host '\(command.words.joined(separator: " "))'.")
        case "cat", "ls", "mkdir", "rm", "mv", "cp", "head", "tail", "grep", "find", "touch":
            throw ShellError("\(command.name) isn't available here. Use the file tools (read, write, edit, ls, find, grep) for workspace files, or ssh for a remote computer.")
        default:
            throw ShellError("\(command.name) isn't available. This shell runs curl, wget, ssh and scp (and echo, true, false). Use javascript for processing data, or run programs on a computer with ssh.")
        }
    }

    // MARK: Files

    /// A workspace file the shell may write: AGENTS.md, tools/, views/ and memory/ go through write and edit, which ask
    /// or label the change as they should.
    func writableURL(_ path: String) throws -> URL {
        let url = try workspace.resolve(path)
        let relative = workspace.relativePath(url)
        guard WritePolicy(path: relative) == .setting else {
            throw ShellError("The shell can't write \(relative): change AGENTS.md, tools/, views/ and memory/ with write or edit.")
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw ShellError("\(relative) is a directory. Name the file to write.")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    private func save(_ data: Data, to path: String, append: Bool) throws {
        let url = try writableURL(path)
        if append, let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url)
        }
    }

    /// Moves a finished download into place.
    private func place(_ temporary: URL, at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    // MARK: curl and wget

    struct CurlOptions {
        var url: String?
        var method: String?
        var headers: [(String, String)] = []
        var body: Data?
        var output: String?
        var remoteName = false
        var fail = false
        var silent = false
        var showError = false
        var includeHeaders = false
        var headOnly = false
        var maxTime: Double?
    }

    /// curl's options this shell understands. Others are refused rather than ignored.
    func parseCurl(_ arguments: [String]) throws -> CurlOptions {
        var options = CurlOptions()
        var data: [String] = []
        var index = 0

        func value(for flag: String) throws -> String {
            guard index < arguments.count else { throw ShellError("curl: \(flag) needs a value.") }
            defer { index += 1 }
            return arguments[index]
        }

        func apply(_ flag: String, inlineValue: String?) throws {
            func needed() throws -> String {
                if let inlineValue { return inlineValue }
                return try value(for: flag)
            }
            switch flag {
            case "-L", "--location": break // Redirects are always followed.
            case "-s", "--silent": options.silent = true
            case "-S", "--show-error": options.showError = true
            case "-f", "--fail", "--fail-with-body": options.fail = true
            case "-i", "--include": options.includeHeaders = true
            case "-I", "--head": options.headOnly = true
            case "-O", "--remote-name": options.remoteName = true
            case "--compressed", "-#", "--progress-bar", "--no-progress-meter", "-v", "--verbose", "--create-dirs", "-g", "--globoff":
                break
            case "-o", "--output": options.output = try needed()
            case "-X", "--request": options.method = try needed().uppercased()
            case "-H", "--header":
                let header = try needed()
                guard let colon = header.firstIndex(of: ":") else { throw ShellError("curl: header \"\(header)\" needs a colon: Name: value.") }
                options.headers.append((header[..<colon].trimmingCharacters(in: .whitespaces), header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii": data.append(try needed())
            case "--data-urlencode":
                let raw = try needed()
                if let equals = raw.firstIndex(of: "=") {
                    let encoded = raw[raw.index(after: equals)...].addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? ""
                    data.append("\(raw[..<equals])=\(encoded)")
                } else {
                    data.append(raw.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? raw)
                }
            case "--json":
                data.append(try needed())
                options.headers.append(("Content-Type", "application/json"))
                options.headers.append(("Accept", "application/json"))
            case "-A", "--user-agent": options.headers.append(("User-Agent", try needed()))
            case "-e", "--referer": options.headers.append(("Referer", try needed()))
            case "-u", "--user":
                let credentials = try needed()
                options.headers.append(("Authorization", "Basic " + Data(credentials.utf8).base64EncodedString()))
            case "-m", "--max-time":
                let raw = try needed()
                guard let seconds = Double(raw), seconds > 0 else { throw ShellError("curl: \(raw) isn't a number of seconds.") }
                options.maxTime = seconds
            case "--url":
                options.url = try needed()
            case "--retry", "--connect-timeout", "--retry-delay", "--retry-max-time":
                _ = try needed()
            case "-k", "--insecure":
                throw ShellError("curl: -k isn't supported: certificates are always checked.")
            default:
                throw ShellError("curl: \(flag) isn't supported here. Supported: -o, -O, -L, -f, -s, -S, -i, -I, -X, -H, -d, --data-urlencode, --json, -u, -A, -e, -m.")
            }
        }

        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument.hasPrefix("--"), argument.count > 2 {
                if let equals = argument.firstIndex(of: "=") {
                    try apply(String(argument[..<equals]), inlineValue: String(argument[argument.index(after: equals)...]))
                } else {
                    try apply(argument, inlineValue: nil)
                }
            } else if argument.hasPrefix("-"), argument.count > 1 {
                // Clustered short options, such as -fsSL or -sLo file; a value may follow in the same word (-ofile).
                let letters = Array(argument.dropFirst())
                var position = 0
                while position < letters.count {
                    let flag = "-\(letters[position])"
                    position += 1
                    let takesValue = ["-o", "-X", "-H", "-d", "-A", "-e", "-u", "-m"].contains(flag)
                    if takesValue, position < letters.count {
                        try apply(flag, inlineValue: String(letters[position...]))
                        break
                    }
                    try apply(flag, inlineValue: nil)
                }
            } else {
                guard options.url == nil else { throw ShellError("curl: one URL per command. Run curl again for the next one.") }
                options.url = argument
            }
        }
        if !data.isEmpty {
            var body = Data()
            for (offset, item) in data.enumerated() {
                if offset > 0 { body.append(Data("&".utf8)) }
                if item.hasPrefix("@") {
                    let path = String(item.dropFirst())
                    let url = try workspace.resolve(path)
                    guard let contents = FileManager.default.contents(atPath: url.path) else { throw ShellError("curl: can't read \(path).") }
                    body.append(contents)
                } else {
                    body.append(Data(item.utf8))
                }
            }
            options.body = body
            if !options.headers.contains(where: { $0.0.lowercased() == "content-type" }) {
                options.headers.append(("Content-Type", "application/x-www-form-urlencoded"))
            }
        }
        return options
    }

    static func url(from raw: String, program: String) throws -> URL {
        // curl and wget read a bare host as a URL; https is the safe guess on iOS, which blocks plain http.
        let text = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil else {
            throw ShellError("\(program): \(raw) isn't an http or https URL.")
        }
        return url
    }

    /// A file name for a URL, the way `curl -O` and wget pick one.
    static func remoteName(for url: URL, fallback: String?) -> String? {
        let name = url.lastPathComponent
        if !name.isEmpty, name != "/" { return name.removingPercentEncoding ?? name }
        return fallback
    }

    private func curl(_ command: ShellScript.Command) async throws -> Output {
        let options = try parseCurl(command.arguments)
        guard let raw = options.url else { throw ShellError("curl: give a URL.") }
        let url = try Self.url(from: raw, program: "curl")
        var request = URLRequest(url: url)
        request.httpMethod = options.method ?? (options.headOnly ? "HEAD" : options.body != nil ? "POST" : "GET")
        for (name, value) in options.headers { request.addValue(value, forHTTPHeaderField: name) }
        if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue("curl/8.7.1", forHTTPHeaderField: "User-Agent") }
        request.httpBody = options.body
        if let maxTime = options.maxTime { request.timeoutInterval = maxTime }

        var outputPath = options.output
        if options.remoteName, outputPath == nil {
            guard let name = Self.remoteName(for: url, fallback: nil) else {
                throw ShellError("curl: -O needs a URL that ends in a file name. Use -o name instead.")
            }
            outputPath = name
        }
        // `curl URL > file` downloads straight to the file rather than through memory.
        if outputPath == nil, case let .file(path, append: false) = command.stdout { outputPath = path }
        if outputPath == "-" { outputPath = nil }

        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await session.download(for: request)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            return .failure(options.silent && !options.showError ? "" : "curl: \(error.localizedDescription)", exitCode: Self.curlExitCode(for: error))
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { return .failure("curl: not an HTTP response", exitCode: 1) }

        let headerText = Self.headerText(http)
        if options.fail, http.statusCode >= 400 {
            let message = "curl: (22) The requested URL returned error: \(http.statusCode)"
            return .failure(options.silent && !options.showError ? "" : message, exitCode: 22)
        }
        if options.headOnly {
            return Output(stdout: Data(headerText.utf8))
        }
        if let outputPath {
            let destination = try writableURL(outputPath)
            try place(temporary, at: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            var note = "Saved \(Self.byteCount(size)) to \(workspace.relativePath(destination)) (HTTP \(http.statusCode)"
            if let type = http.mimeType { note += ", \(type)" }
            note += ")"
            var output = Output(stderr: note + "\n")
            if options.includeHeaders { output.stdout = Data(headerText.utf8) }
            // The redirect was used as the output file, so there's nothing left to write to it.
            if case .file = command.stdout, options.output == nil, !options.remoteName {
                output.stdout = Data()
                output.wroteRedirect = true
            }
            return output
        }
        var body = (try? Data(contentsOf: temporary)) ?? Data()
        if options.includeHeaders { body = Data(headerText.utf8) + body }
        return Output(stdout: body)
    }

    static func headerText(_ response: HTTPURLResponse) -> String {
        var text = "HTTP \(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode))\r\n"
        for (name, value) in response.allHeaderFields.sorted(by: { "\($0.key)" < "\($1.key)" }) {
            text += "\(name): \(value)\r\n"
        }
        return text + "\r\n"
    }

    static func curlExitCode(for error: Error) -> Int {
        switch (error as? URLError)?.code {
        case .cannotFindHost, .dnsLookupFailed: 6
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet: 7
        case .timedOut: 28
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .secureConnectionFailed: 60
        default: 1
        }
    }

    static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func wget(_ arguments: [String]) async throws -> Output {
        var output: String?
        var directory: String?
        var quiet = false
        var headers: [(String, String)] = []
        var urls: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            func value() throws -> String {
                guard index < arguments.count else { throw ShellError("wget: \(argument) needs a value.") }
                defer { index += 1 }
                return arguments[index]
            }
            switch argument {
            case "-O": output = try value()
            case _ where argument.hasPrefix("--output-document="): output = String(argument.dropFirst("--output-document=".count))
            case "-P": directory = try value()
            case _ where argument.hasPrefix("--directory-prefix="): directory = String(argument.dropFirst("--directory-prefix=".count))
            case "-q", "--quiet", "-nv", "--no-verbose", "-c", "--continue", "--content-disposition", "-nc", "--no-clobber", "--show-progress":
                if argument == "-q" || argument == "--quiet" { quiet = true }
            case "--header":
                let header = try value()
                guard let colon = header.firstIndex(of: ":") else { throw ShellError("wget: header \"\(header)\" needs a colon.") }
                headers.append((header[..<colon].trimmingCharacters(in: .whitespaces), header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            case "-U", "--user-agent": headers.append(("User-Agent", try value()))
            case _ where argument.hasPrefix("-"):
                throw ShellError("wget: \(argument) isn't supported here. Supported: -O, -P, -q, --header, -U. curl has more options.")
            default: urls.append(argument)
            }
        }
        guard urls.count == 1, let raw = urls.first else { throw ShellError("wget: give one URL.") }
        let url = try Self.url(from: raw, program: "wget")
        var request = URLRequest(url: url)
        for (name, value) in headers { request.addValue(value, forHTTPHeaderField: name) }
        if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue("Wget/1.24.5", forHTTPHeaderField: "User-Agent") }

        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await session.download(for: request)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            return .failure("wget: \(error.localizedDescription)", exitCode: 4)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { return .failure("wget: not an HTTP response", exitCode: 1) }
        guard http.statusCode < 400 else {
            return .failure("wget: ERROR \(http.statusCode): \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))", exitCode: 8)
        }
        if output == "-" {
            return Output(stdout: (try? Data(contentsOf: temporary)) ?? Data())
        }
        let path: String
        if let output {
            path = output
        } else {
            let name = Self.remoteName(for: http.url ?? url, fallback: "index.html") ?? "index.html"
            let base = directory.map { $0.hasSuffix("/") ? $0 + name : $0 + "/" + name } ?? name
            // wget keeps an existing file and adds .1, .2, … to the new one.
            var candidate = base
            var number = 1
            while FileManager.default.fileExists(atPath: try workspace.resolve(candidate).path) {
                candidate = "\(base).\(number)"
                number += 1
            }
            path = candidate
        }
        let destination = try writableURL(path)
        try place(temporary, at: destination)
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
        return quiet ? Output() : Output(stderr: "Saved \(Self.byteCount(size)) to \(workspace.relativePath(destination))\n")
    }

    // MARK: ssh and scp

    struct SSHCommand: Equatable {
        var destination: SSHDestination
        var command: String
        var connectTimeout: Int?
    }

    static func parseSSH(_ arguments: [String]) throws -> SSHCommand {
        var port: Int?
        var user: String?
        var connectTimeout: Int?
        var index = 0
        func value(_ flag: String) throws -> String {
            guard index < arguments.count else { throw ShellError("ssh: \(flag) needs a value.") }
            defer { index += 1 }
            return arguments[index]
        }
        while index < arguments.count, arguments[index].hasPrefix("-"), arguments[index] != "--" {
            let argument = arguments[index]
            index += 1
            var letters = Array(argument.dropFirst())
            while !letters.isEmpty {
                let letter = letters.removeFirst()
                let rest = letters.isEmpty ? nil : String(letters)
                switch letter {
                case "p":
                    let raw = try rest ?? value("-p")
                    guard let parsed = Int(raw) else { throw ShellError("ssh: \(raw) isn't a port.") }
                    port = parsed
                    letters = []
                case "l":
                    user = try rest ?? value("-l")
                    letters = []
                case "o":
                    let option = try rest ?? value("-o")
                    letters = []
                    let parts = option.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    let key = parts.first?.lowercased() ?? ""
                    let setting = parts.count > 1 ? parts[1] : ""
                    switch key {
                    case "connecttimeout":
                        guard let seconds = Int(setting) else { throw ShellError("ssh: ConnectTimeout needs seconds.") }
                        connectTimeout = seconds
                    case "port":
                        guard let parsed = Int(setting) else { throw ShellError("ssh: \(setting) isn't a port.") }
                        port = parsed
                    case "user": user = setting
                    // New hosts are trusted on first use and changed keys refused, whatever these say.
                    case "batchmode", "stricthostkeychecking", "serveraliveinterval", "serveralivecountmax", "loglevel": break
                    default: throw ShellError("ssh: -o \(parts.first ?? option) isn't supported here.")
                    }
                case "T", "q", "n", "x", "4", "6", "C": break
                case "t": throw ShellError("ssh: there's no terminal here, so -t doesn't work. Run commands that don't need one.")
                case "i": throw ShellError("ssh: the app logs in with its own key (Settings → SSH), so -i doesn't apply.")
                case "L", "R", "D", "W", "J", "A", "N", "f":
                    throw ShellError("ssh: -\(letter) (forwarding, jump hosts, background) isn't supported. Run a command: ssh user@host 'command'.")
                default: throw ShellError("ssh: -\(letter) isn't supported here.")
                }
            }
        }
        if index < arguments.count, arguments[index] == "--" { index += 1 }
        guard index < arguments.count else { throw ShellError("ssh: give a destination and a command: ssh user@host 'command'.") }
        let destination = try SSHDestination.parse(arguments[index], port: port, user: user)
        let command = arguments[(index + 1)...].joined(separator: " ")
        guard !command.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ShellError("ssh: give a command to run: ssh \(destination) 'command'. There's no interactive session here.")
        }
        return SSHCommand(destination: destination, command: command, connectTimeout: connectTimeout)
    }

    private func requireRemote(_ program: String) throws -> any RemoteShell {
        guard let remote else { throw ShellError("\(program) isn't available in this app.") }
        return remote
    }

    private func ssh(_ arguments: [String]) async throws -> Output {
        let parsed = try Self.parseSSH(arguments)
        let remote = try requireRemote("ssh")
        let notes = Notes()
        do {
            let result = try await remote.run(parsed.command, on: parsed.destination, notes: notes.add)
            return Output(stdout: result.stdout, stderr: notes.text + String(decoding: result.stderr, as: UTF8.self), exitCode: result.exitCode)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // ssh exits 255 when it can't connect or log in.
            return .failure(notes.text + "ssh: \(error.localizedDescription)", exitCode: 255)
        }
    }

    /// `[user@]host:path`, as scp writes a remote file.
    struct RemotePath: Equatable {
        var destination: SSHDestination
        var path: String
    }

    static func parseRemotePath(_ text: String, port: Int?) throws -> RemotePath? {
        // Local paths: anything with a slash before the first colon, or no colon.
        guard !text.hasPrefix("/"), !text.hasPrefix("."), let colon = Self.hostColon(in: text) else { return nil }
        let host = String(text[..<colon])
        let path = String(text[text.index(after: colon)...])
        guard !host.contains("/") else { return nil }
        return RemotePath(destination: try SSHDestination.parse(host, port: port, user: nil), path: path)
    }

    /// The colon after the host, skipping one inside [IPv6] brackets.
    private static func hostColon(in text: String) -> String.Index? {
        if let close = text.firstIndex(of: "]") {
            return text[close...].firstIndex(of: ":")
        }
        return text.firstIndex(of: ":")
    }

    private func scp(_ arguments: [String]) async throws -> Output {
        var port: Int?
        var paths: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            switch argument {
            case "-P":
                guard index < arguments.count, let value = Int(arguments[index]) else { throw ShellError("scp: -P needs a port.") }
                port = value
                index += 1
            case "-q", "-p", "-C", "-B", "-O", "-s", "-T", "-4", "-6": break
            case "-r": throw ShellError("scp: -r isn't supported: copy one file at a time, or make an archive on the computer with ssh first (tar czf).")
            case "-i": throw ShellError("scp: the app logs in with its own key (Settings → SSH), so -i doesn't apply.")
            case _ where argument.hasPrefix("-") && argument.count > 1: throw ShellError("scp: \(argument) isn't supported here.")
            default: paths.append(argument)
            }
        }
        guard paths.count == 2 else { throw ShellError("scp: give a source and a destination: scp user@host:path file, or scp file user@host:path.") }
        let source = try Self.parseRemotePath(paths[0], port: port)
        let target = try Self.parseRemotePath(paths[1], port: port)
        let remote = try requireRemote("scp")
        let notes = Notes()
        do {
            switch (source, target) {
            case let (source?, nil):
                var localPath = paths[1]
                let resolved = try workspace.resolve(localPath)
                var isDirectory: ObjCBool = false
                let fileName = (source.path as NSString).lastPathComponent
                if localPath.hasSuffix("/") || localPath == "." || (FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
                    guard !fileName.isEmpty else { throw ShellError("scp: name the remote file to copy.") }
                    localPath = (workspace.relativePath(resolved) as NSString).appendingPathComponent(fileName)
                }
                let destination = try writableURL(localPath)
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("scp-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: temporary) }
                let bytes = try await remote.download(source.path, from: source.destination, to: temporary, notes: notes.add)
                try place(temporary, at: destination)
                return Output(stderr: notes.text + "Copied \(Self.byteCount(bytes)) from \(source.destination):\(source.path) to \(workspace.relativePath(destination))\n")
            case let (nil, target?):
                let local = try workspace.resolve(paths[0])
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDirectory) else { throw ShellError("scp: \(paths[0]): no such file.") }
                guard !isDirectory.boolValue else { throw ShellError("scp: \(paths[0]) is a directory; copy one file at a time.") }
                let written = try await remote.upload(local, to: target.path, on: target.destination, notes: notes.add)
                let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64) ?? 0
                return Output(stderr: notes.text + "Copied \(Self.byteCount(size)) from \(workspace.relativePath(local)) to \(target.destination):\(written)\n")
            case (nil, nil):
                throw ShellError("scp: one side must be remote (user@host:path). Use the file tools to copy within the workspace.")
            case (_?, _?):
                throw ShellError("scp: copying between two remote computers isn't supported. Run scp on one of them with ssh.")
            }
        } catch let error as ShellError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failure(notes.text + "scp: \(error.localizedDescription)", exitCode: 1)
        }
    }
}

/// Notes a connection reports, such as a host key seen for the first time, collected for the command's output.
final class Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var add: @Sendable (String) -> Void {
        { [self] line in lock.withLock { lines.append(line) } }
    }

    var text: String {
        lock.withLock { lines.map { $0 + "\n" }.joined() }
    }
}

extension CharacterSet {
    /// Characters left as they are in a form value: unreserved ones.
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}

/// The hosts a command line connects to, for its approval.
public func shellDestinations(_ text: String) -> [String] {
    guard let script = try? ShellScript(parsing: text) else { return [] }
    var hosts: [String] = []
    for step in script.steps {
        let command = step.command
        switch command.name {
        case "ssh":
            if let parsed = try? ShellRunner.parseSSH(command.arguments) { hosts.append(parsed.destination.description) }
        case "scp":
            for argument in command.arguments {
                if let remote = try? ShellRunner.parseRemotePath(argument, port: nil) { hosts.append(remote.destination.description) }
            }
        default: break
        }
    }
    var seen = Set<String>()
    return hosts.filter { seen.insert($0).inserted }
}
