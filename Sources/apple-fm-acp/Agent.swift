import ACPCore
import Foundation

/// One ACP session: a working directory, a short memory of earlier turns, and at most one running prompt.
///
/// There is no long-lived model session. Each turn is a loop the harness runs: ask the model for one step,
/// run it, keep the result in a budgeted ledger, and finally ask for an answer from that ledger. See
/// docs/PLAN.md for why.
actor AgentSession {
    let id: String
    let workspace: Workspace
    private let writer: StdoutWriter
    private let model = OnDeviceModel()
    private let counter = SystemTokenCounter()
    private let tools: [String: any AgentTool] = [
        "search": SearchTool(), "read_file": ReadFileTool(), "list_dir": ListDirTool()
    ]
    /// Short copies of recent turns. This is all the agent remembers between prompts.
    private var history: [(user: String, assistant: String)] = []
    private var running: Task<String, any Error>?
    /// Set when the client reloaded a session after a restart: earlier turns are gone.
    private var pendingNotice: String?

    /// What the model says about itself in a plain reply; see `AboutAgent`.
    private let about: String

    init(id: String, workspace: Workspace, writer: StdoutWriter, restored: Bool, version: String, client: String?) {
        self.id = id
        self.workspace = workspace
        self.writer = writer
        let model = OnDeviceModel()
        self.about = AboutAgent.facts(contextTokens: model.contextSize(), variant: model.variantName(), version: version, client: client)
        self.pendingNotice = restored
            ? "_The on-device agent does not keep conversations across restarts, so this continues without the earlier context._\n\n"
            : nil
    }

    /// Run one prompt turn and return the ACP stop reason.
    func prompt(_ prompt: UserPrompt) async throws -> String {
        guard running == nil else { throw AgentError("This session is already answering a prompt.", code: JSONRPC.invalidRequest) }
        let task = Task { try await self.turn(prompt) }
        running = task
        defer { running = nil }
        return try await task.value
    }

    func cancel() { running?.cancel() }

    // MARK: client updates

    private func emit(_ text: String) {
        guard !text.isEmpty else { return }
        writer.sessionUpdate(sessionId: id, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]])
    }

    private nonisolated func toolUpdate(_ fields: [String: JSONValue]) {
        writer.sessionUpdate(sessionId: id, .object(fields))
    }

    // MARK: the turn

    private func turn(_ prompt: UserPrompt) async throws -> String {
        if let notice = pendingNotice { emit(notice); pendingNotice = nil }
        if let problem = ModelAvailability.problem() { emit(problem); return "end_turn" }
        // Context the client attached on its own (Xcode's guidance, embedded files) is dropped quietly; only the
        // person's own words being cut gets a note.
        if prompt.keptLastParagraph {
            emit("_Your message was longer than the on-device model can take, so only its last paragraph was used._\n\n")
        } else if prompt.truncated {
            emit("_Your message was longer than the on-device model can take, so only the first \(prompt.message.count) characters were used._\n\n")
        }
        var reply = ""
        do {
            // Greetings and questions about the agent get a plain reply: searching the project for "hey" or
            // "offline" answers from whatever those files happen to say.
            // An embedded file the tools cannot reach is quoted, within what is left of the message budget. Secret
            // files (a .env, anything under ~/.aws) are never quoted, inside the project or out, as the tools refuse them too.
            let questionCap = Budget.characters(forTokens: Budget.questionTokens)
            let question = prompt.question(quoting: { path in
                if SecretFiles.isSecret(path) { return false }
                do { _ = try self.workspace.resolve(path); return false } catch WorkspaceError.secret { return false } catch { return true }
            }, budget: max(0, questionCap - prompt.message.count))
            reply = try await answerQuestion(question, plainReply: AboutAgent.plainReply(for: prompt.message, hasAttachments: !prompt.attachments.isEmpty))
            remember(user: prompt.message, assistant: reply)
            return "end_turn"
        } catch is CancellationError {
            return "cancelled"
        } catch let failure as ModelFailure {
            // Model limits end the turn with a plain message, never an error the client has to interpret.
            switch failure {
            case .contextFull:
                emit("\n\n_This needs more context than the on-device model's 8,000-token window holds. Ask about a smaller piece, such as one file or one function._")
            case .refused:
                emit("\n\n_The on-device model declined to answer this (Apple's safety guardrails). Rephrasing sometimes helps._")
            case .other(let summary):
                log("generation failed in session \(id): \(summary)")
                emit("\n\n_The on-device model could not answer (\(summary)). Try again._")
            }
            return "end_turn"
        }
    }

    /// The step loop, then the streamed answer. Returns the answer text.
    private func answerQuestion(_ question: String, plainReply: AboutAgent.PlainReply?) async throws -> String {
        var ledger = EvidenceLedger()
        let keywords = FileTools.keywords(question)
        let listing = topLevel()
        var steps = 0
        var nudged = false
        var repeats = 0
        var chat = plainReply != nil
        var cutShort = false

        loop: while !chat {
            try Task.checkCancellation()
            guard steps < Budget.maxSteps else { cutShort = true; break }
            let step: Step
            do {
                step = try await decide(question: question, listing: listing, ledger: ledger, keywords: keywords, steps: steps)
            } catch ModelFailure.refused {
                // Something in the findings tripped the guardrails. Answer from what there is.
                break
            }
            steps += 1
            if OnDeviceModel.debug { log("step \(steps): \(step.action.rawValue) query=\(step.query.count)ch path=\(step.path) line=\(step.line)") }
            switch step.action {
            case .chat where ledger.isEmpty:
                chat = true
                break loop
            case .answer, .chat:
                // The answer gate: one harness-run widening per turn before a thin answer is accepted.
                if !nudged, try await widen(question: question, ledger: &ledger) {
                    nudged = true
                    continue
                }
                break loop
            case .search, .read_file, .list_dir:
                guard let tool = tools[step.action.rawValue] else { break loop }
                if ledger.isEmpty {
                    // Before the model's first step, look the whole question up. The model picks search words
                    // badly (often one generic name), and this costs no model call.
                    try await run(QuestionSearchTool(), ToolInput(query: question, path: ".", line: 0), question: question, ledger: &ledger)
                }
                var input = ToolInput(query: step.query.trimmingCharacters(in: .whitespacesAndNewlines), path: step.path, line: step.line)
                if step.action == .search, input.query.isEmpty { input.query = keywords.first ?? question }
                if ledger.has(call: tool.call(input)) {
                    // Stuck on a step it already took. Treat it like wanting to answer.
                    repeats += 1
                    if !nudged, try await widen(question: question, ledger: &ledger) {
                        nudged = true
                        continue
                    }
                    if repeats >= 2 { break loop }
                    ledger.add(Evidence(kind: .note, call: "note", text: "You already did \(tool.call(input)). Take a different step, or answer.", found: false))
                    continue
                }
                try await run(tool, input, question: question, ledger: &ledger)
            }
        }

        let instructions = chat ? OnDeviceModel.chatInstructions(about: plainReply == .smallTalk ? nil : about) : OnDeviceModel.answerInstructions
        var text = try await write(instructions: instructions, question: question, ledger: ledger, keywords: keywords, chat: chat, cutShort: cutShort)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fallback = "_The on-device model returned no answer. Try rephrasing or asking a narrower question._"
            emit(fallback)
            text = fallback
        }
        if !chat, let note = unverifiedNote(answer: text, question: question, ledger: ledger) {
            emit(note)
            text += note
        }
        return text
    }

    // MARK: model calls sized to the window

    private func recap() -> String {
        guard !history.isEmpty else { return "" }
        return "Earlier in this conversation:\n" + history.map { "User: \($0.user)\nYou: \($0.assistant)" }.joined(separator: "\n") + "\n\n"
    }

    /// Build a prompt whose findings fit: start from the evidence budget and shrink until the real token count
    /// leaves room for the reply. `build` gets the rendered findings.
    private func fitted(instructions: String, ledger: EvidenceLedger, keywords: [String], replyTokens: Int, shrink: Int = 1, build: (String) -> String) async -> String {
        let limit = model.contextSize() - replyTokens - Budget.marginTokens
        var characters = Budget.characters(forTokens: Budget.evidenceTokens) / shrink
        while true {
            let prompt = build(ledger.render(budgetCharacters: characters, keywords: keywords))
            let used = await counter.count(instructions + "\n" + prompt)
            if OnDeviceModel.debug { log("prompt: \(used) tokens, findings budget \(characters) chars, limit \(limit)") }
            if used <= limit || characters < 600 { return prompt }
            characters = characters * 3 / 4
        }
    }

    private func decide(question: String, listing: String, ledger: EvidenceLedger, keywords: [String], steps: Int) async throws -> Step {
        let recap = recap()
        func prompt(shrink: Int) async -> String {
            await fitted(instructions: OnDeviceModel.stepInstructions, ledger: ledger, keywords: keywords, replyTokens: Budget.stepReplyTokens + 250, shrink: shrink) { findings in
                """
                Project folder top level: \(listing)

                \(recap)Question: \(question)

                Findings so far:
                \(findings)

                Steps used: \(steps) of \(Budget.maxSteps). Choose the next step.
                """
            }
        }
        do {
            return try await model.decide(prompt: await prompt(shrink: 1))
        } catch ModelFailure.contextFull {
            return try await model.decide(prompt: await prompt(shrink: 2))
        }
    }

    private func write(instructions: String, question: String, ledger: EvidenceLedger, keywords: [String], chat: Bool, cutShort: Bool) async throws -> String {
        let recap = recap()
        let note = cutShort ? "\nThe search was stopped at the step limit, so say that the answer may be incomplete." : ""
        func prompt(shrink: Int) async -> String {
            if chat { return recap + question }
            return await fitted(instructions: instructions, ledger: ledger, keywords: keywords, replyTokens: Budget.answerReplyTokens, shrink: shrink) { findings in
                """
                \(recap)Findings from the project's files:
                \(findings)

                Question: \(question)\(note)
                """
            }
        }
        let sessionId = id
        let writer = writer
        let onDelta: @Sendable (String) -> Void = { delta in
            guard !delta.isEmpty else { return }
            writer.sessionUpdate(sessionId: sessionId, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(delta)]])
        }
        do {
            return try await model.write(instructions: instructions, prompt: await prompt(shrink: 1), greedy: !chat, onDelta: onDelta)
        } catch ModelFailure.contextFull {
            return try await model.write(instructions: instructions, prompt: await prompt(shrink: 2), greedy: !chat, onDelta: onDelta)
        }
    }

    // MARK: tools

    private func run(_ tool: any AgentTool, _ input: ToolInput, question: String, ledger: inout EvidenceLedger) async throws {
        let callId = "call_" + UUID().uuidString.prefix(8).lowercased()
        var rawInput: [String: JSONValue] = ["path": .string(input.path)]
        if tool.kind == "search" { rawInput["query"] = .string(input.query) }
        if input.line > 1 { rawInput["line"] = .int(Int64(input.line)) }
        toolUpdate([
            "sessionUpdate": "tool_call", "toolCallId": .string(callId), "title": .string(tool.title(input)),
            "kind": .string(tool.kind), "status": "in_progress", "rawInput": .object(rawInput)
        ])
        let sessionId = id
        let writer = writer
        let context = ToolContext(workspace: workspace, question: question, model: model, counter: counter) { title in
            writer.sessionUpdate(sessionId: sessionId, ["sessionUpdate": "tool_call_update", "toolCallId": .string(callId), "title": .string(title)])
        }
        var outcome: ToolOutcome
        var failed = false
        do {
            guard case .readOnly = tool.access else { throw WorkspaceError.unreadable(tool.name) }
            outcome = try await tool.run(input, context)
        } catch let error as WorkspaceError {
            failed = true
            outcome = ToolOutcome(evidence: Evidence(kind: .note, call: tool.call(input), text: error.description, found: false))
        } catch is CancellationError {
            toolUpdate(["sessionUpdate": "tool_call_update", "toolCallId": .string(callId), "status": "failed"])
            throw CancellationError()
        } catch {
            failed = true
            outcome = ToolOutcome(evidence: Evidence(kind: .note, call: tool.call(input), text: "Error: \(tool.name) failed.", found: false))
        }
        var update: [String: JSONValue] = [
            "sessionUpdate": "tool_call_update", "toolCallId": .string(callId), "title": .string(tool.title(input)),
            "status": failed ? "failed" : "completed",
            "content": [["type": "content", "content": ["type": "text", "text": .string(outcome.evidence.text)]]]
        ]
        if let path = outcome.path {
            var location: [String: JSONValue] = ["path": .string(path)]
            if let line = outcome.line, line > 0 { location["line"] = .int(Int64(line)) }
            update["locations"] = [.object(location)]
        }
        toolUpdate(update)
        ledger.add(outcome.evidence)
    }

    /// The model wants to answer. If the findings are thin, do the obvious next look for it, once, and say
    /// true so the loop asks again. This is where weak judgment is compensated: it stops early and trusts the
    /// first hit, so the harness opens the hit or widens the search itself.
    private func widen(question: String, ledger: inout EvidenceLedger) async throws -> Bool {
        if ledger.hasFindings {
            // Hits but no file opened: open the best hit of the latest search.
            guard ledger.readPaths.isEmpty, let hit = latestHit(ledger) else { return false }
            try await run(ReadFileTool(), ToolInput(query: "", path: hit.path, line: hit.line), question: question, ledger: &ledger)
            return true
        }
        // Nothing found at all: look where projects explain themselves.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: workspace.root)) ?? []
        var looked = false
        if let readme = names.first(where: { $0.lowercased().hasPrefix("readme") }), !ledger.has(call: "read_file \(readme)") {
            try await run(ReadFileTool(), ToolInput(query: "", path: readme, line: 0), question: question, ledger: &ledger)
            looked = true
        }
        if let docs = names.first(where: { ["docs", "doc", "documentation"].contains($0.lowercased()) }), !ledger.has(call: "list_dir \(docs)") {
            try await run(ListDirTool(), ToolInput(query: "", path: docs, line: 0), question: question, ledger: &ledger)
            looked = true
        }
        ledger.add(Evidence(kind: .note, call: "note", text: "Nothing answered the question yet. Search for a different, shorter word from the question, or open a file from the listings above, before answering.", found: false))
        return looked || !names.isEmpty
    }

    /// `path:line` of the first row of the most recent search that found something.
    private func latestHit(_ ledger: EvidenceLedger) -> (path: String, line: Int)? {
        guard let search = ledger.entries.last(where: { $0.kind == .search && $0.found }) else { return nil }
        for row in search.text.components(separatedBy: "\n").dropFirst() {
            let parts = row.split(separator: ":", maxSplits: 2)
            if parts.count >= 2, let line = Int(parts[1]), search.paths.contains(String(parts[0])) { return (String(parts[0]), line) }
        }
        return nil
    }

    private func topLevel() -> String {
        guard let listing = try? FileTools.listDir(workspace, path: ".") else { return "(unreadable)" }
        return listing.text.components(separatedBy: "\n").dropFirst().prefix(40).joined(separator: ", ")
    }

    // MARK: after the answer

    static let pathExtensions: Set<String> = [
        "swift", "md", "json", "ts", "tsx", "js", "jsx", "mjs", "py", "yml", "yaml", "toml", "plist", "sh", "html", "css",
        "kt", "java", "rs", "go", "c", "h", "m", "mm", "txt", "rb", "xml", "sql"
    ]

    /// A line naming files the answer mentions that appear nowhere in what the tools returned: most likely
    /// invented. The answer has already been streamed, so the honest fallback is to flag them.
    private func unverifiedNote(answer: String, question: String, ledger: EvidenceLedger) -> String? {
        let seen = ledger.seenPaths
        let shown = ledger.entries.map(\.text).joined(separator: "\n")
        var unknown: [String] = []
        for raw in answer.split(whereSeparator: { $0.isWhitespace || "()[]{}<>,;\"'`*".contains($0) }) {
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".:/"))
            let name = token.split(separator: ":").first.map(String.init) ?? token
            guard let ext = name.split(separator: ".").last, name.contains("."), Self.pathExtensions.contains(ext.lowercased()) else { continue }
            let base = name.split(separator: "/").last.map(String.init) ?? name
            if question.contains(base) || shown.contains(base) { continue }
            let known = seen.contains { $0 == name || $0.hasSuffix("/" + name) || name.hasSuffix("/" + $0) }
            if !known, !unknown.contains(name) { unknown.append(name) }
        }
        guard !unknown.isEmpty else { return nil }
        return "\n\n_Not verified: \(unknown.prefix(3).joined(separator: ", ")) did not appear in anything I read._"
    }

    private func remember(user: String, assistant: String) {
        history.append((clip(user, 240), clip(assistant, 480)))
        if history.count > 3 { history.removeFirst(history.count - 3) }
    }

    private func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "..." : flat
    }
}
