import Foundation
@testable import StupidAgentCore
import Testing

@Suite struct ChatGalleryTests {
    private func tool(_ name: String, _ summary: String, status: ToolCallItem.Status = .succeeded) -> ChatStep {
        .tool(ToolCallItem(id: UUID().uuidString, name: name, summary: summary, arguments: [:], status: status, output: nil))
    }

    @Test func imagesNewestFirstOnce() {
        let shot = ToolImage(id: "c-1", data: "AAAA", mimeType: "image/png")
        let entries = [
            ChatEntry(id: "1", kind: .user, files: ["attachments/a.jpg", "attachments/notes.pdf"], timestamp: .now),
            ChatEntry(id: "2", kind: .agent, files: ["b.PNG"], toolImages: [shot], timestamp: .now),
            ChatEntry(id: "3", kind: .agent, files: ["attachments/a.jpg"], timestamp: .now),
        ]
        let images = ChatGallery(entries: entries).images
        #expect(images.map(\.source) == [.file(path: "attachments/a.jpg"), .tool(shot), .file(path: "b.PNG")])
        // A repeated image goes to the latest message that shows it.
        #expect(images.map(\.messageId) == ["3", "2", "2"])
    }

    @Test func viewsWrittenOrShown() {
        let entries = [
            ChatEntry(id: "1", kind: .steps, steps: [
                tool("write", "views/timer.js"),
                tool("write", "./views/habits.js"),
                tool("edit", "views/broken.js", status: .failed),
                tool("write", "views/data/timer.json"),
                tool("write", "notes.js"),
                tool(showViewToolName, "timer"),
                tool(showViewToolName, "weather"),
            ], timestamp: .now),
        ]
        #expect(ChatGallery(entries: entries).views == ["weather", "timer", "habits"])
    }
}
