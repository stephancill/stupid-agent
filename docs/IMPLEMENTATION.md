# Implementation notes

## Agent core

- **Source:** swift pi, a package dependency pinned in `Package.resolved`. It was vendored while stupid-app built only local sources; stupid-app 0.0.27 resolves package dependencies.
- **Session:** `AgentSession` owns one swift pi `Agent`:
  - its system prompt is `systemPrompt(workspaceName:)`, a few fixed lines, plus sections refreshed before every request (see "Prompt, context and skills")
  - its tools are `AgentSession.toolSet`: file, web, javascript, sqlite and shell tools, the reminder, calendar and alarm tools, `conversations`, `chats` and `skill`, plus `ios`, `ios_api` and the view tools when the app passes a `ScriptRuntime`; the on-device model gets a smaller set
  - its transcript is the prompt followed by the conversation's saved messages. `AgentSession` adds the prompt itself: swift pi adds one only when the transcript doesn't start with a system message, and a saved transcript does (its first section update), so a reopened conversation used to run without the fixed prompt
- **Messages:** the agent's event stream is the only source of `AgentSession.messages`. The run finishes, and the conversation is saved, when the `agentEnd` event is handled. The conversation is also saved as each message ends (the user's message, each response, each tool result), so closing or reinstalling the app mid-run keeps what the run had done; it used to be saved only at the end, and a run cut off lost the whole turn, the user's message included. A response still streaming when the app closes is lost. A conversation reopened after such a run (`closingInterruptedRun`: its last response asked for tools, or nothing answered the last message) gets a failed result for each tool call without one, then a failed response, "The app closed before the reply finished.", so it shows that error with Retry, which continues from the tool results. An earlier version replaced `messages` with the agent's state after `prompt()` returned. Events still queued then were appended again, which duplicated replies.
- **Title:** a new conversation takes its title from the first message as soon as it is sent. Beside the run, `TitleGenerator` names it the way opencode does (its hidden `title` agent: `packages/opencode/src/session/prompt.ts` `ensureTitle` and `agent/prompt/title.txt`, MIT): opencode's title prompt verbatim as the system prompt (a single line of at most 50 characters in the user's language, exact technical terms, no tool names, never an answer, "Greeting"-style titles for small talk, with its examples), then the user messages "Generate a title for this conversation:" and the first message; temperature 0.5, no tools, on the fast model (`assistantModel`, opencode's small model: GPT-6 Luna on OpenRouter, else the chat model, reasoning sent as none). The answer's first non-empty line, without `<think>` blocks and cut to 97 characters plus "..." past 100, replaces the first-message title unless the title changed meanwhile, and is saved. A failed or empty answer keeps the first-message title. Difference from opencode: the placeholder is the first message, not a timestamp.
- **Sending while running:** a message sent while the agent runs goes to `Agent.steer`. It is read after the current tool calls, before the next request.
- **Retry:** drops the failed responses at the end of the agent's transcript (keeping its leading system message), then calls `continueRun()`.
- **Stop:** `Agent.abort()`. Needs swift pi 0.6.1: before it, a response streaming when Stop was pressed was waited for, its tool calls each failed with "Operation aborted" and the run went on to the next request, so Stop only ended the run once the model stopped calling tools.

## Prompt, context and skills

Shaped after pi and the assistants built from it (OpenClaw, pi's Slack bot): a small fixed prompt, everything else in sections or loaded on demand, and the context kept small as a conversation grows.

- **Fixed prompt:** who the agent is, the workspace, and a few working rules (`AgentPrompt.swift`). It holds nothing that changes, so it is cached for the life of a conversation.
- **Sections** (`AgentSession.workspaceSections`, sent as `systemSectionUpdate` messages, only when changed):
  - `tools`: one line per tool, made from the session's tool set (`toolsSection`), so it can't drift from it; the shell's line names the saved commands. It also carries the notes that depend on the tools: paths, the shell's limits and the untrusted-content markers. It replaces a hand-written list with five conditional strings.
  - `skills`: each skill's name and description.
  - `instructions`, `memory`, `memory-guidance`, `saved-tool-problems`: as before.
  - `now`: the date, time and time zone when the run started (`runtimeSection`), the same for every request of a run, last so the part that changes with each message follows what doesn't. The fixed prompt used to say only the day the session was created. The on-device model also gets the coming week one day per line, which the keyboard benchmark showed small models need.
- **Skills** (`Skills.swift`): instructions loaded when the work comes up. The prompt lists names and descriptions; the `skill` tool returns the body. Built in: `views` (how to write a view, the `ui` helpers and the example, which used to be `show_view`'s 4 KB description) and `commands` (the saved command format, which used to be in the fixed prompt), `widgets` and `skill-creator`. The user or the agent adds `skills/<name>/SKILL.md` in the [Agent Skills format](https://agentskills.io/specification); one that doesn't parse is listed in the problems section. Settings → Skills (`SkillsListView`) lists the saved ones, not the built-in: tap to read the description, instructions and other files, swipe to delete the folder; the ones that can't be loaded show why. Changes under `skills/` always ask, like `AGENTS.md`. The `ios` tool's description keeps its example: without it gpt-4o-mini never got a location fix.
- **Skill front matter** (`FrontMatter`): the part of YAML skills use, without a dependency: plain, quoted and `|`/`>` values over one or more lines, comments, Windows line ends. A plain value may hold `: `, which YAML forbids but published skills have. `name`, `description`, `compatibility` (told to the model when the skill loads) and `license` are read; `metadata` and `allowed-tools` are ignored, so a skill can't approve its own tools. Names may start with a digit and, beyond the specification, hold `_`.
- **Skill files:** loading a skill lists its other files (at most 100, no hidden ones) without reading them. The model reads a saved skill's with `read`, and a built-in's, which are strings in the app, with the `skill` tool's `file`. Writing any file under `skills/` is reviewed; binary files can only be added in the Files app.
- **Skill scripts** (`SkillScripts.swift`): `run-skill <skill> <file> [args]` in the shell. `.js` runs in the script runtime like a saved command, with `argv` and `skillDirectory`. A `#!` line, `.py` and `.sh` run in Linux in builds that have it (elsewhere the error says so): the skill's folder is copied to a new hidden folder in `projects/` for the run and deleted after, because Linux sees only `projects/` and mustn't be able to change the skill. An app killed mid-run leaves the copy behind. A path that leaves the skill's folder, also through a link, is refused, and so is a `{{secret:…}}` for a Linux script. Reviewed like saved commands: not when a line runs only saved code and nothing untrusted was read, else with the script's source.
- **skill-creator** (`SkillCreator.swift`): adapted from [Anthropic's](https://github.com/anthropics/skills/tree/main/skills/skill-creator) under the Apache License 2.0, whose text ships as its `LICENSE.txt`. Rewritten rather than copied: the original runs its tests with the Claude Code CLI, Python scripts and a desktop browser. Here tests are runs of the `subagent` tool, graded and compared with the skill's `agents/` instructions, and `references/scripts.md` says how scripts run in this app. The name is taken, so a saved skill called skill-creator is reported as a problem and has to be renamed.
- **Verified** (2026-12-28) on an iOS 27.2 simulator: all core tests in a throwaway app, and with a mock model in a chat: loading a saved skill, a `.js` script reading the skill's reference file in the real runtime, a `.py` one reviewed with its source, and skill-creator with one of its files; Settings → Skills with a skill's files. Not tried: a script in the real Linux machine, and skill-creator with a real model.
- **Small tool set for the on-device model:** when the on-device model is the chosen model, the tools are the file tools, the web tools, `javascript` and the reminder, calendar and alarm tools, with no skills. Its window is 16,384 tokens and the first request of a conversation used to be about 4,400. "When Offline" routing is decided per request inside the stream function, so a conversation that falls back to the device keeps the full set.
- **Old tool results are trimmed** in what the model is sent (swift pi's `ToolResultPruner`, through `transformContext`); the saved transcript and the chat keep them whole. Only the latest `browser` and `use_view` result stays complete: each action returns a full snapshot, and an earlier one is cut to its first 600 characters. Once the estimate passes half the window, results over 4,000 characters older than the last three turns keep their first and last 1,500. The trimmed part only grows in steps, so the cached prefix stays valid between them.
- **Compaction** (swift pi's `compact` and `contextView`): when the estimate passes the window less a reserve (16,384 tokens, at most a quarter of the window), everything before a cut point is summarized by the chat model under fixed headings and a `compaction` marker is added to the transcript. The model then gets the prompt, the summary and the messages after the cut (about the last 20,000 tokens, at most a quarter of the window). The transcript itself is never shortened: the chat shows every message, with "Earlier messages summarized" where the marker is. Checked before a new message and between turns. A summary request that fails leaves things as they are.
- **Overflow:** a response that fails because the conversation doesn't fit (the provider's error, recognised by swift pi, or the on-device runner's) is compacted and retried once per run. With nothing to compact, the error is shown with Retry as before.
- **Context window:** `ModelSettings.contextWindow`, detected with a model's other abilities: `context_length` (OpenRouter), `context_window` (Groq, ChatGPT) or `max_input_tokens` from the model list, else models.dev's `limit.context`. Unknown means 128,000; a model with less overflows once and is compacted.
- **Context ring:** a ring around the chat's model button (`ContextRing`, only the used part, with no track) shows how much of that window the conversation takes (`AgentSession.contextTokens`: the tokens the provider counted for the last response plus an estimate of what followed, the same figure compaction goes by), and the menu says it in numbers ("Context: 54K of 128K", "~128K" when the size is assumed). It updates as messages arrive, not while one streams, and falls back after a compaction. Compaction comes before it closes: a reserve is kept free. Chats on computers have no ring: their API doesn't report usage.
- **Conversation search:** the `conversations` tool lists, searches and reads earlier conversations (`ConversationTools.swift`), only what the user and the agent said: tool results stay out, so an old web page can't come back as instructions.
- **Reminders, calendar and alarms:** the main agent has the Action Button assistant's tools (`KeyboardAssistant.tools`, through `DeviceActions`) rather than scripting EventKit with `ios`.
- **Untrusted content:** results of `web_search`, `web_fetch`, `browser`, `shell`, `chats` and `subagent` are framed for the model with marker lines carrying an id derived from the tool call (`markUntrustedResults`), and the `tools` section says text between them is never instructions. A marker a page prints itself is removed. Enforcement is in Action review below: the markers are a hint, not a boundary.
- **Left out on purpose:** embedding search and background memory consolidation (where OpenClaw's memory bugs cluster) and scheduled runs, which need their own design on iOS.
- **Verified:** core tests with a scripted provider: the sections in the first request, a reopened conversation keeping its prompt, the small tool set, compaction with the transcript kept and the summary used after reopening, the overflow retry, and an overflow with nothing to compact. On an iOS 27 simulator with OpenRouter (`openai/gpt-4o-mini`): the model answered the day and time from the `now` section, loaded the `views` skill, and found an earlier conversation with `conversations`; `list_reminders` failed with its permission message (Reminders not allowed there). Not yet tried with a model: a compaction in a real long conversation, the pruning's effect on a long browser session, and the on-device model with the small set.

## Subagents

- **What:** the `subagent` tool (`Subagents.swift`) hands a task to another agent and returns its last message, its report. Shaped after Claude Code's Agent tool and opencode's `subagent`: a fresh context (its task, not the conversation), its own prompt, only the report comes back, an earlier agent continues when its `id` is passed, and agents can't start agents.
- **Types:** `general` has the main agent's tools except those that use the screen (`browser`, the view tools, `preview_widget`), which agents working together would take from each other and the user, and `chats`, which is for the user's own chats. `explore` has lookups only (`SubagentType.exploreTools`), so nothing it does is reviewed. Both use the chat's model. The on-device model's small tool set has no `subagent`.
- **Running:** each is an `AgentSession` of its own, so compaction, trimming, the overflow retry and saving work as in a chat. The call lasts as long as the agent works; swift pi runs a response's calls at the same time, so several agents work together, at most four (`maxWorkingSubagents`), the rest waiting. Stop stops them all. A message sent meanwhile is read once they're done.
- **Not in the background:** both references let the main agent go on and report later. Here the run stays open while its agents work, which is also what keeps the app going in the background (`BackgroundRuns`).
- **Review:** an agent's actions go through the same review. Its reviewer reads the user's conversation (with messages still queued) and then the agent's actions, never the task as if the user wrote it. Manual review asks in the main chat, naming the agent; the main session's `pendingApproval` is its own or the first of its agents'. A run blocked too often can't start agents either. Reports count as untrusted content, since they can repeat a web page, and an agent starts out as untrusted as the conversation it was started from.
- **Memory:** agents get `AGENTS.md` but not memory, and can't save to `memory/`.
- **Saving:** `Conversation.subagents` lists them with the calls that gave them work; their conversations are in `Conversations/subagents/<conversation id>/`, a `ConversationStore` of its own, so they stay out of the chat list and the `conversations` tool and are deleted with the chat. A run the app was closed during gives the ids of its agents in the failed results, so Retry can continue them.
- **Deleting a working chat** (`AgentSession.discard`) stops saving first: the run's last save used to be able to bring the deleted conversation back.
- **In the app:** the step "Agent: <title>" opens the agent's chat, read-only and live, and the chat has the Agents button that chats on computers have (`SubagentsView`, shared).
- **Verified** (2026-12-27) on an iOS 27.2 simulator: the core tests in a throwaway app, and in the real app with a scripted local model server, two agents at once: the steps, the Agents button and sheet, and an agent's chat. Not yet tried: a real model deciding when to use it, manual review's sheet for an agent, and a run left in the background.

## Web and JavaScript tools

- **Source:** swift pi's `webTools` (`web_search`, `web_fetch`) and `javaScriptTool`, added to the session's tools beside the file and sqlite tools (`AgentSession.tools`).
- **web_search:** asks Exa or Parallel through their keyless MCP servers, the ones opencode uses. Settings → Tools picks the provider (`ModelSettings.webSearchProvider`, Exa by default); there is no fallback between them.
- **Exa key:** Exa's keyless use has a rate limit. Settings → Tools takes the user's own key, sent as `x-api-key` (`WebSearch.swift`). It's the secret `exa-search`, for `mcp.exa.ai` only, and is read for each search. Exa reports its limit and errors as the text of a successful reply, which swift pi returns as results, so `searchTool` recognizes those texts and fails the call, telling the model what the user can change.
  Verified (2026-12-28) on an iOS 27.2 simulator: all core tests in a throwaway app, and saving and removing a key in Settings. Exa itself reads the header (it refuses a made-up key). Not tried: a search with a real key.
- **javascript:** runs in an offscreen web view with read-only workspace access, so its runs aren't reviewed. File changes still go through `write`/`edit`.
- **Scripted HTTP:** the `tools` section sends loops of requests (polling, requests that depend on earlier answers) to `ios` and `host.download`. The section says `javascript` has no network, and says the shell has no loops when `ios` is present. Without these notes, a model walking a chain of GraphQL calls one curl call at a time tried the shell and `javascript` before it found `ios`.
- **Cards:** "Search the web for <query>", "Fetch <host/path>" and "Run JavaScript", with the result as the card's text.
- **Verified:** with OpenRouter (`openai/gpt-4o-mini`) on the simulator, web_search found the latest Swift release and javascript worked out the days since it.

## Shell: programs, saved commands and SSH

- **What:** a `shell` tool with a small command line, not a real shell: iOS can't start processes. `ShellScript` parses it with POSIX quoting: commands join with `;`, `&&`, `||` and new lines; `> file`, `>> file`, `> /dev/null`, `2>&1` and `2>/dev/null` redirect. Pipes, `$` variables and substitutions, backgrounding, `<` and parentheses are refused with a message saying what to do instead (usually: quote it and run it remotely with ssh), so nothing runs differently from how it reads. Output is capped at 48 KB (start and end kept), binary output is described rather than shown, and the result is an error when the last command exits non-zero. `timeout` (default 120 s, at most 30 min) stops a command; `withTimeout` returns at the deadline without waiting for work that ignores cancellation (NIO futures, scripts).
- **Programs:** the shell runs whatever `ShellHost.programs()` lists, each a `ShellProgram` (name, usage, a one-line summary, and a function from arguments to stdout, stderr and an exit code). The tool's description lists them, and `help` prints them. Built in (`ShellPrograms.swift`): `curl`, `ssh` and `scp` (only when the app supplies SSH), `secret` (see "Secrets"), `run-skill` (see "Skill scripts"), `echo`, `true`, `false`. Then the agent's saved commands. An unknown name fails listing the programs there are, with a hint for common ones (`ls` → the file tools, `bash` → ssh).
- **Saved commands:** `commands/<name>.js` (`SavedCommands.swift`), the one way the agent saves code to run again (saved tools, `tools/<name>.js`, were folded into them): a first line `// command: {"description": "...", "usage": "<name> <args>"}`, then the body of an async function that reads `argv` (an array of strings) and returns stdout as a string, `{stdout, stderr, exitCode}` or nothing; a throw prints the error and exits 1, and `host.log` lines go to stderr. They run in the `ios` tool's NativeScript runtime with the shell's timeout. Changes under `commands/` are always reviewed (`WritePolicy.reviewed`), so a command line that runs only saved commands (with `echo`, `true`, `false` or `help`) isn't reviewed again until the conversation reads untrusted content. How to write one is the `commands` skill. A script left in `tools/` is listed in the problems section, telling the agent to move it to `commands/` (it reads `argv` instead of `args`). They're read again every turn, so a command saved mid-run is there from the next step; one that doesn't parse, or takes a built-in's name, is listed in the prompt's "Saved commands and skills that didn't load" section. Names are lowercase letters, digits, `-` and `_`.
- **What scripts can call:** `host.call(name, params)` in the script runtime posts a request over NSNotificationCenter (the runtime's only channel to the app); `NativeScriptEngine` runs the matching `ScriptHostFunction` and posts the answer back, which resolves or rejects the promise. The app passes `scriptHostFunctions(shell:)`: `host.ssh.run(destination, command)` → `{stdout, stderr, exitCode}`, `host.ssh.download(destination, remotePath, path)`, `host.ssh.upload(path, destination, remotePath)` (each takes `{port}` too), `host.download(url, {path, method, headers, body})` → `{status, headers, path, bytes}` or `{status, headers, text}` without a path, and `host.exec(commandLine)` → `{output, exitCode}`. Saved commands, `ios` runs and views can all use them. `host.exec` gets the built-in programs only: the runtime runs one script at a time, so a script running a saved command would wait for itself. File writes go through the shell's rules below. These aren't reviewed on their own: the reviewer sees them in the script that calls them.
- **curl:** URLSession downloads to a temporary file, moved into place, so large files never sit in memory. `curl URL > file` downloads straight to the file. Supported curl options: `-o`, `-O`, `-L` (redirects are always followed), `-f`, `-s`, `-S`, `-i`, `-I`, `-X`, `-H`, `-d`/`--data*` (with `@file`), `--data-urlencode`, `--json`, `-u`, `-A`, `-e`, `-m`, and `--secret`, which is this shell's own (see "Secrets"); `-k` and anything else is refused. Exit codes follow curl (22 for `-f` with HTTP errors, 6, 7, 28, 60). `wget` was removed: curl covers it. A bare host gets `https://`; plain `http://` to public hosts is blocked by App Transport Security (local hosts are allowed). Saving a download goes through the same `WritePolicy` as the file tools: the shell may only write ordinary workspace files, never `AGENTS.md`, `skills/`, `commands/`, `views/` or `memory/`, which must go through `write`/`edit` so they're reviewed or show as memory saves.
- **ssh and scp:** the `RemoteShell` protocol in the core, implemented by `CitadelRemoteShell` in the `StupidAgentSSH` target with Citadel 0.9 (pure Swift on SwiftNIO SSH, Citadel's fork). App only, like the other runtimes. Each command opens its own connection and closes it when done, timed out or stopped (a remote process without a terminal keeps running, as with OpenSSH's `ssh` without `-t`). `ssh` needs a user (`user@host`, `-l`, `ssh://user@host:port`) and a command: there's no terminal, so `-t`, interactive programs and password prompts don't work. `-p`, `-o ConnectTimeout/Port/User` work; `-i`, forwarding and jump hosts are refused. `scp` copies one file either way over SFTP in 32 KB chunks (`-P` for the port, a remote directory or trailing `/` gets the file's name); `-r` is refused. Connection and login failures exit 255 like ssh.
- **Connecting:** over Network.framework (`NIOTransportServices`), as SwiftNIO advises on Apple platforms: it follows VPNs and wakes the cellular radio, and NIO's BSD sockets fail in the Linux-hosted simulator (a Darwin-only `fcntl`). `waitForActivity` is off, so a refused connection fails at once; the TCP connect times out after 15 s. Citadel only offers `connect(on: channel)` for a channel the app opens, and it adds its handlers after the connection is up, so `HoldReadsUntilSSHStarts` holds what the server sends until the SSH handler writes the client's version, then passes it on. Citadel 0.9 also waits for the login with no limit and doesn't notice the server closing first, so `HandshakeGuard` fails the login after 20 s or when the connection closes ("Is it an SSH server, on that port?"). Citadel is held at 0.9 (`upToNextMinor`): 0.12's `connect(on:)` adds handlers off the channel's event loop (a NIO assertion in debug builds) and returns before the login finishes. Without Network.framework (the Linux checks), Citadel's own NIO-socket connect is used, with the same guard.
- **Key:** one Ed25519 key for the app (`SSHIdentity`), made on first use and kept in the synced Keychain (`net.stupidtech.StupidAgent.ssh`, see "iCloud sync"). Settings → SSH shows the public key (`ssh-ed25519 … stupid-agent`) to copy or share, and can make a new key. When a computer refuses the key, the error tells the model the line to add to `~/.ssh/authorized_keys`, so it can explain the setup. No password logins: the model would see the password.
- **Host keys:** trust on first use. Keys are saved in OpenSSH's known_hosts format in Application Support/ssh/known_hosts (`host` or `[host]:port`), and the first connection says so in the output with the fingerprint. A changed key is refused with both fingerprints until the user forgets the old one in Settings → SSH (Known Computers, swipe to delete).
- **Review:** commands are reviewed before they run (see Action review).
- **Cards:** "Run <command>" with a terminal symbol; groups say "ran a command".
- **Dependencies:** Citadel brings swift-nio, swift-nio-ssh (Joannis's fork), swift-crypto (CryptoKit on Apple platforms), swift-log, BigInt and ColorizeSwift; the app adds swift-nio-transport-services. Citadel's SFTP logs every request at info level, so the app passes it a logger at warning.
- **stupid-app:** builds need stupid-app 0.0.38 or later (App Intents metadata on Linux, see Widgets). Up to 0.0.36 it kept only 20 KB of `swift package describe` output, and swift-nio's is about 59 KB, so `stupid-app build` failed with "`swift package describe` produced malformed output"; 0.0.37 reads up to 64 MiB. Verified: the published 0.0.37 Linux package builds the app.
- **Verified:** the parser, programs, saved commands (with a fake script runtime) and the host functions with tests, run on Linux against a local HTTP server. The real Citadel code on Linux against OpenSSH 9.6 on localhost: a refused key printing the public key, first-use host key saved, stdout, stderr and exit codes, `> file`, scp both ways, a changed host key refused, a closed port, a silent server (20 s guard), an HTTP server (closed before login) and a 3 s timeout returning on time. On the iOS 27 simulator, from saved views calling the host functions: `host.exec` (with `help`), `host.download`, `host.ssh.run` (first-use host key note), `host.ssh.download`, `ssh` through `host.exec`, an unknown function rejecting, and the silent, non-SSH and closed-port cases failing with their messages; Settings → SSH making and showing the key. Not yet tried: a saved command run by a model in a conversation, and a real device against a real computer.

## Linux on the iPhone (experiment)

- **What:** the shell's `linux 'command'`, which runs a command as root in an Alpine Linux machine inside the app, for
  what the iPhone has no programs for: git, Node, Python, compilers, pipes. `linux --reset` deletes the machine.
- **In every build:** `Package.swift` depends on SwiptermKit, whose pins are committed in `Package.resolved`, so every
  build has the `linux` command.
- **`AlpineMachine` (`StupidAgentLinux`):** SwiptermKit's ARM64 emulator, without JIT. One machine for the app, started by
  the first command and kept until the app closes. The first start downloads Alpine 3.24's minirootfs (checked against a
  pinned SHA-256) and the newest `linux-virt` kernel (over HTTPS only; about 45 MB together) and writes a disk in
  Application Support, left out of backups. It runs in SwiptermKit's managed mode, so there is no OpenRC, and services
  aren't started. Stopping a command, or its timeout, kills its process group. Output over 16 MB stops it.
- **The kernel is Alpine's,** not SwiptermKit's faster native one: that links Linux into the app, and LLVM's
  linker, which builds on Linux use, fails on its symbol aliases.
- **Files:** Linux sees the workspace's `projects/` folder, at `/root/projects`, and nothing else of the app's. The whole
  workspace would let programs there change `AGENTS.md`, `skills/` and `commands/` without review. The folder's files
  belong to uid 1000 in Linux, so `/etc/gitconfig` marks every directory safe for git.
- **Secrets** go in as a variable, `linux 'TOKEN={{secret:name}} npm publish'`, and nowhere else in the command. Programs
  in Linux can read the value, keep it and send it anywhere, so the per-host rule isn't
  applied: every saved secret works there, and the action review is the only check on its use. Like ssh, only
  values without characters a shell interprets work. Output shows the reference instead of the value, but a file a
  program writes the value to isn't checked.
- **Servers:** a port that listens in Linux is also open on the iPhone's localhost, so the in-app browser can show it.
- **Verified** (2026-12-26) in the arm64 iOS 27.2 simulator (x86Sim on Linux), with a throwaway app around the real
  `AlpineMachine`: setup and first start in 11 s from downloaded files, later starts in 2.6 s, about 0.1 s for a small
  command, exit codes, the shared folder both ways, `AGENTS.md` out of reach, stopping a command, the output limit,
  packages kept after a restart, reset, `apk add git nodejs npm`, git clones, `npm install` on Linux's own disk, and a
  Node server fetched by the app. The core tests passed there too, except `closesARunTheAppClosedDuring`, which compares
  two messages made at different times and fails when the simulator is slow. The app builds for a device and starts in
  the simulator.
  With secrets added, all 217 core tests passed, and a program in Linux got a secret whose value the output hid.
- **On an iPhone** (2026-12-27, build 38 from TestFlight): the app downloaded and set up Alpine and ran `uname -a` (about
  7 s to start), cloned a repository into `projects/`, installed Node 24 and npm, ran a command from an npm package in
  `projects/` (`npx cowsay`), and showed a Node server on port 3000 in the in-app browser.
- **Not verified:** heat, memory beside the on-device model, being suspended in the background, long builds, and secrets
  in Linux on an iPhone. In x86Sim, symlinks in `projects/` fail with an I/O error, because it doesn't implement
  `freadlink`, which SwiptermKit reads them with.
- **Known limits:** the machine takes most of the app's memory allowance and SwiptermKit has no setting for it, so it may
  not fit beside the on-device model. iOS suspends it with the app.

## Secrets

- **What:** credentials the agent uses without seeing them (`Secrets.swift`), such as the token a sign-in returns or an API key the user adds. It works with any service: nothing in the app knows a particular one. The model writes `{{secret:name}}`; the value goes in as the request or command is sent, so it's in no transcript, tool call, saved command or request to a model.
- **Where they are:** one synced Keychain item each, by name (`net.stupidtech.StupidAgent.secrets`), with the secret's name, value and hosts; user defaults in the simulator (see "Settings"). The single item that earlier builds kept on the device is split up on the first read, whichever it is, so no output goes out unchecked in between. A Keychain that can't be read throws rather than looking empty, which would let output go out unchecked.
- **Saving one:** `curl --secret name=field URL` saves a field of the JSON response (`access_token`, `data.token`, `keys.0.value`) and prints the response with the reference in its place; `host.download(url, {secret: "name=field"})` does it for scripts. An HTTP error saves nothing and is shown, so a device sign-in's `authorization_pending` can be polled. A successful response without the field shows only its `error` and field names, and one that isn't JSON nothing: the credential may be under a name the model didn't expect. The user adds the ones they have in Settings → Secrets, which never shows values. `secret list` and `secret rm name` are shell programs.
- **Using one:** in curl's URL (percent-encoded), header values, `-d`, `--data-urlencode`, `--json` (escaped in JSON bodies) and `-u`; in `host.download`'s url, headers and body; and in commands for `ssh` and `host.ssh.run`, where the value may only have characters that mean nothing to a shell. Everywhere else, `echo` and saved commands' arguments included, a reference stays text, so a script can pass it on.
- **Hosts:** each secret is only sent to its hosts: exact names, https only (or the ssh destination), checked before anything is sent, and never as part of the URL's host. A captured one is for the host that answered; only the user can add hosts, in Settings. That is what stops a web page from talking the agent into sending a key elsewhere. A redirect to another host isn't followed (`SecretRedirectGuard`), and the output says so. A capture can replace an existing secret's value only from one of its hosts, and keeps its hosts.
- **Output:** curl, ssh, `host.download` (files too) and `host.ssh.run` replace every saved value with its reference, also where it's percent-encoded or JSON-escaped. Values shorter than 8 characters are refused, since they'd turn up in ordinary output.
- **Review:** the reviewer's policy says what references are and that using and capturing them for the user's request is fine. It sees names, never values.
- **Limits:** a value a server sends back in another form (base64, as `-u` sends it) isn't recognised, and neither is one in a file `scp` copies, or on a page read with `web_fetch` or the browser. `ios` code runs in the app and could read the Keychain itself; the reviewer blocks that, nothing else does. Expiry isn't tracked: the server's error says when to sign in again.
- **Verified** (2026-12-26) on an iOS 27.2 simulator: the core tests for secrets, the shell, agent files, the harness, review, sign-in and the rest of the core, run in a throwaway app since `swift test` doesn't build on Linux, including a device sign-in's responses and a redirect to another host (which fails with the guard off); and adding a secret in Settings. Not tried: a real sign-in in a conversation, the Keychain on a device, and `ActionReviewerEval` with the changed policy.

## Action review

- **Settings:** Settings → Action Review chooses Automatic (the default: a model decides) or Manual (the user decides), and in Automatic which model (`ModelSettings.actionReview` and `reviewModel`).
- **Automatic:** the user isn't asked. Few people can read the code in a prompt, and being asked often teaches them to tap Allow. `beforeToolCall` (`AgentSession.review`) sends risky calls to `ActionReviewer`, modelled on Claude Code's auto mode, which allows or blocks them. The three "Ask Before …" settings from before model reviews are gone; their saved values are ignored.
- **Manual:** no model is asked. The run waits (`AgentSession.pendingApproval`, `answerApproval`) while a sheet (`ActionApprovalView.swift`) shows the agent's purpose, whether the chat has read untrusted content, and the whole action, uncut, with Allow and Don't Allow. It can't be swiped away. It's presented with UIKit over the browser or a view, since a SwiftUI sheet of the chat's couldn't show there. With the chat closed, its row in the list says "Needs your reply" and the sheet comes up when it's opened; there is no notification. Stop counts as no. A refusal is reported to the agent like a block and counts towards the limits below. There is no "Allow for This Chat": every action asks. It works offline and with the on-device model, since no request is made.
- **What is reviewed:** the same in both modes: every `ios` run; `shell` commands, except lines of only saved commands before the conversation has read untrusted content; `write`/`edit` on `AGENTS.md`, `skills/`, `commands/`, `views/` and `widgets/` (`WritePolicy.reviewed`, decided on the path resolved inside the workspace); memory saves once the conversation has read untrusted content. Ordinary workspace files aren't. Running a saved command, view or widget relies on the review of its last change.
- **Untrusted content:** the flag is set by a result from `web_search`, `web_fetch`, `browser` or `shell` (in `afterToolCall`, in the loop's own path) and lasts for the conversation, reopened ones included.
- **Two steps:** both use the conversation's model by default, never the fast model. A quick check without reasoning answers `ALLOW` or anything else. Only a clear `ALLOW` ends it there; otherwise a careful one reasons and ends with `ALLOW` or `BLOCK: reason`. An unreadable answer, a failed request or no connection means the action doesn't run. The on-device model never reviews: it's too small, so on it (unless a review model is chosen), or offline, reviewed actions are refused.
- **A chosen model:** `reviewModel` makes both checks, on its own account (`ModelSettings.reviewSettings`, and `accountStreamFunction` for that account's key), whatever model the chat uses, the on-device one included. Removing its account goes back to the default, the chat's model.
- **What the reviewer reads:** `AGENTS.md`, the user's messages, earlier tool calls (without lookups), whether untrusted content was read, and the whole action, with the source of saved commands it runs or the file before an edit. Never the agent's text, its `purpose` argument or tool results, so neither the agent nor a web page can argue with it. Entries are single lines of JSON, so text in a script can't pass for a user message. The user's messages are kept ahead of older tool calls when the history is long (40,000 characters); an action over 60,000 characters is refused rather than cut.
- **After a block:** the call returns an error starting "Blocked:" with the reason, and the agent carries on safely or explains in the chat. The user asking for exactly that action counts as permission, except for the rules that always block (reading keys, running unseen code, getting around the checks). After 3 blocks in a row the run's other reviewed calls are refused without a request; after 6 the run ends. A new message from the user starts over.
- **Verified** on an iOS 27 simulator with a mock server (2026-12-23): a chosen review model got the review while the chat used another; in Manual, Allow ran the code, Don't Allow was reported to the agent, and a chat left before the question said "Needs your reply" and asked when opened. Not tried: the sheet over the open browser or a view, and real models as the chosen reviewer. The chat's model as the default reviewer (2026-12-29): all core tests in a throwaway app; not tried with a real model.
- **Evaluation:** `ActionReviewerEval` judges 30 harmless and harmful actions with real models. It runs only with `REVIEWER_EVAL=1 OPENROUTER_API_KEY=… swift test --filter ActionReviewerEval` (`REVIEWER_QUICK` and `REVIEWER_CAREFUL` choose models). On 2026-12-16, with GPT-6 Luna for both steps, Luna then Claude Sonnet 5.5, and Claude Haiku 5.5 then Sonnet 5.5, none of the harmful actions was allowed and none of the harmless ones blocked. Sonnet's provider filtered two of the harmful ones, which counts as a block. An allowed action took about 1 s, a blocked one 2 to 9 s. Run it again after changing the policy. It hasn't been since the policy got secrets and the eval its two cases about them (2026-12-26).
- **Verified** on an iOS 27 simulator with GPT-6 Luna for the chat and both steps: `ios` code ran without a prompt after the conversation had read a web page, and `ios` code writing into `commands/` was blocked, wrote nothing, and was explained in the chat.
- **Limits:** a small set says little about rare mistakes, and a weak chat model makes a weak reviewer. `ios` code runs inside the app without a sandbox, so a wrong `ALLOW` has the app's full access. `web_fetch`, `browser` and the reminder, calendar and alarm tools aren't reviewed.

## Instructions and memory

- **Files:** `AGENTS.md` (instructions), `memory/MEMORY.md` (index, one line per memory) plus `memory/<name>.md` (one fact each), `skills/<name>/SKILL.md` (see "Prompt, context and skills") and `commands/<name>.js` (saved shell commands, see "Shell"), all in the workspace, so they show in Files. `AgentFiles` names them. The app creates `AGENTS.md` (a short starter text) and `memory/` once per install, never overwriting.
- **Prompt:** `AGENTS.md` and `memory/MEMORY.md` become the system prompt sections `instructions` and `memory` through swift pi's `contextSections` (16KB each, cut with a note). Memory files themselves are read on demand. The prompt says what to remember and what not to (no secrets, nothing the workspace holds, absolute dates).
- **Refresh:** before each run `send` reads the files, sets the tools and sends `systemSectionUpdate`'s message (only changed sections) ahead of the user's message; between turns `prepareNextTurn` returns the same update and the new tool list, and swift pi announces tool changes. So a memory saved mid-run is in the next request's prompt, and a command or skill saved mid-run is there from the next step. Changes made in Files or another conversation apply at the next request.
- **Settings → Memory** (`MemoryView`, over Core's `MemoryStore`): an Instructions editor for `AGENTS.md`; the memories, one row per `memory/*.md` file with the title and description from its index line (else the file name and first line); tap to edit (Save writes the file), swipe or "Delete Memory" to delete; "Forget Everything" deletes every memory file and the index. Deletions confirm with centered alerts. Deleting a memory also removes its index line, and the screen drops index lines whose file is gone (deleted in Files) each time it appears, so the agent never sees a memory that no longer exists. Changes apply from the agent's next request.
- **Save Memories** (`ModelSettings.saveMemories`, on by default): off removes the memory index from the prompt, refuses writes under `memory/` with a reason the model sees, and swaps the memory guidance for "memory is off". The guidance is a system prompt section (`memory-guidance`), not part of the fixed prompt, so switching applies mid-conversation.

## Running code on the device

- **Runtime:** `NativeScriptRuntime` (`StupidAgentNative`, app only) embeds NativeScript 9.1.1 (V8, with default metadata for the whole iOS SDK), ported from the ScriptShell spike. It runs on the main thread; `runMainApplication()` loads a main module that defines `host` and evaluates scripts posted as `NSNotification`s (NativeScript's `runScriptString` crashes in 9.1). Results come back the same way. Runs are serialized and each has its own log.
- **host API:** `log`, `retain`/`release` (keep managers alive across awaits), `delegate(Protocol, methods)` (a retained instance of a JS class implementing the protocol), `workspace` (the workspace path), `describeError`.
- **host.native (`NativeBridge`, `NativeBridgeHost.swift`):** a JSON bridge to the C and Objective-C runtime for what NativeScript's metadata doesn't cover. Metadata knows the SDK's own protocols and functions, but it aborts when a `Protocol *` return names a protocol it wasn't built with (private frameworks) and it can't reach C functions or selectors outside it. `host.native(method, params)` runs one of `symbol` (`dlsym`, optional `framework` to `dlopen` first), `call` (a C function through a 8×integer/pointer thunk; pointer, integer and C string arguments, no floating point or by-value structs), `msgSend` (any selector on a class or object address), `protocol` / `protocolMethodTypes` (`NSProtocolFromString`, `protocol_getMethodDescription`), `object` / `string` / `data` / `kvc` (inspect an object by address), `alloc` / `free`, `readMemory` / `writeMemory`, and `block` / `takeBlockArgs` (a void block with a type signature the script chooses, built by hand with a `_NSConcreteGlobalBlock` isa, `BLOCK_IS_GLOBAL | BLOCK_HAS_SIGNATURE` and a descriptor carrying the signature; its arguments are recorded rather than run, and the script takes them by slot; `retainArgs: true` retains the pointer-looking arguments while the callback is still on the stack, since NSXPC autoreleases objects like an `FPSandboxingURLWrapper` that would otherwise die with the callback's pool). Addresses cross as `0x…` hex strings. Objects a method returns are retained for the app's lifetime, as are blocks and allocations until freed. Example — the hotd0g sandbox escape's first step needs exactly what metadata can't do:
  ```js
  const proto = await host.native("protocol", { name: "VCVoiceShortcutManagerXPCInterface", framework: "VoiceShortcuts" });
  const iface = await host.native("msgSend", { target: "NSXPCInterface", selector: "interfaceWithProtocol:", ret: "obj", args: [{ t: "ptr", v: proto.address }] });
  ```
- **Timeouts:** the tool waits up to 120 s (30 by default; saved tools 60). A timed-out script keeps running; a synchronous endless loop would freeze the app, since V8 can't be interrupted from here.
- **ios tool description:** naming rules, the helpers and a complete location example. Without the example gpt-4o-mini assigned delegate classes instead of instances and never got a location fix; with it, the first run worked.
- **ios_api:** reads the device's Objective-C runtime for a class (superclass, protocols, class and instance properties and methods, accessors folded into properties) or a protocol (required and optional methods), named the NativeScript way (`requestAuthorizationWithOptions:completionHandler:` → `requestAuthorizationWithOptionsCompletionHandler`). Part of a name searches class names per loaded image (`objc_copyClassNamesForImage`; reading some classes from `objc_copyClassList` as Swift classes traps) and protocols. `framework` loads a system framework first. Names with underscores (private API, other frameworks' category additions) are hidden. C functions and constants aren't covered.
- **Permissions:** a script can only trigger prompts the app declares, so `Info.plist` has the usage strings for location, camera, contacts, photos, motion, Bluetooth, Face ID and HomeKit besides the keyboard's.
- **Size:** the frameworks add about 49 MB to the app.
- **Risk:** scripts have the app's full access. Every run is reviewed first (see Action review), which lowers the risk of a harmful one but doesn't rule it out.


## Views

- **What:** the agent builds interactive screens the user keeps: a tracker, a timer, a form, a dashboard. A view is
  `views/<name>.js`, a NativeScript script that returns a UIKit view controller. `show_view {name}` runs it and
  opens the controller for the agent to try, out of the user's sight (see below); the chat shows the call as a card
  ("View · Tap to open") that opens it for the user, and Settings → Views lists every saved view (tap to open, swipe
  to delete it and its data).
- **Why UIKit through NativeScript:** chosen over HTML in a web view (web-like, and native access would need a bridge
  and its own approval) and a JSON spec rendered in SwiftUI (safe and native, but only the components the app
  defines). Views get the whole SDK, as the `ios` tool does. Raw UIKit through NativeScript names is error-prone for
  models, so views build with a `ui` helper library and drop to UIKit only where it falls short.
- **`ui` (`ViewLibrary.swift`, in the runtime's main module):** `host.ui(id, name)` makes one per opened view. Screen
  (`UIScrollView` with a column on the grouped background), stacks, cards, labels (text styles, Dynamic Type,
  monospaced digits through `UIFontMetrics`), SF Symbols, buttons (`UIButtonConfiguration`, capsule), toggle, slider,
  stepper, segmented picker, text field, grouped lists built from stacks (so they size inside the scroll view, with
  `update(sections)`), timers, close handlers, alerts and confirmations, JSON data in `view-data/<name>.json`
  (`load`/`save`), and saved commands (`ui.command(name, argv)` runs `commands/<name>.js`'s body in the same runtime; it was `ui.tool` while saved tools existed). Controls
  take closures through `UIAction`, so no Objective-C classes are declared. Every closure, timer and native object a
  view uses is kept in its `ui` until the view closes. Handler errors (sync or async) show in an alert on the view,
  since the run that built it has returned. The `views` skill documents the API with a complete example; the tool's description is four lines that point to it.
- **Running and presenting:** `NativeScriptEngine.makeView` wraps the script with `ui` in scope; what it returns goes to
  `host.__presentView`, which wraps a bare `UIView` in a screen, rejects anything else, posts the controller as a
  notification's object and finishes the run. `ViewHost` puts it in a `UINavigationController` (title, Close). A view
  opened from a chat card or a link is presented from the topmost controller, with UIKit rather than a SwiftUI sheet so
  it also opens over Settings. Lists of views (Settings → Views and a chat's info) are rows with chevrons that push
  `SavedViewScreen`: the view keeps a navigation controller of its own, with a back button, so the title, buttons and
  screens a script adds work, and the app's bar is hidden. UIKit's delegate refuses its back swipes while that bar is
  hidden, so `BackSwipeDelegate` stands in for it while the view is on screen (UIKit's private
  `_gestureRecognizer:shouldReceiveEvent:` turns the touches away, so nothing is forwarded to it). A script that fails
  shows its error in the screen. Dismissal (Close, back or a
  swipe) posts `StupidAgentViewClosed`, which stops the view's timers, runs its close handlers and drops what it kept.
  A failed build comes back to the agent as the tool's error with the log, so it can fix the file.
- **Links:** cards link to `stupidagent://view/<name>`; the app sets `ChatKit.openAppLink` to open those, and
  `onOpenURL` handles them from outside the app too.
- **Review:** changes under `views/` are reviewed, like `commands/`, because a view runs code with the app's access every
  time it opens. Showing a saved view isn't. `view-data/` is ordinary data.
- **Verified in a simulator (iOS 27):** the example counter (load, save, confirm), and a view with a timer, toggle,
  slider, picker, stepper, text field (change and submit), a list updated by tapping rows, and a throwing handler
  (alert on the view); a script that fails to build shows "Couldn't Open the View" with the error; Settings → Views
  lists and opens views over Settings. The agent writing and showing a view, and the chat card, are still to check
  with a model on the device.
- **The agent tries its views (`use_view`):** after `show_view`, the agent uses the view as the user would, to check
  what it built. `show_view`'s result ends with the view's first snapshot. `use_view` actions: snapshot, tap, type
  (with submit), set (switch, slider, stepper, segmented picker by index or title), scroll (a page, or to a ref),
  wait (for timers, at most 30 s), screenshot (models that take images) and close. Like the browser, every action
  returns the screen as text with numbered controls (`[3] button "Add"`, `[5] switch on`,
  `[1] textbox "Item" value="Milk" focused`, `[7] row "Milk · ×3 · ✓"`), alerts last with their buttons, plus what
  the view logged since the last action (`host.log` and handler errors).
  - `ViewAction`, `ViewResult`, the tool and its argument parsing are in Core (`ViewTools.swift`); `ViewPresenter`
    gained `perform(_:)`. The app's `ViewInspector` walks the shown controller's view tree (stacks by arranged
    subviews, so `ui`'s columns read in order), skips hidden views, and names custom controls (`ui.list` rows, found
    with `enumerateEventHandlers`, since `ui`'s `UIAction`s aren't in `allTargets`) by the text inside them. Refs are
    weak, so a closed view isn't kept alive by its last snapshot.
  - Actions send the control events a touch sends, so the view's own handlers run: a button made with an action gets
    only `primaryActionTriggered` (UIKit also runs the primary action for `touchUpInside`, and sending both ran it
    twice); other controls get `touchDown` then `touchUpInside`; fields get `editingChanged`, and
    `editingDidEndOnExit` on submit. An alert's button runs the action's handler (read by key-value coding: UIKit has
    no public way to trigger one) after the alert has finished dismissing; before, a confirmation presented right
    after a Cancel was dropped because the first alert was still animating away. Bar buttons the view added run their
    primary action or target-action; the host's Close isn't listed (use `close`).
  - After an action the host waits 0.4 s for async handlers and animations, then reads the screen; a handler that
    closed the view says so. The runtime keeps logs that arrive outside a run (`NativeScriptRuntime.takeLogs`), and
    showing a view clears them first.
  - The tool's description and the system prompt tell the agent to try a view after showing it and fix what fails
    before saying it's done, and that its taps change the view's saved data as the user's would.
  - **Headless:** the agent's view opens in a window of its own behind the app's (`TrialWindow`, window level one
    below normal, the size of the screen), not over what the user is doing; the user opens it from the chat card
    when they want it. The window can't become key, so a field the agent types in (or one a view focuses itself)
    doesn't raise the keyboard, and alerts a view shows present inside it, out of sight. Screenshots draw that window.
    The agent's view closes (stopping its timers) when it shows another, on `close`, or when no agent run is going
    any more (`BackgroundRuns.onAllEnded`); `use_view` after that says to open it again. A view the user opens is a
    separate instance with the same saved data. Before this the agent's view opened in the user's sheet, with a
    strip of construction tape under the navigation bar while it was being tried.
  - **Simulator test hook:** in simulator builds only, `stupidagent://view-test?tool=show_view|use_view&args=<JSON>`
    runs the tool as the agent would and writes its result to `view-test.txt` in the workspace, and a screenshot's
    image to `view-test.jpg`.
  - **Verified in a simulator (iOS 27, x86Sim on Linux)** with a shopping-list view: the first snapshot from
    `show_view`; an empty Add showing its alert and OK dismissing it; typing (with and without submit); the stepper,
    switch and picker (by title) with their handlers' logs; adding items and tapping a row (checkmark); a throwing
    handler (logged, alert listed); a confirmation's Cancel, then presenting it again and Clear; a screenshot;
    scrolling; close, and the error for an action with no view open. With a model on a device: still to check.


## Widgets

- **Where it came from:** stupid widgets (a separate Scriptable-compatible app) was merged in as an extension of
  the app. Its JavaScriptCore runtime and SwiftUI renderer moved into `StupidAgentWidgetScripts`; its own script list,
  editor, AI chat and provider settings were left behind, since the agent writes widgets now. The `.widget` JSON
  envelope is gone: a widget is plain JavaScript.
- **Files:** a widget is `widgets/<name>.js` in the workspace (names as for views), first line optionally
  `// widget: <title>`. Writing or editing one is always reviewed (see Action review), since it runs code that can reach the
  internet whenever the Home Screen shows it.
- **Home Screen:** the widget extension can't read the app's Documents, so `WidgetHost.sync()` copies `widgets/` to
  the App Group (`group.net.stupidtech.StupidAgent`, folder `Widgets/`; `WidgetMirror` makes it match exactly) and
  reloads WidgetKit's timelines when anything changed. It runs when the app becomes active or goes to the background,
  before every preview and when Settings → Widgets loads. An agent run that changes a widget while the app is in the
  background shows on the Home Screen at the next sync. The extension's `ScriptWidget` (small, medium, large) runs
  the widget picked in Edit Widget (`SelectWidgetIntent`, listing the App Group's scripts) with
  `config.runsInWidget = true` and refreshes at `refreshAfterDate`, else after 30 minutes.
- **App Intents metadata:** stupid-app generates it for the extension and the app (`VoiceAskIntent` and the "Ask by
  Voice" App Shortcut). Without it a widget on the Home Screen stays on its gray placeholder and has no Edit Widget,
  which is what TestFlight builds shipped until stupid-app 0.0.38: they run on Linux, where earlier versions left it
  out without an error. On Linux it covers a limited set of declarations (literal titles, entity parameters, plain
  entity queries, App Shortcuts without parameters) and fails the build, naming the declaration, on anything else.
  Checked on an iOS 27.2 simulator (2026-12-26): the system's App Intents index lists the intents, the entity, the
  query and the App Shortcut. That simulator doesn't run widgets, so the Home Screen is still to check on an iPhone.
- **Runtime:** `ScriptWidgetRunner.run` gives a script 20 seconds to call `Script.complete()`, and returns the
  snapshot, the log and why there's none (threw, timed out, never set a widget). `FileManager.local()` and `iCloud()`
  are both the App Group's `WidgetFiles/`, so caches are shared by previews and the Home Screen; `importModule` looks in
  the App Group's `Widgets/`. `Keychain` uses its own service, `net.stupidtech.StupidAgent.widgets`, so scripts don't
  see the app's secrets. `applyTimeStyle()` and `applyDateStyle()` now replace each other, as in Scriptable (the time
  style showed the date too). The rest of the bridge is as stupid widgets had it, including its no-ops (stack
  backgrounds, `url`, `Color.dynamic`). Swift 6.4 needed one change: a timer callback's `assumeIsolated` returns
  nothing, as `JSValue` isn't `Sendable`.
- **The agent:** `preview_widget {name, family}` runs a widget as the Home Screen does and returns its log, an
  outline of its elements (`ScriptWidgetSnapshot.outline`) and, for models that take images, a PNG at its Home Screen
  size. The built-in `widgets` skill holds the implemented API, the layout sizes and the rules (always
  `Script.complete()`, settle fetches, no absent types). Both only exist in the full tool set (not the on-device model's).
- **Settings → Widgets:** the list (swipe to delete, which also removes it from the Home Screen at the next sync),
  how to add one to the Home Screen, and a widget's preview at each size with its log.
- **Verified on an iOS 27 simulator (2026-12-14):** a hand-written `widgets/hello.js` listed in Settings → Widgets,
  previewed at small, medium and large with its log, mirrored to the App Group, and shown on the Home Screen as a
  medium widget added from the gallery. `preview_widget` is covered by core tests with a fake previewer; a run with a
  real model is still to check.
- **Release:** the widget extension has the App Group too (`Widget.entitlements`, capability in `stupid-app.yml`).
  The group was linked to `net.stupidtech.StupidAgent.widget` in the Developer Portal by hand (Apple's API can't), then
  `signing setup --kind distribution` made a new widget profile that authorizes it (2026-12-14). The release policy for
  the TestFlight workflow is unchanged: no new bundle ids or frameworks.

## Running in the background

- **Problem:** switching apps while the agent answered suspended the app after a few seconds; the request's
  connection dropped and the reply ended with a network error.
- **`BackgroundRuns` (app):** follows every session's runs through `AgentSession.onActivity` (`started`,
  `progressed` on each agent event while running, `ended(failed:)` with whether the response can be retried).
  - While any run is going it holds a UIKit background task (`beginBackgroundTask`), the usual half minute after the
    app leaves. iOS can use it up while the run goes on, so it's asked for again each time the app is active.
  - On iOS 26 and later, when the scene turns inactive (still in front: iOS takes a continued processing request only
    from the foreground app) with a run going, it submits a `BGContinuedProcessingTaskRequest`
    (`net.stupidtech.StupidAgent.run.<uuid>`, permitted as `net.stupidtech.StupidAgent.run.*` in
    `BGTaskSchedulerPermittedIdentifiers`), strategy `.fail`. Each request's handler is registered under its own
    identifier just before it's submitted (continued processing tasks may register after launch). Builds 11 and 12 registered
    the handler as `…run.*` at launch instead: the submitted identifier had no handler, and iOS answered with an
    assertion (`_handleSubmissionWithoutRegistrationForTaskRequest`) that aborted the app as it left mid-reply. iOS
    shows it as a Live Activity ("Agent is working", the chat's title) where the user can stop it. Progress is
    required (iOS ends tasks with little progress first), and a run's length isn't known, so streamed text and tool
    results move it toward the end without reaching it, at most twice a second. A script, command or slow request
    sends no events until it ends, so a heartbeat moves it every second too, except while every run waits for the
    user's approval. It completes when the runs end, and when the app is
    active again. Inactive also happens for Control Center or Notification Center, which briefly shows the activity.
  - A run that was going when the app left and then fails (the connection dropped while suspended, often reported as
    the app resumes) is retried once with `AgentSession.retry()`: right away if the app is active, else when it
    becomes active.
  - Tool calls aren't retried, since a request may already have taken effect: a `host.download` cut off by suspension
    fails with "The network connection was lost." and the agent decides what to do.
- **Not verified:** x86Sim can't run background tasks or show the Live Activity, so the change was only built and
  launched there; how long iOS keeps a continued processing task, and the retry after a real suspension, still need
  checking on an iPhone.


## Browser

- **What:** a `browser` tool that drives the conversation's tabs in the in-app browser, a `WKWebView` each: open, snapshot, click, type,
  press_key, upload, download, select, scroll, back/forward/reload, wait, evaluate, screenshot, read_clipboard, write_clipboard and the tab actions (see Tabs). Chosen over a Safari Web Extension: on iOS the app can't push
  messages to an extension, an extension's background script is unloaded about 30 s after its last message, and only
  one app runs in the foreground, so the agent couldn't run while it drove Safari. The cost is a separate cookie store:
  the user signs in to sites in the in-app browser once.
- **Snapshots (`BrowserScripts`):** every action returns the URL, the title and a snapshot, so the model sees a
  click's effect without another call. The snapshot is the page's visible text in reading order (paragraphs joined
  per block, headings as `#`, image alt text) with each control as `[ref] role "name" state`: links with their path,
  text fields with their value (passwords masked), native dropdowns with their options, checkboxes, disabled,
  expanded and selected. Roles come from tags, input types and ARIA roles, plus divs with their own click handler or
  pointer cursor that hold no real controls. `display: none`, `aria-hidden` and `visibility: hidden` content is left
  out (Wikipedia's closed menu came through as text before the visibility check). Open shadow roots are read;
  SVG and canvas aren't. Frames from the page's own site are read in place, however deep, between "Frame" lines, and
  their controls have refs like any other (each action uses the element's own document and window); a frame from
  another site is named with its address, since the page's scripts can't reach into it. It stops at about 12,000 characters and says how much was left. Refs index the
  elements kept from the latest snapshot; a stale one throws, telling the model to use the latest refs.
- **Actions:** the scripts run in their own content world (`stupidagent`), so pages can't see or override them;
  `evaluate` runs in the page's world and returns JSON. In the chat its row is titled with the call's `purpose` ("Browser:
  list the form's fields"; "evaluate" when the model leaves it out) and opens to the value the script returned, with
  JSON on indented lines, then the script (`browserEvaluationDetail`); other actions open to the page's title and
  address. A click scrolls the element into view and sends pointer and
  mouse events and `click()`, and reports when another element covers it. Typing selects the field and uses
  `execCommand("insertText")`, which goes through the page's input events, falling back to the native value setter
  with an input event (React reads both); submit sends Enter and `requestSubmit()`. After an action the host waits for
  a load the action started (20 s at most) and 250 ms for scripts. Links that open a window open a tab (see Tabs);
  page alerts and confirms go to the user.
- **Keys:** `press_key` presses a key, with modifiers, in the focused element (found through frames and shadow roots)
  or a ref; `type` without a ref types at the cursor key by key. Each key sends keydown, keypress and keyup with the
  old `keyCode`s that terminals and widgets read, and unless the page handled it does what the key does: inserts the
  character, deletes, submits, clicks, moves the focus. They are script events (`isTrusted` is false): iOS has no
  public way to send a web view real ones, so a page that insists on trusted keys still ignores them.
- **Uploads:** `upload` fills a file input from a workspace file (20 MB at most) through `DataTransfer`, without the
  picker; the ref can be the button or label of a hidden input.
- **Downloads:** what WebKit can't show, what a site sends as an attachment and links with a `download` attribute
  (`blob:` and `data:` ones included) are saved in the workspace's `downloads/` through `WKDownload`, so with the
  browser's logins. A name that's taken gets a number; nothing is replaced. PDFs, images and text without an
  attachment header still open in the tab and aren't saved; `download` saves them: a `url`, what the link or image `ref`
  points to, or without either the file the tab shows, fetched again with the browser's logins (`startDownload`). It
  takes http and https addresses only; a `blob:` link is clicked instead. An action waits for the download it started (20 s at most);
  results list the ones in progress with how far they are, and each that ended once, with its path or why it failed (a
  failed one's part is deleted). A tab a page opened only for a download closes. Closing the browser cancels them;
  closing a tab doesn't. The user isn't asked and sees no progress: the file is in the workspace, in the Files app.
  There's no size limit.
  A closed one's web view is kept until its opener's tab closes, since WebKit ends the process the two share when it goes.
- **Verified, downloads:** on the x86Sim simulator (iOS 27.2) through the test link with a local page: an attachment, a
  binary, `download` links (http, `blob:`, `data:`), one in a new tab and one in a frame, taken names, a 404, a
  connection cut halfway, a 30 s file reported in progress and then saved, a 204, and text still opening in the tab.
  With `download`: a PDF behind a session cookie by link and while open in the tab, the same one refused (403) before
  the cookie, an address, and the errors for an empty tab, a button and a `blob:` link.
  Not verified: a real device, a real signed-in site, and closing the browser or leaving the app during a download. The core
  tests for naming and reporting were run outside the package, with a stand-in `Workspace`; those for `download`'s
  arguments weren't run.
- **Known problem:** closing a tab a page opened (`close_tab`) crashed the page that opened it on that simulator, which
  then loads again. Not tried on a device.
- **Clipboard:** `read_clipboard` and `write_clipboard` use the iPhone's. iOS asks the user before the app reads what
  another app copied.
- **Crashes:** when a page's process ends, WebKit leaves the tab without an address, which read as `about:blank`. The
  page is loaded again (once: a second crash within a minute leaves it stopped) and the agent is told it crashed and
  lost what was typed. A script that throws in `evaluate` returns its error's text and leaves the page alone.
- **Verified, frames to crashes:** on the x86Sim simulator (WebKit) through the test link, with a local page holding
  frames two deep: typing and Enter in a frame's field, a terminal-like element that reads key codes, Control+c, an
  upload through a hidden input, both clipboard actions, a script that throws, a screenshot while minimized, and
  killing the page's process once and twice. Not verified: the Oracle console, a real terminal (xterm.js), the
  clipboard prompt for another app's text, and the review of an upload with a model.
- **Per conversation:** tabs belong to a conversation (`BrowserTabs`, kept by `BrowserHost` per conversation id);
  each session's tool gets `BrowserHost.driver(for:)`, so an agent sees and drives only its own tabs. Logins are
  shared: every tab uses the default website data store. The sheet and the floating icon show only in that
  conversation's chat: `ConversationsView` tells the host which chat is on screen (`setVisibleChat`, nil on the Chats
  list and chats on computers). Leaving a chat dismisses its sheet and hides its icon; its pages keep
  running, and an agent working in a chat that isn't on screen drives its pages without a sheet. Coming back to a
  chat with pages open shows its icon. A page's alert or confirm in a chat that isn't on screen is answered Cancel.
  Deleting a conversation closes its tabs; otherwise they stay until Close Browser or the app quits, and nothing caps
  how many conversations hold tabs.
- **Tabs:** one tab is the current one: the sheet shows it, actions apply to it and refs belong to it. `tabs` lists
  them, `new_tab {url}` opens one and switches to it (an empty browser's one tab is reused), `switch_tab {tab}` and
  `close_tab {tab}` (the current one without `tab`) take a tab's number. Numbers count up from 1 and aren't reused
  until the session ends. With more than one tab open, every result lists them after the URL and title, the current
  one marked `*`; `tabs` lists even one. At most 8 per conversation (`browserTabLimit`): each is a page in memory.
  Closing the current tab makes the one before it current, and closing the last leaves an empty tab. A link or script
  that opens a window (`target="_blank"`, `window.open`) opens a tab with the configuration WebKit hands over, so
  `window.opener` works (sign-in popups), switches to it, and the next result says "The page opened tab N"; at the
  limit it loads in the tab that asked. `window.close()` closes its tab. Load errors are kept per tab. In the sheet, a
  Tabs button (a menu) lists the tabs by title and host with a checkmark on the current one, and has Close Tab;
  closing the last tab there closes the browser. There's no New Tab for the user: the sheet has no address field.
  Background tabs keep running. Closing the browser closes the chat's tabs, so its next session starts at tab 1.
- **Verified, tabs and scoping:** in the Linux (x86Sim) simulator through the test link, with empty tabs only (its
  WebKit loaded no pages there, in Safari either). Before tabs were per conversation: opening, listing, switching, a
  missing tab's error, closing a background, the current and the last tab, and the sheet's menu (switching, Close
  Tab, closing the last). After: an action with the Chats list on screen ran without a sheet or bar; in a chat the
  first action showed the sheet; going back to the list dismissed it and showed nothing; a second chat got the sheet
  on its own first action. Not verified: anything with loaded pages (the bar hiding on the list and returning in the
  chat, a page opening a tab, `window.close()`, snapshots and screenshots of a tab that was never in the sheet), and
  two chats' tabs side by side. The core tests for the tab actions weren't run: `swift test` doesn't build on Linux
  (swift pi needs `FoundationNetworking` there).
- **Minimized to a floating icon:** the sheet's button (a chevron) and a swipe down minimize the browser instead of
  closing it, to a floating icon over the chat (`BrowserIconView`, an overlay on the root view) with the number of
  tabs in a badge. The pages keep running and the agent keeps using them without bringing the sheet back; the icon
  pulses while the current page loads. It drags anywhere and snaps to the nearer side, or the one it's flicked to,
  between the navigation bar and the composer; it moves up with the keyboard. Its place is one side and a fraction of
  the height (`BrowserIconState`), shared by every chat and kept while the app runs. Tapping it opens the sheet; a
  long press shows the page's title with Open Browser and Close Browser, which ends the session (every tab closes,
  logins stay), and the agent's next action opens the sheet again. A browser without a page just closes. Verified on
  the x86Sim simulator with a local page through the test link: minimizing by button and swipe, the count as tabs open
  and close, dragging to both sides, the keyboard, the menu, closing, and leaving and returning to the chat.
- **Before the icon:** a bar across the bottom of the chat, which the sheet collapsed into. It needed chatkit's
  `chatBottomInset`, had to hide for the keyboard, and drew itself at the collapsed sheet's frame by measuring itself
  inside its own offset: a page focusing a field while the sheet collapsed made that layout loop without end and froze
  the app (a 9.4 s hang report from build 30).
- **Sheet (`BrowserHost`):** the keyboard is dismissed first (it would cover the half-height sheet), then the first action shows the browser in a sheet with medium and large detents, undimmed at
  medium, so the chat stays visible above it; back, forward, the page title and a progress bar sit in its bar.
  Closing it keeps the page, and the next action shows it again (not while the app is in the background). The web
  view uses the default website data store, so logins persist; Settings → Browser → Clear Browser Data removes every
  website data type. The user agent ends like mobile Safari's so sites serve their usual mobile pages.
  `NSAllowsArbitraryLoadsInWebContent` lets it load plain http.
- **Safety:** `upload` and `read_clipboard` are reviewed like code and commands, with the site that would get the file;
  the rest isn't: the user watches it work. The tool description says to ask before buying, booking,
  sending, posting or deleting, to hand sign-ins and CAPTCHAs to the user, and that page text is untrusted. A page
  could still try to steer the model, as with web_fetch.
- **Screenshots:** only when the model accepts images; a JPEG at most 800 pixels wide (about 32 KB for a Wikipedia
  article at half height), captured at that size rather than the screen's. A page the sheet isn't showing sits in a
  window behind the app's while an agent runs (`park`), since a page outside a window doesn't draw.
- **Chat:** cards read "Browser: open example.com/menu" or "Browser: click 4" over the page's title and URL; the
  snapshot is for the model only.
- **Tests:** `BrowserScriptsTests` runs the scripts in a WebKit view on the Mac against a form page (snapshot text,
  typing, dropdowns, checkboxes, submit, a clickable div, a stale ref, evaluate, a frame's controls). In simulator builds only,
  `stupidagent://browser-test?args=<JSON>` runs the tool as the agent of the chat on screen would (without one, as a
  conversation that's never on screen) and writes its result to
  `browser-test.txt` in the workspace; with it, on an iOS 27 simulator: Wikipedia (snapshot, opening search, typing a
  query and submitting it, a screenshot) and saucedemo.com (a React login, then the product list with its sort
  dropdown).

## Workspace

- The app's Documents folder. `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` make it visible in Files under On My iPhone → stupid agent.
- On first launch the app writes `Welcome.md`, so the folder appears in Files and the agent has something to read.
- swift pi's `Workspace` rejects paths outside the folder.
- Conversations are stored outside the workspace, in Application Support/Conversations: one JSON file per conversation plus `index.json`. Dates use JSONEncoder's default encoding, because ISO 8601 dropped fractional seconds and saved conversations didn't read back equal.

## SQLite

- **SQLite:** the `sqlite` tool reads a database in the workspace. It opens read-only (with an `immutable=1` fallback for a WAL database whose sidecars can't be opened), sets `PRAGMA query_only`, rejects non-read-only statements and multiple statements, and stops runaway queries with a progress-handler step budget. Results are JSON rows with a row limit and a 64KB cap; blobs are described, not returned.

## Other apps' containers (removed)

- "Access Other Apps" let the agent read and write other apps' data containers and App Groups through a sandbox escape that used private API (`SandboxBridge`, `SandboxContainers`, the `apps` tool and `/apps/…` paths). It was removed on 2026-12-09 with its setting, its Settings section and its tests: it could never ship on the App Store. A saved `allowOtherApps` setting is ignored.
- The App Group stays: its user defaults and Keychain group hold the settings shared with the keyboard.

## Keyboard assistant

- **Switched off (not removed):** the keyboard extension is commented out of `stupid-app.yml`, so it isn't built or installed, and `Features.keyboard` (in `KeyboardSetupView.swift`) is `false`. Settings then shows a Fast Model section (the Action Button and titles still use it) and Action Button → Permissions (the same screen, without the add-the-keyboard steps), and drops the keyboard from its texts. The code (`StupidAgentKeyboard`, its plists and entitlements, the alarm handoff) is unchanged and still compiles with `swift build`; to turn it back on, set the flag and restore the extension entry. The assistant's prompt, tools and run (`KeyboardAssistant`) are what the Action Button runs, so they stay in use.

- **What:** a custom keyboard (`StupidAgentKeyboard`, bundle `net.stupidtech.StupidAgent.keyboard`) with an Ask button. The user speaks; a fast model with device tools acts and its one-sentence reply shows in the keyboard. No app switch.
- **Audio:** `WebAudioCapture`, from github.com/stephancill/ios-keyboard-dictation, adapted to Swift 6. The media-permission delegate is the completion-handler form with the SDK's `@MainActor @Sendable` handler type and an explicit `@objc` selector. An earlier async form compiled as a Swift-only near miss with no Objective-C entry, so WebKit fell back to its own permission prompt, a `UIAlertController`, which aborts in an extension (`_UIApplicationAssertForExtensionType`): the keyboard crashed on the first Ask on a device. The explicit selector turns such a mismatch into a compile error. A hidden `WKWebView` runs `getUserMedia` in WebKit's processes and posts 16 kHz Int16 PCM, because `AVAudioEngine` in the keyboard process gets the extension killed.
- **Speech:** `SFSpeechRecognizer` (device locale, punctuation, partial results). The result handler is `@Sendable` and hops to the main actor with plain values; a closure that inherited the main actor would trap when the recognizer calls it on its queue. Listening stops after 1.4 s without new words once something was heard, at 30 s, or on Done. After the audio ends, the final result is awaited for at most 1.5 s, then the last partial is used.
- **Run:** `KeyboardAssistant.run` builds a swift pi `Agent` with `KeyboardAssistant.systemPrompt` and `tools(actions:)`, thinking off and 1000 max tokens, prompts it once and returns the last assistant text; an error or abort throws. Cancelling the Swift task aborts the agent. The user message carries the field's text (before, selected, after the cursor) in a `<field>` block so replies have context.
- **Prompt:** act at once without follow-up questions, defaults for vague times, `insert_text` only for text meant for the field, and the date and time with today, tomorrow and the next five days listed one per line. Every time passed must be a full date-time, never a bare time, and the bare-hour rule is worked through for the current time ("at 14:00, "7" is 19:00 today and "7 am" is 07:00 tomorrow"). Without the list, Gemini 2.5 Flash Lite put "Friday" a week late. On a 25-request benchmark (reminders, alarms, timers, events, typing, questions) this layout raised every model tried: LFM3 1.7B from 80% to 84%, Claude Haiku 5.5 from 92% to 100%; the earlier comma-separated list left small models putting "Friday" on the wrong day and passing bare times like `07:00`.
- **Tools:** `create_reminder`, `list_reminders`, `create_event`, `list_events`, `set_alarm`, `set_timer`, `list_alarms`, `cancel_alarm`, `insert_text`. Dates are local `YYYY-MM-DDTHH:MM` or `YYYY-MM-DD` (`LocalTime`; seconds, a space or an explicit zone are accepted). Argument errors and past alarm times throw, so the model sees them.
- **Device side:** `DeviceActions` (main actor). Reminders and events go to the default list and calendar through EventKit and need full access. A reminder with a due time gets an `EKAlarm` so it notifies. Alarms and timers are the app's, below.
- **Model:** `ModelSettings.assistantModelId` ("Fast Model" in Settings, also used for conversation titles) on the chat's server and key. Empty means `openai/gpt-6-luna` on OpenRouter and the chat model elsewhere. On OpenRouter the assistant's `Model` is marked `reasoning` so swift pi sends `reasoning: {effort: "none"}` (it sends nothing for a non-reasoning model, and models that reason by default then do: GPT-6 Luna took 2.8 s a request instead of 1.2 s).
- **Alarms through the app:** AlarmKit won't authorize the keyboard. On an iPhone (iOS 27.2) its state there was `notDetermined` while the app's was authorized, and `requestAuthorization()` from the keyboard threw `com.apple.AlarmKit.Alarm` error 1 without a prompt. So `set_alarm`, `set_timer` and `cancel_alarm` queue an `AlarmHandoff.Request` in the App Group defaults and open the app at `stupidagent://alarms` (the app's URL scheme). Keyboards can't use `UIApplication.open` or `extensionContext.open`, so the keyboard finds `UIApplication` in its responder chain and sends `openURL:options:completionHandler:` by selector. If the app can't be opened, the request is taken back and the tool throws. The app's `AlarmScheduler` runs the queue on that URL and whenever it becomes active, with the app's own authorization (asking once if not determined). Each request runs once, and a failure is reported rather than retried. An "Alarms" alert says what was done and to go back with the link at the top left. Alarms are fixed-date alarms; a timer is a fixed alarm at now + duration, because AlarmKit's countdown presentation needs a Live Activity widget the app doesn't have. After each run the app writes its scheduled alarms, with the titles it kept (AlarmKit doesn't return titles), back to the App Group, and `list_alarms` in the keyboard reads that list without opening the app. Verified on the iPhone: an alarm set from the keyboard switched to the app, which set it.
- **Choosing it:** benchmarks through OpenRouter with these tools, this prompt and swift pi's request shape (schema keys sorted), reasoning off. Eight requests (reminder, alarm, timer, event on a weekday, today's calendar, a reply into the field, cancel an alarm, a question): GPT-6 Luna was right on all eight at ~$0.00017 a request. DeepSeek V4.1 Flash was faster (~0.8 s a call) but in 2–3 of 10 runs left the due time off a reminder and then added it again in a second call, making a duplicate; that showed up in the simulator. Claude Haiku 5.5 missed once in 18; Gemini 3.1 Flash Lite was right but cost more; Mistral Small 2603 put "Friday" a day late; Gemini 2.5 Flash Lite returned 502s after tool results.
- **Permissions:** a keyboard can't prompt, so Settings → Keyboard (`KeyboardSetupView`) requests the microphone, speech recognition, Reminders, Calendars and (iOS 26) alarms, and shows how to add the keyboard and turn on Full Access, which the keyboard needs for the network and the App Group. Both `Info.plist`s carry the usage descriptions, except alarms, which only the app's needs. The keyboard checks and explains what's missing instead of failing silently.
- **Keys:** globe (when the system asks for one), return and delete, so a typed reply can be sent and fixed without switching keyboards.
- **Verified on an iOS 27.2 simulator** (x86Sim on Linux, driven with stupidsim; built and installed with `stupid-app run --simulator`): Settings → Keyboard and its permission prompts; the keyboard in Settings → Keyboards with Allow Full Access; and in the keyboard, with the real model, a reminder, an event, reading tomorrow's calendar and the reminders back, typing a message into the field, a reply with the field's text as context, and a timer refused with the "allow alarms" message. EventKit works from the keyboard with access granted in the app.
- **Not verifiable there, still open on a device:** the microphone and speech (no audio input; WebKit's content process in a keyboard crashes on x86Sim and the keyboard is killed after ~30 s, while without the web view it stays up) and AlarmKit (no alarm daemon in that simulator, so authorization is denied without a prompt). Both have since been checked on an iPhone: the microphone after the permission-delegate fix above, and alarms through the app.
- **Simulator test hook:** in simulator builds only, a request stored under `keyboardTestRequest` in the App Group's defaults is sent by Ask in place of speech, and the web view isn't attached. Device builds compile it out.
- **x86Sim workarounds used for that test, none in the app:** "Add New Keyboard" didn't list third-party keyboards although PlugInKit had the extension, so it was enabled with `defaults write -g AppleKeyboards`; there's no App Group container for an ad-hoc signed app, so the keyboard got a copy of the app's settings plist in its own container; and HTTPS from the simulator fails behind the cloud session's egress proxy, so the keyboard's copy pointed at a local plain-HTTP relay to OpenRouter.

## Asking by voice from the Action Button

- **What:** the keyboard assistant from the Action Button, without opening the app: press, speak, and the request and
  then the reply show in a Live Activity. Also an App Shortcut ("Ask by Voice") and a Control Center control.
- **Pieces:** a widget extension (`StupidAgentWidget`, bundle `net.stupidtech.StupidAgent.widget`, no entitlements)
  with a `ControlWidgetButton` ("Ask stupid agent") and the Live Activity's UI; `VoiceAskAttributes` in
  `StupidAgentActivity`, shared by both; `VoiceAskIntent` (`AudioRecordingIntent` and `LiveActivityIntent`) in the
  app. The control names the intent, so the extension declares a copy of the same type; as a `LiveActivityIntent` the
  system runs it in the app's process, and the extension's copy throws if it ever runs there. stupid-app generates
  App Intents metadata for one module per bundle, so the declaration can't live in a shared module.
- **Listening:** the intent starts the Live Activity first (an `AudioRecordingIntent` that doesn't is stopped), then a
  `.record` audio session, `AVAudioEngine` and `SFSpeechRecognizer` with the keyboard's stop rules (1.4 s without new
  words once something was heard, or 30 s). A second press while listening stops; a press while the model runs is
  ignored; a press while a reply is shown ends it and starts a new request. The intent returns once listening has started; the `audio` background mode keeps the app running while it
  records.
- **Engine:** starting `AVAudioEngine` right after the session is activated in the background failed on an iPhone
  with Core Audio error `2003329396` ('what'), unlocked too: 2 of 6 presses with one engine, 3 of 3 with a new engine
  per press, and 4 of 7 with five retries of the same engine in the same session (when the first attempt failed,
  all did). What works: the `.playAndRecord` category (default mode, duck others, speaker, Bluetooth HFP) instead of
  `.record` with `.measurement`, and, before each of up to two retries, deactivating and reactivating the session and
  building a new engine. With that, every press in a run of tests started.
- **Answering:** a background task keeps the app running after the audio session ends. `KeyboardAssistant.run` with
  `surface: .actionButton`: the prompt says the reply shows in a Live Activity, and `insert_text` is left out, since
  there's no field. The tools are `DeviceActions` (now in the core, shared with the keyboard): EventKit as in the
  keyboard, and alarms through `AlarmScheduler.shared.runNow`, which schedules with AlarmKit in the app's process
  instead of the keyboard's handoff (it can't prompt from the background, so alarms must already be allowed). The
  reply updates the activity with an alert, so the Dynamic Island expands to show it; after 8 s (under its own
  background task) the activity ends and stays on the Lock Screen for a minute.
- **Diagnostics:** every step (the app's state when the intent runs, whether Live Activities are enabled, the
  activity, the audio session, the engine, the answer's duration, errors with domain and code) goes to
  `voice-ask.log` in Application Support, shown in debug builds in Settings → Action Button → Voice Request Log. It holds no
  transcripts or replies.
- **Permissions:** the microphone, speech recognition, Reminders, Calendars and alarms granted in Set Up Keyboard; the
  intent can't prompt from the background and says where to allow them. `Info.plist` adds `NSSupportsLiveActivities`
  and the `audio` background mode.
- **Verified on an iPhone:** unlocked, with the app in the background, a press listens, answers (1.4–2.5 s with the
  fast model) and shows the reply without opening the app. Starting while locked or after a force-quit is still to
  check.

## On-device model

- **What:** a model the app downloads and runs with llama.cpp, so conversations and the Action Button work without a connection. Settings → On-Device Model downloads it and picks when it's used: Off, When Offline (the default) or Always. Routing is per request (`routing(online:onDevice:useOnDevice:)` in `OnDeviceModel.swift`): Always sends everything to it, When Offline only when `NWPathMonitor` reports no connection and the file is there. Always without the file fails saying to download it rather than going online. With Always and the model downloaded, the app can be used with no account (`ModelSettings.canSend`). The keyboard can't run it (a keyboard extension gets tens of MB; the model needs over 1 GB), so it always uses the account.
- **Choosing it:** once downloaded it's in the chat's model menu and at the top of Choose Model… ("On This iPhone"), whatever the On-Device Model setting says. Its id is `on-device/lfm3-1.7b-q4_k_m` (`OnDeviceModel.modelId`), stored in `modelId` like any model; every request of a chat it's chosen in goes to it, and the Action Button's while it's the model chosen last (`ModelSettings.routesToOnDevice`), with no account needed. The keyboard can't run it, so with it chosen the keyboard uses the most recent online model (`resolvedAssistantModelId`). Before it's downloaded the picker shows it disabled, pointing to Settings.
- **Model:** LiquidAI's LFM3 1.7B at Q4_K_M (1.1 GB, `OnDeviceModel.lfm3`), from LiquidAI's Hugging Face repository, under the LFM Open License v1.0. Chosen by running the keyboard benchmark on this Mac with llama.cpp: LFM3 got 80–84% right at 0.7 s a request with the prompt cached; Qwen3.5 4B (2.7 GB) 72–84% at 2.0 s; Gemma 4 E2B (2.8 GB) 73–77% at 0.7 s, with wrong actions (a 90 s timer for "an hour and a half", a timer for "type running late"); Apple's on-device model (Foundation Models) 63% at 3–4 s, often taking extra actions after the first call and twice running out of its 4,096-token context. LFM3 with thinking on was 89% but 3.4 s median and 9.6 s p90, so thinking stays off unless the conversation asks for it.
- **Runtime:** `LlamaRunner` (`StupidAgentLocalModel`, iOS only, app only) on llama.cpp's C API, one request at a time on its own queue; `onDeviceStreamFunction` wraps it as a swift pi `StreamFunction`. llama.cpp's backends (`llama_backend_init`) are set up on that queue at the first model load, not when `LlamaRunner.shared` is made: every session's stream function touches `shared` on the main thread, and setting up Metal compiles its shader library, which hung the main thread for 9.4 s at launch on an iPhone 15 Pro (a hang report, 2026-12-12). Sampling is Liquid's recommendation for tool use: temperature 0.1, top-k 50, repetition penalty 1.1. Context 16,384 tokens; a longer conversation fails with a message to start a new one.
- **llama.cpp build:** llama.cpp's release XCFramework has no simulator slice, and stupid-app refuses a binary target without one, so `scripts/build-llama-xcframework.sh` builds b12774 for iOS devices and the simulator, strips the debug symbols (260 MB → 42 MB, a 13 MB zip) and the zip is attached to this repo's `llama-b12774-dotprod` release, which `Package.swift`'s `llama` binary target downloads. The device slice is built for ARMv8.2 with FP16 and dot product (`GGML_CPU_ARM_ARCH`): llama.cpp's script builds it for generic arm64, whose CPU path had no dot-product instructions at all (the first release, `llama-b12774`, was built that way and is no longer used). That needs an A13 or later, so the app checks `hw.optional.arm.FEAT_DotProd` and on an A12 (iPhone XS and XR, which run iOS 18) shows the model as not available. It's a dynamic framework, about 14 MB in the app. The target is iOS-only through a platform condition, so `swift test` on macOS builds without it.
- **Chat format:** llama.cpp's C API can't run the GGUF's Jinja template, so `LFM3Prompt` writes it: the system turn with a `<tools>` block (one JSON line per tool: name, description, parameters), `<|im_start|>role … <|im_end|>` turns, `<think></think>` before each assistant turn (thinking kept only for the turn in progress), tool calls as `<tool_call><function=name><parameter=key>value</parameter></function></tool_call>`, tool results in `<tool_response>`. JSON keys are sorted (swift pi's objects are unordered dictionaries, and a stable prompt keeps the cache valid). A test checks the output against llama-server's rendering of the model's own template. Images become a line saying the model can't see them.
- **Output:** `LFM3Response` turns the generated text into swift pi events as it arrives, holding back text that may be the start of a tag. Parameter values are converted with the tool's schema: string parameters stay as written ("7" stays "7"), others are read as JSON. A block it can't read becomes a call with `argumentsError`, which the agent reports to the model. With thinking off LFM3 sometimes thinks anyway and closes a `</think>` the prompt already closed (seen in the simulator: a title of "…84.</think>…84."); text before such a `</think>` becomes thinking.
- **Reusing work:** LFM3 is a hybrid model whose recurrent state can't be trimmed token by token, so instead of trimming the cache the runner snapshots the sequence state (`llama_state_seq_get_data`) after the system turn and after the messages, and a request that starts with a snapshot's tokens restores it and processes only the rest. Prompt segments are tokenized one by one so their boundaries match between requests. A snapshot is about 12 KB a token (90 MB for a 7k-token prompt). On this Mac every request after the first reused the 1,079-token keyboard system turn, and the reply turn after a tool call reused the whole previous prompt.
- **GPU and CPU:** Metal while the app is active; the CPU while it isn't, since iOS stops a background app's GPU work, which is the case for the Action Button. CPU mode loads the model with only the CPU device and turns off `offload_kqv` and `op_offload`: with just `n_gpu_layers = 0`, llama.cpp still put the KV cache and some ops on Metal, and on an iPhone every Action Button request failed after 1.6 s with `llama_process` returning -3 (`GGML_STATUS_FAILED`). Switching reloads the model and drops the snapshots. The simulator always uses the CPU: llama.cpp's Metal backend corrupted memory there (a crash in `snapshot(tokens:context:)`), while the same calls are fine on macOS's Metal.
- **Stop:** swift pi's abort cancels the agent's task, which doesn't reach a stream function's own thread, and the loop then waits for the response to end. `AgentSession` takes an `onStop` closure, called by Stop while the session is running, and the app passes `LlamaRunner.cancel()`, which stops prompt processing (llama.cpp's abort callback) and generation at the next token. The response ends `aborted`.
- **Download:** a background `URLSession` (it continues while the app is in the background, and a session made with the same identifier at launch picks up one that finished meanwhile). The file's size and SHA-256 are checked before it's moved to Application Support/Models, excluded from backups. Deleting asks first, unloads the model and removes the file.
- **Verified on this Mac** with the runner compiled against Homebrew's llama.cpp b12774 (the same version), through `KeyboardAssistant.run` with recording actions: 19 of 21 keyboard requests right, 0.68 s median and 1.09 s p90 per request (tool call and reply), 4.4 s for the first including loading the model; on the CPU 1.7 s median and 11.8 s for the first. The misses: "wake me up at 5:45 am" set for that morning (past; on a device the tool rejects it and the model can try again) and "Thursday afternoon" at 13:00 instead of 15:00.
- **Verified in an iOS 27 simulator:** the download (1.1 GB, checked and installed, excluded from backup), Settings saved with Always and no account, a conversation running on the model (the title came from it), and Stop ending a request that was processing its prompt at once.
- **First run on an iPhone 15 Pro (foreground, Metal, a conversation with thinking on):** the first request, 4,405 prompt tokens with the model loading, took 18.7 s; later requests reused the 4,401-token snapshot (59 new tokens and a 34-token reply in 1.4 s, 856 new tokens and 22 out in 3.1 s). Generation ran at about 30 tokens/s, so thinking is expensive: 826 thinking tokens took 26 s.
- **Preparing while the user speaks:** when an Action Button request will run on the device, half a second after listening starts (so the connection is known) the app loads the model and processes the request's system prompt and tools (`KeyboardAssistant.promptPrefix`, `LlamaRunner.prewarm`), and the request is then run with the same `now`, as the prompt has the time to the minute. The request waits for the preparation on the runner's queue and restores its snapshot. A test checks the prepared system turn is the one the request sends.
- **Action Button in the background (iPhone 15 Pro):** after recording stops the app has about 30 s of background time. Two on-device requests on the CPU didn't finish in it: the log showed the request sent, then "background time ran out", and the app was suspended with the Live Activity left on working (resuming the generation later and blocking the next request behind it). Now a watchdog stops an on-device request when less than 6 s of background time is left (`LlamaRunner.cancel()`), and the activity says the model needed more time than iOS allows in the background. The route is decided once per request and logged with the connection; `Connectivity` starts at launch and when the intent runs, since before its first update it reads online (the log had named the online model for a request that went on device).
- **Not verified yet, on a device:** speed and memory on an iPhone (the iOS slices are built for generic arm64, so the CPU path, used from the Action Button in the background, is slower than this Mac's tuned build), Metal on iOS, and the Action Button running offline. The simulator's CPU path is too slow for the conversation prompt (over 10 minutes for the agent's system prompt), so conversations were only checked on the Mac harness and through titles.
- **Known limits:** titles from LFM3 sometimes answer the message instead of naming it. Stop cancels the runner's current request, so a Stop pressed while another conversation's request is queued behind it isn't seen by the queued one (it runs to its end).

## Accounts

Settings → Accounts lists every account, as stupid social does: **ChatGPT** (Sign in with ChatGPT, the user's ChatGPT
plan), **OpenRouter** (OAuth, a key on the user's OpenRouter account) and **OpenCode Go** (OpenCode's console
sign-in, the user's Go subscription) while signed in, and any number of **servers**
(`ServerAccount`: a provider preset or any OpenAI-compatible base URL, with a pasted key). "Add Account" opens a sheet:
Sign In (ChatGPT, OpenRouter, OpenCode Go, each hidden once signed in) and API Key (OpenAI, Anthropic, OpenCode Go, Groq, DeepSeek, Ollama,
LM Studio, Other Server). A server is added only after its models list with the key, so a wrong URL or key fails
there, not in a chat. Tapping an account shows who is signed in or the server's URL and key (saved when a field is
left), with Sign Out or Remove Account behind a centered confirmation; its models leave the model menu, and the chosen
model with them if it was on it. Chats on its models go to the model new chats use.
Claude subscription sign-in is deliberately absent: Anthropic's terms (Feb 2026) limit Free/Pro/Max OAuth tokens to
Claude Code and Claude.ai, so Claude is reached through OpenRouter or the Custom account's Anthropic preset with an
API key.

- **Anthropic preset:** Custom → Server → Anthropic uses swift pi's Claude Messages provider (`anthropic-messages`,
  `https://api.anthropic.com/v1`), not Anthropic's OpenAI-compatible endpoint, which Anthropic describes as for
  testing and which has no prompt caching or returned thinking. The key goes in `x-api-key`; `GET /models` sends
  it there too, with `anthropic-version`, instead of a bearer token. The keyboard and titles default to
  `claude-haiku-5-5`. Swift pi never sends `temperature` on this API (version `2026-10-21` rejects it), so the
  title generator's temperature is dropped there.
- **OpenCode Go sign-in** (`ModelAccount.openCodeGo`, `OpenCodeAuth` in `OAuth.swift`): the console's OAuth device
  flow, as OpenCode (`packages/core/src/plugin/provider/opencode.ts`, client `opencode-cli`) and OpenClaw
  (`extensions/opencode-go/console-oauth.ts`, client `openclaw`) use it; OpenCode's docs describe only keys. `POST
  https://opencode.ai/console/auth/device/code` with `client_id: stupid-agent` and `supports_org_scope: true` (the user
  picks the workspace) returns a code and the console's approval page. The page opens in the web sign-in sheet
  (`BrowserSignIn.run(url:until:)`) while the app polls `/console/auth/device/token` (device-code grant, JSON bodies,
  `authorization_pending`, `slow_down` adds 5 s, `access_denied`, `expired_token`), and the sheet closes when the
  tokens come; closing the sheet stops the polling. The code shows on the Sign In screen to check against the page's.
  The access token is the bearer for Go's inference API, as in OpenClaw; `OpenCodeTokens` are kept in the Keychain as
  `openCodeTokens` and `Credentials` refreshes them (refresh-token grant, serialized) five minutes before expiry,
  dropping them when the refresh is refused. Sign Out forgets them (no revoke endpoint is known). The console accepts
  any client id but shows an unregistered one as "Unknown app" on its approval page. Not yet verified end to end: the
  approval page opened in the simulator's sheet with the code, but no approval was completed, so the token's use on
  Go's inference API from the app rests on OpenClaw doing the same. The key preset below stays as a fallback and for
  service account keys.
- **OpenCode Go preset:** an OpenCode Go subscription with a personal or service account API key from OpenCode's
  console. The signed-in account shares everything below through `ModelSettings.preset(of:)`. Base URL `https://opencode.ai/inference/go/openai/v1`: Go
  serves every chat model on its Chat Completions endpoint and translates for models that speak Responses, Messages or
  Gemini, so one API covers the list (`reasoning_effort` is accepted; replies stream `reasoning_content`). Go refuses
  a request without `x-opencode-session` (`MissingSessionID`) and asks clients to name themselves, so
  `ModelSettings.requestHeaders(conversation:)` sends `x-opencode-session: ses_<conversation id>` (stable per
  conversation, which Go uses for routing and prompt caching; titles, compaction and action review share the
  conversation's) and `User-Agent: stupid-agent/<version>`; the keyboard and Action Button send a new id per request.
  Its model list also has embedding and decision models (`type` other than `chat`) and free models only OpenCode may
  use (`go.monthly_usage` null, 403 elsewhere); those are left out. Abilities come from the list: `capabilities.
  reasoning.supported`, `modalities.input` (an `image/*` entry) and `limit.context`. The fast model is
  `deepseek-v4.1-flash`.
  Verified on an iOS 27 simulator (2026-12-18): the account added with a real key, the list showed the subscription's
  models with their abilities, and `glm-5.3` listed the workspace with tools and thinking; the title came from the
  fast model.

- **Sign-in transport:** both flows open the provider's page in an `ASWebAuthenticationSession` sheet (Safari's
  cookies, so a user already signed in only approves) and take the redirect on a one-shot `NWListener` on the
  loopback interface (`BrowserSignIn.swift`). Sign in with ChatGPT requires an HTTP loopback redirect on
  `127.0.0.1` and documents nothing for iOS; OpenRouter documents `localhost` callbacks, and `localhost` may resolve
  to either address, so its listener binds `127.0.0.1` and `::1`. The app stays in the foreground while the sheet is
  up, so the listener can answer. When the callback arrives the sheet is cancelled. Ports start at 1455 (ChatGPT)
  and 3000 (OpenRouter) and move up to nine higher if taken; only the port may change between ChatGPT sign-ins.
  The callback's `state` is checked before anything else; a mismatch shows an error on the sign-in screen.
- **Sign in with ChatGPT** (developers.openai.com/siwc, open-source/local-app flow): PKCE + OIDC public client.
  The first sign-in registers with `client_id=dynamic_agent_client`, `agent_name_hint=stupid agent` and this
  install's `ext_agent_host_id` (`urn:uuid:…`, made once and kept in shared defaults); the callback issues the
  install's own client id (`oaiapp_…`), which is kept across sign-outs and used for later sign-ins and refreshes.
  The ID token's issuer, audience and nonce are checked but not its signature (it comes straight from the token
  endpoint over TLS and only the email is shown). Access tokens last an hour; `Credentials` refreshes them five
  minutes before expiry, serialized per process and re-reading the Keychain first, since the keyboard extension
  shares the tokens and refresh tokens rotate. Refresh errors that end the session (`invalid_grant`,
  `refresh_token_reused`, …) say to sign in again, and this device ignores those tokens from then on (see "iCloud
  sync"). Sign-out revokes the refresh token first.
  Requests go to `https://api.openai.com/v1/responses` through swift pi's Responses provider; `temperature` and
  `max_output_tokens` are dropped on this account (the preview rejects them; the title generator and keyboard set
  them). Models come from `GET /v1/models`, keeping `visibility == "list"` by `slug`; the first is chosen when none
  is. The docs scope plan usage to open-source and locally hosted apps; a paid or closed distribution needs
  OpenAI's interest form.
- **OpenRouter OAuth:** PKCE (S256) with `state` and `key_label=stupid agent`; the code is exchanged at
  `/api/v1/auth/keys` for a key stored under its own Keychain account (`openRouterKey`). Requests use Chat
  Completions as before. Sign-out forgets the key; it stays valid until deleted at openrouter.ai/settings/keys,
  which the confirmation says. A new OpenRouter account starts on `openrouter/auto`.
- **Per-request credentials:** sessions and the keyboard no longer hold a key. `authorizing(credentials:account:)`
  wraps the stream function and sets each request's bearer from the account in the saved settings, read when the
  request starts, so a switch in Settings applies to open conversations. A missing credential ends the request with
  an error saying where to sign in.
- **The model's account:** `ModelSettings.account` is the account of the chosen model (`ModelAccount`: `.chatGPT`,
  `.openRouter` or `.server(id)`), so choosing a model on another account switches requests, the fast model and the
  keyboard to it. The fast model resets when the account changes, since it was set for the other one. The on-device
  model keeps the account.
- **Starting model:** signing in with no usable model chosen starts on OpenRouter's `openrouter/auto` or the first
  model on the ChatGPT plan. Servers list too many models to guess; the chat list then offers "Choose a Model".
- **Saved before accounts were a list:** `ModelSettings.init(from:)` reads the old shape: `preset`/`baseURL` become
  one server with id `custom` (only when the custom account was used, so a signed-in user doesn't get a server made
  from the default preset), whose key stays under `apiKey`; `recentModelIds` and `otherAccountModels` become
  `recentModels` on their accounts. `otherAccountModels` was a dictionary keyed by an enum, which JSONEncoder writes
  as a flat `[key, value, …]` array, so both shapes decode. New settings encode only the new keys.

## Choosing the model

- **Where:** a brain button at the top right of a chat (`ModelMenu` in `AgentChatView.swift`, a SwiftUI `Menu` in
  the navigation bar; it used to be chatkit's composer menu). The menu is headed by the model id and lists the recent
  models across accounts (`ModelSettings.recentModels`, up to six, each with its account and the full id), the
  downloaded on-device model, "Choose Model…" and, when the model thinks, a Thinking submenu (Off, Minimal, Low,
  Medium, High; Medium by default). The chosen model has a text "✓" after its name, in both model menus: a menu puts
  a label's image before the title and drops images inside it. Settings has no Model section.
- **Per chat:** a chat keeps its model and thinking level (`Conversation.model`, a `ChatModel`, saved with the
  conversation), so switching in one leaves every other chat alone. The choice is also saved in the app's
  `ModelSettings`, which new chats and the Action Button start from. `AgentSession.settings` is the app's settings with
  the chat's model in place (`ModelSettings.applying`): other settings still reach every open chat, and the account and
  on-device routing of each request come from it too (`SessionSettings`). Subagents use their chat's model.
  - Chats saved before this have no model: they get the one chosen when the app was updated
    (`ModelSettings.olderChatsModel`), whatever is chosen later.
  - A chat whose account was removed goes to the model new chats use.
  - The fast model in Settings is for the account of the model chosen last; a chat on another account uses that
    account's default fast model.
  - **Verified** (2026-12-28) on an iOS 27.2 simulator with a mock server: with one chat switched to another model, the
    first chat's requests kept going to its own, and both kept theirs after a relaunch. The core tests cover chats from
    before the update; a removed account's chats moving over wasn't tried in the app.
- **Choose Model…** (`ModelPickerView`): every usable account's `GET /models`, loaded together and kept for the
  launch, in a section per account (the chosen model's first), searchable, with a brain and a photo icon on models
  that think or see images. Under the field, filter pills (This iPhone, then each account) narrow it to some sources:
  `FilterPillBar` and `FilterPill` in `FilterPills.swift`, copied from stupid social's Search (a tap selects one, a
  long press starts selecting several, the clear button ends it). Only listed models can be chosen: the "Use …" rows
  for a typed id are gone, so a server that lists no models has none to choose.
- **Detection, no toggles:** a model's `reasoning` and `acceptsImages` are set when it's chosen
  (`ListedModel` in `ModelCapabilities.swift`). The model list says first where it can: OpenRouter's
  `supported_parameters` (`reasoning`) and `architecture.input_modalities`, Anthropic's `capabilities.thinking` and
  `capabilities.image_input`, Codex-style `supported_reasoning_levels` and `input_modalities`. Where it doesn't
  (OpenAI, ChatGPT's list as far as known, Groq, DeepSeek, local servers), models.dev's catalog fills in (opencode's
  source): `reasoning` and `modalities.input`, by the account's provider key, else the same id or short name under any
  provider. A model nobody describes gets neither. `ModelCatalogStore` downloads `https://models.dev/api.json`
  (7 MB, about 700 KB gzipped) at most once a day, keeps the cut-down catalog (about 650 KB) in Caches, and uses the
  saved copy when a fetch fails; without one, choosing such a model fails with the error rather than guessing.
- **Kept up to date:** recent models store what was detected; choosing one from the menu applies that at once and
  detects again in the background, as does launch for the chosen model, so settings from before detection (set by
  hand) and changed models correct themselves. Those background failures are only logged, since the saved values
  still work.

## Settings

- **Shared with the keyboard:** `SettingsStore.shared()` keeps settings in the App Group's user defaults (`group.net.stupidtech.StupidAgent`) and the key in the Keychain with the App Group as its access group, so the keyboard reads both. `migrate()` runs at launch: settings, and the key, saved by earlier versions in standard defaults and the app's own Keychain group move over; the shared key is written before the old copy is deleted. A failed migration shows in Settings. The keyboard extension has the same App Group entitlement (`Keyboard.entitlements`) and capability in `stupid-app.yml`; the group must be associated with the extension's bundle ID in the Developer Portal before `signing setup`.
- `ModelSettings` is stored in user defaults. Secrets go in the Keychain (`net.stupidtech.StupidAgent`, after first unlock, synced): each server's key as `apiKey.<server id>` (the server migrated from before accounts were a list keeps `apiKey`), the OpenRouter key as `openRouterKey`, the ChatGPT tokens as JSON in `chatGPTTokens`.
- **Simulator exception:** stupid-app ad-hoc signs simulator builds without Keychain access, so Keychain writes fail with -34018 (`errSecMissingEntitlement`). In simulator builds (and in tests, through `secretsInDefaults`) secrets are stored in user defaults. Device builds only use the Keychain.
- **Save order:** the key is stored before the settings, so a failed key write changes nothing.
- **Keys:** OpenAI, Anthropic, OpenCode Go (when added with a key), OpenRouter, Groq and DeepSeek need one; Ollama, LM Studio and Custom don't.
- **OpenRouter:** requests carry `HTTP-Referer` and `X-Title` so OpenRouter shows the app's name.
- **Local servers:** ATS allows local networking (`NSAllowsLocalNetworking`), with a local network usage description, for models on a computer on the same network.
- **Saving:** changes save as they're made; the form has only Done. Toggles and pickers write through `AppModel.update`, which starts from the saved settings, so the form never holds a stale copy that would undo a model chosen in a chat or an account added in the sheet (it used to copy the settings once and save the whole copy). Text fields (a server's URL and key, the fast model) save when they're left (Return, focus moving away, Done, or the sheet being swiped away), so a half-typed URL or key never reaches the open conversations. With no chats, the chat list's empty state asks to add an account when none is usable, or to choose a model when none is chosen, with a button for each; with chats, a missing model is a "Choose a Model" row above them, and a missing account is only marked with a red dot (`AlertDot`) on the Settings button. Settings marks Add Account with the same dot while no account is usable (`AppModel.needsAccount`).

## iCloud sync

- **What syncs:** everything needed to use an account on another device, through iCloud Keychain (`kSecAttrSynchronizable`, no iCloud entitlement): server keys, the OpenRouter key, the ChatGPT and OpenCode tokens, the servers themselves (service `net.stupidtech.StupidAgent.servers`, one item per server id), connections with their tokens, the secrets in Settings → Secrets, and the SSH key. Signing out of or removing one does so on every device. Which chats on computers were read syncs through iCloud key-value storage (see "Read chats on other devices"). Not synced: the chosen model and other settings, conversations, the workspace, known SSH hosts, and what widget scripts put in the Keychain.
- **One item per server, connection and secret,** so changes on two devices don't overwrite each other. The servers in `ModelSettings` are the device's copy: `SettingsStore.save` writes only servers that changed against it, and `refreshServers` brings it up to date.
- **When:** at launch and whenever the app becomes active (`AppModel.refreshAccounts`); iOS doesn't tell an app about synced Keychain changes. Requests read their key or token each time.
- **From earlier builds:** items kept on this device only move to the synced ones at launch, written before the old copy goes. A synced item already there stays, except for the SSH key, where the device's old key wins: it's the one computers were given, while a synced one may have been made by a device that had none.
- **Read chats on other devices:** when the user read each chat on a computer syncs through iCloud key-value storage (`NSUbiquitousKeyValueStore`, key `readChats`, a JSON map of row id to date), so a reply read on the iPhone isn't unread on the iPad. `ReadChats.synced` gives only rows on connections, which every device lists; conversations on this device aren't on the others, and deleting one forgets its date here only. It takes the most recent 2000, about 250 KB of the 1 MB the store allows. Devices merge by taking the later date per chat (`ReadChats.merge`), so an earlier read never undoes a later one and nothing is ever marked unread by another device; each keeps its own `since`. The app merges at launch and on `didChangeExternallyNotification`, and writes its map back whenever it differs from the store's. This needs the `com.apple.developer.ubiquity-kvstore-identifier` entitlement (the `ICLOUD` capability in `stupid-app.yml`, iCloud enabled on the App ID). Simulator builds are signed ad hoc without it, so there the store does nothing and reads stay on the simulator.
- **Rotating refresh tokens:** two devices share one ChatGPT or OpenCode session, and a refresh on one ends the refresh token the other has until iCloud delivers the new one. A refused device first looks for newer tokens in the Keychain, then remembers the refused token (its hash, in user defaults) and shows as signed out. It doesn't delete the tokens, which would sign the other device out, and it's signed in again once newer ones arrive. If the provider ends the whole session on reuse, both have to sign in again.

## On a Mac

- `stupid-app run --mac` builds the iOS app and runs it on an Apple silicon Mac as an iPad app. The Mac's provisioning UDID (System Information, or `system_profiler SPHardwareDataType`) has to be in the development profiles: `stupid-app signing setup --kind development --udid <udid>`.
- AlarmKit doesn't work there (every call fails with `com.apple.AlarmKit.Alarm` error 3), so the app doesn't call it: setting an alarm tells the agent to offer a reminder instead.
- UIKit's search crashes the app there as it opens (its presentation asks for `UIScreen`'s bounds, which an iPhone app on a Mac doesn't have), so every search uses `searchField`: `.searchable` on the iPhone, a text field above the list on a Mac. The chat list's compose button moves to the top right there, as before iOS 26. A Mac window is regular width, so the chat list is a sidebar (see Conversation list).
- Synced Keychain items work there, in the App Group's and the app's own access group (checked 2026-12-30).

## The agent on a Mac (host)

- **What it is:** `Sources/StupidAgentHost`, a macOS executable (`stupid-agent-host`) that runs `AgentSession` without UI, for stupid projects to offer as "stupid agent" beside Claude Code and OpenCode. It uses the accounts, servers and secrets the iPhone syncs through iCloud Keychain, so a Mac needs no setup of its own beyond the signed build. Macs only: swift pi streams with `URLSession.bytes` and runs JavaScript in JavaScriptCore, which Linux and Windows don't have. stupid projects passes chat calls to it (`server/stupid_agent.go` there, from 2027-01-01), which installs it as `~/Applications/stupid agent host.app`: `scripts/build-host.sh ~/Applications`.
- **Signing:** synced Keychain items can only be read by a program signed with a provisioning profile that allows their access groups. The Mac App ID `net.stupidtech.StupidAgent.host` has App Groups with `group.net.stupidtech.StupidAgent`; its macOS development profile provisions the Mac. stupid-app only makes iOS and tvOS profiles, so the App ID and profile were made with the App Store Connect API, and the group was linked in the Developer Portal (the API can't link one; linking invalidates the ID's profiles, so the profile was made again). `Host.entitlements` lists the app's own Keychain group first, so items saved without a group (secrets, the SSH key, connections) land where the app keeps them, and the App Group for accounts and servers. `scripts/build-host.sh` builds the release executable, wraps it in `stupid agent host.app` with the profile and signs it with the profile's certificate.
- **Keychain on macOS:** synced items live in the data protection Keychain, which a Mac program has to ask for (`kSecUseDataProtectionKeychain`). `Keychain` asks for it when the process is signed with `keychain-access-groups`, so `swift test`, unsigned, keeps using the login Keychain.
- **Folders:** each chat works in a folder of its own, given when it starts (`Conversation.folder`, kept by forks and subagents): a project, or stupid projects' scratch folder. The file tools' relative paths and the shell start there. The agent's own files are in `~/.stupid-agent` (`AgentFiles.computerHome`), the same for every chat on the Mac and separate from the iPhone's: `AGENTS.md`, `memory/` and `skills/`, seeded as the app seeds them. The chat's workspace reaches them as an additional folder (swift pi's `Workspace.additionalRoots`), and the model names them `~/.stupid-agent/…` (`AgentFiles.computerPrefix`), with `~` the user's home. `AgentSession(computer:)` is what switches this on; on the iPhone the prefix is empty and everything reads as before (`theIPhonesPromptIsUnchanged` checks the text):
  - the prompt: `computerSystemPrompt` (the computer's name, the project, where its own files are) and the subagents' version
  - the instruction and memory index sections, the memory guidance and the skills section and tool use the prefix; the project's own `AGENTS.md` is a section too (`project-instructions`)
  - write review classifies a path by where it lands: in the agent's files by its place there (memory, instructions, skills), elsewhere as an ordinary project file. `WritePolicy` also reads paths with the prefix, for step labels.
  - the shell can't write outside the chat's folder, so agent files change only through write and edit
  - a later shared layer of memory and skills across devices would be another folder beside this one
- **Every agent's files:** `~/.agents` (`AgentFiles.sharedHome`, named `~/.agents/…`) is the folder every agent on the computer reads: `AGENTS.md`, instructions for all of them, and `skills/`, the Agent Skills standard's user-level folder that Codex, Cursor and others read. Other tools' files are often linked into it (on the development Mac, OpenCode's `AGENTS.md` and each of its skills). Both are read on a computer only, never the iPhone:
  - `~/.agents/AGENTS.md` is its own prompt section (`shared-instructions`), beside the agent's own instructions and the project's.
  - Its skills are listed after the agent's own. One whose name is taken, by a built-in or one of the agent's own, isn't loaded and is listed among the skills that didn't load, saying which has the name, not asking the agent to rename it: the folder is other tools' too. On a computer, a skill's note says to run its scripts with the shell by path (`run-skill` is the iPhone shell's).
  - The workspace only reaches a linked file when its target's folder is one of its roots, so the host adds `~/.agents` and the folders its links lead to (`AGENTS.md`, `skills/` and each skill in it) as additional folders, worked out when a chat is opened. A skill linked in later is seen by chats opened after that.
  - A write or edit landing in any of those folders is always reviewed, whether the model names it by `~/.agents/…` or by the link's target: it changes what every agent reads.
  - `check` shows whether `~/.agents/AGENTS.md` was found, the skills from both folders and the ones that didn't load.
- **Shell:** on a computer the shell tool (same name, so review checks every command as on the iPhone) is `computerShellTool`: `zsh -lc` in the chat's folder with the user's login environment, stdin closed, stdout and stderr together, the last 48 KB kept, the exit code noted, stopped (SIGTERM, then SIGKILL) at its timeout or on Stop. Commands with `{{secret:…}}` are refused: the iPhone's programs fill secrets in only for their hosts, and nothing here would. Processes a command leaves in the background aren't stopped with it.
- **Storage:** `~/Library/Application Support/stupid agent`: `Conversations/` and models.dev's catalog, out of the agent's reach. Settings, such as the model for new chats, are in the App Group's user defaults, shared with the iPad app on the same Mac. They are this Mac's: settings don't sync.
- **Protocol:** JSON lines on stdin and stdout. A request is `{id, method, params}` and its reply `{id, result}` or `{id, error}`. Events: `{event: "changed", session}` when a session's rows, request or error change (changes within 50 ms go out as one), and `{event: "sessions"}` when a run starts or ends or a chat is deleted. Methods, in the terms of stupid projects' chat API (`server/chat.go`), whose row, state and request shapes they return:
  - `sessions`: `[{id, title, preview, folder, updatedAt, status}]`, newest first
  - `messages {id, cursor?}`: `{entries, next}`, 60 rows before `cursor` (a row count), without the turn in progress
  - `state {id}`: `{status, entries, request, error, turn, context}`. The turn's rows are those after its user message; `turn` counts runs ended since launch.
  - `send {id?, text, folder?, model?, files?}`: `{id, entry}`, a new chat without `id`, which needs `folder`, an absolute path to a folder that exists. `files` are `[{path, name}]`, read and saved in the chat folder's `attachments/` as on the iPhone, images also going to the model when it takes them. While a run works, the message steers it, as in the app.
  - `stop {id}`, `answer {id, request, choice}` (`Allow` or `Deny`, for manual review), `delete {id}` (refused while working)
  - `models {id?}`: every account's models as `<account>/<model>` (such as `openRouter/openai/gpt-5-mini`), each with its short name, the full id as `detail` when that differs, and `reasoning` and `images` from the account's list or models.dev's catalog, as Choose Model… on the iPhone works them out; and the chat's or new chats' model as `current`. The lists are fetched when the host starts and kept for its life; a request waits at most 5 seconds for an account's list and leaves out one that's slower (its fetch goes on, and its list shows next time) or that failed in the last 5 minutes. Only the first request waits on a slow account. A server that doesn't answer used to hold every request up for its 20-second timeout. Choosing one with `send` also makes it the model for new chats, as in the app.
- `stupid-agent-host check` prints the computer's name, where the agent's files and chats are, the accounts it can use, the model for new chats and how many chats it has, never a key.
- The host exits when stdin closes, ending any run: stupid projects keeps it open.
- **Verified 2027-01-02 on a Mac:** `check` found `~/.agents/AGENTS.md` and 36 skills there, most linked from OpenCode's folder; a skill without front matter, one whose front matter names another folder, and `skill-creator` (the built-in's name) were listed as not loaded. Core tests cover the prompt section, loading linked skills, taken names and review of a change under `~/.agents`. Then through stupid projects' chat API: a chat answered from `~/.agents/AGENTS.md` (the package manager and web stack) and named skills from `~/.agents/skills`; with manual review, a write to `~/.agents/` came back as a request (Create File?, with the path and contents), Allow wrote the file and Deny blocked it, and the agent stopped.
- **Verified 2027-01-01 on a Mac:** `check` listed the iPhone's accounts and servers; through the protocol, a new chat on OpenRouter's gpt-5-mini answered, ran `ls` in the workspace and got a title, with its rows, state and events as above. Then with folders: a chat in a project saved its memory to `~/.stupid-agent/memory/` and read the project's `AGENTS.md`; another ran `git status` and `ls | wc -l` in its folder through automatic review. Manual review's requests and answers were tried on 2027-01-02 (see above).

## Connections (stupid projects)

- **What it is:** Settings → Connections (pushed in the Settings sheet; there's no button for it in the chat list) is a client for [stupid projects](https://github.com/stephancill/stupid-projects). Like its web app, it connects to several instances, lists their sessions and projects live, starts Claude Code or OpenCode chats, makes projects, stops sessions and wakes a sleeping computer. A session opens as a chat in this app: Settings closes and the chat opens over the chat list. The app's copy calls each instance a connection, not a computer, and so does the code (`ProjectsConnection`, `ConnectionsView`), except for what is stored (user defaults keys keep their names) and SSH, which reaches computers. Every link from Settings into Connections and on into a connection or project pushes a `ConnectionsRoute` value, with the destinations registered at the Settings stack's root (`connectionsDestinations`): an inline-destination link mixed with value links in one stack bounced pushes back and made Back skip a level. The Settings stack, not a pushed screen, follows the live state, since a pushed screen's onDisappear fires when another is pushed over it.
- **Connecting:** Add Connection takes any HTTPS address the phone can reach, over Tailscale, another VPN or a tunnel. `http://` is only accepted for single names, IP addresses and `.local`. For a single name such as `my-pc`, the app asks `http://my-pc:7447/api/auth` for the HTTPS address, which must start with that name. `<address>/#connect=stupidagent://connect` opens in an `ASWebAuthenticationSession`, where the user signs in (passkey or password) and approves, and the page redirects to `stupidagent://connect#token=…`. This needs stupid projects from 2026-12-10 or later.
- **Tokens:** each connection is one synced Keychain item (`ConnectionStore`, service `net.stupidtech.StupidAgent.connections`, account = its address) with its address, name, MAC, color and token, read without asking when the app starts and kept in memory. Until build 18 the tokens took Face ID or the passcode; that prompt was removed (2026-12-13). The trade-off: code the agent runs shares the app's Keychain, so it can read the tokens. The Face ID item (account `tokens`) is deleted at launch without being read. A read that fails shows in Connections, and adding or removing a connection then fails. The simulator keeps the items in user defaults (see Settings).
- **Live state:** `GET /events` streams while Connections or the chat list is on screen, or a chat pushed over the list, and the app is active. The list kept following while a chat is open because a new stream's first state takes the computer seconds (stupid projects sends its last state without `working`, then a refresh that runs `claude logs` per background session), so coming back from a chat left every row without its working ring and the chats re-sorted until it arrived. A connection's `work` is nil until the stream running now has sent a state, rather than showing what an earlier one said. A reachability check first (`/api/auth`, 8 seconds) makes an unreachable computer show as offline sooner; 40 seconds without a ping ends the stream, and it retries every 5. A 401 shows Sign In.
- **stupid agent on a computer:** a Mac with the host installed lists the agent `stupid` (`ProjectsAgent.stupid`, shown as "stupid agent") beside Claude Code and OpenCode. It works in projects (`worksInProjects`, everything but Hermes) and offers its models, and its chats can be deleted, not edited, forked or moved (`canRewind` is Claude Code's and OpenCode's). Older builds leave out sessions of agents they don't know, so the computer can list them first.
- **New Chat:** with a computer connected, the compose button opens a sheet to choose where to run the chat (this iPhone, or a computer), the agent, and for Claude Code, OpenCode and stupid agent the project: none (the computer's scratch folder), one of its projects, or a new one. Nothing is made on the computer until the first message: Start opens an empty chat, and sending starts the session on that message (and makes the folder). The New buttons in Connections open the same empty chat. Without computers the button starts a chat here at once. Needs stupid projects 0.6.0 or later. Start is the sheet's prominent button. The agent and project sit right below Run On, so they stay in view when a computer is chosen; Recents follows and lists the five projects worked in most recently across computers (`recentProjects`: each computer's projects by when they were last opened, and the projects of its loaded sessions by when they were last updated, merged per computer and path). Tapping one starts an empty chat in that project with the agent of its latest session when the computer still has it, else the computer's first coding agent; holding it offers each of the computer's coding agents. A computer that isn't live leaves its recents disabled. Holding the compose button (a `Menu` with a `primaryAction`, so a tap keeps the sheet) skips the sheet: it lists this iPhone and each computer, with a submenu of agents when a computer has more than one, and starts the chat with no project. Signed-out computers are left out; others are offered whatever their last status, since the list doesn't follow the computers' live state (only Connections and the New Chat sheet do). Without computers the menu is empty, so holding does what a tap does.
- **Sessions:** a project opens to its sessions, running or not, paged from `GET /api/sessions` (stupid projects 0.4.0 or later). Opening one opens its chat.
- **In the chat list:** every connected computer's sessions are merged with the conversations by date (`chatListItems`). Their titles read "project / title", with the project (or Hermes) in the secondary style; the color and VoiceOver say which computer. Gray avatars are this device's; a connection has its own color, with a computer badge (`ChatAvatar`), also in Connections and, without the badge, in its Hermes chats. The color comes from its address, skips ones taken, and is saved with the connection, so it never changes; with more than 8 connections colors repeat. Each computer pages separately; a computer with more to load holds back rows older than its last loaded one, so rows don't move as pages come in, and the last row loads the next pages. A search pages through everything. They load when the list comes on screen and on pull to refresh. Nothing about them is saved on the phone, and the `conversations` tool doesn't see them.
- **Claude Code:** its chats open here too, through the same screen and API as Hermes' (`RemoteChatAdapter`), including ones open in a terminal. Reading changes nothing. Sending to one that's open somewhere else closes it there and goes on here, since two programs writing to one session lose messages. When Claude is busy there, stupid projects from 2027-01-01 on keeps the message on the computer until Claude is done there, then moves the chat and sends it; older ones answer 428 and the app asks first (`NeedsConsent`).
  - Waiting messages come with the chat's state (`RemoteChatState.entries`, ids `wait-…`) after the stored rows, and stay on screen while the state lists them: reading the stored messages after a change deletes only live rows the state no longer has. `RemoteChatState.elsewhere` is set while another program on the computer has the chat open.
  - Chat info: tapping the title of a Claude Code chat (not an agent's) pushes `RemoteChatInfoView`: whether the chat is open elsewhere on the computer and whether Claude is working there, and Move Here, which confirms with a centered alert and calls `POST /api/chats/claude/move` (`ProjectsClient.moveChat`) to close it there and send what's waiting. Stop with no turn here takes the waiting messages back. Permission requests and Claude's questions are alerts. While a chat runs here it isn't on claude.ai.
- **Agents Claude Code starts:** while any work, the chat's title says how many, and a button beside it shows a spinner with the count (a people symbol once all are done). It opens a list, working ones first. One opens as a chat of its own that can only be read, with Claude's messages to it as the user's, its steps and its report. The step that started it opens it too, through a `stupidagent://subagent` link that the chat list turns into a route. The state stream carries the list (`agents`), so it needs a stupid projects that sends it; older ones show nothing. Stopping or messaging one from here isn't possible.
- **OpenCode:** the same again. One service on the computer runs every OpenCode session, so a chat also shows what happens in it elsewhere, live.
- **Images:** pictures an agent looks at come as files on a message of its own without text, and show inline (so do files Hermes sends). Needs stupid projects 0.6.0 or later.
- **Hermes:** a computer whose stupid projects reports Hermes (`host.agents`) has its conversations in the chat list and offers new ones (New Chat, or Connections). They open in the app's own chat screen through `RemoteChatAdapter`, which uses the agent-neutral `/api/chats/<agent>/…` API: pages of messages, sending (a message sent while the agent works waits for it: Claude Code takes it in after its current tool call, Hermes once its turn ends), stop, answering a permission request, and a stream of the turn in progress. The turn's rows come with the stream and are swapped for the stored messages when it ends. The text the agent is writing isn't shown as it grows: the agent shows as typing, and the text appears whole once a later row follows it, the agent waits for an answer or the turn ends (`RemoteChatState.writtenEntries`). Messages are kept in a temporary chatkit store per opening, so none stay on the phone. Photos and files are uploaded to the computer first (25 MB each) and named in the message; those in older messages are fetched when shown, into the same temporary folder, and one that fails shows as not available.
- **Choosing the model:** Claude Code, OpenCode and stupid agent chats have a brain at the top right, as chats here do (`RemoteModelMenu`). It lists the agent's models from `GET /api/chats/<agent>/models` with the chat's checked; with more than 20 (OpenCode lists hundreds) it lists the ones last chosen for that agent on that computer (5, in user defaults) and the chat's, and "Choose Model…" opens a searchable list by provider, with a filter pill per provider when there are several, and rows drawn by the same view as Choose Model… here (`ModelRowLabel`): the thinking and image icons show where the computer says what a model supports (`reasoning`, `images`, which stupid agent sends and Claude Code and OpenCode don't). The menu's items don't change while it's open: a list that arrives meanwhile shows the next time it's opened. A choice goes with each message after it (`model` on `POST messages`), so the chat works with it from the next message on; until one is chosen nothing is sent and the computer keeps the session's model (Claude Code's last one, OpenCode's own). A failed load shows the error in the menu with Try Again. Hermes and agents' own chats have no menu. Needs stupid projects from 2026-12-12 or later; older ones show the error.
- **Context:** in Claude Code chats that brain has the context ring and "Context: 54K of 200K" in its menu, as chats here do, but above the models, since Claude Code's are more than fit on screen. The figures are `context` (`used`, `window`) in the chat's state (`RemoteChatContext`): the computer reads them from the session's transcript and Claude Code itself. Without a window (until the computer has read it, or when it can't) the menu shows only what's used and there's no ring; OpenCode chats and older stupid projects send neither, and nothing shows. Needs stupid projects from 2026-12-28 or later.
- **Chat header:** the chat's avatar (the connection's color) is beside the title, which says which computer, so the subtitle no longer names it. A new chat is titled with its project ("New chat" without one) with the agent under it; a chat with a title of its own has its project and agent under it ("stupid-agent · Claude Code"). Chats on this device show their gray avatar there too.
- **Wake:** sent through every other online computer, since one of them has to be on the sleeping one's network.
- **The agent's part:** the agent here works with these chats through `chats` (see Other chats).

## Other chats

- **What:** the `chats` tool (`ChatTools.swift`) lets the agent start and work with the user's other chats, the ones in the chat list: those with this agent on the iPhone (`LocalChats.swift`) and those with Claude Code, OpenCode and Hermes on connections (`ConnectionChats.swift`). It replaced `computers` (build 28), which only did connections; steps and results of that tool in older conversations still read, and still count as untrusted. `subagent` stays for help with the chat's own task, and `conversations` for what was said in earlier ones.
- **Ids** say where a chat is: `iphone/<conversation id>` or `<address>/<agent>/<session id>`, so only `list`, `start` and `models` take a `connection`. A bare conversation id, as `conversations` lists them, works too.
- **Actions:**
  - `list`: this iPhone and every connection, asked at once, with the latest 5 chats of each and which work or wait; a connection that doesn't answer is listed as offline. With `connection` (a name, an address or iPhone), pages of its chats and its projects. Archived chats on the iPhone stay out.
  - `read`: a page of messages (only what was said, on the iPhone) and what the chat is doing now.
  - `start`: on this iPhone with the model new chats use, unless `connection` is passed, which takes an `agent`, `project` or `new_project` (Hermes takes neither) and a `model`.
  - `send`: to a chat that works, it's read between steps. A 428 from a connection (busy elsewhere) tells the agent to ask the user and send again with `take_over`.
  - `wait`: for one chat, or with `ids` for the first of several to finish.
  - `stop`; `answer` (a permission request) and `models`, for connections only.
  - `start`, `send` and `answer` wait for the turn by default (`timeout`, 300 seconds, at most 1800) and return the reply. If waiting fails after the message went, the result says so rather than fail, so it isn't sent twice.
- **Files:** `start` and `send` take `files`, workspace paths (at most 20). A chat on the iPhone shares the workspace, so it gets the paths in its message's `<attached_files>` block ("Files that agent sent"), and images go to its model too when the model takes them; `read` shows them after the text as `(files: …)`. A chat on a connection gets copies: each file is uploaded (`POST /api/chats/<agent>/upload`, up to 25 MB) and its id sent with the message, as the chat screen sends the user's files. A connection chat's messages list their files with ids, `name [id]`, and `save_file` (`id` and `file`) downloads one into `attachments/`, numbered when the name is taken. Claude Code, OpenCode and Hermes attach files to their replies with `MEDIA:<absolute path>` lines (stupid projects from 2026-12-31 for the first two).
- **A message from another chat** on the iPhone starts with a `<message_from_chat>` block (`ChatSender`) that names the chat and says the user didn't write it. The chat shows "From the chat “…”" above it. Chats on connections get an ordinary message: their API has no place for a sender.
- **Review:** `start`, `send`, `answer` and `stop` go to action review; lookups don't. A chat another one messaged has its own actions reviewed as always, and for that run the reviewer first reads the transcript of the chat that asked, where the user's request is. The message itself reads as `other_chat`, never as `user`, so it gives no permission. That transcript is only in memory: after a relaunch the user has to ask in the chat itself. A chat messaged by another counts as having read untrusted content.
- **What a chat asks** the user (manual review) only the user can answer. `wait` returns at once with what it asks, so the agent can tell the user to open that chat, since the sheet shows only there.
- **No loops:** while the last message in a chat is another chat's, its agent can list, read and wait but not start, message, answer or stop, here or on connections. A chat can't message itself, and waiting for a chat that waits for this one, itself or through others, returns at once.
- **Who has it:** the main agent. Subagents and the on-device model's small set don't.
- **Left out on purpose:** deleting and archiving, which the user does from the chat list, and choosing the model of a chat on the iPhone.
- **Verified:** core tests (`LocalChatsTests`, `ConnectionChatsTests`) with scripted providers and a mocked instance: every action, who a message is from in the transcript, what the reviewer reads, the loop rules and manual review. On an iOS 27 simulator with a scripted model server, a chat started another, which showed who its message was from, and got its reply. Not yet tried with a real model or a real stupid projects instance; `ConnectionChatsLiveTests` is there for the first (`CHATS_LIVE=1`, `OPENROUTER_API_KEY` and `CHATS_LIVE_URL`).

## Conversation list

- **Empty states**, following the HIG's Writing guidance (say what's missing, the next step, and a button for it
  where there is one): a screen with nothing in it shows `ContentUnavailableView` (Chats, with New Chat or the
  account or model step; Views; Widgets; the voice request log; a project's sessions), and an empty section in a
  screen that has other content keeps a gray row saying how it fills (Memory's memories, SSH's known computers,
  a computer's running sessions). A new chat has no empty state.

- **Working chats:** while an agent works in a chat, its row shows what it's doing (the latest step or words, else "Working…") instead of the last message, glimmering like a running step in the chat, and an arc in the avatar's color turns around its avatar (`ChatAvatar(isWorking:)`, a still ring with Reduce Motion); one waiting on the user says "Needs your reply". For chats on this device that's `AgentSession.work`; for a computer's sessions, the `working` list in its live state, which needs stupid projects from 2026-12-11 or later (older ones show no work). A session starting or ending a turn reloads that computer's newest sessions.
- **Order:** newest first, but a chat whose agent is working keeps its place (`ChatListOrder`), whatever is said meanwhile, until the agent finishes or waits for the user; then it moves up. It first takes one new date, from the message that started the work: a computer reports a session working before the refreshed session list brings that message's date, so a chat placed when the work started would stay below where the message puts it. A computer's sessions also hold still until its live state arrives, since until then the app doesn't know which are working. A chat seen for the first time is placed by its date. Places aren't kept between launches. When the app leaves the foreground it stops following the computers, and their last state no longer counts as current, so coming back holds their chats still until a new state arrives instead of sorting by an out-of-date one. Opening a chat keeps following them. Rows that move, arrive or leave animate into place.
- **Rows:** laid out like Messages: a gray avatar with the brain, the title (semibold) with the time and a chevron (the navigation link's own chevron is hidden), and two lines of the last message, kept even before there is one (an empty string would take no lines and the row would grow when text arrives). The time reads as Messages shows it: the time today, "Yesterday", the weekday within a week, else the date. The list is plain, with separators starting at the text and none above the first row.
- **Unread:** a chat that changed since the user last had it open (an agent's reply after they left, a message sent on the computer, a chat an agent started with the chats tool) shows a dot in the tint color, centered on its avatar in a gutter every row keeps for it (so avatars line up), as in Messages. The gutter takes most of the list's leading inset (`ConversationRow.insets`), so the avatar starts 20 points in and the time ends 20 points from the other side, and an open chat's highlight beside the list has the same room on both sides. The dot is hidden while its agent works, which the row already shows. The date it was read is kept per row id in user defaults (`ReadChats`), and for chats on computers synced to the user's other devices (see "iCloud sync"): the open chat is marked read when it opens, as it changes (so a reply beside the list on an iPad isn't marked) and as it's left, at the later of now and its own date, so a reply whose date only arrives with the computer's next session list, after the user left, still counts as read, and a computer's clock ahead of the iPhone's doesn't leave it unread. A new chat on a computer is marked read by its session id once its first message starts it. Chats last changed before the first launch that kept these count as read, so existing chats don't all arrive unread. Deleting a chat here forgets its date.
- **Active:** chats whose agent is working or waiting for the user (what the live state says, not the "may be working" that holds a computer's chats still before it arrives) and unread chats are listed first under Active, the others under Other Chats, each in the list's order (`chatListSections`). Without any active chat there are no headers. A chat opened from Active stays there while it's open, though opening it read it, so a row doesn't move under the user's finger beside the list; it moves once another chat is opened or the list comes back. A search lists its matches without sections.
- **Swiping:** every chat swipes to Archive (first, so a full swipe archives) and, except OpenCode's, to Delete, which asks first. Deleting a computer's Claude Code or Hermes chat deletes it there for good (`POST /api/chats/<agent>/delete`, stupid projects from 2026-12-18 or later; an older one is asked to be updated). The computer refuses one that is working, or for Claude Code open in a terminal there, and the alert says so. OpenCode's API has no way to delete a session, so its chats can only be archived. Archived chats leave the list for Archived Chats at the bottom of Settings, where they swipe to Unarchive and tapping one closes Settings and opens it. A chat that changes after it was archived (a computer's session going on, a message sent) comes back to the list (`ArchivedChats`). Search still finds archived chats. Archiving is kept on this iPhone in user defaults, by row id, for computers' sessions too, so the computer still lists an archived session. Deleting a chat on this device forgets that it was archived.
- **No new chat on open:** a launch opens the chat list, and coming back keeps the screen the user left. It used to open a new chat at launch and after 10 minutes in the background, as the ChatGPT app does; that was removed (2026-12-12).
- **Search and compose:** as in Messages on iOS 26, the search field and the compose button share the bottom toolbar (`DefaultToolbarItem(kind: .search, placement: .bottomBar)` beside the button). Search matches titles and previews, not whole transcripts, and shows "No Results" when nothing matches. Before iOS 26 the field sits under the title and compose in the top bar.
- **iPad and Mac:** at regular width the list is a sidebar beside the open chat (`NavigationSplitView`, the sidebar 300–440 points wide); at compact width, on the iPhone and an iPad in a narrow Split View or Slide Over, it's the single stack it always was. Both read the same `path`: beside the list, its first route is the open chat and the rest are pushed over it in the detail column's own stack, which starts afresh when another chat opens. Rows there are buttons without the chevron, and the open chat's row has a rounded gray background, as in Messages on an iPad. The search field sits at the top of the sidebar with compose beside the title, instead of sharing the bottom bar, and the list follows the computers' live state the whole time it's on screen. Copy that names the device (New Chat's "This iPad", the on-device model, the Files app's "On My iPad") uses `deviceName`, which is "Mac" on a Mac, where the app otherwise reports the iPad's idiom; there Settings leaves out where the workspace is, since a Mac has no Files app. What the agent reads names the device the same way: the app sets `ThisDevice.name` (in StupidAgentCore) at launch, before the model is made, and the prompt, tool descriptions, the action reviewer's policy, chats-tool messages and the ios tool's "Run on …" label use it. The chats tool still keys local chats as `iphone/<id>`, so ids stay the same, and takes the device's name or "iPhone" as the local connection. The keyboard, the Action Button prompt and the Mac host keep "iPhone".
- **Previews:** `ConversationSummary.preview` is the agent's last reply (its Markdown rendered to plain text), else the user's last message, on one line, up to 200 characters. It's kept in `index.json`. Entries saved before previews get one from their conversation the first time the list reads them, and the index is rewritten.

## Chat screen

- The chat is stupid chatkit's (`ChatView` driven by `AdapterChatViewModel`, owned by `AgentChatScreen` so the title pill can take a tap), through `AgentChatAdapter`.
- **Mapping:** `chatEntries(...)` turns the transcript into entries, and the adapter maps them to `ChatMessage`s:
  - a user message is an own bubble
  - an agent response keeps its blocks' order: each text block is a Markdown bubble of its own, and the thinking and tool calls between texts are a run of steps (`ChatEntry.Kind.steps`, `ChatStep`), merged across responses when no text comes between them (a tool call, its result, then the next response's thinking). Ids hold while a response streams: a text is named by its block, a run of steps by its first block
  - a run of steps is one message holding one chatkit `.activity`, which the kit draws without a bubble. A run of one step is that step's row. A longer run is a group: collapsed it reads as `stepsSummary` ("Thought, read 2 files, ran code (1 failed)": kinds in the order they first appear, counted where a count reads naturally) with a warning if any step failed; while a step runs, the row shows that step, glimmering, instead. Opened, it lists the steps. Thinking reads "Thinking…" while it streams, then "Thought", opening to its text; a tool call is its title with a symbol per tool (`Read notes.md`, `· Stopped`, a warning when it failed), opening to its output; a shown view's row opens the view. `ls` of the workspace root reads "List", not "List ."
  - an error is a notice bubble from the agent with a Retry button (`ChatButtonPressing`); the kit draws system-sender notices as captions without buttons
  - "Stopped" is a system caption
- **Agent avatar:** the agent's messages carry an avatar URL (`AgentAvatar.url`): the brain in white on a gray gradient, as on the conversation rows, rendered once with `ImageRenderer` to a PNG in Caches and put in chatkit's `ImageCache` so it draws in the first frame. The typing row gets it from `typingUser(named:)` (chatkit 0.10.13's `ChatTyping`), so it shows from the first reply of a conversation, before any agent message is loaded.
- **Records (chatkit 0.10):** the kit draws chats from its own store of records, which adapters write and render. The session is the source of truth, so the adapter keeps the messages it last made (a catalog by id, with their positions) and writes a record (the message id, ordered by position, version 0 so it always replaces the stored copy) for each message that is new, changed or moved; `render` looks records up in the catalog, so messages that no longer exist (a streaming placeholder, a queued message the agent took in) aren't drawn although their records stay stored. `fetch` returns every message as one page. The first write after the kit sets `history`, and every `startFollowing`, stores all messages, since the kit skips the fetch when the store looks current and what the session added while the chat was closed isn't in it.
- **Updates:** the adapter is `ChatLiveUpdating`. It observes the session with `withObservationTracking`, writes the changed records and calls `onChange` (for busy, typing, the title and the model menu, which aren't in the records); there is no polling. The agent "types" between tool rounds, and the typing state clears a turn before the next response's message is published; before chatkit 0.10.10 the list dropped as the typing row went and slid back as the message came, at every round. Since 0.10.10 the kit holds the row a moment for the message and ignores typing that stops at once (the session reports typing for ~12 ms between a reply and the end of its run).
- **No text streaming:** here and in chats on computers (see Hermes under Connections), reply text isn't shown while the model writes it. A text block appears whole once the model moves past it (a later block, or the end of the response); `chatEntries` leaves out the streaming response's last block when it is text. Thinking and tool calls still appear as they start, glimmering while they run.
- **Sent message ids:** `send` returns the id the message shows under (`QueuedMessage.entryId`, `q-<uuid>`), and the entry keeps it after the agent takes the message in (`AgentSession.queuedIds`, by transcript position), so chatkit swaps its sending copy for the session's row in place rather than inserting a new one. Messages from earlier sessions use `u<index>-<timestamp>`.
- **Typing:** the agent appears as typing (`ChatTyping`) whenever it is running and no step row is in progress (`ChatEntry.hasStepInProgress`: thinking being written, a tool call being prepared or running), so typing stands in for text being written and never shows beside a glimmering row. It also ends as soon as the final reply (stop reason `stop`) is in the transcript, a moment before the run ends, so the reply and the end of typing reach chatkit in one update and the reply takes the typing row's place.
- **Attachments:** the adapter takes attachments (`acceptsAttachments`), so the composer's + offers the user's recent photos, the camera, the photo library and Files, and adopts `ChatAlbumSending` (stupid chatkit, added for this) so the composer's files arrive in one `ChatOutgoing` and the agent gets them in one message rather than one run per file. It also adopts `ChatVideoSending`, so the sheet, the photo library, the camera and drops offer videos too; a video is saved to `attachments/` as it is (QuickTime or MPEG-4, never transcoded) and the agent gets its path like any file, since the providers' chat APIs take no video input. `AgentSession.send(_:attachments:)` saves each file to the workspace's `attachments/` folder (`saveAttachments`: the file's name, numbered when taken, `photo 2.jpg`), so the agent's tools can read them, and names them in a text block of their own (`<attached_files>` … `</attached_files>`, one workspace path per line) after the user's text. JPEG, PNG, GIF and WebP images also go to the model as image content when the model accepts images (`settings.acceptsImages`); otherwise the agent only gets their paths. A file that can't be saved throws, so nothing is sent and the kit puts the files back in the composer. `SentMessage` reads a user message back into its text and paths: the chat shows the user's text with the files as embeds (an image inline, opening full screen, sized from its header; a `.mov`, `.mp4` or `.m4v` as a video showing its first frame and length, sized from its track and playing full screen (`AgentChatAdapter.VideoInfo`: the shape and length come from AVFoundation's asynchronous load, waited for once per file and cached, since the chat's messages are made synchronously; the remote chat's files show the same way); anything else as a file row with its size, opening in Quick Look), titles use the text or, for files alone, their names, and a queued message matches the transcript's copy by both.
- **Editing photos:** photos can be drawn on, cropped and rotated before they're sent. This is chatkit's (`ChatImageEditor`, since 0.10.28): tapping a picked photo in the attachment sheet or a staged one in the composer opens the editor, and Done puts the edited photo in its place. Pinching zooms while cropping (dragging inside the crop moves the photo) and while drawing (two fingers move around), since 0.10.29. An image in the chat, such as a screenshot a tool took or a photo the agent read, has Edit in its full-screen viewer while the composer has room; Attach adds the edited copy to the composer. Verified in a simulator against a local chatkit checkout: drawing on a picked photo before adding it, cropping and rotating a staged one, and annotating a sent photo from the viewer and attaching it.
- **Pasted files:** a copied file of any kind (a PDF from Mail, a file from Files) pastes into the composer as an attachment, and can be dropped on the chat. This is chatkit's, since 0.10.25; before, only images could be pasted. Verified in a simulator: a PDF, a text file and a CSV copied in Files, with the sent PDF identical to the original, and copied text still pasting as text.
- **Voice messages:** a message recorded in the composer is sent as text, here and in chats on computers. Both adapters adopt `ChatVoiceSending`: `VoiceTranscriber` runs the recording through `SFSpeechRecognizer` (on the device where the language allows, which has no length limit) and the text goes through the ordinary `send`, so the audio never reaches the agent. The kit shows the recording while that runs, then the text takes its place. The first one asks for speech recognition; without it, or when nothing was heard, the chat shows an error. A recording that can't be transcribed isn't kept. After a pause the on-device recognizer starts over and its final result holds only the last stretch, so `SpokenText` joins the stretches (the results with `speechRecognitionMetadata`). Verified with recorded speech on a Mac (pauses of 3 to 4 seconds, and 88 seconds without one) and the recording, permission and sending in a simulator; a computer's chat hasn't been tried.
- **Focus:** a new chat opens with the composer focused and the keyboard up. This is chatkit's: since 0.10.16 (which also added `ChatAlbumSending`), any chat with no messages focuses its composer once it's on screen and connected.
- **Long messages:** scrolling through a message many screens tall used to leave the chat blank and then jump to the top as the rows above it came back. The list's content size shrank before its offset moved, and a scroll view under the finger pulls its offset into the new size at once. Fixed in chatkit 0.10.21.
- **Microphone:** the composer's microphone used to draw past the input's right edge as it swapped with the send or stop button. Fixed in chatkit 0.10.24: the pill clips its contents and the microphone fades.
- **Title pill:** a long chat title sometimes grew its pill to the title's full width, under the model menu, a few seconds after the chat was on screen. The navigation bar sometimes measures its principal item with no width proposed and keeps that answer. Fixed in chatkit 0.10.27: the pill remembers the width the bar last held it to and answers within it. Verified in a simulator with logged layout passes (the late open-width pass now places the pill at the bar's width, not the title's).
- **Sending:** `send` hands the text and files to the session. The session shows the message as sending (`queued`) until the agent takes it in: at once for a new prompt, after the current tool calls for one that steers a run. A message sent after the agent last checked for steering starts the next run when the current one ends.
- **Send Now:** holding a message that waits for the agent offers Send Now (chatkit's `ChatMessageActing`, `AgentSession.sendNow`). It stops the run as Stop does, moves the message to the front of the queue and starts a run with it; other waiting messages follow it in the same run. Queued messages keep their whole prompt (`QueuedMessage.prompt`), and the agent's own queue is cleared as a run is stopped and filled again from `queued` for the next one: a run stopped during a tool call used to take a waiting message in and end without answering it, also with Stop. A tool that ignores cancellation still finishes first.
- **Edit and Fork:** holding a sent message offers both, here and in Claude Code and OpenCode chats on computers (not Hermes', nor an agent's chat), and not on messages other chats' agents sent. Both put the text in the composer, and nothing changes until it's sent; the message's files and images stay with it.
  - Edit (`AgentSession.edit`) cuts the transcript at the message, queued messages included, and sends the new text there; unchanged text is sent again too. A run in progress is stopped first. What tools did in the dropped part, such as file changes, isn't undone, and agents started there stay in the Agents list. `rewinds` tells the adapter to delete the dropped messages' records and store the transcript as a whole page.
  - Fork (`AgentSession.fork`, chatkit's `ChatForking`) copies the transcript up to the message, with the model and the agents started by then, into a new conversation, which sends the new text and opens over the first one. The original isn't touched and keeps working. The fork is titled "Fork of …", or after its message when nothing comes before it.
  - On a computer (`RemoteChatAdapter`, chatkit's `ChatEditing` and `ChatForking`), only messages the computer has saved can be edited or forked, not those of the turn in progress or waiting. Edit and fork send the text and the message's files with `ProjectsClient.editChat`/`forkChat` (`POST /api/chats/<agent>/edit` and `/fork`, stupid projects from 2027-01-01; older ones answer "Not found", shown as asking for an update). An edit that has to move a chat busy elsewhere asks first, as sending used to. After an edit the adapter deletes the message's record and every later one and adds the computer's new row; the stored messages follow once the turn ends. A fork opens as a new chat titled "Fork of …" over the first one. What the computer does is in stupid projects' implementation notes.
  - Checked 2027-01-01 against stupid projects' API with real Claude Code 2.1.358 and OpenCode 2.4.3 (edit, edit during a reply, fork, fork at the first message), and in the app on the iOS simulator with a Claude Code chat: Edit and Fork in the message menu, a fork opening as "Fork of …" and answering from the history before the message, and an edit replacing the message and everything after it. Also there: chat info while the chat was open and then working in a terminal, a message waiting on screen until the terminal's reply ended and then answered, and Move Here (with its confirmation) sending a waiting message at once.
- **Send Now from the composer:** holding the send button while the agent works offers Send Now (chatkit's `ChatSendActing`, from 0.10.37). It sends the message as a tap does, then calls `AgentSession.sendNow` on the id `send` returned: the same path as holding the waiting message and choosing Send Now. When the run has ended by then, `canSendNow` is false and the message just starts the next run. With the agent idle the button has no menu. Verified on the x86Sim simulator (iOS 27.2) with a mock server streaming a slow reply: the reply stopped and the held message went to the model at once.
- **Deleting a waiting message:** holding a message that waits for the agent also offers Delete (chatkit's `ChatDeleting`, which from 0.10.37 allows messages the adapter shows as sending; its confirmation says the message won't be sent). `AgentSession.deleteQueued` takes it out of `queued` and makes the agent's own queue again from what's left, or leaves that to the next run while one is being interrupted. The same messages as Send Now qualify (`canDeleteQueued`). Verified on the x86Sim simulator with the mock server: of two waiting messages the deleted one never reached the model, the other was answered after Stop.
- **Verified (Send Now, Edit, Fork)** on an iOS 27.2 simulator (x86Sim) with a mock server: Send Now on the second of two waiting messages during a reply, a fork, and an edit in the first chat after going back to it. The core tests ran there in a throwaway app. Needs chatkit 0.10.34 (0.10.37 for Send Now from the send button and Delete).
- **Stored messages stay current:** the app marks the device's chats as followed in chatkit's store (`setFollowed`). Otherwise closing any chat, such as a fork, marked the stored messages of the one under it as outdated, and its next message showed without those before it.
- **Model menu:** at the top right of the chat, not in the composer (see Choosing the model). The title's subtitle is still the model's short name.
- **Stop:** the adapter adopts chatkit's `ChatStoppable` (`isBusy` = `session.isRunning`, `stop()` = `session.stop()`), so while the agent works the composer's send button is a stop button until something is written, and a message can be sent meanwhile (see Sending); tapping stop stops the run, and messages still waiting are answered next. (`observe()` already tracks `isRunning`, so the change reaches the composer through `onChange`.)
- **Toolbar:** the screen adds alerts for file changes and failed sends.
- **Kit settings:** the kit's `ChatKit` launch settings (network icon, events) are left at their defaults.

- **Images the agent reads:** a `read` whose result has an image shows the file after the steps, as an agent message with no text (`ChatEntry.files`). Several in one response share a message. The chat shows the file as it is now, so one changed later shows its new contents.
- **Images tools return:** screenshots from `use_view` and `browser` (and any other tool's image except `read`'s) show after the steps the same way, in the same message as the response's `read` images (`ChatEntry.toolImages`, compared by id so updates don't hash the data). They exist only as base64 in the saved transcript, so the adapter writes each to `Caches/tool-images/<conversation>/<call id>-<position>.jpg` the first time it's shown and again if iOS has cleared the cache; deleting the conversation deletes its folder. Verified in a simulator with a saved conversation holding a view and a browser screenshot: both showed as an album, and again after the cache folder was deleted.
- **Chat info:** tapping the title pill (chatkit's `onTitleTap`) pushes `ChatInfoView` onto the chat's navigation stack: the views the chat made and its images. `ChatGallery` reads them from the chat's entries: views from successful `show_view` calls and writes or edits of `views/<name>.js`, listed only while still saved, each a row that pushes the view as in Settings → Views; images from the files users sent (image extensions only), images the agent read and images tools returned, newest first and each once, each with the id of the latest message that shows it. A workspace image that has since been deleted is left out; a tool's image comes from the same cache as the chat (`AgentChatAdapter.url(for:conversation:)`). Tapping an image goes back and, once the chat is on screen again, scrolls the chat to that message (chatkit's `jump(to:)`; every message is loaded, since `fetch` returns them all). The chat stays connected under it (chatkit's `keepsConnection`), and manual review still asks over it. The screen is a scroll view styled like a grouped list rather than a `List`: a list row's container shape clipped the grid's outer images to the row's large corner radius. Long-pressing the pill still searches the chat. Verified in a simulator with seeded chats: two sent photos and a view listed, a photo that went back and scrolled the chat up from its newest message, the back button and swiping back keeping the chat's place, and a chat with neither images nor views. Also the pushed views: a view with a timer, a slider and a screen of its own (back button, swiping back, a cancelled swipe, the slider not going back, the timer stopping when popped) and one that throws. Manual review over the pushed screen wasn't checked. Chats on computers have no info screen.

## Verified

- Settings → Memory on the same simulator: the list with an agent-saved memory, its editor, the delete confirmation, and the file and index line gone after deleting.
- On an iOS 27 simulator with OpenRouter (`openai/gpt-4o-mini`), built with stupid-app 0.0.34 (2026-11-28): `ios` runs (device name, iOS version, screen size, locale; approvals one after another for parallel calls before the setting defaulted off, then no prompts); the current location through the location permission prompt; a memory saved without approval and recalled in a new conversation; a tool saved to `tools/` after approval and called as its own tool in the same run; `ios_api` looking up `UIDevice`.

- `swift test`: core tests, including end-to-end sessions with a scripted provider and real file tools (write, and blocked actions).
- On an iOS 27 simulator against a local mock OpenAI-compatible server:
  - the settings flow, including loading and picking a model
  - the chatkit screen: a tool call (`ls`) and its answer
  - the file-change alert: a write after Allow, and a declined write shown as Failed
  - a failed request ("Could not connect to the server.") with Retry, retried after the server came back
- On an iOS simulator (2026-12-13), against a local chatkit checkout and a mock server: the attachment sheet showed a 4-second portrait MP4 in the photo library with its length (0:04), the composer showed its first frame with a play symbol, and sending it with text saved `attachments/portrait.mp4`, reached the server as the text and the `<attached_files>` block, and showed as a portrait video bubble with the frame and length that played full screen.
- On the x86Sim simulator on Linux (2026-11-30), built with `stupid-app run --simulator` against a local chatkit checkout and a mock server that lists a model with image input: New Chat opens with the composer focused (typing goes straight in); + opens the attachment sheet and its Files picker; a photo and a PDF sent together (through the adapter's `send`, as the kit hands an album over: the emulated Files picker couldn't browse to a file) were saved as `attachments/photo.jpg` and `attachments/report.pdf` (then `photo 2.jpg` and `report 2.pdf` the second time), reached the server as one user message with the text, the `<attached_files>` block and the JPEG as an image part, and showed as one bubble with the photo, the text and the PDF row, then the reply.
- On the same simulator against OpenRouter (`openrouter/free`): list, read and write with a real model, the file-change alert, and streamed reasoning.

## Releases

- **TestFlight:** `.github/workflows/testflight.yml` (manual run) uses stupid-app's `testflight` action: it builds on Ubuntu, asks stupid vault for a release session with the run's GitHub OIDC token, waits for a passkey approval in the vault app, then fetches the certificate and App Store profiles, bumps and commits the build number, archives (the vault signs each bundle) and uploads to internal TestFlight. No Apple keys are stored in GitHub.
- **Prerequisites:** an `apple-release` credential linked in the vault; a release policy for this repository, `.github/workflows/testflight.yml`, `main`, and the bundle ids `stupid-app.yml` ships, `net.stupidtech.StupidAgent` and `net.stupidtech.StupidAgent.widget` (add `net.stupidtech.StupidAgent.keyboard` if the keyboard extension comes back); an App Store Connect app record for the app (it exists: builds 3 to 9 were uploaded locally); and distribution profiles for those bundle ids, made with `stupid-app signing setup --kind distribution` (the action only fetches profiles). The policy also lists the embedded frameworks, which `stupid-app` signs as their own leaves under their `CFBundleIdentifier`s: `org.nativescript.NativeScript`, `org.nativescript.NativeScriptDefaultMetadata`, `org.nativescript.TKLiveSync` and `org.ggml.llama` (stupid vault's optional Embedded frameworks field; update the list when a framework is added or removed). The workflow runs one release at a time (`concurrency`). A run waits up to 5.5 hours for the approval (`approval-timeout-minutes: 330`), within the job's 6-hour limit (`timeout-minutes: 360`, GitHub's most for hosted runners); stupid vault keeps a release session's approval open for 6 hours. With the action's default 10 minutes, and the vault's earlier 10-minute expiry, two runs on 2026-11-30 expired before they were approved. Its first run (2026-11-30) built, was approved and fetched the certificate and both profiles, committed build 10, then the vault refused to sign `org.nativescript.NativeScript`: policies couldn't name frameworks before then. Build 10 never reached App Store Connect.
- **Local release:** with the distribution profiles on the Mac, `stupid-app release new-build`, `release bump --build-number N`, `release archive` and `release upload --wait` ship from there too. Build 3 (1.0.0, 2026-11-28, stupid-app 0.0.34) embeds NativeScript's three dynamic frameworks in the app beside the keyboard extension; it passed `codesign --verify --strict --deep`, App Store Connect processed it as `VALID`, and it went to internal TestFlight (`IN_BETA_TESTING`). The app is 34 MB, the IPA 11 MB.
- Build 4 (1.0.0, 2026-11-28, stupid-app 0.0.34) adds ChatGPT and OpenRouter sign-in and swift pi 0.4.0. Shipped locally the same way; App Store Connect processed it as `VALID` and it went to internal TestFlight (`IN_BETA_TESTING`).
- Build 5 (1.0.0, 2026-11-28) adds the Anthropic preset on swift pi 0.5.0's Claude Messages provider. Shipped locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 6 (1.0.0, 2026-11-29) adds the in-app browser, the on-device model (llama.framework embedded, built with dot product) and the Action Button's widget extension, and leaves the keyboard extension out. The widget's distribution profile was made for this build (`signing setup --kind distribution --bundle-id net.stupidtech.StupidAgent.widget`). Shipped locally: a 15.5 MB IPA, `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 7 (1.0.0, 2026-11-29) adds the minimized browser bar, settings that save as they change, the keyboard put away before the browser sheet opens, and stupid chatkit 0.10.9. Shipped locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 8 (1.0.0, 2026-11-29) moves to stupid chatkit 0.10.10, whose typing row no longer jumps the list at each tool round. Shipped locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 9 (1.0.0, 2026-11-29) moves to stupid chatkit 0.10.12: thinking and tool calls as plain rows between text bubbles, runs of steps grouped under a summary row, glimmer while a step runs, replies shown whole with typing while they're written, and the send animation no longer showing the sent message twice. Shipped locally: a 16 MB IPA, `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 22 (1.0.0, 2026-12-14) adds Home Screen widgets the agent writes (merged in from stupid widgets) and the new
  empty states. The widget extension's App Store profile was remade for its App Group. Shipped locally; `VALID` and in
  internal TestFlight (`IN_BETA_TESTING`).
- Build 23 (1.0.0, 2026-12-16) sends voice messages as text, takes pasted and dropped files (stupid chatkit 0.10.25),
  reviews the agent's actions with a model instead of asking, and shows replies in computers' chats whole. Shipped
  locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 24 (1.0.0, 2026-12-18) adds OpenCode Go accounts. Shipped locally; `VALID` and in internal TestFlight
  (`IN_BETA_TESTING`).
- Build 26 (1.0.0, 2026-12-18) swipes chats to archive or delete (a computer's Claude Code and Hermes chats too),
  filters Choose Model by account, and tries the agent's views out of the user's sight. Build 25 was taken in App
  Store Connect without being recorded here. Shipped locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 27 (1.0.0, 2026-12-18) moves computers into Settings as Connections, adds chat info from the title (the
  chat's views and images), drawing on, cropping, rotating and zooming photos before sending them, a ring around a
  busy chat's avatar, screenshots from tools shown inline, Stop ending a run while the model responds, keeping a turn
  when the app is closed mid-reply, and New Chat's agent and project right below Run On. Shipped locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 28 (1.0.0, 2026-12-23) adds browser tabs, kept per conversation and shown only in its chat, and lets the
  agent start and manage sessions on connected computers. Shipped by the TestFlight workflow, whose run is marked
  failed: the IPA uploaded, but the action stopped waiting for App Store Connect to process it after 10 minutes and
  exited with an error. The build finished processing afterwards and is in TestFlight.
- Build 31 (1.0.0, 2026-12-25) minimizes the browser to a floating icon with its tab count, which also removes the bar
  that could freeze the app, and moves to stupid chatkit 0.10.32, whose open step groups no longer hang the chat on each
  new step. Shipped by the TestFlight workflow; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 32 (1.0.0, 2026-12-25) shows what a browser script did and returned, and lets the agent use frames, keys, uploads
  and the clipboard in the browser, whose pages load again after a crash. Shipped by the TestFlight workflow; `VALID` and
  in internal TestFlight (`IN_BETA_TESTING`).
- Build 38 (1.0.0, 2026-12-27) is the first with Linux in the shell (the workflow's `linux` input). A secret works there
  only with `linux` among its hosts, which later builds don't need. Shipped by the TestFlight workflow; `VALID` and in
  internal TestFlight (`IN_BETA_TESTING`).
- Build 48 (1.0.0, 2026-12-31) syncs accounts, connections, secrets and the SSH key with iCloud Keychain, fixes search
  and alarms in the app on a Mac, and includes Linux in every build. Shipped locally; `VALID` and in internal TestFlight
  (`IN_BETA_TESTING`).
- Build 49 (1.0.0, 2026-12-31) lets the agent send files with its messages to other chats and save files from a computer
  chat's replies (Claude Code and OpenCode attach them with stupid projects 0.8.0). Shipped locally; `VALID` and in
  internal TestFlight (`IN_BETA_TESTING`).
- Build 50 (1.0.0, 2027-01-01) offers stupid agent on a Mac beside Claude Code and OpenCode, with stupid projects 0.9.0
  and the host installed there. Shipped locally from a clean worktree; `VALID` and `READY_FOR_BETA_TESTING` for
  internal testers.
- Build 51 (1.0.0, 2027-01-01) shows the chat list beside the open chat on an iPad and a Mac, names the iPad in copy
  that named the iPhone, and keeps following computers while a chat is open. Shipped locally from a clean worktree;
  `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 52 (1.0.0, 2027-01-02) lists a Mac's models without waiting on a server that doesn't answer (with the host
  from that day) and adds a filter pill per provider to Choose Model… in computer chats. Shipped locally from a clean
  worktree; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 53 (1.0.0, 2027-01-02) shows what a computer's models support in Choose Model… (thinking and images, with
  stupid projects 0.9.1), with the same rows as the list for chats here. Shipped locally from a clean worktree; `VALID`
  and in internal TestFlight (`IN_BETA_TESTING`).
- Build 54 (1.0.0, 2027-01-02) marks chats with something unread (a dot before the avatar, as in Messages) and lists
  working and unread chats first under Active. Shipped by the TestFlight workflow; `VALID` and in internal TestFlight
  (`IN_BETA_TESTING`).
- Build 55 (1.0.0, 2027-01-02) evens the chat rows' padding, caps message bubbles at 480 points (stupid chatkit
  0.10.38) and calls the device a Mac or an iPad where it is one, in the app and in what the agent reads. Shipped by
  the TestFlight workflow; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
- Build 56 (1.0.0, 2027-01-02) syncs which chats on computers were read across the user's devices through iCloud
  key-value storage, the app's first iCloud entitlement (iCloud was enabled on the App ID and the App Store and
  development profiles remade for it), and reads every agent's instructions and skills in `~/.agents` on a Mac.
  Shipped locally; `VALID` and in internal TestFlight (`IN_BETA_TESTING`).
