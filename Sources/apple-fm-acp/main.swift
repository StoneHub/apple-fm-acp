import ACPCore
import Foundation

// apple-fm-acp: an Agent Client Protocol agent over stdio, backed by Apple's on-device Foundation Model.

let agentVersion = "0.2.0"

if CommandLine.arguments.contains("--version") {
    print("apple-fm-acp \(agentVersion)")
    exit(0)
}
if CommandLine.arguments.contains("--availability") {
    // A quick check from a terminal; not part of the protocol.
    print(ModelAvailability.problem() ?? "available")
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--digest"), CommandLine.arguments.count > flag + 2 {
    // A terminal check of chunked extraction, not part of the protocol: apple-fm-acp --digest FILE QUESTION
    // prints the lines of FILE the model picked for QUESTION, after they were checked against the file.
    let file = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
    let question = CommandLine.arguments[(flag + 2)...].joined(separator: " ")
    do {
        let workspace = try Workspace(root: file.deletingLastPathComponent().path)
        let loaded = try FileTools.load(workspace, path: file.lastPathComponent)
        let context = ToolContext(workspace: workspace, question: question, model: OnDeviceModel(), counter: SystemTokenCounter()) { log($0) }
        print(try await Extractor.digest(of: loaded, context: context, maxCharacters: Budget.characters(forTokens: Budget.toolResultTokens)).text)
        exit(0)
    } catch {
        log("digest failed: \((error as? WorkspaceError)?.description ?? String(describing: type(of: error)))")
        exit(1)
    }
}

signal(SIGPIPE, SIG_IGN)

final class Sessions: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: AgentSession] = [:]
    func get(_ id: String) -> AgentSession? { lock.lock(); defer { lock.unlock() }; return sessions[id] }
    func set(_ id: String, _ session: AgentSession) { lock.lock(); sessions[id] = session; lock.unlock() }
    /// The client's name from `initialize`, so the model can say where it is running.
    private var client: String?
    var clientName: String? {
        get { lock.lock(); defer { lock.unlock() }; return client }
        set { lock.lock(); client = newValue; lock.unlock() }
    }
    /// Whether the client advertised `clientCapabilities.fs.readTextFile: true` (e.g. Xcode unsaved buffers).
    private var readsFiles = false
    var clientReadsFiles: Bool {
        get { lock.lock(); defer { lock.unlock() }; return readsFiles }
        set { lock.lock(); readsFiles = newValue; lock.unlock() }
    }
}

let writer = StdoutWriter()
let bridge = ClientBridge(writer: writer)
let sessions = Sessions()
let sessionStore = SessionStore.standard()
sessionStore.prune()

func openSession(id: String, params: JSONValue, restored: Bool) throws -> AgentSession {
    guard let cwd = params["cwd"]?.stringValue else { throw AgentError("cwd is required", code: JSONRPC.invalidParams) }
    let workspace: Workspace
    let additional = params["additionalDirectories"]?.arrayValue?.compactMap(\.stringValue) ?? []
    do { workspace = try Workspace(root: cwd, additional: additional) } catch {
        throw AgentError("Working directory not found: \(cwd)", code: JSONRPC.invalidParams)
    }
    let session = AgentSession(
        id: id, workspace: workspace, writer: writer, restored: restored,
        client: sessions.clientName, bridge: bridge, clientReadsFiles: sessions.clientReadsFiles, store: sessionStore
    )
    sessions.set(id, session)
    if !workspace.extras.isEmpty { log("session \(id) attached folders: \(workspace.extras.map(\.name).joined(separator: ", "))") }
    return session
}

func handleRequest(id: JSONValue, method: String, params: JSONValue) async {
    do {
        switch method {
        case "initialize":
            let info = params["clientInfo"]
            let name = (info?["title"]?.stringValue ?? info?["name"]?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
            sessions.clientName = name.map { String($0.prefix(60)) }.flatMap { $0.isEmpty ? nil : $0 }
            sessions.clientReadsFiles = params["clientCapabilities"]?["fs"]?["readTextFile"]?.boolValue ?? false
            // T3 Code offers ACP v2 and falls back to v1 when the reply has the v1 shape (no `info` key).
            // This agent speaks v1: `session/prompt` answers with the stop reason when the turn ends.
            writer.send(JSONRPC.result(id: id, [
                "protocolVersion": 1,
                "agentInfo": ["name": "apple-fm-acp", "title": "Apple Intelligence (on-device)", "version": .string(agentVersion)],
                "agentCapabilities": [
                    "loadSession": true,
                    "sessionCapabilities": ["resume": [:], "additionalDirectories": [:]],
                    "promptCapabilities": ["image": false, "audio": false, "embeddedContext": false],
                    "mcpCapabilities": ["http": false, "sse": false]
                ],
                "authMethods": []
            ]))
        case "authenticate":
            writer.send(JSONRPC.result(id: id, [:]))
        case "session/new":
            let session = try openSession(id: "fm-" + UUID().uuidString.lowercased(), params: params, restored: false)
            // Only the id is logged: params carry the client's MCP servers, whose env holds an authorization header.
            log("session \(session.id) started")
            writer.send(JSONRPC.result(id: id, ["sessionId": .string(session.id)]))
        case "session/load", "session/resume":
            // Recent turns are saved per session, so a reopened thread picks up where it left off.
            // History is not streamed back: T3 Code and Xcode keep their own transcript.
            guard let sessionId = params["sessionId"]?.stringValue else { throw AgentError("sessionId is required", code: JSONRPC.invalidParams) }
            if sessions.get(sessionId) == nil { _ = try openSession(id: sessionId, params: params, restored: true) }
            writer.send(JSONRPC.result(id: id, [:]))
        case "session/prompt":
            guard let sessionId = params["sessionId"]?.stringValue, let session = sessions.get(sessionId) else {
                throw AgentError("Unknown session", code: JSONRPC.invalidParams)
            }
            let prompt = PromptReader.read(params["prompt"]?.arrayValue ?? [], cap: Budget.characters(forTokens: Budget.questionTokens))
            // Block kinds and sizes only, so a client's prompt layout can be seen without its content.
            log("prompt in session \(sessionId): \(prompt.shape)")
            guard !prompt.message.isEmpty || !prompt.attachments.isEmpty else {
                throw AgentError("The prompt has no text. The on-device model only takes text.", code: JSONRPC.invalidParams)
            }
            let stopReason = try await session.prompt(prompt)
            writer.send(JSONRPC.result(id: id, ["stopReason": .string(stopReason)]))
        default:
            writer.send(JSONRPC.error(id: id, code: JSONRPC.methodNotFound, message: "Method not found: \(method)"))
        }
    } catch let error as AgentError {
        writer.send(JSONRPC.error(id: id, code: error.code, message: error.message))
    } catch {
        writer.send(JSONRPC.error(id: id, code: JSONRPC.internalError, message: "Internal error"))
    }
}

log("\(agentVersion) ready; model: \(ModelAvailability.problem() ?? "available")")

for try await line in FileHandle.standardInput.bytes.lines {
    guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
    switch try? JSONRPC.parse(line: line) {
    case .request(let id, let method, let params):
        if method == "session/prompt" {
            // A prompt runs for seconds; keep reading so `session/cancel` can arrive meanwhile.
            Task { await handleRequest(id: id, method: method, params: params) }
        } else {
            await handleRequest(id: id, method: method, params: params)
        }
    case .notification(let method, let params):
        if method == "session/cancel", let sessionId = params["sessionId"]?.stringValue {
            await sessions.get(sessionId)?.cancel()
        }
    case .response(let id, let result, let error):
        await bridge.resolve(id: id, result: result, error: error)
    case nil:
        writer.send(JSONRPC.error(id: .null, code: JSONRPC.parseError, message: "Parse error"))
    }
}
await bridge.failAll()
