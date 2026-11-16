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
