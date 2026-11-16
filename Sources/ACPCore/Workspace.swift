import Foundation

public enum WorkspaceError: Error, Equatable, CustomStringConvertible {
    case rootNotFound(String)
    case outsideWorkspace(String)
    case notFound(String)
    case notADirectory(String)
    case notAFile(String)
    case unreadable(String)

    public var description: String {
        switch self {
        case .rootNotFound(let p): return "Working directory not found: \(p)"
        case .outsideWorkspace(let p): return "Error: \(p) is outside the working directory. Only paths inside it can be read."
        case .notFound(let p): return "Error: no such file or directory: \(p)"
        case .notADirectory(let p): return "Error: \(p) is not a directory. Use read_file for files."
        case .notAFile(let p): return "Error: \(p) is a directory. Use list_dir for directories."
        case .unreadable(let p): return "Error: \(p) is not a readable text file."
        }
    }
}

/// The session's working directory and the only place the tools may read. Every path is resolved through
/// `realpath`, so `..` and symlinks that lead outside the root are rejected.
public struct Workspace: Sendable, Equatable {
    public let root: String

    public init(root: String) throws {
        guard root.hasPrefix("/"), let real = Self.realPath(root) else { throw WorkspaceError.rootNotFound(root) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw WorkspaceError.rootNotFound(root)
        }
        self.root = real
    }

    static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// The absolute real path for a model-supplied path, or an error when it leaves the root or does not exist.
    public func resolve(_ path: String?) throws -> String {
        let trimmed = (path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == "./" { return root }
        let joined = trimmed.hasPrefix("/") ? trimmed : root + "/" + trimmed
        // Check the textual form first so a missing path outside the root is reported as outside, not as missing.
        let lexical = URL(fileURLWithPath: joined).standardizedFileURL.path
        guard let real = Self.realPath(joined) else {
            throw contains(lexical) ? WorkspaceError.notFound(trimmed) : WorkspaceError.outsideWorkspace(trimmed)
        }
        guard contains(real) else { throw WorkspaceError.outsideWorkspace(trimmed) }
        return real
    }

    public func contains(_ absolutePath: String) -> Bool {
        absolutePath == root || absolutePath.hasPrefix(root + "/")
    }

    /// The path as shown to the model: relative to the root, "." for the root itself.
    public func relative(_ absolutePath: String) -> String {
        if absolutePath == root { return "." }
        if absolutePath.hasPrefix(root + "/") { return String(absolutePath.dropFirst(root.count + 1)) }
        return absolutePath
    }
}
