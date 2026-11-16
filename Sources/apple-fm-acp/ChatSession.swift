import ACPCore
import Foundation
import FoundationModels

enum ModelAvailability {
    /// Nil when the on-device model can be used, otherwise a sentence the user can act on.
    static func problem() -> String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "Apple Intelligence is not supported on this Mac, so the on-device model cannot run."
            case .appleIntelligenceNotEnabled:
                return "Apple Intelligence is turned off. Turn it on in System Settings > Apple Intelligence & Siri, then try again."
            case .modelNotReady:
                return "The on-device model is not ready yet (it may still be downloading). Try again in a few minutes."
            @unknown default:
                return "The on-device model is unavailable on this Mac right now."
            }
        }
    }
}

/// One ACP session: one `LanguageModelSession`, its working directory, and at most one running prompt.
actor ChatSession {
    static let maxPromptCharacters = 6_000

    let id: String
    let workspace: Workspace
    private let writer: StdoutWriter
    private let tools: ToolContext
    private var model: LanguageModelSession
    /// Short copies of recent turns, used to seed a fresh model session when the context window fills.
    private var history: [(user: String, assistant: String)] = []
    private var running: Task<String, any Error>?
    /// Set when the client reloaded a session after a restart: the model's memory of it is gone.
    private var pendingNotice: String?

    init(id: String, workspace: Workspace, writer: StdoutWriter, restored: Bool) {
        self.id = id
        self.workspace = workspace
        self.writer = writer
        self.tools = ToolContext(sessionId: id, workspace: workspace, writer: writer)
        self.model = Self.makeModel(workspace: workspace, tools: tools, recap: nil)
        self.pendingNotice = restored
            ? "_The on-device model does not keep conversations across restarts, so this continues without the earlier context._\n\n"
            : nil
    }

    static func instructions(workspace: Workspace, recap: String?) -> String {
        let listing = (try? FileTools.listDir(workspace, path: "."))?.text
            .split(separator: "\n").dropFirst().prefix(30).joined(separator: ", ") ?? ""
        var text = """
        You are a local assistant running entirely on this Mac with Apple's on-device model. You help with the software project in the working directory \(workspace.root).
        You can look at the project with three read-only tools: grep, read_file and list_dir. Paths are relative to the working directory.
        To find where something is defined, call grep with its exact name, then answer with the file path and line. Prefer source files over tests.
        Use a tool whenever the answer depends on the project's files; do not guess file names or contents.
        If a tool returns an error or no matches, say so. Never make up what a file contains.
        You cannot edit files, run commands or use the network. If asked to, say so briefly.
        Keep answers short and concrete.
        Top level of the working directory: \(listing)
        """
        if let recap { text += "\n\nSummary of the conversation so far:\n\(recap)" }
        return text
    }

    static func makeModel(workspace: Workspace, tools: ToolContext, recap: String?) -> LanguageModelSession {
        LanguageModelSession(
            model: SystemLanguageModel.default,
            tools: [GrepTool(context: tools), ReadFileTool(context: tools), ListDirTool(context: tools)],
            instructions: instructions(workspace: workspace, recap: recap)
        )
    }

    /// Run one prompt turn and return the ACP stop reason. Throws `AgentError` for failures the client should show.
    func prompt(_ text: String) async throws -> String {
        guard running == nil else { throw AgentError("This session is already answering a prompt.", code: JSONRPC.invalidRequest) }
        if let problem = ModelAvailability.problem() { throw AgentError(problem) }
        let task = Task { try await self.turn(text) }
        running = task
        defer { running = nil }
        return try await task.value
    }

    func cancel() {
        running?.cancel()
    }

    private func emit(_ text: String) {
        guard !text.isEmpty else { return }
        writer.sessionUpdate(sessionId: id, [
            "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]
        ])
    }

    private func turn(_ rawText: String) async throws -> String {
        var text = rawText
        if text.count > Self.maxPromptCharacters {
            text = String(text.prefix(Self.maxPromptCharacters))
            emit("_Your message was longer than the on-device model can take, so only the first \(Self.maxPromptCharacters) characters were used._\n\n")
        }
        if let notice = pendingNotice { emit(notice); pendingNotice = nil }
        var restarted = false
        if await contextIsNearlyFull(adding: text) {
            // Reset before the model fails rather than after: cheaper, and no half-finished answer.
            model = Self.makeModel(workspace: workspace, tools: tools, recap: recap())
            restarted = true
            log("context window nearly full; restarting session \(id) with a recap")
            emit(Self.restartNotice)
        }
        while true {
            tools.beginTurn()
            var reply = ""
            do {
                let options = GenerationOptions(maximumResponseTokens: 1_200)
                for try await snapshot in model.streamResponse(to: text, options: options) {
                    try Task.checkCancellation()
                    let content = snapshot.content
                    if content.hasPrefix(reply) {
                        emit(String(content.dropFirst(reply.count)))
                    } else {
                        // The model restarted its answer (for example after a tool call).
                        emit("\n\n" + content)
                    }
                    reply = content
                }
                try Task.checkCancellation()
                if reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emit("_The on-device model returned no answer. Try rephrasing or asking a narrower question._")
                }
                remember(user: text, assistant: reply)
                return "end_turn"
            } catch {
                if Task.isCancelled || error is CancellationError {
                    remember(user: text, assistant: reply)
                    return "cancelled"
                }
                if Self.debug {
                    // Off by default: a full model error can quote the conversation.
                    log("model error: \(String(reflecting: error))")
                }
                switch Self.classify(error) {
                case .contextFull:
                    // Start over with a short recap. The full transcript no longer fits in 8k tokens.
                    model = Self.makeModel(workspace: workspace, tools: tools, recap: recap())
                    if restarted {
                        emit("\n\n_This question needs more context than the on-device model's 8,000-token window holds. Ask about a smaller piece, such as one file or one function._")
                        return "max_tokens"
                    }
                    restarted = true
                    log("context window full; restarting session \(id) with a recap")
                    emit((reply.isEmpty ? "" : "\n\n") + Self.restartNotice)
                case .refused:
                    emit("\(reply.isEmpty ? "" : "\n\n")_The on-device model declined to answer this (Apple's safety guardrails)._")
                    return "refusal"
                case .other(let summary):
                    log("generation failed in session \(id): \(summary)")
                    throw AgentError("The on-device model failed to answer (\(summary)).")
                }
            }
        }
    }

    static let restartNotice = "_The on-device model's context window (about 8,000 tokens) filled up, so I started a fresh session with a short recap of our conversation. Earlier details may be forgotten._\n\n"
    /// Tokens kept free for this turn's tool results and reply.
    static let turnReserveTokens = 2_500

    /// True when the transcript plus this prompt leaves too little room for tool results and an answer.
    private func contextIsNearlyFull(adding prompt: String) async -> Bool {
        guard !history.isEmpty else { return false }
        let systemModel = SystemLanguageModel.default
        guard let used = try? await systemModel.tokenCount(for: model.transcript) else { return false }
        let promptTokens = (try? await systemModel.tokenCount(for: prompt)) ?? prompt.count / 3
        if Self.debug { log("context: \(used) used + \(promptTokens) prompt of \(systemModel.contextSize)") }
        return used + promptTokens + Self.turnReserveTokens > systemModel.contextSize
    }

    /// APPLE_FM_ACP_DEBUG=1 adds token counts and full model errors to stderr.
    static let debug = ProcessInfo.processInfo.environment["APPLE_FM_ACP_DEBUG"] == "1"

    private enum Failure { case contextFull, refused, other(String) }

    /// Map model errors to what the agent does about them. The summary names the error case only, never content.
    private static func classify(_ error: any Error) -> Failure {
        if let error = error as? LanguageModelError {
            switch error {
            case .contextSizeExceeded: return .contextFull
            case .guardrailViolation, .refusal: return .refused
            case .rateLimited: return .other("rate limited")
            case .timeout: return .other("timed out")
            case .unsupportedLanguageOrLocale: return .other("unsupported language")
            default: return .other("unsupported request")
            }
        }
        if let problem = ModelAvailability.problem() { return .other(problem) }
        // Observed on macOS 27.2: a full context window surfaces as a private error type ("Provided 8,234
        // tokens, but the maximum allowed is 8,192 ... context window"), not as the public cases above.
        let description = String(describing: error).lowercased()
        if description.contains("context window") || description.contains("maximum allowed") { return .contextFull }
        return .other(String(describing: type(of: error)))
    }

    private func remember(user: String, assistant: String) {
        history.append((clip(user, 240), clip(assistant, 480)))
        if history.count > 5 { history.removeFirst(history.count - 5) }
    }

    private func recap() -> String? {
        guard !history.isEmpty else { return nil }
        return history.map { "User asked: \($0.user)\nYou answered: \($0.assistant)" }.joined(separator: "\n")
    }

    private func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "..." : flat
    }
}
