// iOS-only: ActivityKit isn't on macOS, and `swift test` builds the package there.
#if os(iOS)
import ActivityKit

/// The Live Activity shown while the Action Button's voice request listens and runs. Shared by the app, which starts
/// and updates it, and the widget extension, which draws it.
public struct VoiceAskAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: Phase
        /// What was heard so far, the request, the reply, or the error.
        public var text: String
        /// The request, under a reply or an error.
        public var request: String?

        public init(phase: Phase, text: String, request: String? = nil) {
            self.phase = phase
            self.text = text
            self.request = request
        }
    }

    public enum Phase: String, Codable, Hashable, Sendable {
        case listening
        /// The assistant is running the request in `text`.
        case working
        /// `text` is the reply.
        case replied
        case failed
    }

    public init() {}
}
#endif
