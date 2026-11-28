import Foundation
import PiAgent
import PiAI

/// Names a conversation from its first message, the way opencode does (its hidden `title` agent,
/// `packages/opencode/src/session/prompt.ts` `ensureTitle` and `agent/prompt/title.txt`, MIT): opencode's title prompt
/// as the system prompt, temperature 0.5, on the fast model, and the first non-empty line of the answer.
public enum TitleGenerator {
    /// opencode's `title.txt`, as it is.
    static let instructions = """
    You are a title generator. You output ONLY a thread title. Nothing else.

    <task>
    Generate a brief title that would help the user find this conversation later.

    Follow all rules in <rules>
    Use the <examples> so you know what a good title looks like.
    Your output must be:
    - A single line
    - ≤50 characters
    - No explanations
    </task>

    <rules>
    - you MUST use the same language as the user message you are summarizing
    - Title must be grammatically correct and read naturally - no word salad
    - Never include tool names in the title (e.g. "read tool", "bash tool", "edit tool")
    - Focus on the main topic or question the user needs to retrieve
    - Vary your phrasing - avoid repetitive patterns like always starting with "Analyzing"
    - When a file is mentioned, focus on WHAT the user wants to do WITH the file, not just that they shared it
    - Keep exact: technical terms, numbers, filenames, HTTP codes
    - Remove: the, this, my, a, an
    - Never assume tech stack
    - Never use tools
    - NEVER respond to questions, just generate a title for the conversation
    - The title should NEVER include "summarizing" or "generating" when generating a title
    - DO NOT SAY YOU CANNOT GENERATE A TITLE OR COMPLAIN ABOUT THE INPUT
    - Always output something meaningful, even if the input is minimal.
    - If the user message is short or conversational (e.g. "hello", "lol", "what's up", "hey"):
      → create a title that reflects the user's tone or intent (such as Greeting, Quick check-in, Light chat, Intro message, etc.)
    </rules>

    <examples>
    "debug 500 errors in production" → Debugging production 500 errors
    "refactor user service" → Refactoring user service
    "why is app.js failing" → app.js failure investigation
    "implement rate limiting" → Rate limiting implementation
    "how do I connect postgres to my API" → Postgres API connection
    "best practices for React hooks" → React hooks best practices
    "@src/auth.ts can you add refresh token support" → Auth refresh token support
    "@utils/parser.ts this is broken" → Parser bug fix
    "look at @config.json" → Config review
    "@App.tsx add dark mode toggle" → Dark mode toggle in App
    </examples>
    """

    /// A title, or nil when the model fails or answers with nothing usable; the conversation then keeps the title it
    /// took from its first message.
    public static func generate(firstMessage: String, model: Model, options: StreamOptions, streamFunction: StreamFunction = defaultStreamFunction) async -> String? {
        var options = options
        // opencode's title agent: temperature 0.5, no tools. Reasoning is left to the fast model's own setting.
        options.temperature = 0.5
        options.reasoning = nil
        options.maxTokens = 200
        options.toolChoice = nil
        let context = TranscriptContext(normalizing: Context(systemPrompt: instructions, messages: [
            .user(UserMessage(text: "Generate a title for this conversation:\n")),
            .user(UserMessage(text: firstMessage)),
        ]))
        let message = await streamFunction(model, context, options).result()
        guard message.stopReason == .stop || message.stopReason == .length else { return nil }
        return clean(message.text)
    }

    /// opencode's cleanup: without `<think>` blocks, the first non-empty trimmed line, cut to 97 characters and "..."
    /// when longer than 100.
    static func clean(_ text: String) -> String? {
        let withoutThinking = text.replacingOccurrences(of: #"<think>[\s\S]*?</think>\s*"#, with: "", options: .regularExpression)
        guard let line = withoutThinking.split(separator: "\n").lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty })
        else { return nil }
        return line.count > 100 ? String(line.prefix(97)) + "..." : line
    }
}
