import Foundation
import PiAgent
import PiAI
import PiTools
@testable import StupidAgentCore
import Testing

@Suite struct WritePolicyTests {
    @Test func classifiesPaths() {
        #expect(WritePolicy(path: "memory/user.md") == .memory)
        #expect(WritePolicy(path: "./memory/MEMORY.md") == .memory)
        #expect(WritePolicy(path: "AGENTS.md") == .reviewed)
        #expect(WritePolicy(path: "/agents.md") == .reviewed)
        #expect(WritePolicy(path: "commands/deploy.js") == .reviewed)
        #expect(WritePolicy(path: "skills/trip/SKILL.md") == .reviewed)
        #expect(WritePolicy(path: "skills/trip/scripts/route.js") == .reviewed)
        // Saved tools became saved commands: tools/ is an ordinary folder now.
        #expect(WritePolicy(path: "tools/log_location.js") == .ordinary)
        #expect(WritePolicy(path: "notes/memory/x.md") == .ordinary)
        #expect(WritePolicy(path: "memory.md") == .ordinary)
        #expect(WritePolicy(path: "views/counter.js") == .reviewed)
        #expect(WritePolicy(path: "./Views/counter.js") == .reviewed)
        #expect(WritePolicy(path: "view-data/counter.json") == .ordinary)
        #expect(WritePolicy(path: "widgets/weather.js") == .reviewed)
        #expect(WritePolicy(path: "./Widgets/weather.js") == .reviewed)
    }
}

/// Records what it was asked to show, returning a canned run.
@MainActor fileprivate final class FakePresenter: ViewPresenter {
    var shown: [(name: String, source: String)] = []
    let result: ScriptRun

    init(result: ScriptRun) {
        self.result = result
    }

    func show(name: String, source: String) async throws -> ScriptRun {
        shown.append((name, source))
        return result
    }

    var actions: [ViewAction] = []

    func perform(_ action: ViewAction) async throws -> ViewResult {
        actions.append(action)
        return ViewResult(name: shown.last?.name ?? "", snapshot: "Title: Water\n[1] button \"Add\"", logs: ["tapped"])
    }
}

@Suite struct SavedViewTests {
    private func workspace(views: [String: String]) throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("views-\(UUID().uuidString)")
        let directory = root.appendingPathComponent(AgentFiles.viewsDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (file, source) in views {
            try Data(source.utf8).write(to: directory.appendingPathComponent(file))
        }
        return Workspace(root: root)
    }

    @Test func listsViewsByTitle() throws {
        let workspace = try workspace(views: [
            "water.js": "// view: Water Tracker\nreturn ui.screen(\"Water\", []);",
            "a_timer.js": "return ui.screen(\"Timer\", []);",
            "Bad-Name.js": "",
            "notes.txt": "",
        ])
        #expect(SavedView.list(workspace: workspace) == [
            SavedView(name: "a_timer", title: "a timer"),
            SavedView(name: "water", title: "Water Tracker"),
        ])
    }

    @Test func showsAViewThroughThePresenter() async throws {
        let workspace = try workspace(views: ["water.js": "// view: Water\nreturn 1;"])
        let presenter = await FakePresenter(result: ScriptRun(ok: true, json: #"{"shown":true}"#, logs: ["built"]))
        let tool = showViewTool(workspace: workspace, presenter: presenter)
        let result = try await tool.execute("t", ["name": "water"]) { _ in }
        #expect(!result.isError)
        #expect(contentText(result.content).contains("Opened views/water.js"))
        #expect(contentText(result.content).contains("built"))
        let shown = await presenter.shown
        #expect(shown.map(\.name) == ["water"])
        #expect(shown.first?.source == "// view: Water\nreturn 1;")
        // The view's first snapshot comes back with the show.
        #expect(contentText(result.content).contains("[1] button \"Add\""))
        #expect(await presenter.actions == [.snapshot])
    }

    @Test func usesTheViewOnScreen() async throws {
        let presenter = await FakePresenter(result: ScriptRun(ok: true, json: "null", logs: []))
        let tool = useViewTool(presenter: presenter, acceptsImages: false)
        let result = try await tool.execute("t", ["action": "tap", "ref": "[1]"]) { _ in }
        let text = contentText(result.content)
        #expect(text.contains("Log:\ntapped"))
        #expect(text.contains("[1] button \"Add\""))
        _ = try await tool.execute("t", ["action": "set", "ref": 2, "value": "on"]) { _ in }
        _ = try await tool.execute("t", ["action": "set", "ref": 3, "value": 4]) { _ in }
        _ = try await tool.execute("t", ["action": "set", "ref": 4, "value": "Weekly"]) { _ in }
        _ = try await tool.execute("t", ["action": "type", "ref": 5, "text": "Milk", "submit": true]) { _ in }
        #expect(await presenter.actions == [
            .tap(ref: 1), .set(ref: 2, value: .bool(true)), .set(ref: 3, value: .number(4)),
            .set(ref: 4, value: .text("Weekly")), .type(ref: 5, text: "Milk", submit: true),
        ])
    }

    @Test func refusesBadViewActions() throws {
        #expect(throws: AssistantError.self) { try viewAction(from: ["action": "tap"], acceptsImages: true) }
        #expect(throws: AssistantError.self) { try viewAction(from: ["action": "screenshot"], acceptsImages: false) }
        #expect(throws: AssistantError.self) { try viewAction(from: ["action": "set", "ref": 1], acceptsImages: true) }
        #expect(try viewAction(from: ["action": "wait", "seconds": 90], acceptsImages: true) == .wait(seconds: 30))
        #expect(try viewAction(from: ["action": "scroll", "ref": 3], acceptsImages: true) == .scrollTo(ref: 3))
    }

    @Test func reportsAFailedViewToTheModel() async throws {
        let workspace = try workspace(views: ["water.js": "return x;"])
        let presenter = await FakePresenter(result: ScriptRun(ok: false, json: #"{"message":"x is not defined"}"#, logs: []))
        let result = try await showViewTool(workspace: workspace, presenter: presenter).execute("t", ["name": "water"]) { _ in }
        #expect(result.isError)
        #expect(contentText(result.content).contains("x is not defined"))
    }

    @Test func refusesMissingOrBadlyNamedViews() async throws {
        let workspace = try workspace(views: [:])
        let presenter = await FakePresenter(result: ScriptRun(ok: true, json: "null", logs: []))
        let tool = showViewTool(workspace: workspace, presenter: presenter)
        await #expect(throws: WorkspaceError.self) { _ = try await tool.execute("t", ["name": "missing"]) { _ in } }
        await #expect(throws: WorkspaceError.self) { _ = try await tool.execute("t", ["name": "../tools/x"]) { _ in } }
        #expect(await presenter.shown.isEmpty)
    }

    @Test func deletesAViewWithItsData() throws {
        let workspace = try workspace(views: ["water.js": "return 1;"])
        let data = workspace.root.appendingPathComponent(SavedView.dataPath(for: "water"))
        try FileManager.default.createDirectory(at: data.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: data)
        try SavedView.delete(name: "water", workspace: workspace)
        #expect(SavedView.list(workspace: workspace).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: data.path))
    }
}

/// Records each run, returning a canned result.
fileprivate actor FakeRuntime: ScriptRuntime {
    private(set) var sources: [String] = []

    func run(source: String, timeout: Duration) async throws -> ScriptRun {
        sources.append(source)
        return ScriptRun(ok: true, json: #"{"ran":true}"#, logs: ["hello"])
    }
}

@Suite struct SkillTests {
    private func makeWorkspace() throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    private func save(_ text: String, as name: String, in workspace: Workspace) throws {
        let directory = workspace.root.appendingPathComponent("skills/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try text.write(to: directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    @Test func parsesFrontMatter() throws {
        let skill = try Skill.parse(name: "trip", source: "---\nname: trip\ndescription: \"Plan a trip\"\n---\n\n1. Ask where.\n2. Book.")
        #expect(skill.description == "Plan a trip")
        #expect(skill.body == "1. Ask where.\n2. Book.")
        #expect(skill.directory == "skills/trip")
        #expect(throws: WorkspaceError.self) { try Skill.parse(name: "trip", source: "no front matter") }
        #expect(throws: WorkspaceError.self) { try Skill.parse(name: "trip", source: "---\nname: other\ndescription: x\n---\n") }
        #expect(throws: WorkspaceError.self) { try Skill.parse(name: "trip", source: "---\nname: trip\n---\n") }
    }

    @Test func listsBuiltInAndSavedSkillsAndReportsBrokenOnes() async throws {
        let workspace = try makeWorkspace()
        try save("---\ndescription: Plan a trip\n---\nAsk where.", as: "trip", in: workspace)
        try save("nothing", as: "broken", in: workspace)
        try save("---\ndescription: Clash\n---\n", as: "views", in: workspace)
        let builtIn = Skills.builtIn(scripts: true, views: true, ssh: false)
        #expect(builtIn.map(\.name) == ["commands", "views", "skill-creator"])
        #expect(Skills.builtIn(scripts: false, views: false, ssh: false).map(\.name) == ["skill-creator"])
        #expect(Skills.builtIn(scripts: false, views: false, widgets: true, ssh: false).map(\.name) == ["widgets", "skill-creator"])

        let loaded = Skills.load(workspace: workspace, builtIn: builtIn)
        #expect(loaded.skills.map(\.name) == ["commands", "views", "skill-creator", "trip"])
        #expect(loaded.problems.count == 2)
        let section = try #require(Skills.section(loaded.skills, canSave: true))
        #expect(section.contains("- trip: Plan a trip"))
        // The list carries descriptions only: the instructions come from the tool.
        #expect(!section.contains("Ask where."))
        #expect(!section.contains("ui.screen"))

        let tool = skillTool(workspace: workspace, builtIn: builtIn)
        #expect(contentText(try await tool.execute("t", ["name": "trip"]) { _ in }.content).hasPrefix("Ask where."))
        #expect(contentText(try await tool.execute("t", ["name": "views"]) { _ in }.content).contains("ui.screen(title, children"))
        #expect(contentText(try await tool.execute("t", ["name": "commands"]) { _ in }.content).contains("// command:"))
        await #expect(throws: WorkspaceError.self) { _ = try await tool.execute("t", ["name": "nope"]) { _ in } }
    }

    @Test func loadsEveryAgentsSkillsOnAComputer() async throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)").resolvingSymlinksInPath()
        func write(_ text: String, _ path: String) throws {
            let url = home.appendingPathComponent(path)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try write("---\ndescription: Plan a trip\n---\nMine.", ".stupid-agent/skills/trip/SKILL.md")
        try write("---\ndescription: Another trip\n---\nTheirs.", ".agents/skills/trip/SKILL.md")
        try write("---\ndescription: Make skills\n---\nTheirs.", ".agents/skills/skill-creator/SKILL.md")
        // A skill linked in from another tool's folder.
        try write("---\ndescription: Deploy the site\n---\nRun scripts/go.sh.", "tool/skills/deploy/SKILL.md")
        try write("echo", "tool/skills/deploy/scripts/go.sh")
        try fileManager.createSymbolicLink(
            at: home.appendingPathComponent(".agents/skills/deploy"), withDestinationURL: home.appendingPathComponent("tool/skills/deploy"))
        try fileManager.createDirectory(at: home.appendingPathComponent("project"), withIntermediateDirectories: true)
        let workspace = Workspace(
            root: home.appendingPathComponent("project"),
            additionalRoots: [".stupid-agent", ".agents", "tool/skills/deploy"].map { home.appendingPathComponent($0) },
            homeDirectory: home)
        let builtIn = Skills.builtIn(scripts: false, views: false, ssh: false)

        let loaded = Skills.load(workspace: workspace, builtIn: builtIn, prefix: AgentFiles.computerPrefix, shared: [AgentFiles.sharedPrefix])
        #expect(loaded.skills.map(\.name) == ["skill-creator", "trip", "deploy"])
        #expect(loaded.skills.map(\.directory) == [nil, "~/.stupid-agent/skills/trip", "~/.agents/skills/deploy"])
        // Taken names are reported, not something to rename: other tools use the folder too.
        #expect(loaded.problems == [
            "~/.agents/skills/skill-creator isn't loaded: a built-in skill has the same name",
            "~/.agents/skills/trip isn't loaded: ~/.stupid-agent/skills/trip has the same name",
        ])

        let tool = skillTool(workspace: workspace, builtIn: builtIn, prefix: AgentFiles.computerPrefix, shared: [AgentFiles.sharedPrefix])
        let deploy = contentText(try await tool.execute("t", ["name": "deploy"]) { _ in }.content)
        #expect(deploy.hasPrefix("Run scripts/go.sh."))
        #expect(deploy.contains("with the shell, by its path in ~/.agents/skills/deploy/"))
        #expect(deploy.contains("- scripts/go.sh]"))
    }

    @Test func parsesTheFrontMatterOtherAgentsWrite() throws {
        let skill = try Skill.parse(name: "2-pdf", source: """
        ---
        # A comment
        name: 2-pdf
        description: >-
          Fill in forms.
          Use when: the user mentions a PDF.

          Not for images.
        license: Apache-2.0
        compatibility: 'It''s for Linux'
        metadata:
          author: someone
          description: not this one
        allowed-tools: Read
        ---
        # PDF

        ---
        More.
        """)
        #expect(skill.description == "Fill in forms. Use when: the user mentions a PDF.\nNot for images.")
        #expect(skill.license == "Apache-2.0")
        #expect(skill.compatibility == "It's for Linux")
        #expect(skill.body == "# PDF\n\n---\nMore.")

        func description(_ value: String) throws -> String {
            try Skill.parse(name: "a", source: "---\ndescription: \(value)\n---\nBody").description
        }
        #expect(try description("Use when: asked") == "Use when: asked")
        #expect(try description("one\n  two\n  three") == "one two three")
        #expect(try description("|\n  one\n    two\n") == "one\n  two")
        #expect(try description(#""Say \"hi\" \\ bye""#) == #"Say "hi" \ bye"#)
        // Windows line ends and a byte order mark.
        #expect(try Skill.parse(name: "a", source: "\u{FEFF}---\r\ndescription: Plan\r\n---\r\nBody\r\n").body == "Body")
    }

    @Test func listsASkillsFilesAndReadsABuiltInsOwn() async throws {
        let workspace = try makeWorkspace()
        try save("---\ndescription: Plan a trip\ncompatibility: Needs a map\n---\nAsk where.", as: "trip", in: workspace)
        let folder = workspace.root.appendingPathComponent("skills/trip")
        for path in ["scripts/route.js", "references/visa.md", ".git/config"] {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x".write(to: url, atomically: true, encoding: .utf8)
        }
        let builtIn = Skills.builtIn(scripts: true, views: true, ssh: false)
        let tool = skillTool(workspace: workspace, builtIn: builtIn)
        let trip = contentText(try await tool.execute("t", ["name": "trip"]) { _ in }.content)
        #expect(trip.contains("Needs a map"))
        #expect(trip.contains("- references/visa.md\n- scripts/route.js]"))
        #expect(trip.contains("run-skill trip <file>"))
        #expect(!trip.contains(".git"))
        await #expect(throws: WorkspaceError.self) { _ = try await tool.execute("t", ["name": "trip", "file": "references/visa.md"]) { _ in } }

        let creator = contentText(try await tool.execute("t", ["name": "skill-creator"]) { _ in }.content)
        // Every file its instructions send the agent to is there.
        for file in ["agents/grader.md", "agents/comparator.md", "references/scripts.md", "LICENSE.txt"] {
            #expect(creator.contains("- \(file)"))
            #expect(!contentText(try await tool.execute("t", ["name": "skill-creator", "file": .string(file)]) { _ in }.content).isEmpty)
        }
        await #expect(throws: WorkspaceError.self) { _ = try await tool.execute("t", ["name": "skill-creator", "file": "nope.md"]) { _ in } }
        // The built-in follows the format's own rules.
        let skill = try #require(builtIn.first { $0.name == "skill-creator" })
        #expect(skill.description.count <= 1024)
        #expect(skill.body.split(separator: "\n", omittingEmptySubsequences: false).count < 500)
    }

    @Test func listsAndDeletesSavedSkillsForSettings() throws {
        let workspace = try makeWorkspace()
        #expect(Skills.saved(workspace: workspace).skills.isEmpty)
        try save("---\ndescription: Plan a trip\n---\nAsk where.", as: "trip", in: workspace)
        try save("---\ndescription: Cook\n---\nPreheat.", as: "cook", in: workspace)
        try save("---\ndescription: Clash\n---\n", as: "widgets", in: workspace)
        try "x".write(to: workspace.root.appendingPathComponent("skills/trip/notes.md"), atomically: true, encoding: .utf8)

        let saved = Skills.saved(workspace: workspace)
        #expect(saved.skills.map(\.name) == ["cook", "trip"])
        #expect(saved.problems.count == 1)

        try Skills.delete(name: "trip", workspace: workspace)
        #expect(Skills.saved(workspace: workspace).skills.map(\.name) == ["cook"])
        #expect(!FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("skills/trip").path))
    }

    @Test func reportsScriptsLeftInTools() throws {
        let workspace = try makeWorkspace()
        let tools = workspace.root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try "// tool: {}".write(to: tools.appendingPathComponent("old.js"), atomically: true, encoding: .utf8)
        let problems = legacySavedToolProblems(workspace: workspace)
        #expect(problems.count == 1)
        #expect(problems[0].contains("tools/old.js") && problems[0].contains("commands/old.js"))
    }
}

/// A provider that makes the given tool calls, one turn each, then answers "Done". It records the system prompt and
/// the declared tools of every request.
fileprivate final class TurnScript: @unchecked Sendable {
    private let lock = NSLock()
    private var turns: [[ToolCall]]
    private(set) var prompts: [String] = []
    private(set) var toolNames: [[String]] = []
    /// How many actions were reviewed. Each is allowed.
    private(set) var reviews = 0

    init(_ turns: [[ToolCall]]) {
        self.turns = turns
    }

    var stream: StreamFunction {
        { [self] model, context, _ in
            let stream = AssistantMessageEventStream()
            let calls: [ToolCall]? = lock.withLock {
                let system = getCurrentSystemPrompt(context.messages)
                if system == TitleGenerator.instructions { return nil }
                if system.hasPrefix(ActionReviewer.policy) {
                    reviews += 1
                    return nil
                }
                prompts.append(getCurrentSystemPrompt(context.messages))
                toolNames.append(getCurrentTools(context.messages).map(\.name))
                return turns.isEmpty ? [] : turns.removeFirst()
            }
            let message = switch calls {
            case nil:
                AssistantMessage(content: [.text(TextContent(text: "ALLOW"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)
            case let calls? where calls.isEmpty:
                AssistantMessage(content: [.text(TextContent(text: "Done"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)
            case let calls?:
                AssistantMessage(content: calls.map { .toolCall($0) }, api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse)
            }
            stream.push(.start(partial: AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .pending)))
            stream.push(.done(reason: message.stopReason, message: message))
            stream.end()
            return stream
        }
    }
}

@Suite(.serialized) @MainActor struct AgentFilesSessionTests {
    fileprivate func makeSession(saveMemories: Bool = true, script: TurnScript, runtime: FakeRuntime? = FakeRuntime()) throws -> (AgentSession, Workspace) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = Workspace(root: root)
        let store = ConversationStore(directory: root.appendingPathComponent(".conversations"))
        let settings = ModelSettings.onServer(.custom, baseURL: "https://example.test/v1", modelId: "m", saveMemories: saveMemories)
        let session = AgentSession(
            conversation: Conversation(), settings: settings, workspace: workspace, store: store,
            scriptRuntime: runtime, streamFunction: script.stream)
        return (session, workspace)
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func write(_ path: String, _ content: String) -> ToolCall {
        ToolCall(id: UUID().uuidString, name: "write", arguments: ["path": .string(path), "content": .string(content)])
    }

    @Test func loadsInstructionsAndPicksUpMemoryAndToolsMidRun() async throws {
        let script = TurnScript([
            [write("memory/MEMORY.md", "- [Name](name.md): the user is Ada")],
            [write("commands/greet.js", "// command: {\"description\": \"Greets\"}\nreturn 'hi';")],
        ])
        let (session, workspace) = try makeSession(script: script)
        try "Call me Ada.".write(to: workspace.root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)

        session.send("remember my name")
        try await waitUntil { !session.isRunning && session.messages.contains { $0.assistant?.text == "Done" } }

        #expect(script.prompts.count == 3)
        // The saved command is reviewed; the memory save isn't.
        #expect(script.reviews == 1)
        #expect(script.prompts[0].contains("# Instructions (AGENTS.md)\n\nCall me Ada."))
        #expect(!script.prompts[0].contains("Memory index"))
        // The memory written in the first turn is in the second request's prompt.
        #expect(script.prompts[1].contains("# Memory index (memory/MEMORY.md)\n\n- [Name](name.md): the user is Ada"))
        // The command saved in the second turn is in the third request's tool list.
        #expect(!script.prompts[1].contains("commands saved in commands/ (greet)"))
        #expect(script.prompts[2].contains("commands saved in commands/ (greet)"))
        #expect(script.toolNames[0].contains(iosToolName))
        // The prompt lists the tools and skills and says when it is, and leaves the guides to the skills.
        #expect(script.prompts[0].contains("# Tools\n\n- read: read a file"))
        #expect(script.prompts[0].contains("- commands: Save a program for the shell tool"))
        #expect(script.prompts[0].contains("# Now\n\nIt is "))
        #expect(!script.prompts[0].contains("// command:"))
    }

    @Test func memoryOffHidesTheIndexAndRefusesSaves() async throws {
        let script = TurnScript([[write("memory/new.md", "x")]])
        let (session, workspace) = try makeSession(saveMemories: false, script: script)
        try FileManager.default.createDirectory(at: workspace.root.appendingPathComponent("memory"), withIntermediateDirectories: true)
        try "- [Old](old.md): something".write(to: workspace.root.appendingPathComponent("memory/MEMORY.md"), atomically: true, encoding: .utf8)

        session.send("remember this")
        try await waitUntil { !session.isRunning && session.messages.contains { $0.assistant?.text == "Done" } }
        #expect(!script.prompts[0].contains("Memory index"))
        #expect(script.prompts[0].contains("Memory is off in Settings"))
        #expect(!FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("memory/new.md").path))
    }

    @Test func onAComputerTheAgentsFilesAreInItsHomeBesideTheProject() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("computer-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let userHome = base.appendingPathComponent("home")
        let agentHome = userHome.appendingPathComponent(AgentFiles.computerHome)
        let sharedHome = userHome.appendingPathComponent(AgentFiles.sharedHome)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedHome.appendingPathComponent("skills/review"), withIntermediateDirectories: true)
        try "Prefer bun.".write(to: sharedHome.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "---\ndescription: Review a diff\n---\nRead it."
            .write(to: sharedHome.appendingPathComponent("skills/review/SKILL.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: agentHome.appendingPathComponent("skills/deploy"), withIntermediateDirectories: true)
        try "Call me Ada.".write(to: agentHome.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "Use tabs.".write(to: project.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "---\nname: deploy\ndescription: Ship it\n---\nRun the deploy."
            .write(to: agentHome.appendingPathComponent("skills/deploy/SKILL.md"), atomically: true, encoding: .utf8)

        let script = TurnScript([
            [write("~/.stupid-agent/memory/MEMORY.md", "- [Name](name.md): the user is Ada"), write("notes.md", "x")],
            [write("~/.stupid-agent/AGENTS.md", "Call me Ada Lovelace.")],
            [write("~/.agents/skills/review/SKILL.md", "---\ndescription: Review a diff\n---\nRead it twice.")],
        ])
        let workspace = Workspace(root: project, additionalRoots: [agentHome, sharedHome], homeDirectory: userHome)
        let session = AgentSession(
            conversation: Conversation(), settings: ModelSettings.onServer(.custom, baseURL: "https://example.test/v1", modelId: "m"),
            workspace: workspace, store: ConversationStore(directory: base.appendingPathComponent("conversations")),
            computer: "Studio", streamFunction: script.stream)
        session.send("remember my name")
        try await waitUntil { !session.isRunning && session.messages.contains { $0.assistant?.text == "Done" } }

        let prompt = try #require(script.prompts.first)
        #expect(prompt.contains("here running on their computer \"Studio\". You work in \(workspace.root.path)"))
        #expect(prompt.contains("# Instructions (~/.stupid-agent/AGENTS.md)\n\nCall me Ada."))
        #expect(prompt.contains("# Project instructions (AGENTS.md in the project)\n\nUse tabs."))
        #expect(prompt.contains("# Instructions for every agent (~/.agents/AGENTS.md)\n\nPrefer bun."))
        #expect(prompt.contains("- review: Review a diff"))
        #expect(prompt.contains("- deploy: Ship it"))
        #expect(prompt.contains("save it as ~/.stupid-agent/skills/<name>/SKILL.md"))
        #expect(prompt.contains("~/.stupid-agent/memory/ is your memory"))
        #expect(prompt.contains("- shell: run any command with zsh on this computer"))
        #expect(!prompt.contains("no other programs on the iPhone"))
        // Memory goes to the agent's home and the project's file to the project; only the instructions are reviewed.
        #expect(FileManager.default.fileExists(atPath: agentHome.appendingPathComponent("memory/MEMORY.md").path))
        #expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("notes.md").path))
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("memory").path))
        #expect(script.prompts[1].contains("# Memory index (~/.stupid-agent/memory/MEMORY.md)\n\n- [Name](name.md): the user is Ada"))
        // The instructions, and the skill every agent reads.
        #expect(script.reviews == 2)
    }

    @Test func theIPhonesPromptIsUnchanged() {
        // Conversations keep the prompt they started with; these must read as they always have.
        #expect(memoryGuidance(prefix: "") == """
            # Memory
            memory/ is your memory across conversations: one fact per file (memory/<short-name>.md) and one line per memory \
            in memory/MEMORY.md (- [Title](file.md): what it's about). The index is in this prompt; read a memory file when \
            it's relevant. Save what will help later: who the user is, their preferences and corrections, ongoing plans, with \
            absolute dates. Don't save secrets, what the workspace already holds, or details of this conversation only. \
            Update a memory rather than adding a duplicate, and delete one that turned out wrong. Keep them accurate. The \
            user can see, edit and delete memories in Settings → Memory.
            """)
        #expect(memoryOffGuidance(prefix: "") == "# Memory\nMemory is off in Settings: don't read or write memory/, and don't offer to remember things.")
        #expect(subagentPrompt(type: .explore, workspaceName: "stupid agent").hasPrefix("""
            You are an agent that stupid agent, the assistant on the user's iPhone, started to do one task. You can use the \
            user's workspace, a folder the user also sees in the Files app as "stupid agent".

            You only find things out
            """))
    }

    @Test func withoutARuntimeThereIsNoIosTool() async throws {
        let script = TurnScript([])
        let (session, _) = try makeSession(script: script, runtime: nil)
        session.send("hi")
        try await waitUntil { !session.isRunning && session.messages.contains { $0.assistant?.text == "Done" } }
        #expect(!(script.toolNames.first ?? []).contains(iosToolName))
        #expect(!(script.prompts.first ?? "").contains("- commands:"))
        #expect(!(script.prompts.first ?? "").contains("- \(iosToolName):"))
    }
}

@Suite struct IOSAPITests {
    @Test func namesSelectorsTheNativeScriptWay() {
        #expect(nativeScriptName(selector: "requestAuthorizationWithOptions:completionHandler:") == "requestAuthorizationWithOptionsCompletionHandler")
        #expect(nativeScriptName(selector: "init") == "init")
        #expect(nativeScriptName(selector: "setObject:forKey:") == "setObjectForKey")
    }

    @Test func describesAClassAndAProtocol() {
        let manager = describeObjCAPI("NSFileManager")
        #expect(manager.hasPrefix("class NSFileManager : NSObject"))
        #expect(manager.contains("Class properties (NSFileManager.x):\n  defaultManager (readonly)"))
        #expect(manager.contains("  contentsOfDirectoryAtPathError"))
        // Accessors read as their property, not as methods.
        #expect(!manager.contains("  setDelegate\n"))

        let delegate = describeObjCAPI("NSFileManagerDelegate")
        #expect(delegate.contains("protocols: [NSFileManagerDelegate]"))
        #expect(delegate.contains("  fileManagerShouldRemoveItemAtPath"))

        #expect(describeObjCAPI("FileManag").contains("NSFileManager"))
        #expect(describeObjCAPI("NoSuchThingAnywhere123").hasPrefix("No class or protocol matches"))
    }
}

@Suite struct MemoryStoreTests {
    func makeStore() throws -> (MemoryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("memory-\(UUID().uuidString)")
        let memory = root.appendingPathComponent("memory")
        try FileManager.default.createDirectory(at: memory, withIntermediateDirectories: true)
        try "Ada, a runner.\n".write(to: memory.appendingPathComponent("user.md"), atomically: true, encoding: .utf8)
        try "Metric units.\n".write(to: memory.appendingPathComponent("units.md"), atomically: true, encoding: .utf8)
        try """
        # Memory
        - [Who the user is](user.md): Ada, training for a marathon
        - [Gone](gone.md): deleted in Files
        """.write(to: memory.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        return (MemoryStore(workspace: Workspace(root: root)), memory)
    }

    @Test func listsMemoriesWithIndexTitles() throws {
        let (store, _) = try makeStore()
        let entries = try store.entries()
        #expect(entries.map(\.file) == ["units.md", "user.md"])
        #expect(entries[1].title == "Who the user is")
        #expect(entries[1].summary == "Ada, training for a marathon")
        // Without an index line: the file name and the first line.
        #expect(entries[0].title == "units")
        #expect(entries[0].summary == "Metric units.")
    }

    @Test func deletingKeepsTheIndexInStep() throws {
        let (store, memory) = try makeStore()
        try store.pruneIndex()
        var index = try String(contentsOf: memory.appendingPathComponent("MEMORY.md"), encoding: .utf8)
        #expect(!index.contains("gone.md"))
        #expect(index.contains("# Memory"))

        try store.delete(file: "user.md")
        index = try String(contentsOf: memory.appendingPathComponent("MEMORY.md"), encoding: .utf8)
        #expect(index == "# Memory\n")
        #expect(try store.entries().map(\.file) == ["units.md"])

        try store.deleteAll()
        #expect(try store.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: memory.appendingPathComponent("MEMORY.md").path))
    }

    @Test func refusesNamesOutsideMemory() throws {
        let (store, _) = try makeStore()
        for name in ["../AGENTS.md", "MEMORY.md", "notes.txt", ""] {
            #expect(throws: WorkspaceError.self) { try store.save("x", file: name) }
        }
    }
}

@Suite struct TitleRequestTests {
    @Test func asksTheFastModelWithOpencodesPrompt() async throws {
        final class Captured: @unchecked Sendable {
            var model: Model?
            var context: TranscriptContext?
            var options: StreamOptions?
        }
        let captured = Captured()
        let stream: StreamFunction = { model, context, options in
            captured.model = model
            captured.context = context
            captured.options = options
            let stream = AssistantMessageEventStream()
            stream.push(.done(reason: .stop, message: AssistantMessage(content: [.text(TextContent(text: "Greeting"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)))
            stream.end()
            return stream
        }
        let settings = ModelSettings(modelId: "big/model")
        let title = await TitleGenerator.generate(firstMessage: "hey", model: settings.assistantModel, options: StreamOptions(), streamFunction: stream)
        #expect(title == "Greeting")
        #expect(captured.model?.id == KeyboardAssistant.defaultOpenRouterModel)
        #expect(captured.options?.temperature == 0.5)
        let messages = try #require(captured.context?.messages)
        #expect(getCurrentSystemPrompt(messages).hasPrefix("You are a title generator. You output ONLY a thread title."))
        let users = messages.compactMap { if case let .user(user) = $0 { contentText(user.content) } else { nil } }
        #expect(users == ["Generate a title for this conversation:\n", "hey"])
    }
}
