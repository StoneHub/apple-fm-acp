# apple-fm-acp plan

An ACP (Agent Client Protocol) agent backed by Apple's on-device model, so "Apple Intelligence" works as a free, offline agent provider in T3 Code and any other ACP client.

Status: phase 1 built and verified on 2026-11-15 (unit tests, 22 end-to-end checks, eval 12 of 12 against 4 of 12 for the first import). Per the 2026-12-09 direction, `apple-fm-acp` stays read-only (Phase 1); Phases 2 and 3 are skipped. Facts below were checked on 2026-11-15 against macOS 27.2 (M5 Pro), Swift 6.4, T3 Code (Beta) 0.1.9 and the ACP site.

## Rules that do not change

- **No server, no background process.** The client starts `apple-fm-acp` as a child process and talks to it over stdin/stdout. It exits when stdin closes. It calls FoundationModels in-process; it does not use `fm serve`, a LaunchAgent, Node, or the network.
- **Read-only until asked.** Phase 1 has no writes, no command execution, no network.
- **Confined.** Every path is resolved with `realpath` and must stay inside the session's working directory. Files that usually hold secrets are refused by name.
- **Nothing sensitive in logs.** stderr gets short diagnostics only: never prompts, replies, file contents, or `session/new` params (T3 puts an authorization header for its own MCP bridge there).
- **Never crash on a model error.** Context overflow, guardrail refusals and unavailability become a plain agent message.

## What T3 Code 0.1.9 does (from its bundled server code)

- Launches a local ACP agent without a shell: `commandPath` + `commandArgs` from settings, cwd = the project folder, T3's environment.
- Sends `initialize` with `protocolVersion: 2` plus the v1 fields, and treats a reply without an `info` key as ACP v1. v1 is the stable spec; v2 is still a draft. **This agent speaks v1.**
- Advertises `fs.readTextFile: false`, `fs.writeTextFile: false`, `terminal: false` to local ACP agents. The agent must read files itself; `fs/*` and `terminal/*` are not available.
- Passes one MCP server in `session/new`: its own `t3-code` stdio bridge. It does not pass the user's other MCP servers.
- Watches its `settings.json` folder and reloads on change (100 ms debounce), so a `commandPath` edit is picked up while T3 runs.

## What the model can do (measured)

- `SystemLanguageModel.default`: available, context 8,192 tokens.
- A structured "next step" decision (guided generation) takes 0.7 to 1.0 s. Streaming text works.
- `tokenCount(for:)` gives real counts: 6,000 characters of Swift is about 1,400 tokens.
- Overflow arrives as `LanguageModelError.contextSizeExceeded` with the counts.
- Judgment is weak: it stops early and trusts the first hit. The harness compensates (below).

## Architecture

One Swift package, two targets, no dependencies.

- `ACPCore` (no model, testable anywhere): JSON-RPC framing, `Workspace` path confinement and secret-file refusal, the file tools, the chunker, the evidence ledger and its budget.
- `apple-fm-acp` (executable): stdio transport, ACP v1 methods, the agent loop, FoundationModels calls.

It does not depend on `apple-fm-swift`'s `AppleFM` library (`StoneHub/apple-fm-swift`, canonical checkout `~/Developer/GitRepos/apple-fm-swift`): that client hides model error types behind one `generationFailed` case, and this agent has to tell overflow, refusal and unavailability apart. A path dependency would also make the repository impossible to build from GitHub alone.

### The agent loop is in the harness, not in the model session

FoundationModels can run tools itself inside one `respond` call, but then every tool result stays in that session's transcript, the harness cannot cap steps or trim history between them, and one large result ends the turn with an overflow. So each prompt turn runs as separate short model calls that the harness assembles:

1. **Route** using the current message, recent conversation and workspace name, without reading project files. A narrow guided call selects conversation or project lookup. Greetings and questions about the agent skip routing; attached files go straight to lookup.
2. **Decide** for project lookup (fresh session, guided generation, greedy, at most 8 per turn). Input: the question, recent conversation, the top-level directory and the evidence gathered so far. Output: a tool call or `answer`. Before the first model-selected tool runs, the harness also looks the whole question up itself.
3. **Run the tool** in the harness. Report it to the client as `tool_call` then `tool_call_update` with the result and its file location. Add the capped result to the evidence ledger.
4. **Answer** (fresh session, streamed as `agent_message_chunk`). Use the recent conversation for chat and the evidence for project answers. No tools.

`session/prompt` returns `end_turn` when the answer is out, `cancelled` after `session/cancel` (checked between and during model calls), and `refusal` after a guardrail message.

### Tools (phase 1, all read-only)

| Tool | Arguments | Result |
|---|---|---|
| `list_dir` | `path` | Entries, folders marked with `/`, capped at 80 |
| `read_file` | `path`, `line` | From `line`: numbered lines up to the result cap. Without `line`: the whole file if it fits, otherwise a digest made by chunked extraction (below) |
| `search` | `query`, `path` | `path:line: text` hits. Exact text, case-insensitive fallback, then identifier-word fallback. Likely definitions first, tests and fixtures last, 20 hits |

Search skips `.git`, `node_modules`, build folders, binary files, files over 1 MB, symlinks, and secret files.

Tools sit behind one small protocol (`name`, one-line summary for the prompt, ACP `kind`, `access` level, `run`). The loop only sees that protocol, so phase 2 and phase 3 tools plug in without changing it.

### Context budget (8,192 tokens, measured with `tokenCount`)

| Part | Budget |
|---|---|
| Instructions and step schema | about 350 |
| Question (longer ones are cut with a notice) | 1,200 |
| Recent conversation (whole turns) | up to 2,400 |
| Evidence ledger | 4,800 |
| Reply reserve | 120 for a step, 700 for an answer |
| Margin | 300 |

- Each tool result is capped at 1,200 tokens.
- The ledger keeps the newest results in full. When it is over budget, older results shrink to a digest (the call, the lines that matched the question's keywords, the first lines), then the oldest digests are dropped.
- The agent counts the assembled step and answer prompts, including chat. It shrinks evidence first, then drops the oldest whole turns if necessary. On a model overflow it retries once with less evidence and history; after that it asks for a narrower question. The history and evidence budgets are ceilings, not guaranteed allocations.
- There is no long-lived model session, so a conversation cannot fill up over time.

### Large inputs: chunked extraction

When a file (or, in phase 3, an MCP or web result) is larger than the result cap:

1. The harness splits it on line boundaries into chunks of about 1,500 tokens.
2. Each chunk goes to its own fresh model session with **no tools** and one job: return the lines that help answer the current question, quoted exactly with their line numbers, or nothing.
3. The harness checks every quote against the real line and drops any that do not match, so an extraction call cannot invent content.
4. Merge: if the surviving quotes fit the result cap they are joined in line order with no model call. If not, one merge call condenses them.

The main loop sees only the digest. Limits: 12 chunks per call (about 18,000 tokens of file); a larger file is narrowed first with `search`. Progress is reported on the tool call, and cancel is honored between chunks.

**Scheduling.** Unrestricted parallel scans delayed foreground chat, so extraction stays
serial. A per-user advisory lock signals routing and conversation replies across ACP
processes. Extraction and condensation yield to that signal, cancel only the in-flight
inference, and retry when chat releases the lock. Completed chunks stay verified and
cancelling the whole ACP turn still stops work. The lock stores no conversation data and
is released automatically if a process exits. The `scripts/acp.py e2e` replay runs a
separate digest process alongside chat and checks both the pause and the recovered quote.

### Compensating for weak judgment

In the harness, not only in the prompt:

- Search results are ranked (definition lines first, tests last) and labelled, and show enough of each line to tell similar hits apart.
- A search with no hits is widened automatically (case, identifier words) before the model is told there is nothing.
- The first lookup is the harness's own: the model tends to search for one generic name, so the harness ranks lines by the question's rarer words before the model chooses anything.
- A repeated identical step, including one that failed, is not run again; it is treated like wanting to answer.
- **Answer gate, once per turn.** When the model chooses `answer`, the harness checks: is there any evidence at all; has at least one file been opened, not just searched. If not, the harness does the obvious next look itself (opens the best hit; or reads the README and lists `docs/` when nothing was found) and asks again.
- After the answer, any file path it names that appears in nothing the tools returned gets a one-line "not verified" note.
- At the step cap the agent answers from what it has and says the search was cut short.

## Phases

- **Phase 0 (done):** research and this plan.
- **Phase 1:** the read-only agent above; unit tests; an end-to-end script that drives the binary as a fake ACP client; an eval of about 12 questions on local repositories; install to `~/.local/bin/apple-fm-acp`; point T3's "Apple Intelligence" provider at it.
- **Phase 2 (skipped per 2026-12-09 direction):** `edit_file` and `run_command`. Each call goes through `session/request_permission` (allow once / reject once) before it runs; the edit is shown as an ACP `diff`. No "always allow".
- **Phase 3 (skipped per 2026-12-09 direction):** MCP tools (for example Tavily). Connect to the servers named in `session/new`, or to a small config file (`~/.config/apple-fm-acp/mcp.json`), since T3 passes only its own bridge. Expose at most three or four tools per turn (choose by the question), with a two-stage step: pick the tool, then fill that tool's arguments from its own schema (`DynamicGenerationSchema`). Every result goes through the 1,200-token cap or chunked extraction. **While any web or external-content tool is enabled the session is read-only: no edits, no commands**, because that content is untrusted and could carry instructions.

## Test plan

- **Unit (`swift test`, no model):** JSON-RPC parsing and one-line encoding; path confinement (`..`, absolute paths, symlinks out of the root); secret-file refusal in read and search; search ranking; chunk splitting on a fake token counter; quote checking; ledger shrinking under budget.
- **End to end (`scripts/acp.py e2e`):** start the binary; T3-style `initialize` gets a v1 reply; `session/new`; a prompt produces tool call updates, message chunks and `end_turn`; `session/cancel` mid-turn gives `cancelled`; a `.env` read and a path outside the root are refused and their contents never reach stdout or stderr; garbage input gets a parse error and the process stays up; chunked extraction returns only real lines; the process exits when stdin closes.
- **Eval (`eval/questions.json`, `scripts/acp.py eval`):** about 12 questions with expected answers, including the two an earlier trial got wrong (where `AppleFMClient` is defined; how often TailOps refreshes Fleet health) and two whose answer sits deep in a large file. The score is reported as it comes out, with the failures listed.
