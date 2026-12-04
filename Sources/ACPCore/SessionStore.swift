import CryptoKit
import Foundation

/// One remembered exchange. The agent already trims these to the recap budget before saving.
public struct Turn: Codable, Equatable, Sendable {
    public var user: String
    public var assistant: String
    public init(user: String, assistant: String) { self.user = user; self.assistant = assistant }
}

/// Saves each session's recent turns so a client can reopen a thread after the agent restarts.
///
/// One small JSON file per session, readable only by this user, under
/// `~/Library/Application Support/apple-fm-acp/sessions` (or `APPLE_FM_ACP_STATE_DIR`).
/// Files untouched for `maxAge` are removed when the store opens. Failures are silent: memory is a convenience.
public struct SessionStore: Sendable {
    public let directory: URL
    public static let maxAge: TimeInterval = 30 * 24 * 60 * 60

    struct Record: Codable {
        var cwd: String
        var turns: [Turn]
    }

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> SessionStore {
        if let override = environment["APPLE_FM_ACP_STATE_DIR"], !override.isEmpty {
            return SessionStore(directory: URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("sessions"))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return SessionStore(directory: support.appendingPathComponent("apple-fm-acp/sessions", isDirectory: true))
    }

    /// The file for a session id. Ids come from the client on load, so anything unusual is hashed.
    func file(for sessionId: String) -> URL {
        let safe = !sessionId.isEmpty && sessionId.count <= 100
            && sessionId.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let name = safe ? sessionId : SHA256.hash(data: Data(sessionId.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }

    /// Turns saved for this session, or empty. A session saved for a different folder is not restored.
    public func load(sessionId: String, cwd: String) -> [Turn] {
        guard let data = try? Data(contentsOf: file(for: sessionId)),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.cwd == cwd else { return [] }
        return record.turns
    }

    public func save(sessionId: String, cwd: String, turns: [Turn]) {
        guard let data = try? JSONEncoder().encode(Record(cwd: cwd, turns: turns)) else { return }
        let target = file(for: sessionId)
        let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if (try? FileManager.default.replaceItemAt(target, withItemAt: temp)) == nil {
            try? FileManager.default.removeItem(at: temp)
        }
    }

    /// Removes session files not written within `maxAge`.
    public func prune(now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        for file in files where file.pathExtension == "json" {
            let modified = (try? file.resourceValues(forKeys: keys))?.contentModificationDate ?? now
            if now.timeIntervalSince(modified) > Self.maxAge { try? FileManager.default.removeItem(at: file) }
        }
    }
}
