# Cloud work: apple-fm-acp

An ACP agent backed by Apple's on-device model. The README covers what it does and how it is built; [PLAN.md](PLAN.md) covers the design and the phases. Read both, then the assigned issue.

## What Linux can and cannot prove

`Package.swift` targets macOS 27 only, and the `apple-fm-acp` executable imports FoundationModels, so Linux cannot build or run the agent. Installing Swift on Linux does not supply Apple's SDK. Do not add platform stubs or change the package graph to get around it.

`ACPCore` imports only Foundation (JSON-RPC framing, `Workspace` confinement and secret refusal, the file tools, the chunker, the evidence ledger, the budget). Its tests can run on Linux with a downloaded Swift toolchain in a scratch package holding only `ACPCore` and `ACPCoreTests`. Treat that as a partial check and say so.

| Work | Cloud proof | Proved later on the Mac |
| --- | --- | --- |
| `ACPCore` logic, `scripts/acp.py`, docs, `eval/questions.json` | Scratch-package `ACPCoreTests`, `python3 -I -m py_compile scripts/acp.py`, `git diff --check` | `swift test` |
| The agent loop, model calls, streaming, ACP methods | Careful source review; uncompiled | `swift build -c release`, `python3 -I scripts/acp.py e2e` (22 checks) |
| Answer quality | None | `python3 -I scripts/acp.py eval` (14 questions; reports a score, failures listed) |
| Install to `~/.local/bin`, T3 Code or Xcode setup | None | Monroe's Mac |

The e2e and eval runs need the real model and Monroe's local repositories, so they are Mac-only. Never report an eval score you did not run.

## Rules that do not change

From PLAN.md, and they bind every change: no server or background process, read-only until a phase says otherwise, every path confined to the session's working directory, secret files refused by name, nothing sensitive in stderr, and a model error becomes a plain reply rather than a crash. A change that weakens one of these needs Monroe's decision first.

## Return

One scoped PR with the checks you ran, the ones you could not run, and a short "test on the Mac" list: build, `swift test`, e2e, and eval when the loop or prompts changed.
