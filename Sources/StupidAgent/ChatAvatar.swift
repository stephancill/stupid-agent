// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import StupidChatKit
import SwiftUI

/// Who a chat is with: gray for the agent on this device, and a connection's own color with a computer badge for one
/// on a computer.
struct ChatAvatar: View {
    /// Nil for this device.
    var connection: ProjectsConnection?
    /// Whether an agent is at work in the chat: a ring turns around the avatar.
    var isWorking = false

    static let size: CGFloat = 44

    /// Colors white shows up on, apart from the badge's blue.
    static let colors: [Color] = [.orange, .purple, .green, .pink, .teal, .indigo, .red, .brown]

    static func color(for connection: ProjectsConnection?) -> Color {
        guard let index = connection?.color, colors.indices.contains(index) else { return .gray }
        return colors[index]
    }

    var body: some View {
        Image(systemName: "brain")
            .font(.title3)
            .foregroundStyle(.white)
            .frame(width: Self.size, height: Self.size)
            .background(Circle().fill(Self.color(for: connection).gradient))
            .overlay {
                if isWorking {
                    WorkingRing(color: Self.color(for: connection))
                        .padding(-4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if connection != nil {
                    Image(systemName: "desktopcomputer")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(.blue))
                        .background(Circle().fill(Color(.systemBackground)).padding(-2))
                        .offset(x: 4, y: 4)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(connection.map { "On \($0.displayName)" } ?? "")
            .accessibilityHidden(connection == nil)
    }
}

/// An arc turning around an avatar while its chat's agent works; a still ring with Reduce Motion.
private struct WorkingRing: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Circle().stroke(color, lineWidth: 2)
        } else {
            TimelineView(.animation) { context in
                let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360))
            }
        }
    }
}

/// The avatar in a chat's messages: the brain in white on the chat's color, written once to Caches as a PNG that
/// chatkit loads like any avatar URL (it crops it to a circle).
@MainActor
enum AgentAvatar {
    private static var urls: [String: URL] = [:]

    static func url(for connection: ProjectsConnection? = nil) -> URL {
        let name = connection?.color.map { "agent-avatar-\($0).png" } ?? "agent-avatar.png"
        if let url = urls[name] { return url }
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: name)
        // Chatkit's message avatars are 34 points; the brain keeps the rows' proportion (title3 in 44).
        let size: CGFloat = 34
        let renderer = ImageRenderer(content: Image(systemName: "brain")
            .font(.system(size: 20 * size / ChatAvatar.size))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(ChatAvatar.color(for: connection).gradient))
        renderer.scale = 3
        guard let image = renderer.uiImage, let png = image.pngData() else {
            preconditionFailure("Rendering the agent avatar failed")
        }
        do {
            try png.write(to: url, options: .atomic)
        } catch {
            preconditionFailure("Writing the agent avatar failed: \(error)")
        }
        // In memory too, so the first frame draws it.
        ImageCache.shared.setImage(image, for: url)
        urls[name] = url
        return url
    }
}
#endif
