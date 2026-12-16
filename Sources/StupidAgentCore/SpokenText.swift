import Foundation

/// What was said in a recording, put together from the recognizer's finished stretches: it starts over after a pause,
/// so its last result holds only what followed the last one.
public struct SpokenText: Sendable {
    private var stretches: [(start: TimeInterval, text: String)] = []

    public init() {}

    /// Adds a finished stretch. One that starts at or before earlier ones replaces them, since it repeats them.
    public mutating func add(_ text: String, start: TimeInterval) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stretches.removeAll { $0.start >= start }
        stretches.append((start, text))
    }

    public var text: String {
        stretches.map(\.text).joined(separator: " ")
    }
}
