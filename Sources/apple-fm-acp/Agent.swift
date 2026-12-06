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
    private let bridge: ClientBridge?
    private let clientReadsFiles: Bool
    private let model = OnDeviceModel()
    private let counter = SystemTokenCounter()
    /// The tools the model can call in a step, by the name it chooses them with.
    private let tools: [String: any AgentTool] = [
        "search": SearchTool(), "read_file": ReadFileTool(), "list_dir": ListDirTool()
    ]
    /// Short copies of recent turns. This is all the agent remembers between prompts; `store` keeps it across restarts.
    private var history: [(user: String, assistant: String)] = []
    private let store: SessionStore?
    private var running: Task<String, any Error>?
    /// Set when the client reloaded a session after a restart and nothing was saved for it.
    private var pendingNotice: String?

    /// What the model says about itself in a plain reply; see `AboutAgent`.
    private let about: String

    init(id: String, workspace: Workspace, writer: StdoutWriter, restored: Bool, client: String?, bridge: ClientBridge? = nil, clientReadsFiles: Bool = false, store: SessionStore? = nil) {
        self.id = id
        self.workspace = workspace
        self.writer = writer
        self.bridge = bridge
        self.clientReadsFiles = clientReadsFiles
        let model = OnDeviceModel()
        self.about = AboutAgent.facts(contextTokens: model.contextSize(), variant: model.variantName(), client: client)
        self.store = store
        let saved = restored ? (store?.load(sessionId: id, cwd: workspace.root) ?? []) : []
        self.history = saved.map { ($0.user, $0.assistant) }
        self.pendingNotice = restored && saved.isEmpty
            ? "_The on-device agent had nothing saved for this thread, so this continues without the earlier context._\n\n"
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
        if prompt.truncated {
            emit("_Your message was longer than the on-device model can take, so only the first \(prompt.message.count) characters were used._\n\n")
        }
        var reply = ""
        do {
            if let conversation = try await conversationReply(for: prompt) {
                reply = conversation
            } else {
                reply = try await answerQuestion(prompt.question, chat: false)
            }
            await remember(user: prompt.message, assistant: reply)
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
                return "refusal"
            case .other(let summary):
                log("generation failed in session \(id): \(summary)")
                emit("\n\n_The on-device model could not answer (\(summary)). Try again._")
            }
            return "end_turn"
        }
    }

    private func conversationReply(for prompt: UserPrompt) async throws -> String? {
        guard prompt.attachments.isEmpty else { return nil }
        let foreground = try await InferencePriority.beginForeground()
        defer { InferencePriority.endForeground(foreground) }
        guard try await isConversation(prompt.message) else { return nil }
        return try await answerQuestion(prompt.question, chat: true)
    }

    /// The step loop, then the streamed answer. Returns the answer text.
    private func answerQuestion(_ question: String, chat initialChat: Bool) async throws -> String {
        var ledger = EvidenceLedger()
        let keywords = FileTools.keywords(question)
        let listing = initialChat ? "" : "Project folder top level: \(topLevel())\n\n"
        var steps = 0
        var nudged = false
        var modelLooked = false
        var chat = initialChat
        var cutShort = false

        var answerHint = ""
        if !chat, AboutAgent.asksForOverview(question) {
            // Projects explain themselves in a top-level doc; searching for the sentence found stray notes instead.
            let docs = overviewDocs()
            // Without this, an earlier wrong overview in the recap won over the doc that was just read.
            if !docs.isEmpty { answerHint = "\n(Answer from the opening lines of \(docs.joined(separator: " and ")), where the project describes itself, not from earlier replies.)" }
            for doc in docs {
                try await run(ReadFileTool(), ToolInput(query: "", path: doc, line: 0), question: question, ledger: &ledger)
            }
        }
        if !chat, ledger.isEmpty {
            // Look the whole question up before the model's first step. The model picks search words badly,
            // and seeing the pinned code up front lets it answer in one step instead of searching blind.
            try await firstLook(question: question, ledger: &ledger)
        }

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
            case .chat where !modelLooked && !ledger.hasFindings:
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
                var input = ToolInput(query: step.query.trimmingCharacters(in: .whitespacesAndNewlines), path: step.path, line: step.line)
                if step.action == .search, input.query.isEmpty { input.query = keywords.first ?? question }
                if ledger.has(call: tool.call(input)) {
                    // Stuck on a step it already took. Widen once if thin, otherwise answer immediately.
                    if !nudged, try await widen(question: question, ledger: &ledger) {
                        nudged = true
                        continue
                    }
                    break loop
                }
                modelLooked = true
                try await run(tool, input, question: question, ledger: &ledger)
            }
        }

        let foreground = chat && !initialChat ? try await InferencePriority.beginForeground() : nil
        defer { InferencePriority.endForeground(foreground) }
        let instructions = chat ? OnDeviceModel.chatInstructions(about: about) : OnDeviceModel.answerInstructions
        var text = try await write(instructions: instructions, question: question + answerHint, ledger: ledger, keywords: keywords, chat: chat, cutShort: cutShort)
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

    private func recap(_ turns: [(user: String, assistant: String)], questionsOnly: Bool = false) -> String {
        guard !turns.isEmpty else { return "" }
        if questionsOnly {
            // For answers from the files: the earlier questions give follow-ups their subject, while earlier answers
            // only anchored the model to its own mistakes (a wrong overview repeated after the right doc was read).
            return "Earlier questions in this conversation:\n" + turns.map { "- \($0.user)" }.joined(separator: "\n") + "\n\n"
        }
        // "Assistant", not "You": with "You:" the model read the user's "my horse" lines as its own.
        return "Earlier in this conversation:\n" + turns.map { "User: \($0.user)\nAssistant: \(Self.gist($0.assistant))" }.joined(separator: "\n") + "\n\n"
    }

    /// The first sentence of an earlier reply. Given whole replies, the small model stitched them into each new one.
    static func gist(_ reply: String) -> String {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let end = text.range(of: #"[.!?](\s|$)"#, options: .regularExpression), end.upperBound < text.endIndex else { return text }
        return String(text[..<end.upperBound]).trimmingCharacters(in: .whitespaces)
    }

    /// Fit the complete input, not just the files. Preserve the current question and drop
    /// old turns only after shrinking evidence; never send a prompt we already know is too large.
    private func fitted(instructions: String, ledger: EvidenceLedger, keywords: [String], replyTokens: Int, shrink: Int = 1, questionsOnly: Bool = false, stripLabels: Bool = false, build: (String, String) -> String) async throws -> String {
        let limit = model.contextSize() - replyTokens - Budget.marginTokens
        var characters = ledger.isEmpty ? 0 : Budget.characters(forTokens: Budget.evidenceTokens) / shrink
        var recent = shrink > 1 ? Array(history.suffix(history.count / 2)) : history
        while true {
            let findings = ledger.render(budgetCharacters: characters, keywords: keywords, stripLabels: stripLabels)
            let prompt = build(recap(recent, questionsOnly: questionsOnly), findings)
            let used = await counter.count(instructions + "\n" + prompt)
            if OnDeviceModel.debug { log("prompt: \(used) tokens, findings budget \(characters) chars, limit \(limit)") }
            if used <= limit { return prompt }
            if characters > 0 {
                characters = characters >= 600 ? characters * 3 / 4 : 0
            } else if !recent.isEmpty {
                recent.removeFirst()
            } else {
                throw ModelFailure.contextFull
            }
        }
    }

    /// Decides whether a message is chat (true) or a question for the project's files (false). In order: a plain
    /// reply (a greeting, or about the agent) is chat; an overview question or a name from the code is project; a
    /// message with nothing to look up is chat; otherwise the router model chooses, and its "conversation" guess is
    /// overruled when the message is a question the project's files speak to and the chat so far does not.
    private func isConversation(_ message: String) async throws -> Bool {
        if AboutAgent.wantsPlainReply(message) { return true }
        // An overview comes from the project's docs even when an earlier reply already tried one.
        if AboutAgent.asksForOverview(message) { return false }
        // A name from the code ("what does mentionsTogether do?") is a code question; the router called it chat.
        if FileTools.namesIdentifier(workspace, message: message) { return false }
        // Questions about the agent's own capabilities ("can you edit files?") after overview and code names are ruled out.
        if AboutAgent.asksAboutCapabilities(message) { return true }
        // Nothing to look up ("16 + 8", "why?"): the router sent sums to a file search once the chat had history.
        if FileTools.keywords(message).isEmpty { return true }
        let projectName = URL(fileURLWithPath: workspace.root).lastPathComponent
        let prompt = try await fitted(instructions: OnDeviceModel.routeInstructions, ledger: EvidenceLedger(), keywords: [], replyTokens: Budget.stepReplyTokens) { recap, _ in
            "Workspace name: \(projectName)\n\n" + recap + "Current user message: " + message
        }
        guard try await model.route(prompt: prompt) == .conversation else { return false }
        // The small router guesses "conversation" for project rules it has never seen, then the chat model invents
        // an answer. When the project has a line with the question's words and the chat so far does not, look first.
        let said = history.map { ($0.user + " " + $0.assistant).lowercased() }.joined(separator: " ")
        // Most of the question's words, not just one: "call" or "model" turn up in almost any earlier reply.
        let words = FileTools.keywords(message)
        let inChat = words.filter { said.contains(FileTools.stem($0)) }.count * 2 > words.count
        if !inChat, AboutAgent.isQuestion(message),
           FileTools.mentionsTogether(workspace, message: message) || FileTools.namesDeclaration(workspace, message: message) {
            if OnDeviceModel.debug { log("route: conversation overruled by a project match") }
            return false
        }
        return true
    }

    private func decide(question: String, listing: String, ledger: EvidenceLedger, keywords: [String], steps: Int) async throws -> Step {
        func prompt(shrink: Int) async throws -> String {
            try await fitted(instructions: OnDeviceModel.stepInstructions, ledger: ledger, keywords: keywords, replyTokens: Budget.stepReplyTokens + 250, shrink: shrink, questionsOnly: true) { recap, findings in
                """
                \(listing)\(recap)Question: \(question)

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
        let note = cutShort ? "\nThe search was stopped at the step limit, so say that the answer may be incomplete." : ""
        func prompt(shrink: Int) async throws -> String {
            try await fitted(instructions: instructions, ledger: ledger, keywords: keywords, replyTokens: Budget.answerReplyTokens, shrink: shrink, questionsOnly: !chat, stripLabels: true) { recap, findings in
                if chat { return recap + "User: " + question }
                return """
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
        let readClientFile: (@Sendable (String) async -> String?)?
        if clientReadsFiles, let bridge {
            readClientFile = { path in
                let result = try? await bridge.call("fs/read_text_file", params: ["sessionId": .string(sessionId), "path": .string(path)])
                return result?["content"]?.stringValue
            }
        } else {
            readClientFile = nil
        }
        let context = ToolContext(workspace: workspace, question: question, model: model, counter: counter, readPaths: ledger.readPaths, readClientFile: readClientFile) { title in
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

    /// The harness's look before the model's first step: the question's words against declaration names and file
    /// lines, then the best-matching non-test declarations opened whole. The small model rarely opens the right
    /// function itself, and a function fits the window where a fixed slice of its file cuts it in half.
    private func firstLook(question: String, ledger: inout EvidenceLedger) async throws {
        let declarations = FileTools.declarations(workspace, question: question)
        try await run(QuestionSearchTool(declarations: declarations), ToolInput(query: question, path: ".", line: 0), question: question, ledger: &ledger)
        let named = declarations.filter { $0.namesTerm && !FileTools.isTestPath($0.path) }
        guard let best = named.first else { return }
        var open = [best]
        if let next = named.dropFirst().first(where: { $0.score >= best.score * 0.6 && !($0.path == best.path && $0.first <= best.last && best.first <= $0.last) }) {
            open.append(next)
        }
        // Best last: the newest finding is the one kept whole and read last.
        for declaration in open.reversed() {
            try await run(ReadBlockTool(last: declaration.last), ToolInput(query: "", path: declaration.path, line: declaration.first), question: question, ledger: &ledger)
        }
        // Resolve constants referenced by the pinned blocks (e.g. Budget.maxChunks, DEFAULT_BRIEF_LIMIT).
        let pinnedText = ledger.entries.filter(\.pinned).map(\.text).joined(separator: "\n")
        let refs = FileTools.referencedConstants(workspace, in: pinnedText)
        if !refs.isEmpty {
            let paths = Set(refs.compactMap { $0.split(separator: ":", maxSplits: 1).first.map(String.init) })
            ledger.add(Evidence(kind: .search, call: "referenced constants", text: "Referenced constant definitions:\n" + refs.joined(separator: "\n"), found: true, paths: paths, pinned: true))
        }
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

    /// README first, then agent guides that hold more than a pointer to another file. At most two.
    private func overviewDocs() -> [String] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: workspace.root)) ?? []).sorted()
        let readmes = names.filter { $0.lowercased().hasPrefix("readme") }
        let guides = ["AGENTS.md", "CLAUDE.md"].filter { name in
            guard names.contains(name), let size = try? FileManager.default.attributesOfItem(atPath: workspace.root + "/" + name)[.size] as? Int else { return false }
            return size > 200
        }
        return Array((readmes + guides).prefix(2))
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

    private func remember(user: String, assistant: String) async {
        history.append((user, assistant))
        while !history.isEmpty, await counter.count(recap(history)) > Budget.recapTokens {
            history.removeFirst()
        }
        store?.save(sessionId: id, cwd: workspace.root, turns: history.map { Turn(user: $0.user, assistant: $0.assistant) })
    }
}
