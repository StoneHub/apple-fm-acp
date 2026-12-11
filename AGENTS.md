# apple-fm-acp

Read-only Apple Foundation Models ACP agent for T3 Code and Xcode. `CLAUDE.md` only imports this file.

## Commands
- Test: `swift test`
- Build: `swift build`

## Guardrails
- **Apple-provided models only**; stays read-only Phase 1 per Monroe's 2026-12-09 direction.
- When a new working build passes checks on Monroe's Pro, install it to `~/.local/bin` per `~/Developer/Projects/Apple Intelligence/notes/apple-fm-acp-install-latest.md`.
- Launch any T3 test threads in T3's **Apple Intelligence** project, never Scratch.
- For cloud work, read `docs/CLOUD-WORK.md`; follow Fleet's current `/council` and `docs/model-routing.md` policy.
- Include before/after verification output in every PR. Keep repo bugs in GitHub Issues (`Closes #<n>`).
