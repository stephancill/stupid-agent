// iOS-only: WidgetKit controls and Live Activities; `swift test` builds the package on macOS.
#if os(iOS)
import ActivityKit
import AppIntents
import StupidAgentActivity
import StupidAgentWidgetScripts
import SwiftUI
import WidgetKit

@main
struct StupidAgentWidgets: WidgetBundle {
    var body: some Widget {
        ScriptWidget()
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
/// A widget the agent wrote: runs the `widgets/<name>.js` picked in Edit Widget, which the app copies to the App Group.
struct ScriptWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "net.stupidtech.StupidAgent.script-widget", intent: SelectWidgetIntent.self, provider: Provider()) { entry in
            ScriptWidgetSnapshotView(snapshot: entry.snapshot)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Widget")
        .description("Shows a widget you made with stupid agent.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }

    struct Entry: TimelineEntry {
        let date: Date
        let snapshot: ScriptWidgetSnapshot
    }

    struct Provider: AppIntentTimelineProvider {
        func placeholder(in context: Context) -> Entry {
            Entry(date: .now, snapshot: .message(title: "stupid agent", body: "Ask the agent to make a widget."))
        }

        func snapshot(for configuration: SelectWidgetIntent, in context: Context) async -> Entry {
            await entry(for: configuration, family: context.family)
        }

        func timeline(for configuration: SelectWidgetIntent, in context: Context) async -> Timeline<Entry> {
            let entry = await entry(for: configuration, family: context.family)
            let refresh = entry.snapshot.refreshAfterDate ?? .now.addingTimeInterval(30 * 60)
            return Timeline(entries: [entry], policy: .after(refresh))
        }

        private func entry(for configuration: SelectWidgetIntent, family: WidgetFamily) async -> Entry {
            let scripts: [WidgetScript]
            do {
                scripts = try WidgetScriptStorage.availableScripts()
            } catch {
                return Entry(date: .now, snapshot: .message(title: "Couldn't load widgets", body: error.localizedDescription))
            }
            // Until one is picked in Edit Widget, the first one shows.
            guard let script = configuration.widget.flatMap({ picked in scripts.first { $0.name == picked.id } }) ?? scripts.first else {
                let body = configuration.widget == nil
                    ? "Ask the agent to make a widget, then pick it in Edit Widget."
                    : "This widget was deleted. Pick another in Edit Widget."
                return Entry(date: .now, snapshot: .message(title: "No widget", body: body))
            }
            let run = await ScriptWidgetRunner.run(script: script, family: name(of: family))
            let snapshot = run.snapshot ?? .message(title: script.title, body: run.error ?? "The widget didn't show anything.")
            return Entry(date: .now, snapshot: snapshot)
        }

        private func name(of family: WidgetFamily) -> String {
            switch family {
            case .systemSmall: "small"
            case .systemLarge: "large"
            case .systemExtraLarge: "extraLarge"
            default: "medium"
            }
        }
    }
}

/// A widget in `widgets/`, as Edit Widget lists it.
struct WidgetScriptEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Widget")
    static let defaultQuery = WidgetScriptQuery()

    /// The script's name: widgets/<name>.js.
    let id: String
    let title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct WidgetScriptQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetScriptEntity] {
        try WidgetScriptStorage.availableScripts()
            .filter { identifiers.contains($0.name) }
            .map { WidgetScriptEntity(id: $0.name, title: $0.title) }
    }

    func suggestedEntities() async throws -> [WidgetScriptEntity] {
        try WidgetScriptStorage.availableScripts().map { WidgetScriptEntity(id: $0.name, title: $0.title) }
    }

    func defaultResult() async -> WidgetScriptEntity? {
        try? await suggestedEntities().first
    }
}

/// Described in WidgetMetadata/Metadata.appintents, as are the other intents, entities and queries here: update it with
/// them, or the widget stays on its placeholder.
struct SelectWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Widget"
    static let description = IntentDescription("Choose which of your widgets this shows.")

    @Parameter(title: "Widget")
    var widget: WidgetScriptEntity?
}
#endif
