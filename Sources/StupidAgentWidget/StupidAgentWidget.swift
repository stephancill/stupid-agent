// iOS-only: WidgetKit controls and Live Activities; `swift test` builds the package on macOS.
#if os(iOS)
import ActivityKit
import AppIntents
import StupidAgentActivity
import SwiftUI
import WidgetKit

@main
struct StupidAgentWidgets: WidgetBundle {
    var body: some Widget {
        VoiceAskControl()
        VoiceAskLiveActivity()
    }
}

/// The control the Action Button (or Control Center, or the Lock Screen) runs to ask by voice.
struct VoiceAskControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "net.stupidtech.StupidAgent.voice-ask") {
            ControlWidgetButton(action: VoiceAskIntent()) {
                Label("Ask stupid agent", systemImage: "waveform")
            }
        }
        .displayName("Ask stupid agent")
        .description("Speak a request without opening the app.")
    }
}

/// Declared again here so the control can name it. It's a `LiveActivityIntent`, so the system runs it in the app's
/// process with the app's `VoiceAskIntent`; this copy's `perform` only runs if that routing fails.
struct VoiceAskIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Ask stupid agent"
    static let description = IntentDescription("Listens for a request, runs it with the assistant and shows the reply in a Live Activity.")

    func perform() async throws -> IntentResultContainer<Never, Never, Never, Never> {
        throw VoiceAskWidgetError.ranInExtension
    }
}

enum VoiceAskWidgetError: Error, CustomLocalizedStringResourceConvertible {
    case ranInExtension

    var localizedStringResource: LocalizedStringResource {
        "The voice request ran in the widget extension instead of the app."
    }
}

struct VoiceAskLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceAskAttributes.self) { context in
            VStack(alignment: .leading, spacing: 4) {
                Text(caption(context.state)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                Text(context.state.text.isEmpty ? "…" : context.state.text)
                    .font(.body)
                    .lineLimit(5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: symbol(context.state.phase))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(caption(context.state)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.text.isEmpty ? "…" : context.state.text)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: symbol(context.state.phase))
            } compactTrailing: {
                Text(title(context.state.phase)).font(.caption)
            } minimal: {
                Image(systemName: symbol(context.state.phase))
            }
        }
    }

    private func title(_ phase: VoiceAskAttributes.Phase) -> String {
        switch phase {
        case .listening: "Listening"
        case .working: "Working"
        case .replied: "Done"
        case .failed: "Failed"
        }
    }

    /// Above the text: the phase, or the request under a reply or an error.
    private func caption(_ state: VoiceAskAttributes.ContentState) -> String {
        if let request = state.request, state.phase == .replied || state.phase == .failed { return "\u{201C}\(request)\u{201D}" }
        return title(state.phase)
    }

    private func symbol(_ phase: VoiceAskAttributes.Phase) -> String {
        switch phase {
        case .listening: "waveform"
        case .working: "ellipsis"
        case .replied: "checkmark"
        case .failed: "exclamationmark.triangle"
        }
    }
}
#endif
