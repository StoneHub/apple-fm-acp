import Foundation

public enum WorkspaceError: Error, Equatable, CustomStringConvertible {
    case rootNotFound(String)
    case outsideWorkspace(String)
    case secret(String)
    case notFound(String)
    case notADirectory(String)
    case notAFile(String)
    case unreadable(String)

    public var description: String {
        switch self {
        case .rootNotFound(let p): return "Working directory not found: \(p)"
        case .outsideWorkspace(let p): return "Error: \(p) is outside the working directory. Only paths inside it can be read."
        case .secret(let p): return "Error: \(p) looks like a secrets file (keys, tokens or passwords), so this agent does not read it."
        case .notFound(let p): return "Error: no such file or directory: \(p)"
        case .notADirectory(let p): return "Error: \(p) is not a directory. Use read_file for files."
        case .notAFile(let p): return "Error: \(p) is a directory. Use list_dir for directories."
        case .unreadable(let p): return "Error: \(p) is not a readable text file."
        }
    }
}

/// Files that usually hold credentials. They are refused by name, before anything is read, in both
/// read_file and search. Erring towards refusal is intended: a wrongly refused file costs one answer.
public enum SecretFiles {
    /// Anything inside these folders.
    static let folders: Set<String> = [".ssh", ".aws", ".gnupg", ".azure", ".kube", ".docker", ".git"]
    static let names: Set<String> = [
        ".netrc", "_netrc", ".npmrc", ".pypirc", ".git-credentials", ".htpasswd", ".dockercfg", ".pgpass",
        "credentials", "master.key", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"
    ]
    static let extensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "kdbx", "ppk", "secret", "secrets", "tfstate", "tfvars"
    ]
    /// `.env.example` and the like document variable names without values.
    static let harmlessEnvSuffixes: Set<String> = ["example", "sample", "template", "dist", "defaults"]
    /// A data or config file whose name contains one of `markers` is treated as a secret store.
    static let markers = ["secret", "credential", "token", "apikey", "api_key", "api-key", "password", "service-account", "serviceaccount"]
    static let dataExtensions: Set<String> = ["", "json", "yml", "yaml", "toml", "txt", "ini", "cfg", "conf", "properties", "plist", "xml", "env"]

    /// `relativePath` is relative to the working directory. A folder is secret only by the folder rule, so a
    /// source folder called `tokens` stays listable.
    public static func isSecret(_ relativePath: String, isDirectory: Bool = false) -> Bool {
        let parts = relativePath.lowercased().split(separator: "/").map(String.init)
        guard let name = parts.last else { return false }
        if parts.dropLast().contains(where: { folders.contains($0) }) || folders.contains(name) { return true }
        if isDirectory { return false }
        if names.contains(name) { return true }
        if name == ".env" || name.hasSuffix(".env") { return true }
        if name.hasPrefix(".env.") { return !harmlessEnvSuffixes.contains(String(name.dropFirst(5))) }
        if name.hasPrefix("id_"), !name.hasSuffix(".pub"), names.contains(String(name.prefix(while: { $0 != "." }))) { return true }
        let ext = name.contains(".") ? String(name.split(separator: ".").last ?? "") : ""
        if extensions.contains(ext) { return true }
        if dataExtensions.contains(ext), markers.contains(where: { name.contains($0) }) { return true }
        return false
    }
}

/// The session's working directory, plus any extra folders the client attached, and the only places the tools
/// may read. Every path is resolved through `realpath`, so `..` and symlinks that lead outside are rejected.
public struct Workspace: Sendable, Equatable {
    public let root: String
    /// Extra roots from the client (T3 Code's tracked folders). The model sees each as a top-level folder `name/`.
    public let extras: [Extra]

    public struct Extra: Sendable, Equatable {
        public let name: String
        public let root: String
    }

    public init(root: String, additional: [String] = []) throws {
        guard let real = Self.directory(root) else { throw WorkspaceError.rootNotFound(root) }
        self.root = real
        var extras: [Extra] = []
        var taken = Set(((try? FileManager.default.contentsOfDirectory(atPath: real)) ?? []).map { $0.lowercased() })
        for path in additional.prefix(32) {
            // Missing folders and ones already inside the workspace are skipped, not errors.
            guard let extra = Self.directory(path), extra != real, !extra.hasPrefix(real + "/"),
                  !extras.contains(where: { $0.root == extra }) else { continue }
            let base = URL(fileURLWithPath: extra).lastPathComponent
            var name = base
            var n = 2
            while taken.contains(name.lowercased()) { name = "\(base)-\(n)"; n += 1 }
            taken.insert(name.lowercased())
            extras.append(Extra(name: name, root: extra))
        }
        self.extras = extras
    }

    static func directory(_ path: String) -> String? {
        guard path.hasPrefix("/"), let real = realPath(path) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return real
    }

    /// Every root the tools may search: the working directory first, then the extras.
    public var roots: [String] { [root] + extras.map(\.root) }

    static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// The absolute real path for a model-supplied path, or an error when it leaves the root, names a secrets
    /// file, or does not exist. The secrets check runs on both the path as written and the path it resolves
    /// to, so a harmless-looking symlink to `.env` is refused too.
    public func resolve(_ path: String?) throws -> String {
        var trimmed = (path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Models wrap paths in quotes or backticks often enough to be worth forgiving.
        trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "`'\""))
        if trimmed.isEmpty || trimmed == "." || trimmed == "./" { return root }
        let joined = trimmed.hasPrefix("/") ? trimmed : mapped(trimmed)
        // Check the textual form first so a missing path outside the root is reported as outside, not as missing.
        let lexical = URL(fileURLWithPath: joined).standardizedFileURL.path
        guard contains(lexical) || Self.realPath(joined).map(contains) == true else {
            throw WorkspaceError.outsideWorkspace(trimmed)
        }
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: joined, isDirectory: &isDirectory)
        if SecretFiles.isSecret(relative(lexical), isDirectory: isDirectory.boolValue) { throw WorkspaceError.secret(trimmed) }
        guard let real = Self.realPath(joined) else { throw WorkspaceError.notFound(trimmed) }
        guard contains(real) else { throw WorkspaceError.outsideWorkspace(trimmed) }
        if SecretFiles.isSecret(relative(real), isDirectory: isDirectory.boolValue) { throw WorkspaceError.secret(trimmed) }
        return real
    }

    /// A relative path, with a leading extra-folder name mapped to that folder.
    public func mapped(_ relativePath: String) -> String {
        let first = relativePath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? relativePath
        if let extra = extras.first(where: { $0.name == first }) {
            return extra.root + relativePath.dropFirst(first.count)
        }
        return root + "/" + relativePath
    }

    public func contains(_ absolutePath: String) -> Bool {
        roots.contains { absolutePath == $0 || absolutePath.hasPrefix($0 + "/") }
    }

    /// The path as shown to the model: relative to the root, "." for the root itself, `name/...` in an extra.
    public func relative(_ absolutePath: String) -> String {
        if absolutePath == root { return "." }
        if absolutePath.hasPrefix(root + "/") { return String(absolutePath.dropFirst(root.count + 1)) }
        for extra in extras {
            if absolutePath == extra.root { return extra.name }
            if absolutePath.hasPrefix(extra.root + "/") { return extra.name + "/" + absolutePath.dropFirst(extra.root.count + 1) }
        }
        return absolutePath
    }
}
