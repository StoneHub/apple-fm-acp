# apple-fm-acp

An [Agent Client Protocol](https://agentclientprotocol.com) agent that wraps Apple's on-device Foundation Model
(Apple Intelligence). It speaks JSON-RPC over stdio, so an ACP client such as T3 Code can use the Mac's built-in
model as an offline, free assistant. No server, no network, no account.

## What it is good for

Short, single-step, read-only questions about the project you have open:

- "Which file defines `AppleFMClient`?"
- "Summarize `Sources/AppleFM/AppleFM.swift`."
- "Where is the retry limit set?"

The model can call three read-only tools, each confined to the session's working directory:

| Tool | What it does | Limits |
| --- | --- | --- |
| `grep` | Literal text search. Likely definitions are listed first, source before tests. | 20 matches; skips `.git`, `node_modules`, `.build`, `build`, `.swiftpm`, `DerivedData`, symlinks, binaries and files over 1 MB |
| `read_file` | Reads a line range with line numbers. | 120 lines and about 2,000 characters per call |
| `list_dir` | Lists one directory. | 80 entries |

Each call shows up in the client as a tool call with its result.

## Limits

- **One small model.** `SystemLanguageModel.default` is the only on-device model and its context window is 8,192
  tokens for the whole conversation: instructions, tool results, and replies. It answers a focused question
  well and loses the thread on multi-step work. It is not a coding agent.
- **Read-only.** It cannot edit files, run commands, or reach the network. Paths outside the working directory
  are refused, including through `..` and symlinks.
- **Budget per question:** 5 tool calls and about 6,000 characters of tool output. Prompts are cut at 6,000
  characters. Replies are capped at 1,200 tokens.
- **Context resets.** When the window is nearly full the agent starts a fresh model session seeded with a short
  recap of the last few turns and says so in the reply. Details older than the recap are gone.
- **No memory across restarts.** `session/load` is accepted so a client can reopen a thread, but the model
  starts empty and the first reply says so.
- **Text only.** Images and audio are not accepted. MCP servers passed by the client are ignored.
- **It can still be wrong.** The model sometimes answers without checking, or misreads a tool result.

## Requirements

macOS 27 on Apple silicon with Apple Intelligence turned on, and Xcode 27 (Swift 6) to build. No package
dependencies; nothing is downloaded.

## Build, test, install

```sh
swift build -c release
swift test                                   # JSON-RPC framing, path confinement, the file tools
python3 -I scripts/smoke.py                  # real model: initialize, session/new, one prompt

mkdir -p ~/.local/bin
cp .build/release/apple-fm-acp ~/.local/bin/apple-fm-acp
python3 -I scripts/smoke.py --bin ~/.local/bin/apple-fm-acp
```

`apple-fm-acp --availability` prints `available` or the reason the model cannot be used.
`scripts/smoke.py --help` lists options for other prompts, `session/cancel`, and `session/load`.

## T3 Code setup

1. Open **Settings → Providers** and pick the ACP Registry provider used for Apple Intelligence (driver
   `acpRegistry`, source **Local**).
2. Set the executable (command path) to `/Users/monroe/.local/bin/apple-fm-acp`.
3. Leave the arguments empty.
4. Refresh the provider. T3 starts the agent, runs `initialize` and a test `session/new`, and marks it ready.

Then start a thread with that provider in the project you want to ask about. The thread's project folder
becomes the working directory the tools can read.

If the provider shows an error, its message is the reason: Apple Intelligence turned off, the model still
downloading, or the working directory missing.

## Protocol notes

Shapes were matched to the `effect-acp` client bundled in T3 Code (Beta) 0.1.9.

- Transport: newline-delimited JSON-RPC 2.0 on stdin/stdout. Logs go to stderr only and never include prompts,
  replies, or file contents. `APPLE_FM_ACP_DEBUG=1` adds token counts and full model errors to stderr.
- `initialize`: T3 sends `protocolVersion: 2` together with the v1 fields and treats a reply without an `info`
  key as ACP v1. This agent answers `protocolVersion: 1` with `agentInfo`, `agentCapabilities`
  (`loadSession: true`, no image/audio/embedded context, no MCP transports) and `authMethods: []`.
- T3's ACP Registry runtime advertises `fs.readTextFile: false`, `fs.writeTextFile: false` and `terminal: false`,
  so the agent reads files itself.
- `session/new` and `session/load` take `cwd`; `mcpServers` is ignored. Both fail with a readable JSON-RPC
  error (`-32000`) when the model is unavailable.
- `session/prompt` streams `session/update` notifications: `agent_message_chunk` (text deltas), `tool_call`
  (`in_progress`, kind `read` or `search`, `rawInput`) and `tool_call_update` (`completed` or `failed`, text
  content, `locations`). The response carries `stopReason`: `end_turn`, `cancelled` (after `session/cancel`),
  `refusal` (Apple's guardrails), or `max_tokens` (the question cannot fit even after a context reset).
- Other methods return `-32601`.

## Layout

- `Sources/ACPCore`: JSON-RPC framing, `Workspace` (path confinement) and `FileTools`. No model dependency.
- `Sources/apple-fm-acp`: stdio loop (`main.swift`), one `ChatSession` actor per ACP session, and the
  FoundationModels tools (`ModelTools.swift`).

### Adding write and shell tools later

`ModelTools.swift` has the seam: every tool call goes through `ToolContext.run`, which asks a `PermissionGate`
before running. v1 uses `ReadOnlyGate`, which allows `ToolAccess.readOnly` and refuses everything else. A
write or shell tool would declare `.needsPermission`, and a new gate would send `session/request_permission`
to the client and wait for the reply; `main.swift` already parses incoming responses and drops them at the
marked place.
