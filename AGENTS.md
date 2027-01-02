# stupid agent

An iOS app for a bring-your-own-model agent that runs on the device: the user sets an OpenAI-compatible server, key
and model, and the agent executes tool calls on the phone against the app's workspace folder. Built on swift pi
(github.com/stephancill/swift-pi), a Swift port of pi.

## Before changing anything

- Read `docs/PLAN.md` for product direction and `docs/IMPLEMENTATION.md` for the current state and decisions.
- Agent behavior (loop, providers, tools) belongs in swift pi, not here, except tools that need dependencies (swift pi
  has none): the NativeScript-backed `ios` tool lives here. change it in `../swift-pi`, tag a release
  (`vX.Y.Z`), then `swift package update swift-pi` here (raise `from:` when the app needs the new version) and commit
  `Package.resolved`. Chat screen behavior belongs in stupid chatkit (`../stupid-chatkit`), released the same way.

## Project structure

```
Sources/
  StupidAgent/            # SwiftUI screens (iOS only)
    StupidAgent.swift     # @main and AppModel: settings, workspace, sessions, conversation list
    ConversationsView.swift
    Glimmer.swift         # The sweep of light over what a working chat is doing
    AgentChatView.swift   # Chat screen: stupid chatkit's chat, the model menu (top right), Stop
    ActionApprovalView.swift # Manual review: the sheet that asks about an action, over whatever is on screen
    SubagentsView.swift   # The Agents button and list: agents a chat's agent started, here or on a computer
    ChatInfoView.swift    # Chat info from the title: the chat's views and images
    AgentChatAdapter.swift # ChatAdapter: session entries → chat kit messages, sends through the session
    SettingsView.swift    # Accounts, on-device model, workspace, tools and the other settings
    ChatAvatar.swift      # A chat's avatar: gray for this device, a connection's color with a computer badge
    ConnectionsView.swift # Settings → Connections: connected stupid projects instances, their sessions and projects
    NewSessionView.swift  # New Chat with computers connected: where to run it, the agent and the project
    ProjectSessionsView.swift # A project's sessions on a computer, paged; opening one opens its chat
    RemoteChatView.swift  # A chat with an agent on a computer (Claude Code, OpenCode, Hermes): the screen, the agents it started and its chatkit adapter
    RemoteModelMenu.swift # The model menu and Choose Model… list in a computer's Claude Code and OpenCode chats
    ProjectsStore.swift   # Their live state; connections and tokens from ConnectionStore
    SSHSettingsView.swift # Settings → SSH: the app's public key, a new key, known computers
    SecretsView.swift     # Settings → Secrets: credentials the agent uses without seeing them, and their hosts
    AccountsView.swift    # Account rows, Add Account (sign in or a server and key), an account's settings
    ModelPickerView.swift # Choose Model…: every account's models, with what each supports
    SearchField.swift     # Search: .searchable on the iPhone, a field above the list on a Mac, where UIKit's search crashes
    FilterPills.swift     # Filter pills under a search field (from stupid social), for Choose Model…
    BrowserSignIn.swift   # Loopback callback server and web sign-in sheet for ChatGPT and OpenRouter
    KeyboardSetupView.swift # Keyboard assistant permissions and setup steps
    AlarmScheduler.swift  # Runs the keyboard's alarm requests with AlarmKit (stupidagent://alarms)
    VoiceTranscriber.swift # Voice messages recorded in a chat → the text that's sent
    VoiceAsk.swift        # Action Button voice request: the AudioRecordingIntent, recorder, Live Activity and its log
    ViewHost.swift        # Presents saved views (views/*.js) over the app or pushed from a list, and runs use_view on them; Settings → Views
    SkillsView.swift      # Settings → Skills: the saved skills, to read and delete
    ViewInspector.swift   # The shown view as text with numbered controls, and taps, typing and settings on them
    WidgetHost.swift      # Runs widgets for preview_widget, copies widgets/ to the App Group; Settings → Widgets
    BackgroundRuns.swift  # Keeps runs going when the user leaves the app (background and continued processing tasks), retries cut-off ones
    BrowserHost.swift     # The in-app browser: each conversation's tabs (a WKWebView each), shown in its chat in a half-height sheet or, minimized, as a floating icon
    OnDeviceModelStore.swift # Downloading the on-device model, connectivity, routing requests to it
  StupidAgentKeyboard/    # Keyboard extension (iOS only): the voice assistant. Switched off: not in stupid-app.yml, Features.keyboard false
    KeyboardViewController.swift # Listen, auto-stop on silence, run the assistant, show the reply
    WebAudioCapture.swift # Microphone through a hidden WKWebView (from ios-keyboard-dictation)
  StupidAgentWidget/      # Widget extension (iOS only): Home Screen widgets from widgets/*.js, the Action Button control and the voice Live Activity
  StupidAgentWidgetScripts/ # iOS only: widgets' Scriptable-compatible JavaScriptCore runtime, their SwiftUI rendering and App Group storage
  StupidAgentActivity/    # The voice Live Activity's attributes, shared by the app and the widget extension
  StupidAgentNative/      # iOS only, app only: NativeScriptRuntime (the ios tool's runtime) and ViewLibrary (views' ui helpers); empty on macOS
  StupidAgentSSH/         # App only: CitadelRemoteShell, ssh and scp for the shell tool (Citadel on SwiftNIO SSH)
  StupidAgentLinux/       # App only: LinuxHost and AlpineMachine, Alpine Linux in SwiptermKit for the shell's linux command
  StupidAgentLocalModel/  # iOS only, app only: LlamaRunner (llama.cpp) and the on-device stream function; empty on macOS
  NativeScriptShim/       # Objective-C shim exposing NativeScript's header to Swift (no module map upstream)
  StupidAgentHost/        # macOS only: stupid-agent-host, the agent on a Mac for stupid projects (JSON lines on stdin/stdout)
    Host.swift            # Sessions, rows, models and the synced accounts
    Protocol.swift        # Requests, replies, events and the rows stupid projects passes on
  StupidAgentCore/        # No UI; tested with `swift test` on macOS
    ModelSettings.swift   # Accounts, provider presets, ModelSettings, SettingsStore (shared with the keyboard), Credentials
    ModelCapabilities.swift # Model lists, what a model supports (from the list or models.dev's catalog)
    OAuth.swift           # PKCE, Sign in with ChatGPT and OpenRouter OAuth
    KeyboardAssistant.swift # The keyboard assistant's prompt, tools and run; LocalTime
    DeviceActions.swift   # AssistantActions with EventKit; alarms and typing supplied by the keyboard or the app
    AlarmHandoff.swift    # Alarm requests and the alarm list shared by the keyboard and the app
    Keychain.swift        # Keychain items, synced with iCloud Keychain unless kept on this device
    ConnectionStore.swift # The stupid projects connections and their tokens, one synced item each
    ConversationStore.swift
    ChatEntries.swift     # Transcript → chat entries (user, agent response with thinking and tools, notices)
    ChatGallery.swift     # A chat's images and views, for its info screen
    Attachments.swift     # Files sent with a message: MessageAttachment, saving to attachments/, SentMessage
    SpokenText.swift      # A recording's text, joined from the stretches the recognizer returns between pauses
    SQLiteTool.swift      # Read-only SQLite query tool
    ComputerShell.swift   # macOS only: the shell tool on a computer, zsh in the chat's folder
    ShellScript.swift     # The shell tool's command line: words, quoting, ;, &&, ||, redirections; SSHDestination
    ShellTool.swift       # The shell tool, ShellProgram, ShellHost (the programs), ShellRunner
    ShellPrograms.swift   # Built-in programs: curl, ssh, scp, secret, echo, true, false; RemoteShell
    LinuxProgram.swift    # The shell's linux command; LinuxMachine, LinuxFolder (projects/, what Linux sees of the workspace)
    Secrets.swift         # Credentials saved in the Keychain, {{secret:name}} references, capturing and hiding values
    WebSearch.swift       # web_search with the user's Exa key (a secret), failing on Exa's limit and error notices
    SavedCommands.swift   # Saved commands (commands/*.js) and the host functions scripts call (host.ssh, host.download, host.exec)
    ChatList.swift        # The chat list's rows: conversations here merged with sessions on connected computers; ChatWork, what a working one is doing
    ChatListOrder.swift   # Keeps a working chat's place in the list
    RecentProjects.swift  # The projects worked in most recently across computers, for New Chat's Recents
    RemoteChats.swift     # stupid projects' chat API: messages, the turn in progress, requests
    ProjectsClient.swift  # stupid projects' API: addresses, sign-in link, live state, sessions
    SSHKeys.swift         # SSHIdentity (the app's Ed25519 key in the Keychain) and KnownHosts
    AgentSession.swift    # One conversation: the swift pi Agent, tool sets, action review, prompt sections, compaction, interrupting, editing and forking, saving
    ActionApproval.swift  # Automatic or manual review, and an action as the user is asked about it
    ActionReviewer.swift  # Decides whether code, commands and steering changes run: the policy, the two-step check, what it reads
    AgentPrompt.swift     # The fixed system prompt, the generated tools section, the date and time section, memory guidance
    Skills.swift          # Skill and its front matter, the built-in skills, saved skills (skills/<name>/SKILL.md and their files), the skill tool
    SkillCreator.swift    # The built-in skill-creator skill and its files, adapted from Anthropic's (Apache-2.0)
    SkillScripts.swift    # The shell's run-skill command: a skill's scripts in the script runtime or Linux
    UntrustedContent.swift # Which tools return other people's text, and the markers the model sees around it
    ConversationTools.swift # The conversations tool: list, search and read earlier conversations
    Subagents.swift       # The subagent tool, the kinds of subagent, their prompt and records; AgentSession runs them
    ChatTools.swift       # The chats tool: list, read, start, message (with files), wait for and stop the user's other chats; ChatHost, ChatFile
    LocalChats.swift      # chats on this iPhone: ChatDirectory, LocalChatHost, ChatSender (who sent a message when not the user)
    ConnectionChats.swift # chats on connections: ConnectionDirectory, ConnectionChatHost
    AgentMemory.swift     # AgentFiles (AGENTS.md, memory/, skills/, commands/) and WritePolicy
    ScriptTools.swift     # ScriptRuntime and the ios tool
    ViewTools.swift       # ViewPresenter, SavedView (views/*.js), the show_view and use_view tools
    WidgetTools.swift     # SavedWidget (widgets/*.js), WidgetMirror, WidgetPreviewer, preview_widget and the widgets skill
    BrowserTools.swift    # BrowserDriver, BrowserAction, BrowserTab and the browser tool
    BrowserScripts.swift  # The browser's page scripts: snapshot with refs, click, type, select, scroll
    IOSAPITool.swift      # ios_api: Objective-C runtime lookup with NativeScript's JavaScript names
    TitleGenerator.swift  # Short conversation titles from the first message
    ThisDevice.swift      # The device's name in what the agent reads: iPhone, iPad or Mac
    OnDeviceModel.swift   # The on-device model, when it's used, LFM3's chat format and output parsing
Tests/StupidAgentCoreTests/
scripts/
  build-llama-xcframework.sh # Builds the llama.cpp XCFramework release the `llama` binary target downloads
  build-host.sh           # Builds and signs the Mac host into `stupid agent host.app` (Host.entitlements)
```

Keep this section in sync when files are added, moved or renamed.

## Stack and style

- Swift 6, SwiftUI, Observation, iOS 18. Built and run with the `stupid-app` CLI (0.0.38 or later: it resolves
  package dependencies, reads swift-nio's large package description and writes App Intents metadata on Linux).
- Dependencies are package dependencies pinned in `Package.resolved`:
  - swift pi (`https://github.com/stephancill/swift-pi`)
  - stupid chatkit (`https://github.com/stephancill/stupid-chatkit`), iOS-only through a platform condition so
    `swift test` builds on macOS
  - NativeScript's iOS runtime (`https://github.com/NativeScript/ios-spm`, exact version): three dynamic frameworks,
    linked by the app only. stupid-app 0.0.34 or later embeds them; extensions can't embed dynamic frameworks yet, so
    the keyboard must never depend on `StupidAgentNative`
  - Citadel (`https://github.com/orlandos-nl/Citadel`, held at 0.9) with swift-nio, swift-nio-ssh (Citadel's fork),
    swift-nio-transport-services and swift-log: SSH for the shell tool, app only through `StupidAgentSSH`. Building needs stupid-app 0.0.38 or
    later (see `docs/IMPLEMENTATION.md`)
  - llama.cpp (the `llama` binary target): a dynamic XCFramework with iOS device (dot product, A13 and later) and
    simulator slices, built by `scripts/build-llama-xcframework.sh` and attached to a `llama-<tag>-dotprod` release of
    this repo (upstream's has no simulator slice and no dot product). App only, like NativeScript: the keyboard must never depend on `StupidAgentLocalModel`
  - SwiptermKit (`https://github.com/swipt-automation/SwiptermKit`, exact version): always included, for the shell's
    linux command; its pins are committed in `Package.resolved`
- The chat screen is chatkit's: extend it through the adapter, and change chatkit itself in `../stupid-chatkit` (see its
  AGENTS.md). While working on a dependency, point at a local checkout with `.package(path:)`, but never commit that.
- Follow the stupid iOS design rules: native components, no monospaced fonts, at most two font sizes per group,
  centered `.alert` confirmations for destructive actions.
- UI files are wrapped in `#if os(iOS)` so `swift test` can build the package on macOS.
- Prefer failing loudly over fallbacks. The one deliberate exception is the simulator-only API key storage in
  `SettingsStore` (see `docs/IMPLEMENTATION.md`).
- Named parameters, value types, `@MainActor @Observable` for UI state.

## Build, test, run

- `swift test` runs the core tests.
- `stupid-app build` after source changes; `stupid-app run --simulator` to install. Follow the simulator claim rules in
  the user's global instructions before using a simulator.
- In a cloud session or on any Linux machine without a Mac, set up the toolchain, SDKs and simulator first by following [stupid-app's "Claude Code cloud sessions and CI" instructions](https://github.com/stephancill/stupid-app-cli#claude-code-cloud-sessions-and-ci), then check changes on the simulator with `stupidsim` (`stupidsim ui-tree booted`, `tap --verify`, `screenshot`).

## Before committing

- Update `docs/IMPLEMENTATION.md` to describe the current state. Never include personal information: assume it is public.
- Conventional commits (`feat:`, `fix:`, `chore:`, ...).
