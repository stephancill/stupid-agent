import Foundation
import PiAI
import PiTools

/// The workspace files that shape the agent: its instructions, its memory and the scripts it saved as tools. They are
/// plain files the user also sees in the Files app, and the agent changes them with its file tools.
public enum AgentFiles {
    /// Instructions for every conversation, written by the user or the agent.
    public static let instructions = "AGENTS.md"
    /// One line per memory; each memory is its own file in `memoryDirectory`.
    public static let memoryIndex = "memory/MEMORY.md"
    public static let memoryDirectory = "memory"
    /// Saved scripts, each one a tool (`ScriptTools.swift`).
    public static let toolsDirectory = "tools"

    /// The system prompt sections these files become, read again before every request.
    public static let contextFiles = [
        ContextFile(section: "instructions", path: instructions, heading: "# Instructions (AGENTS.md)"),
        ContextFile(section: "memory", path: memoryIndex, heading: "# Memory index (memory/MEMORY.md)"),
    ]

    /// The sections `contextFiles` own; `systemSectionUpdate` leaves every other section alone.
    public static let sectionNames = Set(contextFiles.map(\.section))

    /// What `AGENTS.md` holds when the app creates it.
    public static let starterInstructions = """
    # Instructions

    Write here how you want stupid agent to work: your preferences, what to call you, rules to follow. \
    The agent reads this file at the start of every request and can update it when you ask.
    """
}

/// How a change to a workspace path is approved.
public enum WritePolicy: Equatable, Sendable {
    /// Memory: written without asking. The tool card in the chat says what was saved.
    case memory
    /// Instructions and saved tools: always asks, whatever the setting, because they steer every later conversation
    /// and saved tools run code with access to the device.
    case alwaysAsk
    /// Everything else: asks when "Ask Before Changing Files" is on.
    case setting

    public init(path: String) {
        let normalized = Self.normalize(path)
        if normalized == AgentFiles.instructions.lowercased()
            || normalized.hasPrefix(AgentFiles.toolsDirectory + "/")
        {
            self = .alwaysAsk
        } else if normalized.hasPrefix(AgentFiles.memoryDirectory + "/") {
            self = .memory
        } else {
            self = .setting
        }
    }

    /// Lowercased, without a leading `./` or `/`, so `./AGENTS.md` and `agents.md` match: the workspace may be on a
    /// case-insensitive file system.
    private static func normalize(_ path: String) -> String {
        var value = path.trimmingCharacters(in: .whitespaces).lowercased()
        while value.hasPrefix("./") { value.removeFirst(2) }
        while value.hasPrefix("/") { value.removeFirst() }
        return value
    }
}
