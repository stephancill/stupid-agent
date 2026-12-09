# Plan

## Goal

An agent that runs on the iPhone with the user's own model. The model can be any server speaking the OpenAI Chat
Completions API: a hosted provider with the user's key, or a model on their own computer. Tool calls execute on the
device. The tool set grows over time.

## Now

- Bring your own model:
  - provider presets (OpenAI, OpenRouter, Groq, DeepSeek, Ollama, LM Studio) or a custom base URL
  - an API key, stored in the Keychain
  - a model id, which can be picked from the server's model list
  - reasoning level and image input
- File tools on the app's workspace folder: read, write, edit, ls, find, grep. The workspace is visible in the Files app.
- Other apps' containers: with "Access Other Apps" on, the agent can list and read/write app data containers and App Groups on iOS 26 and 27 (device only).
- Read-only SQLite queries on the workspace and on other apps' databases (`.sqlite`, `.db`, app data stores).
- The agent asks before it changes its instructions, skills, saved commands or views, and, once a request has read the web or another computer, before saving a memory or running code. Asking before ordinary file changes is a setting, off by default.
- Web search, web fetch and JavaScript (read-only workspace access) on the device.
- A small command line: curl downloads into the workspace, ssh and scp reach the user's computers with the
  app's own key, and the agent adds its own programs (`commands/`), built on SSH, downloads and the iOS SDK.
- Skills: instructions for particular kinds of work, loaded when needed; the agent can save its own (`skills/`).
- Long conversations: old tool output is trimmed and earlier messages summarized for the model; the chat keeps everything.
- The agent can search earlier conversations, and has reminders, calendar, alarms and timers as tools.
- Conversations: list, new, delete, persisted on the device. Messages sent while the agent works steer it. Stop and retry.
- Instructions (`AGENTS.md`) and memory (`memory/`) the agent reads every request and keeps up to date.
- Running code on the iPhone with the whole iOS SDK (`ios`, through NativeScript), looking up APIs (`ios_api`), and
  saving working scripts as shell commands (`commands/`).
- Views: the agent builds interactive native screens (UIKit through NativeScript, with a small `ui` helper
  library), saves them in `views/` and shows them; the user reopens them from the chat or Settings → Views.
- An in-app browser the agent drives (open, read, click, type, screenshot) while the user watches in a sheet; it
  keeps sites signed in.
- A keyboard assistant, a Siri replacement in any app: speak a request in the stupid agent keyboard and a fast, cheap
  model adds reminders and events, sets alarms and timers, answers questions or types text into the field.

## Next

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
