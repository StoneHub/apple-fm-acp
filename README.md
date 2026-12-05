# apple-fm-acp

An [Agent Client Protocol](https://agentclientprotocol.com) agent backed by Apple's on-device Foundation Model
(Apple Intelligence). An ACP client such as T3 Code or Xcode's coding assistant starts it as a child process and talks to it over
stdin/stdout, so the Mac's built-in model works as an offline, free assistant. No server, no background
process, no network, no account.

The design and the reasons for it are in [docs/PLAN.md](docs/PLAN.md).

## What it is good for

Short, read-only questions about the project you have open:

- "Where is `AppleFMClient` defined?"
- "How often does TailOps refresh Fleet health?"
- "Which script builds a release, according to the README?"

It is not a coding agent. It cannot edit files, run commands or reach the network (phase 2 and 3 in the plan).

## How a question is answered

The on-device model has an 8,192-token window and weak judgment: left alone it stops early and trusts the first
hit. So the loop lives in the harness, and the model is asked small, separate questions:

1. The harness looks the question up itself: declarations whose names match its words (camelCase split, a few
   synonyms, code ahead of docs), then lines that hold its rarer words. It opens the best-matching function or
   type whole and keeps it in the findings for the rest of the turn.
2. The model picks one step at a time (`search`, `read_file`, `list_dir`, or `answer`), at most 8 per question.
   Each is shown in the client as a tool call with its result.
3. Before a thin answer is accepted the harness opens the best hit, or the README and docs when nothing was found.
4. The model writes the answer from the collected findings, streamed.

Conversation turns can answer without opening project files. A small routing call uses the current message and recent turns, not repository contents. Short greetings and questions about the agent itself ("Hey?", "are you offline?", "what model are you?") skip
the search and get a plain reply with a few facts: which on-device model and tier, offline, context size, limits.
When a client sends several text blocks, long ones ahead of the last are its own context (Xcode's guidance) and
are dropped; T3's user-request wrapper is unpacked and its trailing runtime guidance is ignored.
Attached files become paths the tools can open. stderr logs each prompt's block kinds and sizes.

A file too large to show whole is read by chunked extraction: about 1,500 tokens at a time, each chunk in its
own tool-less model call that returns the lines relevant to the question. Every returned line is checked against
the file, so the digest holds only text that is really there.

| Tool | What it does | Limits |
| --- | --- | --- |
| `search` | Exact text, then ignoring case, then lines with the query's rarer words. Likely definitions first, tests last. | 20 hits; skips `.git`, `node_modules`, build folders, symlinks, binaries, files over 1 MB |
| `read_file` | From a line: numbered lines. Whole file: as is if it fits, otherwise a digest by chunked extraction. | About 1,200 tokens per result; 12 chunks per file |
| `list_dir` | Lists one folder. | 80 entries |

## Safety

- **Confined.** Paths are resolved with `realpath` and must stay inside the session's working directory,
  including through `..` and symlinks.
- **Secrets are refused by name** in both `read_file` and `search`: `.env` files, private keys (`*.pem`, `*.key`,
  `id_rsa`...), `.npmrc`, `.netrc`, anything under `.git`, `.ssh`, `.aws`, and data files named like
  `credentials`, `secrets` or `token`. A wrongly refused file costs one answer; that trade is intended.
- **Read-only.** No writes, no commands, no network.
- **Quiet logs.** stderr gets short diagnostics only: never prompts, replies, file contents, the working
  directory, or `session/new` params. `APPLE_FM_ACP_DEBUG=1` adds step names, token counts and full model errors.
- **Model limits become a plain reply**, not an error: context overflow, guardrail refusals, an unavailable model.

## Limits

- One small model: `SystemLanguageModel.default`, 8,192 tokens. Expect about 10 seconds per question.
- No bigger offline model: macOS picks the tier ("AFM 3 Core" or "AFM 3 Core Advanced") from the hardware, both
  8,192 tokens. Apple's 32K model runs on Private Cloud Compute (online, entitlement, daily quota), so it isn't used.
- A foreground chat can interrupt a large-file scan in another Apple FM ACP process on the same
  Mac. The scan keeps verified results from finished chunks and retries only the interrupted chunk
  after chat. This does not control inference started by other apps.
- Between questions it keeps recent turns verbatim up to a 2,400-token conversation budget. Those turns are saved
  per session in `~/Library/Application Support/apple-fm-acp/sessions` (owner-only, removed after 30 days unused;
  `APPLE_FM_ACP_STATE_DIR` moves it), so `session/load` or `session/resume` after a restart restores them.
- Text only. MCP servers passed by the client are ignored for now.
- It can still be wrong. When an answer names a file that appears in nothing it read, it says so.

## Requirements

macOS 27 on Apple silicon with Apple Intelligence turned on. Xcode 27 only if you build it yourself. No package
dependencies.

## Install

```sh
sh -c "$(curl -fsSL https://github.com/StoneHub/apple-fm-acp/releases/latest/download/install.sh)"
```

The same command updates. It downloads the binary from the latest GitHub release, checks its SHA-256 against the
release's `SHA256SUMS` (a check for a damaged download, not proof of origin) and puts it at
`~/.local/bin/apple-fm-acp`. The binary is ad-hoc signed, not Developer ID signed or notarized. To remove it,
delete that file and, for saved conversation turns, `~/Library/Application Support/apple-fm-acp`. Then add it to
[Xcode](#xcode-coding-assistant-setup) or [T3 Code](#t3-code-setup).

## Build, test, install from source

```sh
swift build -c release
swift test                              # framing, path confinement, secret refusal, search, chunker, ledger
python3 -I scripts/acp.py e2e           # real model: drives the binary as a fake ACP client, including conversation replay
python3 -I scripts/acp.py eval          # real model: 18 questions on local repositories, prints a score
scripts/mac-check.sh                    # all four above in one command

mkdir -p ~/.local/bin
cp .build/release/apple-fm-acp ~/.local/bin/apple-fm-acp
```

`scripts/release.sh` builds the release archive, `install.sh` and `SHA256SUMS` into `release/`. It publishes nothing.

Other handy commands:

```sh
python3 -I scripts/acp.py ask --cwd ~/some/project --verbose "Where is Foo defined?"
apple-fm-acp --availability                       # "available", or why the model cannot be used
apple-fm-acp --digest FILE "a question"           # show chunked extraction on one file
```

## Eval

`eval/questions.json` holds 18 questions (13 about the author's own repositories, 5 greetings or questions about the agent, three behind Xcode-style context) with a pattern each answer must
match, including two an earlier trial got wrong and two whose answer sits deep in a large file. Results on
2026-11-15, macOS 27.2, M5 Pro:

| Build | Score | Typical time per question |
| --- | --- | --- |
| First import (`69fc901`): the framework's own tool loop in one long-lived session | 4 of 12 | 2 s |
| This harness loop | 12 of 12 | 10 s |

The 12 are the questions the loop was tuned on, so read that score as "these now work", not as a general
accuracy figure. Two of the passes are loose: the extension-version answer is right but also quotes an older
version from another file, and one answer copies a line that the search had clipped.

On 2026-12-04, the consolidation build (`9798898`) passed 17 unit tests and all
26 protocol checks. The local question suite scored 17/18: the VS Code version
question returned the README's release command rather than the value in
`package.json`. Recheck that case with
`python3 -I scripts/acp.py eval --only vscode-version`; this uses the live
model. For the editor-buffer protocol sequence, `python3 -I scripts/acp.py e2e`
supplies a fake client: the buffer differs from disk, and secret and outside
paths must be refused before the client receives a read request.

The end-to-end check also replays a four-turn chat: name a demo Juniper, recall
it, correct it to Alder, and recall the correction. Each reply must use the
current name without a workspace tool call. Run `python3 -I scripts/acp.py e2e`
against the release build to reproduce it.

## Xcode coding assistant setup

1. Open **Xcode → Settings → Intelligence → Add an Agent**.
2. Set **Name** to `Apple Intelligence`, **Executable** to `/Users/<you>/.local/bin/apple-fm-acp` (use the full path; Xcode does not expand `~`), and leave **Interpreter**, **Arguments**, and **Environment Variables** empty.
3. Click **Add**, then pick **Apple Intelligence** in the coding assistant.

When a client advertises `clientCapabilities.fs.readTextFile: true` (as Xcode does), `read_file` asks the client for the buffer first so unsaved edits are included, after path confinement and secret-file refusal have passed.

## T3 Code setup

1. **Settings → Providers**, the "Apple Intelligence" provider (driver `acpRegistry`, source **Local**).
2. Set the executable to `/Users/<you>/.local/bin/apple-fm-acp`. Leave the arguments empty.
3. Start a thread with that provider in the project you want to ask about. The thread's project folder becomes
   the working directory the tools can read.

T3 watches its `settings.json`, so the path can also be edited there while T3 runs
(`providerInstances.<id>.config.commandPath`).

## Protocol notes

Checked against the ACP client bundled in T3 Code (Beta) 0.1.9.

- Transport: newline-delimited JSON-RPC 2.0 on stdin/stdout. The agent exits when stdin closes.
- `initialize`: T3 sends `protocolVersion: 2` together with the v1 fields and treats a reply without an `info`
  key as ACP v1. This agent answers `protocolVersion: 1` with `agentInfo`, `agentCapabilities`
  (`loadSession: true`, `sessionCapabilities.resume` and `.additionalDirectories`, no image/audio/embedded context, no MCP transports) and `authMethods: []`.
- T3 advertises `fs.readTextFile: false`, `fs.writeTextFile: false` and `terminal: false` to local ACP agents, so
  the agent reads files itself. When a client advertises `fs.readTextFile: true` (such as Xcode), `read_file`
  reads through `fs/read_text_file` after `Workspace` confinement and secret-file refusal pass, falling back to disk on error.
- `session/new`, `session/load` and `session/resume` take `cwd` and `additionalDirectories` (searchable as top-level `name/` folders, same confinement); `mcpServers` is ignored.
- `session/prompt` streams `session/update` notifications: `tool_call` (`in_progress`, kind `search` or `read`,
  `rawInput`), `tool_call_update` (progress titles, then `completed` or `failed` with text content and
  `locations`), and `agent_message_chunk`. The response carries `stopReason`: `end_turn`, or `cancelled` after
  `session/cancel`.
- Other methods return `-32601`.

## Layout

- `Sources/ACPCore`: no model dependency, unit tested. JSON-RPC framing, `Workspace` (confinement and secret
  refusal), `FileTools` (search, read, list), `Chunker` and `QuoteCheck`, `EvidenceLedger`, `Budget`.
- `Sources/apple-fm-acp`: `main.swift` (stdio loop and ACP methods), `Agent.swift` (the step loop, answer gate
  and budgeting), `Tools.swift` (the tool protocol, the three tools, chunked extraction), `Model.swift` (every
  FoundationModels call), `Transport.swift`.
- `scripts/acp.py`: the fake ACP client behind `ask`, `e2e` and `eval`.

Tools sit behind one protocol (`AgentTool`) with an access level: `readOnly` now, `needsPermission` for the
phase 2 edit and run tools (each call approved through `session/request_permission`), `external` for phase 3
MCP and web tools.

## Apple FM projects

Part of the [Apple FM developer tools](https://monroes.tech/work/apple-fm/) family:

- [Apple FM ACP](https://github.com/StoneHub/apple-fm-acp): this offline, read-only ACP agent for T3 Code and Xcode.
- [Apple FM Swift](https://github.com/StoneHub/apple-fm-swift): native on-device FoundationModels library and JSON helper.
- [Apple FM Terminal](https://github.com/StoneHub/apple-fm-terminal): request-only shell assistance with reviewed insertion and separate execution.
- [Apple FM VS Code](https://github.com/StoneHub/apple-fm-vscode): local inline suggestions, refactors and explicit image questions.
