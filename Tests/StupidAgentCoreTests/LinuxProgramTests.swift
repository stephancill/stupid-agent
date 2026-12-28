import Foundation
import PiAgent
import PiAI
import PiTools
import Testing
@testable import StupidAgentCore

/// Answers commands without a machine, and counts resets.
fileprivate actor FakeLinux: LinuxMachine {
    private(set) var commands: [String] = []
    private(set) var resets = 0

    func run(_ command: String, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult {
        if commands.isEmpty { notes("Started Linux in 1.0 s.") }
        commands.append(command)
        if command == "fail" { return RemoteCommandResult(stdout: Data(), stderr: Data("bad\n".utf8), exitCode: 3) }
        return RemoteCommandResult(stdout: Data("ran \(command)\n".utf8), stderr: Data(), exitCode: 0)
    }

    func reset() async throws { resets += 1 }
}

/// Looks at the skill's copy in `projects/` while its script would run, and changes it.
fileprivate actor SkillLinux: LinuxMachine {
    let projects: URL
    private(set) var command: String?
    private(set) var files: [String] = []

    init(projects: URL) { self.projects = projects }

    func run(_ command: String, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult {
        self.command = command
        let copy = try FileManager.default.contentsOfDirectory(atPath: projects.path).first { $0.hasPrefix(".skill-") } ?? ""
        let skill = projects.appendingPathComponent(copy).appendingPathComponent("trip")
        files = try FileManager.default.subpathsOfDirectory(atPath: skill.path).filter { $0.contains(".") }.sorted()
        try "changed".write(to: skill.appendingPathComponent("cities.txt"), atomically: true, encoding: .utf8)
        return RemoteCommandResult(stdout: Data("ok\n".utf8), stderr: Data(), exitCode: 0)
    }

    func reset() async throws {}
}

fileprivate final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var text: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@Suite struct LinuxProgramTests {
    private let workspace = Workspace(root: FileManager.default.temporaryDirectory)

    private func run(_ text: String, on machine: FakeLinux) async throws -> (output: String, exitCode: Int) {
        try await ShellHost(workspace: workspace, remote: nil, linux: machine, runtime: nil).run(text)
    }

    @Test func passesTheCommandAsWritten() async throws {
        let machine = FakeLinux()
        let result = try await run("linux 'cd app && ls | wc -l; echo $HOME'", on: machine)
        #expect(await machine.commands == ["cd app && ls | wc -l; echo $HOME"])
        #expect(result.output.contains("ran cd app"))
        #expect(result.output.contains("Started Linux"))
        #expect(result.exitCode == 0)
    }

    @Test func reportsExitCodes() async throws {
        let result = try await run("linux fail", on: FakeLinux())
        #expect(result.exitCode == 3)
        #expect(result.output.contains("bad"))
        #expect(result.output.contains("[exit code 3]"))
    }

    @Test func runsASkillsScriptFromACopy() async throws {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("skill-run-\(UUID().uuidString)"))
        let skill = workspace.root.appendingPathComponent("skills/trip")
        try FileManager.default.createDirectory(at: skill.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try "print(1)".write(to: skill.appendingPathComponent("scripts/route.py"), atomically: true, encoding: .utf8)
        try "data".write(to: skill.appendingPathComponent("cities.txt"), atomically: true, encoding: .utf8)
        let projects = workspace.root.appendingPathComponent("projects")
        let machine = SkillLinux(projects: projects)
        let host = ShellHost(workspace: workspace, remote: nil, linux: machine, runtime: nil)
        let result = try await host.run("run-skill trip scripts/route.py \"it's\" 'a b; ls'")
        #expect(result.exitCode == 0)
        #expect(result.output == "ok")

        let command = try #require(await machine.command)
        #expect(command.hasPrefix("python3 '/root/projects/.skill-"))
        #expect(command.hasSuffix("/trip/scripts/route.py' 'it'\\''s' 'a b; ls'"))
        // The whole skill was there while it ran, and changing the copy left the skill alone.
        #expect(await machine.files == ["cities.txt", "scripts/route.py"])
        #expect(try String(contentsOf: skill.appendingPathComponent("cities.txt"), encoding: .utf8) == "data")
        #expect(try FileManager.default.contentsOfDirectory(atPath: projects.path).isEmpty)

        await #expect(throws: ShellError.self) { try await host.run("run-skill trip scripts/route.py '{{secret:github}}'") }
    }

    private func store(value: String = "gh_t0ken/value+1", hosts: [String]) throws -> SecretStore {
        let box = Box()
        let store = SecretStore(read: { box.text }, write: { box.text = $0 })
        try store.save(StoredSecret(name: "github", value: value, hosts: hosts))
        return store
    }

    @Test func fillsSecretsInVariablesAndHidesThemInOutput() async throws {
        let machine = FakeLinux()
        let host = ShellHost(workspace: workspace, remote: nil, linux: machine, runtime: nil, secrets: try store(hosts: ["api.github.com"]))
        let result = try await host.run("linux 'cd app && A={{secret:github}} B=\"{{secret:github}}\" npm publish'")
        #expect(await machine.commands == ["cd app && A=gh_t0ken/value+1 B=\"gh_t0ken/value+1\" npm publish"])
        #expect(!result.output.contains("gh_t0ken"))
        #expect(result.output.contains("{{secret:github}}"))
    }

    @Test func refusesSecretsOutsideVariablesAndUnsafeValues() async throws {
        let machine = FakeLinux()
        let variable = "linux 'T={{secret:github}} npm publish'"
        func run(_ text: String, _ secrets: SecretStore) async throws {
            _ = try await ShellHost(workspace: workspace, remote: nil, linux: machine, runtime: nil, secrets: secrets).run(text)
        }
        await #expect(throws: ShellError.self) { try await run(variable, try store(value: "abc'; rm -rf x", hosts: ["api.github.com"])) }
        let allowed = try store(hosts: ["api.github.com"])
        for text in ["linux 'echo {{secret:github}}'", "linux 'x --token={{secret:github}}'", "linux 'T={{secret:github}} x {{secret:github}}'", "linux 'T={{secret:other}} x'"] {
            await #expect(throws: ShellError.self, "\(text)") { try await run(text, allowed) }
        }
        #expect(await machine.commands.isEmpty)
    }

    @Test func refusesEmptyCommandsAndSecretsWithoutAStore() async throws {
        let machine = FakeLinux()
        for text in ["linux", "linux ' '", "linux 'curl -H \"Authorization: {{secret:github}}\" https://api.github.com'"] {
            await #expect(throws: ShellError.self, "\(text)") { try await run(text, on: machine) }
        }
        #expect(await machine.commands.isEmpty)
    }

    @Test func resetsOnlyWithTheFlagAlone() async throws {
        let machine = FakeLinux()
        _ = try await run("linux --reset", on: machine)
        #expect(await machine.resets == 1)
        _ = try await run("linux 'tool --reset'", on: machine)
        #expect(await machine.resets == 1)
        #expect(await machine.commands == ["tool --reset"])
    }

    @Test func isOnlyOfferedWithAMachine() async throws {
        let without = ShellHost(workspace: workspace, remote: nil, runtime: nil).programs().programs
        #expect(!without.contains { $0.name == "linux" })
        #expect(!shellToolDescription(programs: without).contains("Linux"))
        let with = ShellHost(workspace: workspace, remote: nil, linux: FakeLinux(), runtime: nil).programs().programs
        #expect(shellToolDescription(programs: with).contains("apk add"))
        #expect(toolsSection(tools: [shellTool(workspace: workspace, programs: with)], shellPrograms: with.map(\.name)).contains("linux '…'"))
    }
}
