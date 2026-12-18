import Foundation

/// What a chat collected, for its info screen: the images sent, read and returned by tools, and the views it made.
public struct ChatGallery: Equatable, Sendable {
    public struct Image: Hashable, Sendable {
        public enum Source: Hashable, Sendable {
            /// A workspace file: one the user sent, or one the agent read.
            case file(path: String)
            /// An image a tool returned, such as a screenshot.
            case tool(ToolImage)
        }

        public var source: Source
        /// The chat message that shows it (`ChatEntry.id`).
        public var messageId: String

        public init(source: Source, messageId: String) {
            self.source = source
            self.messageId = messageId
        }
    }

    /// Newest first, each once: where an image shows more than once, the latest message that shows it.
    public var images: [Image]
    /// The names of the views the chat wrote or showed, most recent first, each once.
    public var views: [String]

    public init(images: [Image] = [], views: [String] = []) {
        self.images = images
        self.views = views
    }

    public init(entries: [ChatEntry]) {
        var images: [Image] = []
        var views: [String] = []
        for entry in entries {
            switch entry.kind {
            case .user, .agent:
                images += entry.files.filter(Self.isImage).map { Image(source: .file(path: $0), messageId: entry.id) }
                images += entry.toolImages.map { Image(source: .tool($0), messageId: entry.id) }
            case .steps:
                for step in entry.steps {
                    if case let .tool(call) = step, call.status == .succeeded, let name = Self.viewName(of: call) {
                        views.append(name)
                    }
                }
            case .notice:
                break
            }
        }
        self.images = Self.newestOnce(images, by: \.source)
        self.views = Self.newestOnce(views, by: \.self)
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"]

    static func isImage(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// The view a call made or showed: `show_view`'s name, or a write or edit of `views/<name>.js`.
    static func viewName(of call: ToolCallItem) -> String? {
        if call.name == showViewToolName { return SavedView.isValidName(call.summary) ? call.summary : nil }
        guard call.name == "write" || call.name == "edit" else { return nil }
        let path = call.summary.drop { $0 == "." || $0 == "/" }
        let prefix = "\(AgentFiles.viewsDirectory)/"
        guard path.hasPrefix(prefix), path.hasSuffix(".js") else { return nil }
        let name = String(path.dropFirst(prefix.count).dropLast(3))
        return SavedView.isValidName(name) ? name : nil
    }

    /// Reversed, keeping each item's last appearance.
    private static func newestOnce<T, Key: Hashable>(_ items: [T], by key: (T) -> Key) -> [T] {
        var seen = Set<Key>()
        return items.reversed().filter { seen.insert(key($0)).inserted }
    }
}
