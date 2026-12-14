import Foundation
import PiAgent
import PiAI
import PiTools
@testable import StupidAgentCore
import Testing

/// Records what it was asked to run, returning a canned preview.
@MainActor fileprivate final class FakePreviewer: WidgetPreviewer {
    var runs: [(name: String, source: String, family: String)] = []
    let result: WidgetPreview

    init(result: WidgetPreview) {
        self.result = result
    }

    func preview(name: String, source: String, family: String) async -> WidgetPreview {
        runs.append((name, source, family))
        return result
    }
}

@Suite struct WidgetToolsTests {
    private func workspace(widgets: [String: String]) throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("widgets-\(UUID().uuidString)")
        let directory = root.appendingPathComponent(AgentFiles.widgetsDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (file, source) in widgets {
            try Data(source.utf8).write(to: directory.appendingPathComponent(file))
        }
        return Workspace(root: root)
    }

    @Test func listsWidgetsByTitle() throws {
        let workspace = try workspace(widgets: [
            "weather.js": "// widget: Cape Town Weather\nScript.complete();",
            "a_count.js": "Script.complete();",
            "Bad-Name.js": "",
            "notes.txt": "",
        ])
        #expect(SavedWidget.list(workspace: workspace) == [
            SavedWidget(name: "a_count", title: "a count"),
            SavedWidget(name: "weather", title: "Cape Town Weather"),
        ])
    }

    @Test func mirrorsWidgetsAndReportsChanges() throws {
        let workspace = try workspace(widgets: ["weather.js": "1", "count.js": "2", "Bad-Name.js": "3"])
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)")
        #expect(try WidgetMirror.sync(workspace: workspace, to: destination))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: destination.path)) == ["weather.js", "count.js"])
        // Nothing changed: no reload needed.
        #expect(try !WidgetMirror.sync(workspace: workspace, to: destination))

        let widgets = workspace.root.appendingPathComponent(AgentFiles.widgetsDirectory)
        try FileManager.default.removeItem(at: widgets.appendingPathComponent("count.js"))
        try Data("4".utf8).write(to: widgets.appendingPathComponent("weather.js"))
        #expect(try WidgetMirror.sync(workspace: workspace, to: destination))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["weather.js"])
        #expect(try String(contentsOf: destination.appendingPathComponent("weather.js"), encoding: .utf8) == "4")
    }

    @Test func previewsAWidget() async throws {
        let workspace = try workspace(widgets: ["weather.js": "// widget: Weather\nScript.complete();"])
        let previewer = await FakePreviewer(result: WidgetPreview(
            logs: ["fetched"], outline: "text \"21°\"", image: Data([1, 2, 3])))
        let tool = previewWidgetTool(workspace: workspace, previewer: previewer, acceptsImages: true)
        let result = try await tool.execute("t", ["name": "weather", "family": "small"]) { _ in }
        #expect(!result.isError)
        let text = contentText(result.content)
        #expect(text.contains("widgets/weather.js, small"))
        #expect(text.contains("Log:\nfetched"))
        #expect(text.contains("text \"21°\""))
        #expect(result.content.count == 2)
        let runs = await previewer.runs
        #expect(runs.map(\.family) == ["small"])
        #expect(runs.first?.source == "// widget: Weather\nScript.complete();")
    }

    @Test func reportsAFailedWidgetWithoutTheImage() async throws {
        let workspace = try workspace(widgets: ["weather.js": "x"])
        let previewer = await FakePreviewer(result: WidgetPreview(logs: [], error: "x is not defined", image: Data([1])))
        let tool = previewWidgetTool(workspace: workspace, previewer: previewer, acceptsImages: true)
        let result = try await tool.execute("t", ["name": "weather"]) { _ in }
        #expect(result.isError)
        #expect(contentText(result.content).contains("Error: x is not defined"))
        #expect(result.content.count == 1)
        #expect(await previewer.runs.map(\.family) == ["medium"])
    }

    @Test func refusesUnknownWidgetsAndFamilies() async throws {
        let workspace = try workspace(widgets: [:])
        let previewer = await FakePreviewer(result: WidgetPreview(logs: []))
        let tool = previewWidgetTool(workspace: workspace, previewer: previewer, acceptsImages: false)
        await #expect(throws: WorkspaceError.self) { try await tool.execute("t", ["name": "missing"]) { _ in } }
        await #expect(throws: WorkspaceError.self) { try await tool.execute("t", ["name": "a", "family": "huge"]) { _ in } }
    }
}
