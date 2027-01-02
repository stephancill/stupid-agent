import Foundation
import PiAgent
import PiAI

/// The instructions every conversation starts with. It is the transcript's leading system message, so it stays as
/// written for the life of a conversation: everything that changes (the tools, skills, the date, instructions and
/// memory) is in sections that are refreshed before each request.
public func systemPrompt(workspaceName: String) -> String {
    """
    You are stupid agent, an assistant that runs on the user's \(ThisDevice.name). You can work with files in the user's \
    workspace, a folder the user also sees in the Files app as "\(workspaceName)".

    Search the web for anything recent or that you're unsure of. Read a file before you edit it, and prefer edit \
    over rewriting a whole file. Keep answers short; the user reads them on a phone.

    Your tools, the date and time, the user's instructions (AGENTS.md) and your memory follow in sections that are \
    kept up to date. Change AGENTS.md only when the user asks.

    Code, commands and changes to your instructions, skills and saved code are checked for safety before they run. \
    Don't ask the user for permission first when they already asked for the result. When one is blocked, say so \
    plainly and let the user decide; never work around it.
    """
}

/// The instructions every conversation on a computer starts with: the agent works in a project there, and keeps its own
/// files in `AgentFiles.computerPrefix`.
public func computerSystemPrompt(computerName: String, project: String) -> String {
    """
    You are stupid agent, the assistant the user also has on their iPhone, here running on their computer \
    "\(computerName)". You work in \(project): paths you give the tools are relative to it, and the shell starts there.

    Your own files are in \(AgentFiles.computerPrefix): your instructions (AGENTS.md), your memory and your skills. \
    Name them with that prefix; they're this computer's, not the iPhone's. \(AgentFiles.sharedPrefix) holds \
    instructions (AGENTS.md) and skills that every agent on this computer reads, you included.

    Search the web for anything recent or that you're unsure of. Read a file before you edit it, and prefer edit \
    over rewriting a whole file. Keep answers short; the user often reads them on a phone.

    Your tools, the date and time, your instructions, the instructions for every agent, the project's AGENTS.md and \
    your memory follow in sections that are kept up to date. Change instructions only when the user asks.

    Code, commands and changes to your instructions and skills are checked for safety before they run. Don't ask \
    the user for permission first when they already asked for the result. When one is blocked, say so plainly and \
    let the user decide; never work around it.
    """
}

/// How to use memory, as a prompt section so the Save Memories setting applies mid-conversation. `prefix` is where the
/// agent's files are: empty on the iPhone, `AgentFiles.computerPrefix` on a computer.
func memoryGuidance(prefix: String) -> String {
    let memory = prefix + AgentFiles.memoryDirectory
    let whereToSee = prefix.isEmpty ? "in Settings → Memory" : "in \(memory)/"
    return """
    # Memory
    \(memory)/ is your memory across conversations: one fact per file (\(memory)/<short-name>.md) and one line per \
    memory in \(memory)/MEMORY.md (- [Title](file.md): what it's about). The index is in this prompt; read a memory file \
    when it's relevant. Save what will help later: who the user is, their preferences and corrections, ongoing plans, \
    with absolute dates. Don't save secrets, what the workspace already holds, or details of this conversation only. \
    Update a memory rather than adding a duplicate, and delete one that turned out wrong. Keep them accurate. The \
    user can see, edit and delete memories \(whereToSee).
    """
}

func memoryOffGuidance(prefix: String) -> String {
    """
    # Memory
    Memory is off in Settings: don't read or write \(prefix)\(AgentFiles.memoryDirectory)/, and don't offer to remember things.
    """
}

/// One line per tool for the prompt's list. The tools' own descriptions say how to call them; this says what each is
/// for, in the order the model should think of them.
private let toolSnippets: [(names: [String], snippet: String)] = [
    (["read"], "read a file (text or image)"),
    (["write"], "create or overwrite a file"),
    (["edit"], "change part of a file by exact text replacement"),
    (["ls"], "list a directory"),
    (["find"], "find files by glob pattern"),
    (["grep"], "search file contents"),
    (["sqlite"], "query a SQLite database read-only"),
    (["web_search"], "search the web for current information"),
    (["web_fetch"], "read a web page or other URL"),
    ([browserToolName], "use web pages in a browser the user sees, with their logins: click, type, read and screenshot"),
    (["javascript"], "run JavaScript for calculations and data processing; it can read workspace files but not change them, and has no network"),
    ([iosToolName], "run JavaScript with the iOS SDK (location, contacts, photos, notifications, device settings and more), and HTTP requests with host.download: use it for loops, polling and requests that depend on earlier answers"),
    (["ios_api"], "look up an iOS class or protocol's members by their JavaScript names; check names here before an ios run"),
    ([showViewToolName], "open a native, interactive view saved in views/ to try it; the user opens it from the chat"),
    ([useViewToolName], "tap, type and read the view show_view opened to check it works"),
    ([previewWidgetToolName], "run a Home Screen widget saved in widgets/ and see what it shows"),
    (["create_reminder", "list_reminders"], "the user's reminders"),
    (["create_event", "list_events"], "the user's calendar"),
    (["set_alarm", "set_timer", "list_alarms", "cancel_alarm"], "alarms and timers"),
    ([conversationsToolName], "search and read the user's earlier conversations with you"),
    ([chatsToolName], "start, read, message, wait for and stop the user's other chats: with you on this \(ThisDevice.name), and with Claude Code, OpenCode and Hermes on their connections"),
    ([subagentToolName], "hand a task to another agent and get its report: for searches that mean reading a lot, and separate work that can run at the same time"),
    ([skillToolName], "load a skill's instructions before doing the work it covers"),
]

/// The prompt section listing the tools the agent has now, made from the tool set itself so it can't drift from it.
/// `shellPrograms` are the names the shell tool runs.
public func toolsSection(tools: [AgentTool], shellPrograms: [String], onComputer: Bool = false) -> String {
    let names = Set(tools.map(\.name))
    var listed: Set<String> = []
    var lines: [String] = []
    for entry in toolSnippets {
        let present = entry.names.filter(names.contains)
        guard !present.isEmpty else { continue }
        listed.formUnion(present)
        lines.append("- \(present.joined(separator: ", ")): \(entry.snippet)")
    }
    let hasSSH = shellPrograms.contains("ssh")
    let hasLinux = shellPrograms.contains("linux")
    if names.contains(shellToolName), onComputer {
        listed.insert(shellToolName)
        lines.append("- \(shellToolName): run any command with zsh on this computer, starting in the project folder")
    } else if names.contains(shellToolName) {
        listed.insert(shellToolName)
        let saved = shellPrograms.filter { !ShellHost.builtInNames.contains($0) }
        var what = "curl to download files into the workspace"
        if hasSSH { what += ", ssh and scp to run commands on and copy files to and from the user's computers and servers" }
        if hasLinux { what += ", linux to run anything in a Linux machine on this \(ThisDevice.name) (git, Node, Python, compilers)" }
        if shellPrograms.contains(runSkillProgramName) { what += ", \(runSkillProgramName) to run a script that comes with a skill" }
        if !saved.isEmpty { what += ", and the commands saved in commands/ (\(saved.joined(separator: ", ")))" }
        lines.append("- \(shellToolName): \(what)")
    }
    // A tool nobody wrote a line for still shows, by the first sentence of its description.
    for tool in tools where !listed.contains(tool.name) {
        let sentence = tool.description.split(separator: ".", maxSplits: 1).first.map(String.init) ?? tool.description
        lines.append("- \(tool.name): \(sentence.prefix(160))")
    }

    var notes = [onComputer ? "Paths are relative to the project folder." : "Paths are relative to the workspace root."]
    if names.contains(shellToolName), !onComputer {
        notes.append(
            "The shell runs only the programs its description lists: there are no other programs on the \(ThisDevice.name)"
                + (hasLinux ? ", and anything else can run in Linux with linux '…'" + (hasSSH ? " or on a computer the user reaches with ssh." : ".")
                    : hasSSH ? ", and anything else can run on a computer the user reaches with ssh." : ".")
                + (names.contains(iosToolName) ? " It has no loops or variables: for those, write the steps as one ios run." : ""))
    }
    if !names.isDisjoint(with: untrustedToolNames) {
        notes.append(untrustedContentNote)
    }
    return "# Tools\n\n" + lines.joined(separator: "\n") + "\n\n" + notes.joined(separator: " ")
}

/// The prompt section with the date and time of the request being answered. Made once per run, so it adds one small
/// update to the transcript per user message and never changes the cached prompt before it.
///
/// `upcomingDays` lists the next week one day per line. Small models put "Friday" on the wrong date without it (the
/// keyboard assistant's benchmark), so the on-device model gets it; larger ones work it out.
public func runtimeSection(now: Date, calendar: Calendar = .current, upcomingDays: Bool = false) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "EEEE d MMMM yyyy, HH:mm"
    let seconds = calendar.timeZone.secondsFromGMT(for: now)
    let offset = String(format: "UTC%@%02d:%02d", seconds < 0 ? "-" : "+", abs(seconds) / 3600, abs(seconds) / 60 % 60)
    var text = "# Now\n\nIt is \(formatter.string(from: now)) in the user's time zone, \(calendar.timeZone.identifier) (\(offset))."
    if upcomingDays {
        formatter.dateFormat = "EEEE"
        let days = (0 ..< 7).compactMap { calendar.date(byAdding: .day, value: $0, to: now) }.enumerated().map { index, day in
            let label = index == 0 ? "Today" : index == 1 ? "Tomorrow" : formatter.string(from: day)
            let weekday = index < 2 ? " (\(formatter.string(from: day)))" : ""
            return "- \(label)\(weekday): \(LocalTime.format(day, hasTime: false, calendar: calendar))"
        }
        text += "\n" + days.joined(separator: "\n")
    }
    return text
}
