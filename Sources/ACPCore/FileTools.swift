import Foundation

/// The read-only operations behind the model's tools. Every result is a short string: the model has about
/// 8,000 tokens for the whole conversation, so each call is capped well below that.
public enum FileTools {
    public static let maxResultCharacters = 2_000
    public static let maxListEntries = 80
    public static let maxReadLines = 120
    public static let maxLineCharacters = 200
    public static let maxGrepMatches = 20
    public static let maxFileBytes = 1_000_000
    public static let maxFilesScanned = 5_000
    /// Directories a search never enters.
    public static let skippedDirectories: Set<String> = [".git", "node_modules", ".build", "build", ".swiftpm", "DerivedData"]

    public struct Output: Sendable, Equatable {
        public let text: String
        /// Absolute path and optional line the call touched, for the client's follow-along view.
        public let location: (path: String, line: Int?)?

        public static func == (a: Output, b: Output) -> Bool {
            a.text == b.text && a.location?.path == b.location?.path && a.location?.line == b.location?.line
        }
    }

    // MARK: list_dir

    public static func listDir(_ workspace: Workspace, path: String?) throws -> Output {
        let directory = try workspace.resolve(path)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory)
        guard isDirectory.boolValue else { throw WorkspaceError.notADirectory(workspace.relative(directory)) }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0 != ".DS_Store" }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var lines: [String] = []
        for name in names.prefix(maxListEntries) {
            var entryIsDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: directory + "/" + name, isDirectory: &entryIsDirectory)
            lines.append(entryIsDirectory.boolValue ? name + "/" : name)
        }
        if names.count > maxListEntries { lines.append("... \(names.count - maxListEntries) more entries not shown") }
        if names.isEmpty { lines.append("(empty directory)") }
        let header = "Contents of \(workspace.relative(directory)):"
        return Output(text: cap(header + "\n" + lines.joined(separator: "\n")), location: (directory, nil))
    }

    // MARK: read_file

    public static func readFile(_ workspace: Workspace, path: String, startLine: Int?, endLine: Int?) throws -> Output {
        let file = try workspace.resolve(path)
        let shown = workspace.relative(file)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory)
        guard !isDirectory.boolValue else { throw WorkspaceError.notAFile(shown) }
        guard let text = readText(file) else { throw WorkspaceError.unreadable(shown) }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard !lines.isEmpty else { return Output(text: "\(shown) is empty.", location: (file, nil)) }

        let first = min(max(startLine ?? 1, 1), lines.count)
        let requestedLast = max(endLine ?? (first + maxReadLines - 1), first)
        var last = min(requestedLast, lines.count, first + maxReadLines - 1)
        // Fit whole lines into the character budget, leaving room for the header and the note.
        var body: [String] = []
        var used = 0
        for number in first...last {
            var line = lines[number - 1]
            if line.count > maxLineCharacters { line = String(line.prefix(maxLineCharacters)) + "..." }
            let row = "\(number): \(line)"
            if used + row.count + 1 > maxResultCharacters - 220, !body.isEmpty { last = number - 1; break }
            body.append(row)
            used += row.count + 1
        }
        var result = "\(shown) lines \(first)-\(last) of \(lines.count):\n" + body.joined(separator: "\n")
        if last < lines.count {
            result += "\n... more lines follow. Call read_file with startLine \(last + 1) to continue."
        }
        return Output(text: result, location: (file, first))
    }

    // MARK: grep

    public static func grep(_ workspace: Workspace, pattern: String, path: String?) throws -> Output {
        let needle = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return Output(text: "Error: pattern is empty.", location: nil) }
        let start = try workspace.resolve(path)
        var matches = search(workspace, start: start, needle: needle, caseSensitive: true)
        var note = ""
        if matches.found.isEmpty {
            matches = search(workspace, start: start, needle: needle, caseSensitive: false)
            if !matches.found.isEmpty { note = " (no exact-case match; showing case-insensitive matches)" }
        }
        guard !matches.found.isEmpty else {
            return Output(text: "No matches for \"\(needle)\" in \(workspace.relative(start)).", location: nil)
        }
        // Likely definitions first, then source before tests: the model tends to stop at the first hit.
        let ranked = matches.found.enumerated().sorted { a, b in
            let ra = rank(a.element, needle: needle), rb = rank(b.element, needle: needle)
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
        var lines: [String] = []
        for match in ranked.prefix(maxGrepMatches) {
            var text = match.text.trimmingCharacters(in: .whitespaces)
            if text.count > 160 { text = String(text.prefix(160)) + "..." }
            lines.append("\(match.path):\(match.line): \(text)")
        }
        var result = "Matches for \"\(needle)\"\(note), most likely definitions first:\n" + lines.joined(separator: "\n")
        let hidden = matches.found.count - min(matches.found.count, maxGrepMatches)
        if hidden > 0 || matches.truncated { result += "\n... more matches not shown. Narrow the pattern or the path." }
        let top = ranked[0]
        return Output(text: cap(result), location: (workspace.root + "/" + top.path, top.line))
    }

    struct Match { let path: String; let line: Int; let text: String }

    static func search(_ workspace: Workspace, start: String, needle: String, caseSensitive: Bool) -> (found: [Match], truncated: Bool) {
        var found: [Match] = []
        var scanned = 0
        let options: String.CompareOptions = caseSensitive ? [.literal] : [.literal, .caseInsensitive]
        func scan(_ file: String) -> Bool {
            scanned += 1
            guard let text = readText(file) else { return true }
            guard text.range(of: needle, options: options) != nil else { return true }
            let shown = workspace.relative(file)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.range(of: needle, options: options) != nil {
                found.append(Match(path: shown, line: index + 1, text: line))
                if found.count >= 200 { return false }
            }
            return scanned < maxFilesScanned
        }
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: start, isDirectory: &isDirectory)
        guard isDirectory.boolValue else {
            let finished = scan(start)
            return (found, !finished)
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: start), includingPropertiesForKeys: keys) else {
            return (found, false)
        }
        // Collect then sort so results do not depend on directory order.
        var files: [String] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            // Symlinks are never followed: one could point outside the working directory.
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            if values?.isRegularFile == true { files.append(url.path) }
            if files.count >= maxFilesScanned { break }
        }
        for file in files.sorted() where !scan(file) { return (found, true) }
        return (found, files.count >= maxFilesScanned)
    }

    static let definitionKeywords = [
        "struct", "class", "enum", "protocol", "actor", "func", "extension", "typealias", "def", "function",
        "interface", "type", "const", "let", "var", "fn", "trait", "impl", "module", "package"
    ]

    /// 0 for a line that declares the name, 1 for other source lines, then the same again for tests.
    static func rank(_ match: Match, needle: String) -> Int {
        let line = match.text
        let declares = definitionKeywords.contains { line.contains("\($0) \(needle)") }
        let lowered = match.path.lowercased()
        let isTest = lowered.contains("test") || lowered.contains("spec") || lowered.contains("fixture")
        return (declares ? 0 : 1) + (isTest ? 2 : 0)
    }

    // MARK: shared

    /// UTF-8 text of a regular file under the size limit, or nil for binary, oversized or unreadable files.
    static func readText(_ file: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file),
              let size = attributes[.size] as? Int, size <= maxFileBytes,
              let data = FileManager.default.contents(atPath: file), !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func cap(_ text: String) -> String {
        guard text.count > maxResultCharacters else { return text }
        return String(text.prefix(maxResultCharacters)) + "\n... output truncated."
    }
}
