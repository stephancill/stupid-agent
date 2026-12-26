import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAI
import PiTools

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
/// `StupidAgentSSH`); without it there are no `ssh` and `scp` commands, and scripts' `host.ssh` fails.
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

/// The programs the shell has built in: curl downloads into the workspace, ssh and scp reach the user's
/// computers, and echo, true and false help join commands.
struct BuiltinPrograms: Sendable {
    let workspace: Workspace
    let remote: (any RemoteShell)?
    var secrets: SecretStore? = nil
    let session: URLSession

    var programs: [ShellProgram] {
        var programs = [
            ShellProgram(name: "curl", usage: "curl [-fsSL] [-o file | -O] [-X method] [-H header] [-d data | --json data] [--secret name=field] URL",
                         summary: "download a URL into the workspace or print it") { try await curl($0) },
        ]
        if remote != nil {
            programs += [
                ShellProgram(name: "ssh", usage: "ssh [-p port] user@host 'command'",
                             summary: "run a command on another computer with the app's key (Settings → SSH); no terminal, so no interactive programs or -t") { try await ssh($0.arguments) },
                ShellProgram(name: "scp", usage: "scp [-P port] user@host:path local | scp local user@host:path",
                             summary: "copy one file between the workspace and a computer") { try await scp($0.arguments) },
            ]
        }
        if let secrets {
            programs.append(ShellProgram(
                name: "secret", usage: "secret list | secret rm name",
                summary: "list the saved credentials' names and hosts, or delete one") { try Self.secret($0.arguments, store: secrets) })
        }
        programs += [
            ShellProgram(name: "echo", usage: "echo text", summary: "print text") {
                ShellOutput(stdout: Data(($0.arguments.joined(separator: " ") + "\n").utf8))
            },
            ShellProgram(name: "true", usage: "true", summary: "exit 0") { _ in ShellOutput() },
            ShellProgram(name: "false", usage: "false", summary: "exit 1") { _ in ShellOutput(exitCode: 1) },
        ]
        return programs
    }

    func writableURL(_ path: String) throws -> URL {
        try shellWritableURL(path, in: workspace)
    }

    /// Moves a finished download into place.
    func place(_ temporary: URL, at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    // MARK: secret

    static func secret(_ arguments: [String], store: SecretStore) throws -> ShellOutput {
        switch (arguments.first, arguments.count) {
        case ("list", 1):
            let lines = try store.all().map { "\($0.reference) for \($0.hosts.joined(separator: ", "))\n" }
            return ShellOutput(stdout: Data((lines.isEmpty ? "No secrets saved.\n" : lines.joined()).utf8))
        case ("rm", 2):
            try store.delete(name: arguments[1])
            return ShellOutput(stdout: Data("Deleted the secret \(arguments[1]).\n".utf8))
        default:
            throw ShellError("secret: use secret list or secret rm name. To save one, use curl --secret name=field, or ask the user to add it in Settings → Secrets.")
        }
    }

    /// What a program prints, without the secrets' values.
    func redacted(_ output: ShellOutput) throws -> ShellOutput {
        guard let secrets else { return output }
        var output = output
        output.stdout = try secrets.redact(output.stdout)
        output.stderr = try secrets.redact(output.stderr)
        return output
    }

    // MARK: curl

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
        /// `--secret name=field`, this shell's own option.
        var captures: [SecretCapture] = []
    }

    /// curl's options this shell understands. Others are refused rather than ignored. `use` fills in references to
    /// secrets, once it's known where the request goes.
    func parseCurl(_ arguments: [String], use: SecretUse = .none) throws -> CurlOptions {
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
                options.headers.append((header[..<colon].trimmingCharacters(in: .whitespaces), try use.header(header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces))))
            case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii": data.append(try needed())
            case "--data-urlencode":
                // The value is encoded as it's filled in below, so the reference itself is kept.
                func encode(_ text: String) -> String {
                    var encoded = ""
                    var rest = text[...]
                    for name in SecretReference.names(in: text) {
                        let reference = SecretReference.text(name)
                        guard let range = rest.range(of: reference) else { break }
                        encoded += SecretEncoding.url.encode(String(rest[..<range.lowerBound])) + use.fill(reference, as: .url)
                        rest = rest[range.upperBound...]
                    }
                    return encoded + SecretEncoding.url.encode(String(rest))
                }
                let raw = try needed()
                if let equals = raw.firstIndex(of: "=") {
                    let encoded = encode(String(raw[raw.index(after: equals)...]))
                    data.append("\(raw[..<equals])=\(encoded)")
                } else {
                    data.append(encode(raw))
                }
            case "--json":
                data.append(try needed())
                options.headers.append(("Content-Type", "application/json"))
                options.headers.append(("Accept", "application/json"))
            case "-A", "--user-agent": options.headers.append(("User-Agent", try needed()))
            case "-e", "--referer": options.headers.append(("Referer", try needed()))
            case "-u", "--user":
                let credentials = try needed()
                options.headers.append(("Authorization", "Basic " + Data(use.fill(credentials).utf8).base64EncodedString()))
            case "-m", "--max-time":
                let raw = try needed()
                guard let seconds = Double(raw), seconds > 0 else { throw ShellError("curl: \(raw) isn't a number of seconds.") }
                options.maxTime = seconds
            case "--url":
                options.url = try needed()
            case "--secret":
                options.captures.append(try SecretCapture(parsing: try needed()))
            case "--retry", "--connect-timeout", "--retry-delay", "--retry-max-time":
                _ = try needed()
            case "-k", "--insecure":
                throw ShellError("curl: -k isn't supported: certificates are always checked.")
            default:
                throw ShellError("curl: \(flag) isn't supported here. Supported: -o, -O, -L, -f, -s, -S, -i, -I, -X, -H, -d, --data-urlencode, --json, -u, -A, -e, -m, --secret.")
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
            let json = options.headers.contains { $0.0.lowercased() == "content-type" && $0.1.lowercased().contains("json") }
            var body = Data()
            for (offset, item) in data.enumerated() {
                if offset > 0 { body.append(Data("&".utf8)) }
                if item.hasPrefix("@") {
                    let path = String(item.dropFirst())
                    let url = try workspace.resolve(path)
                    guard let contents = FileManager.default.contents(atPath: url.path) else { throw ShellError("curl: can't read \(path).") }
                    body.append(contents)
                } else {
                    body.append(Data(use.fill(item, as: json ? .json : .plain).utf8))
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
        // curl reads a bare host as a URL; https is the safe guess on iOS, which blocks plain http.
        let text = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil else {
            throw ShellError("\(program): \(raw) isn't an http or https URL.")
        }
        return url
    }

    /// A file name for a URL, the way `curl -O` picks one.
    static func remoteName(for url: URL, fallback: String?) -> String? {
        let name = url.lastPathComponent
        if !name.isEmpty, name != "/" { return name.removingPercentEncoding ?? name }
        return fallback
    }

    func curl(_ command: ShellInvocation) async throws -> ShellOutput {
        try redacted(try await request(command))
    }

    private func request(_ command: ShellInvocation) async throws -> ShellOutput {
        var options = try parseCurl(command.arguments)
        guard let raw = options.url else { throw ShellError("curl: give a URL.") }
        // Where it goes decides which secrets it may carry, so the arguments are read again to fill them in.
        let use = try SecretUse(command.arguments.filter { $0 != raw }, url: raw, program: "curl", store: secrets)
        if !use.secrets.isEmpty { options = try parseCurl(command.arguments, use: use) }
        if options.headOnly, !options.captures.isEmpty { throw ShellError("curl: -I gets no body to save a secret from.") }
        let url = try Self.url(from: use.fill(raw, as: .url), program: "curl")
        var request = URLRequest(url: url)
        request.httpMethod = options.method ?? (options.headOnly ? "HEAD" : options.body != nil ? "POST" : "GET")
        for (name, value) in options.headers { request.addValue(value, forHTTPHeaderField: name) }
        if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue("curl/8.7.1", forHTTPHeaderField: "User-Agent") }
        request.httpBody = options.body
        if let maxTime = options.maxTime { request.timeoutInterval = maxTime }

        var outputPath = options.output
        if options.remoteName, outputPath == nil {
            guard let name = Self.remoteName(for: try Self.url(from: raw, program: "curl"), fallback: nil) else {
                throw ShellError("curl: -O needs a URL that ends in a file name. Use -o name instead.")
            }
            outputPath = name
        }
        // `curl URL > file` downloads straight to the file rather than through memory.
        if outputPath == nil, case let .file(path, append: false) = command.stdout { outputPath = path }
        if outputPath == "-" { outputPath = nil }

        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await session.download(for: request, delegate: SecretRedirectGuard(use))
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
        var notes = ""
        if let location = Self.stoppedRedirect(http, use: use) { notes += "curl: \(location)\n" }
        var exitCode = 0
        if !options.captures.isEmpty {
            let captured = try SecretCapture.apply(options.captures, to: try Data(contentsOf: temporary), response: http, store: secrets)
            try captured.body.write(to: temporary)
            notes += captured.notes.map { "curl: \($0)\n" }.joined()
            if !captured.complete { exitCode = 1 }
        }
        if options.headOnly {
            return ShellOutput(stdout: Data(headerText.utf8))
        }
        if let outputPath {
            let destination = try writableURL(outputPath)
            try secrets?.redact(file: temporary)
            try place(temporary, at: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            var note = "Saved \(Self.byteCount(size)) to \(workspace.relativePath(destination)) (HTTP \(http.statusCode)"
            if let type = http.mimeType { note += ", \(type)" }
            note += ")"
            var output = ShellOutput(stderr: notes + note + "\n", exitCode: exitCode)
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
        return ShellOutput(stdout: body, stderr: notes, exitCode: exitCode)
    }

    /// Says that a redirect wasn't followed because of the request's secrets.
    static func stoppedRedirect(_ response: HTTPURLResponse, use: SecretUse) -> String? {
        guard (300 ..< 400).contains(response.statusCode), let location = response.value(forHTTPHeaderField: "Location"),
              let target = URL(string: location, relativeTo: response.url), !use.mayGo(to: target) else { return nil }
        return "The redirect to \(target.host ?? location) wasn't followed: the request's secrets aren't for that host."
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

    func ssh(_ arguments: [String]) async throws -> ShellOutput {
        let parsed = try Self.parseSSH(arguments)
        let remote = try requireRemote("ssh")
        let command = try remoteCommand(parsed.command, on: parsed.destination)
        let notes = Notes()
        do {
            let result = try await remote.run(command, on: parsed.destination, notes: notes.add)
            return try redacted(ShellOutput(stdout: result.stdout, stderr: notes.text + String(decoding: result.stderr, as: UTF8.self), exitCode: result.exitCode))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // ssh exits 255 when it can't connect or log in.
            return try redacted(.failure(notes.text + "ssh: \(error.localizedDescription)", exitCode: 255))
        }
    }

    /// A command for another computer with its secrets filled in. Its shell reads the value, inside quotes or not, so
    /// only values that mean nothing to a shell are put in.
    func remoteCommand(_ command: String, on destination: SSHDestination) throws -> String {
        let use = try SecretUse(names: SecretReference.names(in: command), host: destination.host, store: secrets)
        for secret in use.secrets where secret.value.range(of: "^[A-Za-z0-9_./+=:@%,-]+$", options: .regularExpression) == nil {
            throw ShellError("The secret \(secret.name) has characters a shell would interpret, so it can't go in a remote command.")
        }
        return use.fill(command)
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

    func scp(_ arguments: [String]) async throws -> ShellOutput {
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
                return ShellOutput(stderr: notes.text + "Copied \(Self.byteCount(bytes)) from \(source.destination):\(source.path) to \(workspace.relativePath(destination))\n")
            case let (nil, target?):
                let local = try workspace.resolve(paths[0])
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDirectory) else { throw ShellError("scp: \(paths[0]): no such file.") }
                guard !isDirectory.boolValue else { throw ShellError("scp: \(paths[0]) is a directory; copy one file at a time.") }
                let written = try await remote.upload(local, to: target.path, on: target.destination, notes: notes.add)
                let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64) ?? 0
                return ShellOutput(stderr: notes.text + "Copied \(Self.byteCount(size)) from \(workspace.relativePath(local)) to \(target.destination):\(written)\n")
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
