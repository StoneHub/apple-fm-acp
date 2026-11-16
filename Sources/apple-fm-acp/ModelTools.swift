import ACPCore
import Foundation
import FoundationModels

/// What a tool does to the machine. v1 has read-only tools only.
enum ToolAccess: Sendable {
    case readOnly
    /// Seam for the next step (write_file, run_command): such a tool must be approved by the user through
    /// an ACP `session/request_permission` request before it runs.
    case needsPermission
}

/// Decides whether a tool call may run. `ReadOnlyGate` is the only gate in v1. A later gate sends
/// `session/request_permission` to the client and awaits the reply (`JSONRPC.Incoming.response`).
protocol PermissionGate: Sendable {
    func allows(tool: String, access: ToolAccess, toolCallId: String) async -> Bool
}

struct ReadOnlyGate: PermissionGate {
    func allows(tool: String, access: ToolAccess, toolCallId: String) async -> Bool {
        if case .readOnly = access { return true }
        return false
    }
}

/// Shared by a session's tools: confines paths, reports each call to the client, and limits how much tool
/// output one turn may add to the 8k-token context.
final class ToolContext: Sendable {
    static let maxCallsPerTurn = 5
    static let maxCharactersPerTurn = 6_000

    let sessionId: String
    let workspace: Workspace
    let writer: StdoutWriter
    let gate: any PermissionGate
    private let budget = Budget()

    private final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var characters = 0
        func reset() { lock.lock(); calls = 0; characters = 0; lock.unlock() }
        func take() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard calls < ToolContext.maxCallsPerTurn, characters < ToolContext.maxCharactersPerTurn else { return false }
            calls += 1
            return true
        }
        func spend(_ count: Int) { lock.lock(); characters += count; lock.unlock() }
    }

    init(sessionId: String, workspace: Workspace, writer: StdoutWriter, gate: any PermissionGate = ReadOnlyGate()) {
        self.sessionId = sessionId; self.workspace = workspace; self.writer = writer; self.gate = gate
    }

    func beginTurn() { budget.reset() }

    /// Run one tool call. Failures are returned to the model as text so it can correct itself; throwing
    /// from a tool would abort the whole reply.
    func run(
        tool: String, title: String, kind: String, access: ToolAccess = .readOnly, input: JSONValue,
        operation: (Workspace) throws -> FileTools.Output
    ) async -> String {
        guard budget.take() else {
            return "Tool limit for this question reached. Answer now using what you already found."
        }
        let id = "call_" + UUID().uuidString.prefix(8).lowercased()
        writer.sessionUpdate(sessionId: sessionId, [
            "sessionUpdate": "tool_call", "toolCallId": .string(id), "title": .string(title),
            "kind": .string(kind), "status": "in_progress", "rawInput": input
        ])
        var failed = false
        var text: String
        var location: (path: String, line: Int?)?
        if await gate.allows(tool: tool, access: access, toolCallId: id) {
            do {
                let output = try operation(workspace)
                text = output.text
                location = output.location
            } catch let error as WorkspaceError {
                failed = true
                text = error.description
            } catch {
                failed = true
                text = "Error: \(tool) failed."
            }
        } else {
            failed = true
            text = "Error: \(tool) is not permitted."
        }
        budget.spend(text.count)
        var update: [String: JSONValue] = [
            "sessionUpdate": "tool_call_update", "toolCallId": .string(id),
            "status": failed ? "failed" : "completed",
            "content": [["type": "content", "content": ["type": "text", "text": .string(text)]]]
        ]
        if let location {
            var entry: [String: JSONValue] = ["path": .string(location.path)]
            if let line = location.line { entry["line"] = .int(Int64(line)) }
            update["locations"] = [.object(entry)]
        }
        writer.sessionUpdate(sessionId: sessionId, .object(update))
        return text
    }
}

struct ListDirTool: Tool {
    let context: ToolContext
    let name = "list_dir"
    let description = "List the files and folders in a directory of the project."

    @Generable
    struct Arguments {
        @Guide(description: "Directory path relative to the project root. Use \".\" for the root.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        let shown = arguments.path.isEmpty ? "." : arguments.path
        return await context.run(tool: name, title: "List \(shown)", kind: "read", input: ["path": .string(arguments.path)]) {
            try FileTools.listDir($0, path: arguments.path)
        }
    }
}

struct ReadFileTool: Tool {
    let context: ToolContext
    let name = "read_file"
    let description = "Read part of a text file in the project, with line numbers. Returns at most 120 lines per call."

    @Generable
    struct Arguments {
        @Guide(description: "File path relative to the project root.")
        var path: String
        @Guide(description: "First line to read, starting at 1. Omit to start at the top.")
        var startLine: Int?
        @Guide(description: "Last line to read. Omit to read up to 120 lines.")
        var endLine: Int?
    }

    func call(arguments: Arguments) async throws -> String {
        var input: [String: JSONValue] = ["path": .string(arguments.path)]
        var title = "Read \(arguments.path)"
        if let start = arguments.startLine { input["startLine"] = .int(Int64(start)); title += ":\(start)" }
        if let end = arguments.endLine {
            input["endLine"] = .int(Int64(end))
            title += arguments.startLine == nil ? ":1-\(end)" : "-\(end)"
        }
        return await context.run(tool: name, title: title, kind: "read", input: .object(input)) {
            try FileTools.readFile($0, path: arguments.path, startLine: arguments.startLine, endLine: arguments.endLine)
        }
    }
}

struct GrepTool: Tool {
    let context: ToolContext
    let name = "grep"
    let description = "Search the project's files for an exact piece of text, such as a type or function name. Returns matching lines as path:line: text."

    @Generable
    struct Arguments {
        @Guide(description: "The exact text to find, for example a name. Not a regular expression.")
        var pattern: String
        @Guide(description: "Directory or file to search, relative to the project root. Omit to search the whole project.")
        var path: String?
    }

    func call(arguments: Arguments) async throws -> String {
        var input: [String: JSONValue] = ["pattern": .string(arguments.pattern)]
        if let path = arguments.path { input["path"] = .string(path) }
        return await context.run(tool: name, title: "Search for \"\(arguments.pattern)\"", kind: "search", input: .object(input)) {
            try FileTools.grep($0, pattern: arguments.pattern, path: arguments.path)
        }
    }
}
