#if os(iOS)
import StupidAgentCore
import StupidChatKit
import SwiftUI

/// A chat's details, pushed from its title: the views it made and the images sent, read and returned in it.
/// Tapping an image goes to its message in the chat.
struct ChatInfoView: View {
    let session: AgentSession
    /// Goes back to the chat and shows the message (`ChatEntry.id`).
    let showMessage: (String) -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let gallery = ChatGallery(entries: session.entries)
        let views = savedViews(gallery.views)
        let images = gallery.images.compactMap { image in url(for: image.source).map { (url: $0, messageId: image.messageId) } }
        // Not a List: a row's rounded corners cut into the grid's outer images.
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !views.isEmpty {
                    section("Views") {
                        VStack(spacing: 0) {
                            ForEach(views) { view in
                                if view != views.first { Divider().padding(.horizontal, 16) }
                                NavigationLink {
                                    SavedViewScreen(view: view)
                                } label: {
                                    HStack {
                                        Text(view.title)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "chevron.forward")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .buttonStyle(RowButtonStyle())
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(.rect(cornerRadius: 26))
                    }
                }
                if !images.isEmpty {
                    section("Images") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 4)], spacing: 4) {
                            ForEach(images, id: \.url) { image in
                                Button {
                                    showMessage(image.messageId)
                                } label: {
                                    Thumbnail(url: image.url)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Image")
                                .accessibilityHint("Shows its message")
                            }
                        }
                    }
                }
            }
            // Without content the scroll view would shrink to the padding's width, and the empty message with it.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(.systemGroupedBackground))
        .overlay {
            if views.isEmpty, images.isEmpty {
                ContentUnavailableView("No Images or Views", systemImage: "photo.on.rectangle", description: Text("Images and views from this chat show up here."))
            }
        }
        .navigationTitle(session.conversation.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// A section's header over its content, as a grouped list sets it.
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            content()
        }
    }

    /// The chat's views that are still saved, in the chat's order.
    private func savedViews(_ names: [String]) -> [SavedView] {
        let saved = Dictionary(SavedView.list(workspace: app.workspace).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return names.compactMap { saved[$0] }
    }

    /// A workspace image that's still there, or a tool's image in the caches folder.
    private func url(for source: ChatGallery.Image.Source) -> URL? {
        switch source {
        case let .file(path):
            guard let url = try? app.workspace.resolve(path), FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        case let .tool(image):
            return AgentChatAdapter.url(for: image, conversation: session.conversation.id)
        }
    }
}

/// A row as a grouped list draws one, for outside a `List`: plain text that turns gray while pressed.
private struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(.rect)
            .background(configuration.isPressed ? Color(.systemGray4) : .clear)
    }
}

/// A square image.
private struct Thumbnail: View {
    let url: URL

    var body: some View {
        Color(.secondarySystemFill)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                CachedAsyncImage(url: url) {
                    EmptyView()
                } failure: {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .clipShape(.rect(cornerRadius: 6))
            .contentShape(.rect)
    }
}
#endif
