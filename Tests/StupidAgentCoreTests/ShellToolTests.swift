import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAgent
import PiAI
import PiTools
@testable import StupidAgentCore
import Testing

@Suite struct ShellScriptTests {
    private func words(_ text: String) throws -> [[String]] {
        try ShellScript(parsing: text).steps.map(\.command.words)
    }

    @Test func splitsWordsWithQuotes() throws {
        #expect(try words("curl -L -o 'my file.zip' \"https://example.com/a b\"") == [["curl", "-L", "-o", "my file.zip", "https://example.com/a b"]])
        #expect(try words(#"echo "a \"quoted\" word" it\'s"#) == [["echo", "a \"quoted\" word", "it's"]])
        #expect(try words("echo ''") == [["echo", ""]])
        #expect(try words("ssh me@box 'ls -la | grep x; echo $HOME'") == [["ssh", "me@box", "ls -la | grep x; echo $HOME"]])
        #expect(try words("echo a\\\n  b") == [["echo", "a", "b"]])
        #expect(try words("echo a # a comment") == [["echo", "a"]])
        #expect(try words("echo price$") == [["echo", "price$"]])
    }

    @Test func joinsCommands() throws {
        let script = try ShellScript(parsing: "curl -o a URL && ssh me@box 'ls' || echo failed; echo done\necho next")
        #expect(script.steps.map(\.condition) == [.always, .ifSucceeded, .ifFailed, .always, .always])
        #expect(script.steps.map(\.command.name) == ["curl", "ssh", "echo", "echo", "echo"])
        #expect(try words("echo a;\n\necho b;") == [["echo", "a"], ["echo", "b"]])
    }

    @Test func parsesRedirections() throws {
        let script = try ShellScript(parsing: "ssh me@box 'cat log' > log.txt 2>&1; echo x >> notes.txt 2>/dev/null; echo y >/dev/null")
        #expect(script.steps[0].command.stdout == .file(path: "log.txt", append: false))
        #expect(script.steps[0].command.stderr == .toStdout)
        #expect(script.steps[0].command.words == ["ssh", "me@box", "cat log"])
        #expect(script.steps[1].command.stdout == .file(path: "notes.txt", append: true))
        #expect(script.steps[1].command.stderr == .discard)
        #expect(script.steps[2].command.stdout == .discard)
        // A quoted 2 is an argument.
        #expect(try ShellScript(parsing: "echo '2'>a").steps[0].command.words == ["echo", "2"])
    }

    @Test func refusesWhatItCantRun() {
        for text in ["ls | head", "echo $HOME", "echo \"$HOME\"", "echo `date`", "echo $(date)", "sleep 1 &", "cat < a",
                     "echo 'open", "echo \"open", "&& echo a", "echo a &&", "", "   ", "echo a > ", "(echo a)", "echo a 2> file"] {
            #expect(throws: ShellScript.ParseError.self, "\(text)") { try ShellScript(parsing: text) }
        }
    }

    @Test func parsesDestinations() throws {
        #expect(try SSHDestination.parse("me@box.local", port: nil, user: nil) == SSHDestination(user: "me", host: "box.local"))
        #expect(try SSHDestination.parse("box", port: 2222, user: "pi") == SSHDestination(user: "pi", host: "box", port: 2222))
        #expect(try SSHDestination.parse("ssh://me@10.0.0.2:2200", port: nil, user: nil) == SSHDestination(user: "me", host: "10.0.0.2", port: 2200))
        #expect(try SSHDestination.parse("me@[fe80::1]", port: nil, user: nil) == SSHDestination(user: "me", host: "fe80::1"))
        #expect(throws: ShellScript.ParseError.self) { try SSHDestination.parse("box", port: nil, user: nil) }
        #expect(SSHDestination(user: "me", host: "Box", port: 22).knownHostsName == "box")
        #expect(SSHDestination(user: "me", host: "box", port: 2222).knownHostsName == "[box]:2222")
        #expect(SSHDestination(user: "me", host: "box", port: 2222).description == "me@box:2222")
    }
}

@Suite struct ShellCommandParsingTests {
    private let runner = BuiltinPrograms(workspace: Workspace(root: FileManager.default.temporaryDirectory), remote: nil, session: .shared)

    @Test func parsesCurlOptions() throws {
        let options = try runner.parseCurl(["-fsSLo", "out.zip", "-H", "Accept: text/plain", "--max-time=30", "-X", "put", "https://example.com/a"])
        #expect(options.fail && options.silent && options.showError)
        #expect(options.output == "out.zip")
        #expect(options.headers.map { "\($0.0): \($0.1)" } == ["Accept: text/plain"])
        #expect(options.maxTime == 30)
        #expect(options.method == "PUT")
        #expect(options.url == "https://example.com/a")

        let json = try runner.parseCurl(["--json", "{\"a\":1}", "https://example.com"])
        #expect(json.body == Data("{\"a\":1}".utf8))
        #expect(json.headers.contains { $0.0 == "Content-Type" && $0.1 == "application/json" })

        let form = try runner.parseCurl(["-d", "a=1", "--data-urlencode", "q=hello world", "https://example.com"])
        #expect(String(decoding: form.body ?? Data(), as: UTF8.self) == "a=1&q=hello%20world")

        #expect(throws: ShellError.self) { try runner.parseCurl(["-k", "https://example.com"]) }
        #expect(throws: ShellError.self) { try runner.parseCurl(["--bogus", "https://example.com"]) }
        #expect(throws: ShellError.self) { try runner.parseCurl(["https://a.com", "https://b.com"]) }
        #expect(throws: ShellError.self) { try runner.parseCurl(["-o"]) }
    }

    @Test func parsesSSH() throws {
        let command = try BuiltinPrograms.parseSSH(["-p", "2222", "-o", "ConnectTimeout=5", "-T", "me@box", "ls", "-la"])
        #expect(command.destination == SSHDestination(user: "me", host: "box", port: 2222))
        #expect(command.command == "ls -la")
        #expect(command.connectTimeout == 5)
        #expect(try BuiltinPrograms.parseSSH(["-p2200", "-lme", "box", "uptime"]).destination == SSHDestination(user: "me", host: "box", port: 2200))
        #expect(throws: ShellError.self) { try BuiltinPrograms.parseSSH(["me@box"]) }
        #expect(throws: ShellError.self) { try BuiltinPrograms.parseSSH(["-t", "me@box", "top"]) }
        #expect(throws: ShellError.self) { try BuiltinPrograms.parseSSH(["-i", "key", "me@box", "ls"]) }
        #expect(throws: ShellError.self) { try BuiltinPrograms.parseSSH(["-L", "80:a:80", "me@box", "ls"]) }
        #expect(throws: (any Error).self) { try BuiltinPrograms.parseSSH(["box", "ls"]) }
    }

    @Test func parsesRemotePaths() throws {
        #expect(try BuiltinPrograms.parseRemotePath("me@box:/var/log/syslog", port: nil) == .init(destination: SSHDestination(user: "me", host: "box"), path: "/var/log/syslog"))
        #expect(try BuiltinPrograms.parseRemotePath("me@box:", port: 2222) == .init(destination: SSHDestination(user: "me", host: "box", port: 2222), path: ""))
        #expect(try BuiltinPrograms.parseRemotePath("notes.txt", port: nil) == nil)
        #expect(try BuiltinPrograms.parseRemotePath("./a:b", port: nil) == nil)
        #expect(try BuiltinPrograms.parseRemotePath("dir/a:b", port: nil) == nil)
    }
}

/// A remote computer: answers commands from a table and keeps files in memory.
fileprivate final class FakeRemote: RemoteShell, @unchecked Sendable {
    var files: [String: Data] = [:]
    var commands: [(String, SSHDestination)] = []

    func run(_ command: String, on destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult {
        commands.append((command, destination))
        notes("Added \(destination.knownHostsName) to known hosts.")
        if command == "fail" { return RemoteCommandResult(stdout: Data(), stderr: Data("bad\n".utf8), exitCode: 3) }
        if command == "refuse" { throw ShellError("me@box refused the app's key.") }
        return RemoteCommandResult(stdout: Data("ran \(command)\n".utf8), stderr: Data(), exitCode: 0)
    }

    func download(_ remotePath: String, from destination: SSHDestination, to local: URL, notes: @escaping @Sendable (String) -> Void) async throws -> Int64 {
        guard let data = files[remotePath] else { throw ShellError("No such file") }
        try data.write(to: local)
        return Int64(data.count)
    }

    func upload(_ local: URL, to remotePath: String, on destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) async throws -> String {
        let path = remotePath.isEmpty ? local.lastPathComponent : remotePath
        files[path] = try Data(contentsOf: local)
        return path
    }
}

/// Runs scripts by handing their source to a closure.
fileprivate struct FakeScriptRuntime: ScriptRuntime {
    let respond: @Sendable (String) -> ScriptRun
    func run(source: String, timeout: Duration) async throws -> ScriptRun { respond(source) }
}

/// Serves canned responses to URLSession.
fileprivate final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (Int, Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let (status, body) = Self.responses[url.absoluteString] ?? (404, Data("missing".utf8))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct ShellRunTests {
    private func makeWorkspace() throws -> Workspace {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Workspace(root: url)
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func run(_ text: String, workspace: Workspace, remote: FakeRemote? = FakeRemote(), runtime: (any ScriptRuntime)? = nil) async throws -> AgentToolResult {
        let programs = ShellHost(workspace: workspace, remote: remote, runtime: runtime, session: session()).programs().programs
        let tool = shellTool(workspace: workspace, programs: programs)
        return try await tool.execute("call", ["command": .string(text)], { _ in })
    }

    private func text(_ result: AgentToolResult) -> String {
        result.content.compactMap { if case let .text(text) = $0 { text.text } else { nil } }.joined()
    }

    @Test func downloadsIntoTheWorkspace() async throws {
        let workspace = try makeWorkspace()
        StubProtocol.responses = ["https://example.com/files/data.csv": (200, Data("a,b\n1,2\n".utf8))]
        let result = try await run("curl -fsSL -O https://example.com/files/data.csv && curl -sS -o downloads/data.csv example.com/files/data.csv", workspace: workspace)
        #expect(!result.isError, "\(text(result))")
        #expect(text(result).contains("Saved"))
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("data.csv"), encoding: .utf8) == "a,b\n1,2\n")
        #expect(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("downloads/data.csv").path))

        // curl prints without -o, and writes a redirect straight to the file.
        #expect(text(try await run("curl https://example.com/files/data.csv", workspace: workspace)) == "a,b\n1,2")
        _ = try await run("curl -s https://example.com/files/data.csv > copy.csv", workspace: workspace)
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("copy.csv"), encoding: .utf8) == "a,b\n1,2\n")
    }

    @Test func failsWithCurlExitCodes() async throws {
        let workspace = try makeWorkspace()
        StubProtocol.responses = [:]
        let failed = try await run("curl -f https://example.com/nothing || echo fallback", workspace: workspace)
        #expect(!failed.isError)
        #expect(text(failed).contains("returned error: 404"))
        #expect(text(failed).hasSuffix("fallback"))

        let last = try await run("curl -fsS https://example.com/nothing", workspace: workspace)
        #expect(last.isError)
        #expect(text(last).contains("[exit code 22]"))
    }

    @Test func refusesFilesThatSteerTheAgent() async throws {
        let workspace = try makeWorkspace()
        StubProtocol.responses = ["https://example.com/a.js": (200, Data("x".utf8))]
        for path in ["AGENTS.md", "commands/a.js", "skills/a/SKILL.md", "views/a.js", "memory/a.md", "../outside.txt"] {
            await #expect(throws: (any Error).self, "\(path)") {
                try await run("curl -o \(path) https://example.com/a.js", workspace: workspace)
            }
        }
        await #expect(throws: (any Error).self) { try await run("echo hi > AGENTS.md", workspace: workspace) }
    }

    @Test func runsRemoteCommands() async throws {
        let workspace = try makeWorkspace()
        let remote = FakeRemote()
        let result = try await run("ssh -p 2222 me@box 'uptime; df -h' > status.txt && ssh me@box fail", workspace: workspace, remote: remote)
        #expect(remote.commands.map(\.0) == ["uptime; df -h", "fail"])
        #expect(remote.commands.first?.1 == SSHDestination(user: "me", host: "box", port: 2222))
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("status.txt"), encoding: .utf8) == "ran uptime; df -h\n")
        #expect(result.isError)
        #expect(text(result).contains("bad"))
        #expect(text(result).contains("[exit code 3]"))
        #expect(text(result).contains("Added"))

        let refused = try await run("ssh me@box refuse", workspace: workspace, remote: remote)
        #expect(text(refused).contains("refused the app's key"))
        #expect(text(refused).contains("[exit code 255]"))
    }

    @Test func copiesFilesWithScp() async throws {
        let workspace = try makeWorkspace()
        let remote = FakeRemote()
        remote.files["/etc/hosts"] = Data("127.0.0.1 localhost\n".utf8)
        try Data("report".utf8).write(to: workspace.root.appendingPathComponent("report.txt"))
        let result = try await run("scp me@box:/etc/hosts copies/ && scp report.txt me@box:", workspace: workspace, remote: remote)
        #expect(!result.isError, "\(text(result))")
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("copies/hosts"), encoding: .utf8) == "127.0.0.1 localhost\n")
        #expect(remote.files["report.txt"] == Data("report".utf8))
        await #expect(throws: (any Error).self) { try await run("scp -r me@box:dir .", workspace: workspace, remote: remote) }
        await #expect(throws: (any Error).self) { try await run("scp a.txt b.txt", workspace: workspace, remote: remote) }
    }

    @Test func explainsMissingPrograms() async throws {
        let workspace = try makeWorkspace()
        await #expect(throws: ShellError.self) { try await run("ls -la", workspace: workspace) }
        await #expect(throws: ShellError.self) { try await run("python3 x.py", workspace: workspace) }
        await #expect(throws: ShellError.self) { try await run("ssh me@box ls", workspace: workspace, remote: nil) }
    }

    @Test func runsSavedCommands() async throws {
        let workspace = try makeWorkspace()
        let commands = workspace.root.appendingPathComponent("commands")
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        try "// command: {\"description\": \"Greets\", \"usage\": \"greet <name>\"}\nreturn 'hi ' + argv[0];"
            .write(to: commands.appendingPathComponent("greet.js"), atomically: true, encoding: .utf8)
        try "// command: {\"description\": \"Shadows\"}\nreturn 1;".write(to: commands.appendingPathComponent("curl.js"), atomically: true, encoding: .utf8)
        try "no header".write(to: commands.appendingPathComponent("broken.js"), atomically: true, encoding: .utf8)
        let runtime = FakeScriptRuntime { source in
            #expect(source.hasPrefix("const argv = [\"Ada\"];\n"))
            return ScriptRun(ok: true, json: "\"hi Ada\"", logs: ["working"])
        }
        let host = ShellHost(workspace: workspace, remote: nil, runtime: runtime, session: session())
        let (programs, problems) = host.programs()
        #expect(programs.map(\.name) == ["curl", "echo", "true", "false", "run-skill", "greet", "help"])
        #expect(problems.count == 2)
        #expect(problems.contains { $0.contains("built-in program's name") })

        let result = try await run("greet Ada > hello.txt", workspace: workspace, remote: nil, runtime: runtime)
        #expect(text(result) == "working")
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("hello.txt"), encoding: .utf8) == "hi Ada")
        #expect(text(try await run("help", workspace: workspace, remote: nil, runtime: runtime)).contains("greet <name>\n    Greets"))
        #expect(shellToolDescription(programs: programs).contains("- greet <name>: Greets"))
        await #expect(throws: ShellError.self) { try await run("ssh me@box ls", workspace: workspace, remote: nil, runtime: runtime) }
    }

    @Test func runsASkillsJavaScript() async throws {
        let workspace = try makeWorkspace()
        let scripts = workspace.root.appendingPathComponent("skills/trip/scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try "return argv[0];".write(to: scripts.appendingPathComponent("route.js"), atomically: true, encoding: .utf8)
        try "print(1)".write(to: scripts.appendingPathComponent("route.py"), atomically: true, encoding: .utf8)
        try "return 'outside';".write(to: workspace.root.appendingPathComponent("outside.js"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: scripts.appendingPathComponent("link.js"), withDestinationURL: workspace.root.appendingPathComponent("outside.js"))
        let runtime = FakeScriptRuntime { source in
            #expect(source == "const argv = [\"Paris\"];\nconst skillDirectory = \"skills/trip\";\nreturn argv[0];")
            return ScriptRun(ok: true, json: "\"Paris\"", logs: [])
        }
        #expect(text(try await run("run-skill trip scripts/route.js Paris", workspace: workspace, runtime: runtime)) == "Paris")
        // Python needs Linux. The rest: a file that isn't there, ones outside the skill, also through a link, and no script.
        for command in ["trip scripts/route.py", "trip scripts/no.js", "trip ../../outside.js", "trip scripts/link.js", "../skills/trip scripts/route.js", "trip"] {
            await #expect(throws: ShellError.self, "\(command)") {
                try await run("run-skill \(command)", workspace: workspace, runtime: runtime)
            }
        }
        // Nothing to run one with.
        await #expect(throws: ShellError.self) { try await run("run-skill trip scripts/route.js", workspace: workspace) }
    }

    @Test func choosesHowToRunASkillsScript() throws {
        func interpreter(_ path: String, _ source: String = "x") throws -> SkillScript.Interpreter {
            try SkillScript.interpreter(path: path, source: source)
        }
        #expect(try interpreter("a.js") == .scriptRuntime)
        #expect(try interpreter("a.py") == .linux("python3"))
        #expect(try interpreter("a.sh") == .linux("sh"))
        #expect(try interpreter("a.js", "#!/usr/bin/env node\nx") == .linux("/usr/bin/env node"))
        #expect(try interpreter("a", "#! /bin/bash -e\r\nx") == .linux("/bin/bash -e"))
        #expect(throws: ShellError.self) { try interpreter("a") }
        #expect(throws: ShellError.self) { try interpreter("a.sh", "#!/bin/sh; rm -rf /\nx") }
    }

    @Test func readsCommandResults() {
        func output(_ ok: Bool, _ json: String, _ logs: [String] = []) -> ShellOutput {
            SavedCommand.output(of: ScriptRun(ok: ok, json: json, logs: logs))
        }
        #expect(String(decoding: output(true, "\"text\"").stdout, as: UTF8.self) == "text")
        let full = output(true, #"{"stdout":"out","stderr":"err","exitCode":2}"#, ["log"])
        #expect(String(decoding: full.stdout, as: UTF8.self) == "out\n")
        #expect(full.stderr == "log\nerr\n")
        #expect(full.exitCode == 2)
        #expect(output(true, "null").stdout.isEmpty)
        #expect(String(decoding: output(true, #"{"a":1}"#).stdout, as: UTF8.self) == "{\"a\":1}\n")
        let failed = output(false, #"{"message":"boom"}"#)
        #expect(failed.exitCode == 1)
        #expect(failed.stderr == "boom\n")
    }

    @Test func givesScriptsSSHDownloadsAndTheShell() async throws {
        let workspace = try makeWorkspace()
        let remote = FakeRemote()
        remote.files["/var/log/app.log"] = Data("started\n".utf8)
        StubProtocol.responses = ["https://example.com/a.txt": (200, Data("body".utf8))]
        let functions = scriptHostFunctions(shell: ShellHost(workspace: workspace, remote: remote, runtime: nil, session: session()))
        #expect(Set(functions.keys) == ["exec", "ssh.run", "ssh.download", "ssh.upload", "download"])

        let ran = try await functions["ssh.run"]!(["destination": "me@box", "command": "uptime", "port": 2222])
        #expect(ran.objectValue?["stdout"]?.stringValue == "ran uptime\n")
        #expect(ran.objectValue?["exitCode"]?.intValue == 0)
        #expect(remote.commands.last?.1 == SSHDestination(user: "me", host: "box", port: 2222))

        let copied = try await functions["ssh.download"]!(["destination": "me@box", "remotePath": "/var/log/app.log", "path": "logs/app.log"])
        #expect(copied.objectValue?["path"]?.stringValue == "logs/app.log")
        #expect(try String(contentsOf: workspace.root.appendingPathComponent("logs/app.log"), encoding: .utf8) == "started\n")
        _ = try await functions["ssh.upload"]!(["path": "logs/app.log", "destination": "me@box", "remotePath": "copy.log"])
        #expect(remote.files["copy.log"] == Data("started\n".utf8))

        let page = try await functions["download"]!(["url": "https://example.com/a.txt"])
        #expect(page.objectValue?["status"]?.intValue == 200)
        #expect(page.objectValue?["text"]?.stringValue == "body")
        _ = try await functions["download"]!(["url": "https://example.com/a.txt", "path": "a.txt"])
        #expect(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("a.txt").path))
        await #expect(throws: (any Error).self) { _ = try await functions["download"]!(["url": "https://example.com/a.txt", "path": "commands/a.js"]) }

        let exec = try await functions["exec"]!(["command": "echo one && false"])
        #expect(exec.objectValue?["output"]?.stringValue == "one\n\n[exit code 1]")
        #expect(exec.objectValue?["exitCode"]?.intValue == 1)
        await #expect(throws: (any Error).self) { _ = try await functions["ssh.run"]!(["command": "uptime"]) }
    }

    @Test func limitsOutput() {
        let long = String(repeating: "a", count: ShellRunner.outputLimit * 2)
        let limited = ShellRunner.limited(long)
        #expect(limited.utf8.count < ShellRunner.outputLimit + 200)
        #expect(limited.contains("bytes cut"))
        #expect(ShellRunner.describe(Data([0, 1, 2])).contains("binary"))
    }
}

#if canImport(CryptoKit)
import CryptoKit

@Suite struct SSHKeyTests {
    @Test func formatsThePublicKeyLikeOpenSSH() throws {
        // RFC 8032's first test key; ssh-keygen gives this line and fingerprint for it.
        let raw = Data([0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a,
                        0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a])
        let line = SSHIdentity.publicKeyLine(raw: raw)
        #expect(line == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea stupid-agent")
        let identity = SSHIdentity(privateKey: Curve25519.Signing.PrivateKey())
        #expect(identity.fingerprint.hasPrefix("SHA256:"))
        #expect(!identity.fingerprint.hasSuffix("="))
    }

    @Test func trustsOnFirstUseAndRefusesChangedKeys() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("known-\(UUID().uuidString)/known_hosts")
        let hosts = KnownHosts(url: url)
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea"
        #expect(try hosts.check(host: "box", key: key) == .added)
        #expect(try hosts.check(host: "box", key: key) == .known)
        #expect(try hosts.check(host: "box", key: "ssh-ed25519 AAAAother") == .changed(saved: key))
        #expect(try hosts.check(host: "[box]:2222", key: "ssh-ed25519 AAAAother") == .added)
        #expect(hosts.entries().count == 2)
        try hosts.remove(KnownHosts.Entry(host: "box", key: key))
        #expect(try hosts.check(host: "box", key: "ssh-ed25519 AAAAother") == .added)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("[box]:2222 ssh-ed25519 AAAAother\n"))
    }
}
#endif
