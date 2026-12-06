import ACPCore
import Foundation

/// What a tool does to the machine or brings into the conversation.
enum ToolAccess: Sendable {
    /// Reads inside the working directory. Phase 1 has only these.
    case readOnly
    /// Changes files or runs commands (phase 2): must be approved through `session/request_permission` first.
    case needsPermission
    /// Brings in content from outside the machine (phase 3, MCP and web). While any such tool is enabled the
    /// session stays read-only, because that content is untrusted.
    case external
}

/// The arguments the model can give a step. Phase 3 tools with their own schemas will add a second, per-tool
/// argument call; the loop does not change.
struct ToolInput: Sendable {
    var query: String
    var path: String
    var line: Int
}

struct ToolContext: Sendable {
    let workspace: Workspace
    let question: String
    let model: OnDeviceModel
    let counter: any TokenCounter
    /// Relative paths already read earlier in this turn.
    let readPaths: Set<String>
    /// Optional client-provided file read (`fs/read_text_file`) for unsaved editor buffers. Always called after
    /// `Workspace.resolve` has checked path confinement and secret-file refusal.
    let readClientFile: (@Sendable (String) async -> String?)?
    /// Reports progress on the running tool call (shown by the client as its title).
    let progress: @Sendable (String) -> Void

    init(
        workspace: Workspace,
        question: String,
        model: OnDeviceModel,
        counter: any TokenCounter,
        readPaths: Set<String> = [],
        readClientFile: (@Sendable (String) async -> String?)? = nil,
        progress: @Sendable @escaping (String) -> Void
    ) {
        self.workspace = workspace
        self.question = question
        self.model = model
        self.counter = counter
        self.readPaths = readPaths
        self.readClientFile = readClientFile
        self.progress = progress
    }
}

struct ToolOutcome: Sendable {
    let evidence: Evidence
    /// Absolute path and optional 1-based line, for the client's follow-along view.
    var path: String?
    var line: Int?
}

/// One thing the agent can do in a step. The loop knows tools only through this.
protocol AgentTool: Sendable {
    var name: String { get }
    /// ACP tool kind: read, search, edit, execute, fetch, other.
    var kind: String { get }
    var access: ToolAccess { get }
    /// The call as shown to the model and the user. Also how a repeated step is recognised.
    func call(_ input: ToolInput) -> String
    func title(_ input: ToolInput) -> String
    func run(_ input: ToolInput, _ context: ToolContext) async throws -> ToolOutcome
}

private func shownPath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "." : trimmed
}

struct SearchTool: AgentTool {
    let name = "search"
    let kind = "search"
    let access = ToolAccess.readOnly

    func call(_ input: ToolInput) -> String { "search \"\(input.query)\" in \(shownPath(input.path))" }
    func title(_ input: ToolInput) -> String { "Search for \"\(input.query)\"" + (shownPath(input.path) == "." ? "" : " in \(input.path)") }

    func run(_ input: ToolInput, _ context: ToolContext) async throws -> ToolOutcome {
        let cap = Budget.characters(forTokens: Budget.toolResultTokens)
        let result = try FileTools.search(context.workspace, query: input.query, path: input.path, maxCharacters: cap)
        let evidence = Evidence(kind: .search, call: call(input), text: result.text, found: !result.hits.isEmpty, paths: Set(result.hits.map(\.path)))
        let top = result.hits.first
        return ToolOutcome(evidence: evidence, path: top.map { context.workspace.mapped($0.path) }, line: top?.line)
    }
}

/// The harness's own first look: declarations the question's words name, then lines that hold its rarer words.
/// Not offered to the model.
struct QuestionSearchTool: AgentTool {
    /// From `FileTools.declarations`, best first. Listed above the line matches: code outranks prose that mentions it.
    var declarations: [FileTools.Declaration] = []
    let name = "search"
    let kind = "search"
    let access = ToolAccess.readOnly

    func call(_ input: ToolInput) -> String { "search for the question's words in \(shownPath(input.path))" }
    func title(_ input: ToolInput) -> String { "Search for \"\(FileTools.keywords(input.query).prefix(6).joined(separator: " "))\"" }

    func run(_ input: ToolInput, _ context: ToolContext) async throws -> ToolOutcome {
        let cap = Budget.characters(forTokens: Budget.toolResultTokens)
        let rows = FileTools.rows(for: declarations)
        let head = rows.isEmpty ? "" : "Declarations in the code that match the question, most likely first:\n" + rows.joined(separator: "\n")
        let result = try FileTools.search(context.workspace, query: input.query, path: input.path, maxCharacters: cap - head.count, wordsOnly: true, maxHits: rows.isEmpty ? 12 : 8)
        let text = head.isEmpty ? result.text : (result.hits.isEmpty ? head : head + "\n" + result.text)
        let paths = Set(result.hits.map(\.path)).union(declarations.map(\.path))
        let evidence = Evidence(kind: .search, call: call(input), text: text, found: !paths.isEmpty, paths: paths)
        let top = declarations.first.map { ($0.path, $0.line) } ?? result.hits.first.map { ($0.path, $0.line) }
        return ToolOutcome(evidence: evidence, path: top.map { context.workspace.mapped($0.0) }, line: top?.1)
    }
}

/// The harness opening a declaration it found: the function or type itself, not a fixed window. Not offered to the model.
struct ReadBlockTool: AgentTool {
    let last: Int
    let name = "read_file"
    let kind = "read"
    let access = ToolAccess.readOnly

    func call(_ input: ToolInput) -> String { "read_file \(shownPath(input.path)) lines \(input.line)-\(last)" }
    func title(_ input: ToolInput) -> String { "Read \(shownPath(input.path)):\(input.line)-\(last)" }

    func run(_ input: ToolInput, _ context: ToolContext) async throws -> ToolOutcome {
        let loaded = try await ReadFileTool.loadFile(input.path, context: context)
        let block = FileTools.block(loaded, first: input.line, last: last, maxCharacters: Budget.characters(forTokens: Budget.toolResultTokens))
        let evidence = Evidence(kind: .read, call: call(input), text: block.text, found: !loaded.lines.isEmpty, paths: [loaded.shown], readPath: loaded.shown, pinned: true)
        return ToolOutcome(evidence: evidence, path: loaded.file, line: input.line)
    }
}

struct ListDirTool: AgentTool {
    let name = "list_dir"
    let kind = "read"
    let access = ToolAccess.readOnly

    func call(_ input: ToolInput) -> String { "list_dir \(shownPath(input.path))" }
    func title(_ input: ToolInput) -> String { "List \(shownPath(input.path))" }

    func run(_ input: ToolInput, _ context: ToolContext) async throws -> ToolOutcome {
        let listing = try FileTools.listDir(context.workspace, path: input.path)
        let folder = context.workspace.relative(listing.directory)
        let names = listing.text.components(separatedBy: "\n").dropFirst().filter { !$0.hasPrefix("...") && !$0.hasPrefix("(") }
        let paths = names.map { name -> String in
            let clean = name.hasSuffix("/") ? String(name.dropLast()) : name
            return folder == "." ? clean : folder + "/" + clean
        }
        let evidence = Evidence(kind: .list, call: call(input), text: listing.text, found: !names.isEmpty, paths: Set(paths))
        return ToolOutcome(evidence: evidence, path: listing.directory, line: nil)
    }
}

struct ReadFileTool: AgentTool {
    let name = "read_file"
    let kind = "read"
    let access = ToolAccess.readOnly

    func call(_ input: ToolInput) -> String {
        "read_file \(shownPath(input.path))" + (input.line > 1 ? " from line \(input.line)" : "")
    }
    func title(_ input: ToolInput) -> String { "Read \(shownPath(input.path))" + (input.line > 1 ? ":\(input.line)" : "") }

    func run(_ input: ToolInput, _ context: ToolContext) async throws -> ToolOutcome {
        let loaded = try await Self.loadFile(input.path, context: context)
        let cap = Budget.characters(forTokens: Budget.toolResultTokens)
        func outcome(_ text: String, found: Bool, line: Int?) -> ToolOutcome {
            let evidence = Evidence(kind: .read, call: call(input), text: text, found: found, paths: [loaded.shown], readPath: loaded.shown)
            return ToolOutcome(evidence: evidence, path: loaded.file, line: line)
        }
        guard !loaded.lines.isEmpty else { return outcome("\(loaded.shown) is empty.", found: false, line: nil) }
        if input.line > 1 {
            // Start a little above the asked line: a hit's meaning is often in the lines before it.
            let window = FileTools.window(loaded, from: max(1, input.line - 3), maxCharacters: cap)
            return outcome(window.text, found: true, line: input.line)
        }
        let whole = FileTools.window(loaded, from: 1, maxCharacters: .max)
        if whole.text.count <= cap { return outcome(whole.text, found: true, line: 1) }
        if await context.counter.count(whole.text) <= Budget.toolResultTokens { return outcome(whole.text, found: true, line: 1) }
        let fileName = (loaded.shown as NSString).lastPathComponent
        if context.readPaths.contains(loaded.shown), !context.question.localizedCaseInsensitiveContains(fileName) {
            return outcome(
                "\(loaded.shown) has \(loaded.lines.count) lines and sections of it were already read above. Use search with this file as the path, or read_file with a line number, or answer.",
                found: false,
                line: nil
            )
        }
        let digest = try await Extractor.digest(of: loaded, context: context, maxCharacters: cap)
        return outcome(digest.text, found: digest.found, line: digest.firstLine)
    }

    static func loadFile(_ path: String, context: ToolContext) async throws -> FileTools.LoadedFile {
        // Always enforce realpath confinement and secret-file refusal before consulting the client or disk.
        let resolved = try context.workspace.resolve(path)
        let shown = context.workspace.relative(resolved)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
        guard !isDirectory.boolValue else { throw WorkspaceError.notAFile(shown) }
        if let readClientFile = context.readClientFile,
           let text = await readClientFile(resolved),
           text.utf8.count <= FileTools.maxFileBytes,
           !text.utf8.contains(0) {
            var lines = text.components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            return FileTools.LoadedFile(file: resolved, shown: shown, lines: lines)
        }
        return try FileTools.load(context.workspace, path: path)
    }
}

/// Chunked extraction: read a file too large for the budget by asking the model, one chunk at a time and with
/// no tools, which lines help answer the question. Every quoted line is checked against the file, so the
/// digest holds only text that is really there.
enum Extractor {
    static func render(_ quotes: [Quote]) -> String {
        quotes.map { "\($0.line): " + ($0.text.count > 600 ? String($0.text.prefix(600)) + "..." : $0.text) }.joined(separator: "\n")
    }

    static func digest(of loaded: FileTools.LoadedFile, context: ToolContext, maxCharacters: Int) async throws -> (text: String, found: Bool, firstLine: Int?) {
        let split = await Chunker.split(lines: loaded.lines, targetTokens: Budget.chunkTokens, maxChunks: Budget.maxChunks, counter: context.counter)
        var quotes: [Quote] = []
        var skipped = 0
        for (index, chunk) in split.chunks.enumerated() {
            try Task.checkCancellation()
            do {
                let raw = try await InferencePriority.scan(onPause: { context.progress("Paused scan for chat") }) {
                    context.progress("Scanning \(loaded.shown), lines \(chunk.first)-\(chunk.last) (part \(index + 1) of \(split.chunks.count))")
                    return try await context.model.extract(question: context.question, path: loaded.shown, chunk: chunk)
                }
                quotes += QuoteCheck.verify(raw, lines: loaded.lines, range: chunk.first...chunk.last)
            } catch is ModelFailure {
                // A refused or failed chunk loses that chunk only.
                skipped += 1
            }
        }
        let total = loaded.lines.count
        var tail = ""
        if split.covered < total { tail += "\nOnly lines 1-\(split.covered) of \(total) were scanned. Use search with this file as the path to look further." }
        if skipped > 0 { tail += "\n\(skipped) part\(skipped == 1 ? "" : "s") could not be scanned." }
        guard !quotes.isEmpty else {
            return ("\(loaded.shown) has \(total) lines, too long to show whole. No line looked relevant to the question. Use search with this file as the path, or read_file with a line number." + tail, false, nil)
        }
        let header = "\(loaded.shown) has \(total) lines, too long to show whole. Lines relevant to the question:\n"
        var body = render(quotes)
        if header.count + body.count + tail.count > maxCharacters {
            // Too many quotes to keep: one more model call picks the best, checked against the file again.
            context.progress("Condensing what was found in \(loaded.shown)")
            let budget = Budget.characters(forTokens: Budget.chunkTokens)
            let input = String(body.prefix(budget))
            let picked: [Quote]?
            do {
                picked = try await InferencePriority.scan(onPause: { context.progress("Paused scan for chat") }) {
                    return try await context.model.merge(question: context.question, quotes: input)
                }
            } catch is ModelFailure {
                picked = nil
            }
            if let picked {
                let verified = QuoteCheck.verify(picked, lines: loaded.lines, range: 1...total)
                if !verified.isEmpty { quotes = verified; body = render(quotes) }
            }
            while header.count + body.count + tail.count > maxCharacters, quotes.count > 1 {
                quotes.removeLast()
                body = render(quotes)
            }
        }
        return (header + body + tail, true, quotes.first?.line)
    }
}
