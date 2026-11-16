# apple-fm-acp

An [Agent Client Protocol](https://agentclientprotocol.com) agent backed by Apple's on-device Foundation Model
(Apple Intelligence). An ACP client such as T3 Code starts it as a child process and talks to it over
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

1. The harness looks the question up itself: lines that hold its rarer words, most telling first.
2. The model picks one step at a time (`search`, `read_file`, `list_dir`, or `answer`), at most 8 per question.
   Each is shown in the client as a tool call with its result.
3. Before a thin answer is accepted the harness opens the best hit, or the README and docs when nothing was found.
4. The model writes the answer from the collected findings, streamed.

A question about the agent itself ("are you offline?", "what model are you?") skips the search and gets a
plain reply from facts the harness supplies: Apple's on-device model and the tier this Mac runs, running offline on this Mac, its context size,
the client it runs in, and what it cannot do. Otherwise the loop would search the project for "offline".
Greetings and thanks ("Hey?", "thanks!") get a plain reply the same way.

Clients attach their own context to a prompt: Xcode adds its guidance, and any client can embed files. Only the
person's words go to the model. Embedded and linked files become paths the tools can open, long tagged sections
and long text blocks before the message are dropped, and stderr logs the prompt's shape (block kinds, sizes and
tag names, never content) so a new client's layout can be checked.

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
- Apps can't choose a bigger on-device model. macOS 27 ships two tiers, "AFM 3 Core" and "AFM 3 Core Advanced",
  and picks one from the Mac's hardware; `SystemLanguageModel.default.variant` reports which, read-only. An M5 Pro
  with 64 GB gets Core Advanced, still 8,192 tokens. The agent names its tier when asked. Apple's larger model (32K tokens, `PrivateCloudComputeLanguageModel` in the macOS 27 SDK) runs on Private
  Cloud Compute, so it needs the internet, an entitlement Apple grants on application, and counts against a daily
  per-user quota. This agent doesn't use it.
- Between questions it remembers only a short recap of the last three turns. Nothing survives a restart;
  `session/load` is accepted so a client can reopen a thread, and the first reply says the context is gone.
- Text only. MCP servers passed by the client are ignored for now.
- It can still be wrong. When an answer names a file that appears in nothing it read, it says so.

## Requirements

macOS 27 on Apple silicon with Apple Intelligence turned on, and Xcode 27 to build. No package dependencies.

## Build, test, install

```sh
swift build -c release
swift test                              # framing, path confinement, secret refusal, search, chunker, ledger
python3 -I scripts/acp.py e2e           # real model: drives the binary as a fake ACP client, 24 checks
python3 -I scripts/acp.py eval          # real model: 18 questions on local repositories, prints a score
scripts/mac-check.sh                    # all four above in one command

mkdir -p ~/.local/bin
cp .build/release/apple-fm-acp ~/.local/bin/apple-fm-acp
```

Other handy commands:

```sh
python3 -I scripts/acp.py ask --cwd ~/some/project --verbose "Where is Foo defined?"
apple-fm-acp --availability                       # "available", or why the model cannot be used
apple-fm-acp --digest FILE "a question"           # show chunked extraction on one file
```

## Eval

`eval/questions.json` holds 18 questions (13 about the author's own repositories, 5 about the agent itself or small talk, three of them behind the kind of context Xcode attaches) with a pattern each answer must
match, including two an earlier trial got wrong and two whose answer sits deep in a large file. Results on
2026-11-15, macOS 27.2, M5 Pro:

| Build | Score | Typical time per question |
| --- | --- | --- |
| First import (`69fc901`): the framework's own tool loop in one long-lived session | 4 of 12 | 2 s |
| This harness loop | 12 of 12 | 10 s |

The 12 are the questions the loop was tuned on, so read that score as "these now work", not as a general
accuracy figure. Two of the passes are loose: the extension-version answer is right but also quotes an older
version from another file, and one answer copies a line that the search had clipped.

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
  (`loadSession: true`, no image/audio/embedded context, no MCP transports) and `authMethods: []`.
- T3 advertises `fs.readTextFile: false`, `fs.writeTextFile: false` and `terminal: false` to local ACP agents, so
  the agent reads files itself.
- `session/new` and `session/load` take `cwd`; `mcpServers` is ignored.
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
