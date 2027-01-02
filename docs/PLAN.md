# Plan

## Goal

An agent that runs on the iPhone with the user's own model. The model can be any server speaking the OpenAI Chat
Completions API: a hosted provider with the user's key, or a model on their own computer. Tool calls execute on the
device. The tool set grows over time.

## Now

- Bring your own model:
  - provider presets (OpenAI, OpenRouter, Groq, DeepSeek, Ollama, LM Studio) or a custom base URL
  - an API key, stored in the Keychain and synced to the user's other devices with iCloud Keychain
  - a model id, which can be picked from the server's model list
  - reasoning level and image input
- File tools on the app's workspace folder: read, write, edit, ls, find, grep. The workspace is visible in the Files app.
- Read-only SQLite queries on databases in the workspace.
- A second model checks code, commands and changes to the agent's instructions, skills and saved code before they run, and blocks what is harmful or wasn't asked for. The user can choose that model, or review each action themselves instead.
- Web search, web fetch and JavaScript (read-only workspace access) on the device.
- A small command line: curl downloads into the workspace, ssh and scp reach the user's computers with the
  app's own key, and the agent adds its own programs (`commands/`), built on SSH, downloads and the iOS SDK.
- Secrets: credentials the agent saves from a sign-in or the user adds, used by reference (`{{secret:name}}`) without
  the model seeing them, and only sent to their hosts.
- Skills: instructions for particular kinds of work, loaded when needed; the agent can save its own (`skills/`), with
  scripts and other files, and a built-in skill-creator helps write, test and improve them.
- Long conversations: old tool output is trimmed and earlier messages summarized for the model; the chat keeps everything.
- Subagents: the agent hands tasks to other agents, several at once, and gets their reports; the user can open each one's chat.
- Other chats: the agent starts, reads, messages and waits for the user's other chats, on the iPhone and with the agents
  on their connections.
- The agent can search earlier conversations, and has reminders, calendar, alarms and timers as tools.
- Conversations: list, new, delete, persisted on the device. Messages sent while the agent works steer it. Stop and retry.
- Instructions (`AGENTS.md`) and memory (`memory/`) the agent reads every request and keeps up to date.
- Running code on the iPhone with the whole iOS SDK (`ios`, through NativeScript), looking up APIs (`ios_api`), and
  saving working scripts as shell commands (`commands/`).
- Views: the agent builds interactive native screens (UIKit through NativeScript, with a small `ui` helper
  library), saves them in `views/` and shows them; the user reopens them from the chat or Settings → Views.
- Home Screen widgets: the agent writes Scriptable-style scripts in `widgets/`, previews them at each size and the
  user adds them to the Home Screen (merged in from stupid widgets).
- An in-app browser the agent drives (open, read, click, type, screenshot) while the user watches in a sheet; it
  keeps sites signed in.
- A keyboard assistant, a Siri replacement in any app: speak a request in the stupid agent keyboard and a fast, cheap
  model adds reminders and events, sets alarms and timers, answers questions or types text into the field.

## Next

- The agent on a Mac, as "stupid agent" in stupid projects beside Claude Code and OpenCode (see
  `docs/IMPLEMENTATION.md` § The agent on a Mac). Open:
  - ship it: release a stupid projects version with the adapter, restart it on the Mac, and a TestFlight build; then
    try a chat from the phone end to end
  - try manual review on the phone's chat screen (Allow and Deny work through stupid projects' API)
  - saved secrets in the Mac shell: refused for now, since nothing keeps a secret to its hosts there
  - stop what a command leaves running in the background when the command stops
  - a full reply on the simulator (its saved key had expired when this was checked)
  - later: memory and skills shared across devices, as a folder beside `~/.stupid-agent`; Windows and Linux

- Keyboard assistant: more tools (complete reminders, contacts, web search), a typed request, and streaming
  transcription to a server for languages Apple's recognizer handles poorly.

- More tools, each running in the app sandbox:
  - contacts with permission
  - photos as input
  - Shortcuts
- Attach images and files to messages.
- Remote MCP servers over HTTP.
- Scheduled runs (a morning summary, a check every hour): needs a design for iOS, which gives no dependable background schedule. Explicit jobs with their own small context, not a polling heartbeat.
- Usage and error reporting through stupid metrics.
