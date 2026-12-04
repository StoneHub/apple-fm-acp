import ACPCore
import Foundation

/// stdout carries protocol messages only, one JSON object per line. Writes are serialized.
final class StdoutWriter: Sendable {
    private let lock = NSLock()

    func send(_ message: JSONValue) {
        var data = JSONRPC.encodeLine(message)
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        try? FileHandle.standardOutput.write(contentsOf: data)
    }

    func sessionUpdate(sessionId: String, _ update: JSONValue) {
        send(JSONRPC.notification(method: "session/update", params: ["sessionId": .string(sessionId), "update": update]))
    }
}

/// Diagnostics go to stderr. Prompts, replies and file contents are never logged.
func log(_ message: String) {
    FileHandle.standardError.write(Data("apple-fm-acp: \(message)\n".utf8))
}

/// A failure the client should show as-is.
struct AgentError: Error {
    let code: Int
    let message: String
    init(_ message: String, code: Int = -32000) { self.message = message; self.code = code }
}

/// Sends JSON-RPC requests from the agent to the client (such as `fs/read_text_file`) and matches replies by id.
actor ClientBridge {
    private let writer: StdoutWriter
    private var nextId: Int64 = 1
    private var pending: [Int64: CheckedContinuation<JSONValue, any Error>] = [:]

    init(writer: StdoutWriter) { self.writer = writer }

    func call(_ method: String, params: JSONValue) async throws -> JSONValue {
        let id = nextId
        nextId += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                writer.send(JSONRPC.request(id: .int(id), method: method, params: params))
            }
        } onCancel: {
            Task { await self.cancelCall(id) }
        }
    }

    func resolve(id: JSONValue, result: JSONValue?, error: JSONValue?) {
        guard case .int(let key) = id, let continuation = pending.removeValue(forKey: key) else { return }
        if let error {
            let message = error["message"]?.stringValue ?? "Client error"
            continuation.resume(throwing: AgentError(message))
        } else {
            continuation.resume(returning: result ?? .null)
        }
    }

    func failAll() {
        let all = pending
        pending.removeAll()
        for continuation in all.values { continuation.resume(throwing: CancellationError()) }
    }

    private func cancelCall(_ id: Int64) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
    }
}
