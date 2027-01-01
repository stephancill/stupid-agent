import Foundation
import PiAI
import PiTools

/// A file the user sends with a message. It's saved in the workspace's `attachments` folder, where the agent's tools
/// can read it, and the message names it; an image also goes to the model as an image when the model accepts them.
public struct MessageAttachment: Hashable, Sendable {
    public var data: Data
    public var mimeType: String
    public var filename: String
    public var isImage: Bool

    public init(data: Data, mimeType: String, filename: String, isImage: Bool) {
        self.data = data
        self.mimeType = mimeType
        self.filename = filename
        self.isImage = isImage
    }

    /// The image types every provider with image input takes.
    static let modelImageTypes: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp"]

    /// One of `modelImageTypes`, by the file's extension; nil for other files.
    public static func imageType(of filename: String) -> String? {
        switch (filename as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "gif": "image/gif"
        case "webp": "image/webp"
        default: nil
        }
    }
}

/// The workspace folder sent files are saved in.
public let attachmentsFolder = "attachments"

/// A user message as it was written: the text and the workspace paths of the files sent with it, and the chat it came
/// from when another chat's agent sent it. The files are
/// named in a text block of their own, so the model reads where they are and the chat shows them as files rather
/// than as text.
public struct SentMessage: Hashable, Sendable {
    public var text: String
    public var files: [String]
    /// Nil when the user wrote it.
    public var sender: ChatSender?

    static let opening = "<attached_files>"
    static let closing = "</attached_files>"

    public init(text: String, files: [String] = [], sender: ChatSender? = nil) {
        self.text = text
        self.files = files
        self.sender = sender
    }

    /// Reads a user message's content back.
    public init(_ content: [UserContent]) {
        var texts: [String] = []
        var files: [String] = []
        var sender: ChatSender?
        for (index, content) in content.enumerated() {
            guard case let .text(block) = content else { continue }
            // Only the first block says it: one further on is part of what was written.
            if index == 0, let from = ChatSender(block: block.text) {
                sender = from
            } else if let named = Self.files(in: block.text) {
                files += named
            } else {
                texts.append(block.text)
            }
        }
        self.init(text: texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), files: files, sender: sender)
    }

    /// The message's content for the model: who sent it if not the user, the text, the block naming the files, then the
    /// images.
    func content(images: [ImageContent]) -> [UserContent] {
        var content: [UserContent] = sender.map { [.text(TextContent(text: $0.block))] } ?? []
        if !text.isEmpty { content.append(.text(TextContent(text: text))) }
        if !files.isEmpty {
            let note = sender == nil ? "Files the user attached, saved in the workspace:" : "Files that agent sent, in the workspace:"
            let lines = [Self.opening, note] + files + [Self.closing]
            content.append(.text(TextContent(text: lines.joined(separator: "\n"))))
        }
        return content + images.map(UserContent.image)
    }

    static func files(in text: String) -> [String]? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 3, lines.first == opening, lines.last == closing else { return nil }
        return Array(lines.dropFirst(2).dropLast())
    }

    /// A few words for the message where there's no text: the files' names.
    public var summary: String {
        text.isEmpty ? files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") : text
    }
}

/// Saves the files in the workspace's `attachments` folder, each under its own name, or with a number when that's
/// taken (`photo 2.jpg`), and returns their workspace paths.
public func saveAttachments(_ attachments: [MessageAttachment], in workspace: Workspace) throws -> [String] {
    let folder = workspace.root.appending(path: attachmentsFolder, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return try attachments.map { attachment in
        let name = availableName(for: attachment.filename, in: folder)
        try attachment.data.write(to: folder.appending(path: name), options: .withoutOverwriting)
        return "\(attachmentsFolder)/\(name)"
    }
}

/// The file's name without path separators or a leading dot, numbered when the folder already has it or it's one of
/// the `taken` names.
func availableName(for filename: String, in folder: URL, taken: Set<String> = []) -> String {
    var cleaned = filename.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    while cleaned.hasPrefix(".") { cleaned.removeFirst() }
    if cleaned.isEmpty { cleaned = "file" }
    let base = (cleaned as NSString).deletingPathExtension
    let pathExtension = (cleaned as NSString).pathExtension
    var name = cleaned
    var number = 2
    while taken.contains(name) || FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
        name = pathExtension.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(pathExtension)"
        number += 1
    }
    return name
}
