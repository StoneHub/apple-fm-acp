import Foundation

/// The read-only file operations behind the agent's tools. Results are plain text sized by the caller's
/// character cap (see `Budget`), because the model has about 8,000 tokens for everything.
public enum FileTools {
    public static let maxListEntries = 80
    public static let maxLineCharacters = 240
    public static let maxSearchHits = 20
    public static let maxFileBytes = 1_000_000
    public static let maxFilesScanned = 5_000
    /// Directories a search never enters.
    public static let skippedDirectories: Set<String> = [
        ".git", "node_modules", ".build", "build", ".swiftpm", "DerivedData", "dist", ".next", "Pods", ".venv", "__pycache__",
        // Agent settings and skills: long prose that matches almost any question and crowded out the code.
        ".claude", ".codex", ".cursor", ".agents"
    ]

    // MARK: list_dir

    public static func listDir(_ workspace: Workspace, path: String?) throws -> (text: String, directory: String) {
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
        if directory == workspace.root { lines += workspace.extras.map { $0.name + "/ (attached folder)" } }
        if lines.isEmpty { lines.append("(empty directory)") }
        return ("Contents of \(workspace.relative(directory)):\n" + lines.joined(separator: "\n"), directory)
    }

    // MARK: read_file

    public struct LoadedFile: Sendable {
        /// Absolute real path.
        public let file: String
        /// Path relative to the working directory, as shown to the model.
        public let shown: String
        public let lines: [String]
        public init(file: String, shown: String, lines: [String]) {
            self.file = file; self.shown = shown; self.lines = lines
        }
    }

    public static func load(_ workspace: Workspace, path: String) throws -> LoadedFile {
        let file = try workspace.resolve(path)
        let shown = workspace.relative(file)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory)
        guard !isDirectory.boolValue else { throw WorkspaceError.notAFile(shown) }
        guard let text = readText(file) else { throw WorkspaceError.unreadable(shown) }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return LoadedFile(file: file, shown: shown, lines: lines)
    }

    /// Numbered whole lines from `from`, as many as fit in `maxCharacters`.
    public static func window(_ loaded: LoadedFile, from: Int, maxCharacters: Int) -> (text: String, first: Int, last: Int) {
        guard !loaded.lines.isEmpty else { return ("\(loaded.shown) is empty.", 0, 0) }
        let first = min(max(from, 1), loaded.lines.count)
        var body: [String] = []
        var used = 0
        var last = first - 1
        for number in first...loaded.lines.count {
            var line = loaded.lines[number - 1]
            if line.count > 600 { line = String(line.prefix(600)) + "..." }
            let row = "\(number): \(line)"
            if used + row.count + 1 > maxCharacters - 160, !body.isEmpty { break }
            body.append(row)
            used += row.count + 1
            last = number
        }
        var result = "\(loaded.shown) lines \(first)-\(last) of \(loaded.lines.count):\n" + body.joined(separator: "\n")
        if last < loaded.lines.count { result += "\n(lines \(last + 1)-\(loaded.lines.count) not shown)" }
        return (result, first, last)
    }

    // MARK: search

    public struct Hit: Sendable, Equatable {
        public let path: String
        public let line: Int
        public let text: String
        public let isDefinition: Bool
        public let isTest: Bool
    }

    public struct SearchResult: Sendable {
        public let text: String
        public let hits: [Hit]
        /// How the query was matched: "exact", "case-insensitive", "words", or "none".
        public let mode: String
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "into", "what", "where", "which", "when", "does", "how",
        "are", "was", "were", "has", "have", "its", "use", "used", "uses", "often", "defined", "definition", "file",
        "files", "code", "project", "repo", "repository", "function", "class", "find", "show", "tell", "about", "many",
        "much", "there", "their", "they", "you", "your", "can", "will", "would", "should", "not", "any", "all"
    ]

    /// Distinct searchable words of a question or query, longest first. Identifiers such as `AppleFMClient`,
    /// `snake_case` and `file.ext` survive whole; hyphenated prose words are split.
    public static func keywords(_ text: String) -> [String] {
        var seen = Set<String>()
        var words: [String] = []
        for raw in text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }) {
            let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
            let lowered = word.lowercased()
            guard word.count >= 3, !stopWords.contains(lowered), seen.insert(lowered).inserted else { continue }
            words.append(word)
        }
        return words.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
    }

    /// A crude stem so "refreshes" finds "refresh" and "posted" finds "POST". Matching is by substring.
    public static func stem(_ word: String) -> String {
        let lowered = word.lowercased()
        if lowered.hasSuffix("ss") { return lowered }
        for suffix in ["ing", "ed", "es", "s"] where lowered.hasSuffix(suffix) && lowered.count - suffix.count >= 4 {
            return String(lowered.dropLast(suffix.count))
        }
        return lowered
    }

    /// Search for `query` under `path`. Tries the exact text, then ignoring case, then lines that hold the
    /// query's rarer words, so a natural-language query still finds something. `wordsOnly` skips straight to
    /// the last: the harness uses it to look up a whole question.
    public static func search(_ workspace: Workspace, query: String, path: String?, maxCharacters: Int, wordsOnly: Bool = false, maxHits: Int = maxSearchHits) throws -> SearchResult {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "`'\""))
        guard !needle.isEmpty else { return SearchResult(text: "Error: the search text is empty.", hits: [], mode: "none") }
        let start = try workspace.resolve(path)
        let files = collectFiles(workspace, start: start)
        let words = keywords(needle)
        var mode = "exact"
        var found: [(hit: Hit, score: Double, focus: String)] = []
        if !wordsOnly || words.count <= 1 {
            let literal = wordsOnly ? (words.first ?? needle) : needle
            found = scan(workspace, files: files.paths, name: literal) { $0.range(of: literal, options: .literal) != nil }
            if found.isEmpty {
                mode = "case-insensitive"
                found = scan(workspace, files: files.paths, name: literal) { $0.range(of: literal, options: [.literal, .caseInsensitive]) != nil }
            }
        }
        if found.isEmpty, words.count > 1 {
            mode = "words"
            found = wordScan(workspace, files: files.paths, words: words)
        }
        let where_ = workspace.relative(start)
        guard !found.isEmpty else {
            return SearchResult(text: "No matches for \"\(needle)\" in \(where_).", hits: [], mode: "none")
        }
        // Best score first, then likely definitions, then source before tests: the model tends to stop at the first hit.
        let ranked = found.enumerated().sorted { a, b in
            if a.element.score != b.element.score { return a.element.score > b.element.score }
            let ra = rank(a.element.hit), rb = rank(b.element.hit)
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
        var lines: [String] = []
        var used = 0
        var shown: [Hit] = []
        for entry in ranked.prefix(maxHits) {
            let hit = entry.hit
            let label = hit.isDefinition ? "  [definition]" : (hit.isTest ? "  [test]" : "")
            let row = "\(hit.path):\(hit.line): \(excerpt(hit.text, around: entry.focus))\(label)"
            if used + row.count + 1 > maxCharacters - 200, !lines.isEmpty { break }
            lines.append(row)
            used += row.count + 1
            shown.append(hit)
        }
        let note = mode == "exact" ? "" : mode == "words" ? " (lines with the most telling words)" : " (ignoring case)"
        let what = mode == "words" ? words.joined(separator: " ") : needle
        var result = "Matches for \"\(what)\" in \(where_)\(note), most likely first:\n" + lines.joined(separator: "\n")
        if shown.count < found.count || files.truncated {
            result += "\n(\(found.count - shown.count) more matches not shown)"
        }
        return SearchResult(text: result, hits: shown, mode: mode)
    }

    /// True when one line of the workspace holds two or more of the message's search words. Used to overrule a
    /// "conversation" guess for questions the project's files plainly speak to ("where do credentials live?").
    public static func mentionsTogether(_ workspace: Workspace, message: String) -> Bool {
        guard keywords(message).count >= 2,
              let result = try? search(workspace, query: message, path: ".", maxCharacters: 2_000, wordsOnly: true, maxHits: 1) else { return false }
        return !result.hits.isEmpty
    }

    /// True when the message names a code identifier (camelCase, snake_case or file.ext) that appears verbatim in
    /// the workspace. Such a question is about the code even when the chat already mentioned the name.
    public static func namesIdentifier(_ workspace: Workspace, message: String) -> Bool {
        let identifiers = keywords(message).filter(looksLikeIdentifier)
        guard !identifiers.isEmpty else { return false }
        let files = collectFiles(workspace, start: workspace.root).paths
        return identifiers.prefix(3).contains { name in
            !scan(workspace, files: files, name: name) { $0.range(of: name, options: .literal) != nil }.isEmpty
        }
    }

    static func looksLikeIdentifier(_ word: String) -> Bool {
        guard word.count >= 4 else { return false }
        if word.contains("_") || word.contains(".") { return true }
        let scalars = Array(word.unicodeScalars)
        return zip(scalars, scalars.dropFirst()).contains { CharacterSet.lowercaseLetters.contains($0) && CharacterSet.uppercaseLetters.contains($1) }
    }

    /// The part of a long line around the match, so two similar hits can be told apart.
    static func excerpt(_ line: String, around needle: String) -> String {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.count > maxLineCharacters else { return text }
        let position = text.range(of: needle, options: [.literal, .caseInsensitive]).map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
        let from = max(0, min(position - 60, text.count - maxLineCharacters))
        let slice = text.dropFirst(from).prefix(maxLineCharacters)
        return (from > 0 ? "..." : "") + slice + (from + maxLineCharacters < text.count ? "..." : "")
    }

    static func collectFiles(_ workspace: Workspace, start: String) -> (paths: [String], truncated: Bool) {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: start, isDirectory: &isDirectory)
        guard isDirectory.boolValue else { return ([start], false) }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        // A search from the top covers the attached folders too.
        let starts = start == workspace.root ? workspace.roots : [start]
        // Collect then sort so results do not depend on directory order.
        var files: [String] = []
        for start in starts {
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: start), includingPropertiesForKeys: keys) else { continue }
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            // Symlinks are never followed: one could point outside the working directory.
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            if values?.isRegularFile == true, !SecretFiles.isSecret(workspace.relative(url.path)) { files.append(url.path) }
            if files.count >= maxFilesScanned { break }
        }
        }
        return (files.sorted(), files.count >= maxFilesScanned)
    }

    static func scan(_ workspace: Workspace, files: [String], name: String, matches: (String) -> Bool) -> [(hit: Hit, score: Double, focus: String)] {
        var found: [(hit: Hit, score: Double, focus: String)] = []
        for file in files {
            guard let text = readText(file) else { continue }
            let shown = workspace.relative(file)
            let isTest = isTestPath(shown)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where matches(line) {
                found.append((Hit(path: shown, line: index + 1, text: line, isDefinition: declares(line, name), isTest: isTest), 1, name))
                if found.count >= 400 { return found }
            }
        }
        return found
    }

    static func isTestPath(_ path: String) -> Bool {
        let lowered = path.lowercased()
        return lowered.contains("test") || lowered.contains("spec") || lowered.contains("fixture") || lowered.contains("mock")
    }

    /// Lines scored by which of `words` they hold. A word found on few lines counts for more than one found
    /// everywhere (in a repository called TailOps, "TailOps" says nothing), and test files count for less.
    static func wordScan(_ workspace: Workspace, files: [String], words: [String]) -> [(hit: Hit, score: Double, focus: String)] {
        let stems = Array(words.prefix(12)).map(stem)
        var lineCounts = [Int](repeating: 0, count: stems.count)
        var totalLines = 0
        var candidates: [(hit: Hit, mask: [Bool])] = []
        let need = stems.count == 1 ? 1 : 2
        for file in files {
            guard let text = readText(file) else { continue }
            let shown = workspace.relative(file)
            let isTest = isTestPath(shown)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                totalLines += 1
                guard !line.isEmpty else { continue }
                let lowered = line.prefix(2_000).lowercased()
                let mask = stems.map { lowered.contains($0) }
                var count = 0
                for (i, hit) in mask.enumerated() where hit { lineCounts[i] += 1; count += 1 }
                if count >= need, candidates.count < 20_000 {
                    candidates.append((Hit(path: shown, line: index + 1, text: line, isDefinition: declares(line, words[0]), isTest: isTest), mask))
                }
            }
        }
        let weights = lineCounts.map { log(Double(totalLines + 1) / Double($0 + 1)) + 0.2 }
        return candidates.map { candidate in
            var score = 0.0
            var rarest = 0
            var rarestWeight = -1.0
            for (i, hit) in candidate.mask.enumerated() where hit {
                score += weights[i]
                if weights[i] > rarestWeight { rarestWeight = weights[i]; rarest = i }
            }
            return (candidate.hit, candidate.hit.isTest ? score * 0.8 : score, stems[rarest])
        }
    }

    static let definitionKeywords = [
        "struct", "class", "enum", "protocol", "actor", "func", "extension", "typealias", "def", "function",
        "interface", "type", "const", "let", "var", "fn", "trait", "impl", "module", "package"
    ]

    /// 0 for a line that declares the name, 1 for other source lines, then the same again for tests.
    static func rank(_ hit: Hit) -> Int {
        (hit.isDefinition ? 0 : 1) + (hit.isTest ? 2 : 0)
    }

    static func declares(_ line: String, _ needle: String) -> Bool {
        definitionKeywords.contains { line.contains("\($0) \(needle)") }
    }

    // MARK: shared

    /// UTF-8 text of a regular file under the size limit, or nil for binary, oversized or unreadable files.
    static func readText(_ file: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file),
              let size = attributes[.size] as? Int, size <= maxFileBytes,
              let data = FileManager.default.contents(atPath: file), !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
