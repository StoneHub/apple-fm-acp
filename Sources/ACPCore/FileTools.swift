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
        /// How the query was matched: "exact", "case-insensitive", "words", "longest word", or "none".
        public let mode: String
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "into", "what", "where", "which", "when", "does", "how",
        "are", "was", "were", "has", "have", "its", "use", "used", "uses", "often", "defined", "definition", "file",
        "files", "code", "project", "repo", "repository", "function", "class", "find", "show", "tell", "about", "many",
        "much", "there", "their", "they", "you", "your", "can", "will", "would", "should", "not", "any", "all",
        // "where is X set": the verb, which as a substring matches `Set<`, "offset" and "reset".
        "set"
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
        var lone = ""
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
            if found.isEmpty, wordsOnly {
                // No line holds two of the words. The longest one found is the most telling on its own.
                for word in words {
                    found = scan(workspace, files: files.paths, name: word) { $0.range(of: word, options: [.literal, .caseInsensitive]) != nil }
                    if !found.isEmpty { mode = "longest word"; lone = word; break }
                }
            }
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
        let what = mode == "words" ? words.joined(separator: " ") : mode == "longest word" ? lone : needle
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
        return result.mode == "words" && !result.hits.isEmpty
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
        // Collect then sort so results do not depend on directory order. The working directory's files stay ahead
        // of the attached folders': between equal hits, the project's own rule beats a mention next door.
        var files: [String] = []
        for start in starts {
        var inRoot: [String] = []
        defer { files += inRoot.sorted() }
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: start), includingPropertiesForKeys: keys) else { continue }
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            // Symlinks are never followed: one could point outside the working directory.
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            if values?.isRegularFile == true, !SecretFiles.isSecret(workspace.relative(url.path)) { inRoot.append(url.path) }
            if files.count + inRoot.count >= maxFilesScanned { break }
        }
        }
        return (files, files.count >= maxFilesScanned)
    }

    static func scan(_ workspace: Workspace, files: [String], name: String, matches: (String) -> Bool) -> [(hit: Hit, score: Double, focus: String)] {
        var found: [(hit: Hit, score: Double, focus: String)] = []
        for file in files {
            guard let text = readText(file) else { continue }
            let shown = workspace.relative(file)
            let isTest = isTestPath(shown)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where matches(line) {
                found.append((Hit(path: shown, line: index + 1, text: line, isDefinition: declares(line, name), isTest: isTest), quotesQuestion(line) ? 0.5 : 1, name))
                if found.count >= 400 { return found }
            }
        }
        return found
    }

    /// A line that quotes a question ("where do credentials live?") in a comment, test or prompt. It holds the
    /// asker's words, so it matched best, but it is someone asking, not the answer: left out of a question's
    /// word search and ranked last in the others.
    static func quotesQuestion(_ line: String) -> Bool {
        line.range(of: #""[^"]{6,}\?[")]"#, options: .regularExpression) != nil
    }

    public static func isTestPath(_ path: String) -> Bool {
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
                if count >= need, candidates.count < 20_000, !quotesQuestion(line) {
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

    // MARK: declarations

    /// A named declaration in a code file (func, type, case, or a member/top-level let or var) that a question's
    /// words point at. Line numbers are 1-based.
    public struct Declaration: Sendable, Equatable {
        public let path: String
        public let line: Int
        public let name: String
        /// The declaration line, trimmed.
        public let text: String
        /// The lines worth showing: the declaration with its comment and body, or for a one-line member the
        /// enclosing type (a constant means little without its neighbours).
        public let first: Int
        public let last: Int
        public let score: Double
        /// A question word is part of the declared name, as opposed to only its body or enclosing type.
        public let namesTerm: Bool
        /// How many distinct question words the name, enclosing type or body hold.
        public let covered: Int
    }

    static let codeExtensions: Set<String> = [
        "swift", "py", "ts", "tsx", "js", "jsx", "mjs", "kt", "java", "rs", "go", "c", "h", "m", "mm", "cc", "cpp", "hpp",
        "cs", "rb", "php", "scala", "sh", "zsh", "bash"
    ]
    static let declarationModifiers: Set<String> = [
        "public", "private", "fileprivate", "internal", "open", "static", "final", "override", "mutating", "nonisolated",
        "indirect", "lazy", "weak", "unowned", "required", "convenience", "dynamic", "optional",
        "async", "export", "default", "abstract", "pub", "protected", "readonly", "declare"
    ]
    /// Words that stand in for each other often enough in questions about code ("chat" for `isConversation`).
    static let synonymGroups: [[String]] = [
        ["chat", "conversation"], ["reply", "response", "answer"], ["limit", "max", "maximum", "cap", "budget"],
        ["length", "size", "tokens", "characters"], ["stored", "store", "save", "saved", "persist"],
        ["decide", "choose", "route", "select"], ["delete", "remove"], ["error", "failure", "fail"]
    ]
    /// Dropped from a search as filler, but in a short question ("chat vs project") they are the subject.
    static let softWords: Set<String> = ["project", "code", "file", "function", "class"]

    /// `answerReplyTokens` → answer, reply, tokens; `read_file` → read, file.
    public static func nameParts(_ identifier: String) -> [String] {
        var parts: [String] = []
        var current = ""
        let characters = Array(identifier)
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { parts.append(current); current = "" }
                continue
            }
            // A new word starts at lower→Upper ("replyTokens") and before the last capital of a run ("ACPCore").
            if character.isUppercase, let previous = current.last,
               previous.isLowercase || previous.isNumber || (index + 1 < characters.count && characters[index + 1].isLowercase) {
                parts.append(current); current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { parts.append(current) }
        return parts.map { $0.lowercased() }
    }

    static let controlKeywords: Set<String> = [
        "if", "for", "while", "switch", "catch", "return", "new", "throw", "await", "super", "constructor", "init", "guard", "case"
    ]

    /// The name and keyword a line declares, or nil. `let` and `var` count only on type members and top-level
    /// lines (`maxValueIndent`), not locals inside a function body. Also recognizes Python top-level constants
    /// (`MAX_LIMIT = 50`) and TypeScript/JS class members when `inClass` is true.
    static func declaredName(_ line: String, maxValueIndent: Int = 4, inClass: Bool = false) -> (name: String, keyword: String)? {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        guard let start = trimmed.first, start.isLetter || start == "@" else { return nil }
        let tokens = trimmed.prefix(200).split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true)
        var sawModifier = false
        for (index, token) in tokens.enumerated().prefix(6) {
            let word = String(token)
            if word.hasPrefix("@") || declarationModifiers.contains(word) { sawModifier = true; continue }
            // `class func`, `class var`.
            if word == "class", index + 1 < tokens.count, ["func", "var", "let"].contains(String(tokens[index + 1])) { sawModifier = true; continue }
            if word == "case" || definitionKeywords.contains(word) {
                guard index + 1 < tokens.count else { return nil }
                let name = String(tokens[index + 1].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                guard name.count >= 2, name.first?.isNumber == false else { return nil }
                // A switch's `case .x:` or `case x:` is not a declaration.
                if word == "case", trimmed.hasSuffix(":") { return nil }
                if ["let", "var", "const"].contains(word), indent(line) > maxValueIndent { return nil }
                return (name, word)
            }
            // Top-level ALL_CAPS constant (Python `DEFAULT_LIMIT = 40` or `DEFAULT_LIMIT: int = 40`).
            if index == 0, indent(line) == 0, let name = pythonConstantName(String(trimmed)) {
                return (name, "const")
            }
            // TypeScript/JS class members only inside a class body (prevents false hits on `useEffect(() => {`, etc.).
            if inClass, indent(line) <= maxValueIndent {
                let tail = trimmed[token.startIndex...]
                if let paren = tail.firstIndex(of: "("), paren < token.endIndex {
                    let name = String(tail[..<paren])
                    let afterOpen = tail[tail.index(after: paren)...]
                    if let close = afterOpen.firstIndex(of: ")") {
                        let inside = afterOpen[..<close]
                        let afterClose = afterOpen[afterOpen.index(after: close)...].drop { $0 == " " || $0 == "\t" }
                        let hasCallArgs = inside.contains("(") || inside.contains("=>") || inside.contains("\"") || inside.contains("'") || inside.contains("`")
                        if name.count >= 2, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                           name.first?.isNumber == false, !controlKeywords.contains(name),
                           !hasCallArgs, !afterClose.hasPrefix("=>"),
                           afterClose.hasPrefix("{") || afterClose.hasPrefix(":") {
                            return (name, "function")
                        }
                    }
                }
                if sawModifier {
                    let name = String(word.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                    let afterName = tail.dropFirst(name.count).drop { $0 == " " || $0 == "\t" }
                    if name.count >= 2, name.first?.isNumber == false, !controlKeywords.contains(name),
                       (afterName.hasPrefix("=") && !afterName.hasPrefix("==")) || afterName.hasPrefix(":") || afterName.hasPrefix("?:") {
                        return (name, "const")
                    }
                }
            }
            return nil
        }
        return nil
    }

    static func pythonConstantName(_ trimmed: String) -> String? {
        let name = String(trimmed.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
        guard name.count >= 3, name.first?.isUppercase == true,
              name.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }),
              name.filter(\.isUppercase).count >= 2 else { return nil }
        let rest = trimmed.dropFirst(name.count).drop { $0 == " " || $0 == "\t" }
        if rest.hasPrefix("=") && !rest.hasPrefix("==") { return name }
        if rest.hasPrefix(":"), let eq = rest.firstIndex(of: "="), !rest[eq...].hasPrefix("==") { return name }
        return nil
    }

    static func indent(_ line: String) -> Int {
        var width = 0
        for character in line {
            if character == " " { width += 1 } else if character == "\t" { width += 4 } else { break }
        }
        return width
    }

    /// The question's words as matched against declaration names: identifiers split into their parts.
    static func declarationTerms(_ question: String) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        func add(_ word: String) {
            for part in nameParts(word) where part.count >= 3 && !stopWords.contains(part) {
                let stemmed = stem(part)
                if seen.insert(stemmed).inserted { terms.append(stemmed) }
            }
        }
        keywords(question).forEach(add)
        if terms.count < 3 {
            for raw in question.lowercased().split(whereSeparator: { !$0.isLetter }) where softWords.contains(String(raw)) {
                if seen.insert(String(raw)).inserted { terms.append(String(raw)) }
            }
        }
        return Array(terms.prefix(8))
    }

    static func synonyms(of term: String) -> [String] {
        synonymGroups.filter { group in group.contains { stem($0) == term } }.flatMap { $0 }.map(stem).filter { $0 != term }
    }

    /// Declarations in the workspace's code files that the question's words point at, best first. A word in the
    /// declared name counts most, then one in the enclosing type's name, then one in the comment or body; rare
    /// words count for more, and a declaration covering more of the question beats one that covers a single word.
    public static func declarations(_ workspace: Workspace, question: String, limit: Int = 6) -> [Declaration] {
        let terms = declarationTerms(question)
        guard !terms.isEmpty else { return [] }
        let alternates = terms.map(synonyms)
        let exactNames = Set(keywords(question).filter(looksLikeIdentifier).map { $0.lowercased() })
        let asksHow = question.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("how")
        struct Parsed {
            let path: String; let line: Int; let indent: Int; let name: String; let keyword: String; let text: String
            let first: Int; let last: Int; let parent: Int?; let body: String; let isTest: Bool
        }
        var parsed: [Parsed] = []
        var lineCounts = [Int](repeating: 0, count: terms.count)
        var totalLines = 0
        for file in collectFiles(workspace, start: workspace.root).paths {
            guard codeExtensions.contains(URL(fileURLWithPath: file).pathExtension.lowercased()), let text = readText(file) else { continue }
            let shown = workspace.relative(file)
            let isTest = isTestPath(shown)
            let lines = text.components(separatedBy: "\n")
            totalLines += lines.count
            var inString = false
            // Indices into `parsed` of the declarations still open at this line, outermost first.
            var open: [Int] = []
            for (index, line) in lines.enumerated() {
                let lowered = line.prefix(2_000).lowercased()
                for (i, term) in terms.enumerated() where lowered.contains(term) { lineCounts[i] += 1 }
                let wasInString = inString
                if (line.components(separatedBy: "\"\"\"").count - 1) % 2 == 1 { inString.toggle() }
                guard !wasInString, !line.allSatisfy(\.isWhitespace) else { continue }
                let width = indent(line)
                let closer = line.drop { $0 == " " || $0 == "\t" }.first.map { ")]}".contains($0) } ?? false
                // A line at or left of an open declaration ends it, unless it is that declaration's own `}` or `) {`.
                while let top = open.last, width < parsed[top].indent || (width == parsed[top].indent && !closer) { open.removeLast() }
                let inClass = open.last.map { parsed[$0].keyword == "class" } ?? false
                guard let (name, keyword) = declaredName(line, inClass: inClass) else { continue }
                while let top = open.last, parsed[top].indent >= width { open.removeLast() }
                let end = blockEnd(lines, from: index)
                var docStart = index
                while docStart > 0, isComment(lines[docStart - 1]) { docStart -= 1 }
                let body = lines[docStart...end].joined(separator: "\n").prefix(6_000).lowercased()
                parsed.append(Parsed(path: shown, line: index + 1, indent: width, name: name, keyword: keyword,
                                     text: line.trimmingCharacters(in: .whitespaces), first: docStart + 1, last: end + 1,
                                     parent: open.last, body: String(body), isTest: isTest))
                open.append(parsed.count - 1)
            }
        }
        let weights = lineCounts.map { log(Double(totalLines + 1) / Double($0 + 1)) + 0.2 }
        func holds(_ parts: [String], _ term: String) -> Bool { parts.contains { $0.hasPrefix(term) || (term.count >= 4 && term.hasPrefix($0) && $0.count >= 4) } }
        var found: [Declaration] = []
        for entry in parsed {
            let own = nameParts(entry.name)
            let outer = entry.parent.map { nameParts(parsed[$0].name) } ?? []
            let length = Double(entry.last - entry.first + 1)
            let bodyFactor = min(1, 30 / length)
            let isValue = ["let", "var", "const", "case"].contains(entry.keyword)
            var score = 0.0
            var covered = 0
            var namesTerm = false
            for (i, term) in terms.enumerated() {
                var best = 0.0
                // A value whose whole name is the word (`let tools`) says more than a part of a longer name (`ToolInput`).
                if holds(own, term) { best = own.count == 1 && isValue ? 3 : 2; namesTerm = true }
                else if alternates[i].contains(where: { holds(own, $0) }) { best = 1.4; namesTerm = true }
                else if holds(outer, term) { best = 1 }
                else if alternates[i].contains(where: { holds(outer, $0) }) { best = 0.7 }
                if best == 0 {
                    if entry.body.contains(term) { best = 0.5 * bodyFactor }
                    else if alternates[i].contains(where: entry.body.contains) { best = 0.35 * bodyFactor }
                }
                if best > 0 { covered += 1; score += best * weights[i] }
            }
            let exact = exactNames.contains(entry.name.lowercased())
            // A match in the body alone is a mention, which the line search already finds.
            guard exact || namesTerm else { continue }
            score *= Double(covered) / Double(terms.count)
            // "How does it ..." asks for behaviour: a function, not the constant or prompt text beside it.
            if asksHow, ["func", "def", "function", "fn"].contains(entry.keyword) { score *= 1.3 }
            if exact { score += 100; namesTerm = true }
            if entry.isTest { score *= 0.5 }
            // A one-line member is shown with its enclosing type, or a few lines either side of it in a long one.
            var first = entry.first, last = entry.last
            if entry.last - entry.line < 2 {
                if let parent = entry.parent.map({ parsed[$0] }), parent.last - parent.first < 40 { first = parent.first; last = parent.last }
                else { first = max(1, min(first, entry.line - 4)); last = entry.line + 8 }
            }
            found.append(Declaration(path: entry.path, line: entry.line, name: entry.name, text: entry.text,
                                     first: first, last: last, score: score, namesTerm: namesTerm, covered: covered))
        }
        return Array(found.enumerated().sorted { a, b in
            a.element.score == b.element.score ? a.offset < b.offset : a.element.score > b.element.score
        }.map(\.element).prefix(limit))
    }

    static func isComment(_ line: String) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        return trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*")
    }

    static let maxBlockLines = 200

    /// Index of the last line of the declaration starting at `from`: everything indented deeper, its own closing
    /// line, and for a `"""` string everything up to the closing quotes. Works for braces and for indentation.
    static func blockEnd(_ lines: [String], from: Int) -> Int {
        let base = indent(lines[from])
        var inString = (lines[from].components(separatedBy: "\"\"\"").count - 1) % 2 == 1
        var end = from
        var index = from + 1
        while index < lines.count, index - from < maxBlockLines {
            let line = lines[index]
            defer { index += 1 }
            if inString {
                end = index
                if (line.components(separatedBy: "\"\"\"").count - 1) % 2 == 1 { inString = false; if indent(line) <= base { break } }
                continue
            }
            if line.allSatisfy(\.isWhitespace) { continue }
            let width = indent(line)
            if width > base { end = index; continue }
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard width == base, let start = trimmed.first, ")]}".contains(start) else { break }
            end = index
            // `) -> T {` opens the body; a bare `}` closes the declaration.
            if !trimmed.hasSuffix("{") { break }
        }
        return end
    }

    /// Search rows for declarations, in the same `path:line: text` form as other hits. Just the declaration
    /// line: with its comment alongside, the model answered by repeating the comment.
    public static func rows(for declarations: [Declaration]) -> [String] {
        declarations.map { "\($0.path):\($0.line): \(String($0.text.prefix(maxLineCharacters)))  [definition]" }
    }

    /// Numbered lines `first...last` without blank lines, as many as fit in `maxCharacters`.
    /// When a large block is cut short, appends a compact outline of nested declarations in the remaining lines
    /// so functions/tools later in the block remain visible without spending another tool call.
    public static func block(_ loaded: LoadedFile, first: Int, last: Int, maxCharacters: Int) -> (text: String, first: Int, last: Int) {
        guard !loaded.lines.isEmpty else { return ("\(loaded.shown) is empty.", 0, 0) }
        let lower = min(max(first, 1), loaded.lines.count), upper = min(max(last, lower), loaded.lines.count)
        let fullCap = maxCharacters - 160
        var body: [(number: Int, row: String)] = []
        var used = 0
        var shownLast = lower
        for number in lower...upper {
            var line = loaded.lines[number - 1]
            if line.allSatisfy(\.isWhitespace) { continue }
            if line.count > 400 { line = String(line.prefix(400)) + "..." }
            let row = "\(number): \(line)"
            if used + row.count + 1 > fullCap, !body.isEmpty { break }
            body.append((number, row))
            used += row.count + 1
            shownLast = number
        }
        // Only reserve outline space when non-blank lines were actually dropped: trim body first, then build
        // the outline from the final `shownLast` so both ranges match and nothing trimmed is missed.
        var tail = ""
        let hasMoreCode = shownLast < upper && ((shownLast + 1)...upper).contains { !loaded.lines[$0 - 1].allSatisfy(\.isWhitespace) }
        if hasMoreCode {
            let trimmedCap = max(400, fullCap - 500)
            while body.count > 1, used > trimmedCap {
                used -= body.removeLast().row.count + 1
            }
            shownLast = body.last?.number ?? lower
            var outline: [String] = []
            var outlineUsed = 0
            for number in (shownLast + 1)...upper {
                let raw = loaded.lines[number - 1]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                let isNested = declaredName(raw, maxValueIndent: 0) != nil || trimmed.hasPrefix("@")
                guard isNested else { continue }
                let row = "\(number): \(String(trimmed.prefix(120)))"
                if outlineUsed + row.count + 1 > 460 || outline.count >= 12 { break }
                outline.append(row)
                outlineUsed += row.count + 1
            }
            tail = "\n(lines \(shownLast + 1)-\(upper) not shown)"
            if !outline.isEmpty {
                tail += "\nAlso in lines \(shownLast + 1)-\(upper):\n" + outline.joined(separator: "\n")
            }
        }
        let result = "\(loaded.shown) lines \(lower)-\(shownLast) of \(loaded.lines.count):\n" + body.map(\.row).joined(separator: "\n") + tail
        return (result, lower, shownLast)
    }

    /// Resolve definitions of constants referenced in `text` (such as `DEFAULT_BRIEF_LIMIT` or `Budget.maxChunks`)
    /// so two-hop questions get the underlying value without extra tool rounds.
    public static func referencedConstants(_ workspace: Workspace, in text: String, maxResults: Int = 6) -> [String] {
        var candidates: [(owner: String?, name: String)] = []
        var seen = Set<String>()
        func add(owner: String?, name: String) {
            // Skip method calls like `FileTools.isTestPath(` so we only look up constant references.
            guard !text.contains("\(name)(") else { return }
            let key = (owner ?? "") + "." + name
            guard seen.insert(key).inserted else { return }
            candidates.append((owner, name))
        }
        for raw in text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }) {
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if token.contains(".") {
                let parts = token.split(separator: ".")
                guard parts.count == 2 else { continue }
                let owner = String(parts[0]), member = String(parts[1])
                guard owner.count >= 2, owner.first?.isUppercase == true, owner.contains(where: \.isLowercase),
                      member.count >= 3, member.first?.isLowercase == true,
                      member.contains(where: \.isUppercase) || member.contains("_") else { continue }
                add(owner: owner, name: member)
            } else if token.count >= 4, token.contains("_"),
                      token.first?.isUppercase == true,
                      token.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }) {
                add(owner: nil, name: token)
            }
        }
        guard !candidates.isEmpty else { return [] }
        // Skip unqualified constants already defined inside `text` itself; keep owner-qualified ones (e.g. `let x = Budget.maxChunks`).
        let locallyDefined = Set(text.components(separatedBy: "\n").compactMap { line -> String? in
            let stripped = line.replacingOccurrences(of: #"^\d+:\s*"#, with: "", options: .regularExpression)
            return declaredName(stripped)?.name
        })
        let wanted = Array(candidates.filter { $0.owner != nil || !locallyDefined.contains($0.name) }.prefix(8))
        guard !wanted.isEmpty else { return [] }
        func declaresOwner(_ owner: String, in content: String) -> Bool {
            let escaped = NSRegularExpression.escapedPattern(for: owner)
            let pattern = #"\b(?:enum|struct|class|actor|extension|interface|protocol|object)\s+\#(escaped)\b"#
            return content.range(of: pattern, options: .regularExpression) != nil
        }
        let codeFiles = collectFiles(workspace, start: workspace.root).paths.filter {
            codeExtensions.contains(URL(fileURLWithPath: $0).pathExtension.lowercased())
        }
        var resolved: [String] = []
        var resolvedNames = Set<String>()
        for file in codeFiles {
            guard resolved.count < maxResults, resolvedNames.count < wanted.count, let content = readText(file) else { continue }
            let shown = workspace.relative(file)
            if isTestPath(shown) { continue }
            guard wanted.contains(where: { candidate in
                guard !resolvedNames.contains(candidate.name), content.contains(candidate.name) else { return false }
                return candidate.owner.map { declaresOwner($0, in: content) } ?? true
            }) else { continue }
            for (index, line) in content.components(separatedBy: "\n").enumerated() {
                guard let decl = declaredName(line), ["let", "var", "const"].contains(decl.keyword) else { continue }
                guard let match = wanted.first(where: { candidate in
                    guard candidate.name == decl.name, !resolvedNames.contains(decl.name) else { return false }
                    return candidate.owner.map { declaresOwner($0, in: content) } ?? true
                }) else { continue }
                resolvedNames.insert(match.name)
                resolved.append("\(shown):\(index + 1): \(String(line.trimmingCharacters(in: .whitespaces).prefix(maxLineCharacters)))")
                if resolved.count >= maxResults || resolvedNames.count >= wanted.count { break }
            }
        }
        return resolved
    }

    /// True when a declaration in the code is named by one of the question's words and holds all the others.
    /// Used with `mentionsTogether` to overrule a "conversation" guess ("how does it decide chat vs project?").
    public static func namesDeclaration(_ workspace: Workspace, message: String) -> Bool {
        let terms = declarationTerms(message)
        guard terms.count >= 2 else { return false }
        return declarations(workspace, question: message, limit: 1).first.map { $0.namesTerm && $0.covered == terms.count } ?? false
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
