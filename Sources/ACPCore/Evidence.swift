import Foundation

/// One thing the agent found this turn: a tool call and its (already capped) result.
public struct Evidence: Sendable, Equatable {
    public enum Kind: String, Sendable { case search, read, list, note }
    public let kind: Kind
    /// The call as shown to the model, e.g. `search "AppleFMClient" in .`. Also the key for spotting repeats.
    public let call: String
    public let text: String
    /// False for errors and empty results.
    public let found: Bool
    /// Relative paths this result showed the model.
    public let paths: Set<String>
    /// The file whose contents were shown, for `read`.
    public let readPath: String?

    public init(kind: Kind, call: String, text: String, found: Bool, paths: Set<String> = [], readPath: String? = nil) {
        self.kind = kind; self.call = call; self.text = text; self.found = found; self.paths = paths; self.readPath = readPath
    }
}

/// What the agent knows so far in a turn. It replaces a model transcript: every model call gets a fresh
/// rendering sized to the budget, with the newest results in full and older ones shrunk.
public struct EvidenceLedger: Sendable {
    public private(set) var entries: [Evidence] = []
    public static let digestCharacters = 700

    public init() {}

    public mutating func add(_ evidence: Evidence) { entries.append(evidence) }
    /// True when this exact call was already made, whether it worked or failed.
    public func has(call: String) -> Bool { entries.contains { $0.call == call } }
    public var isEmpty: Bool { !entries.contains { $0.kind != .note } }
    public var hasFindings: Bool { entries.contains { $0.found && $0.kind != .note } }
    public var readPaths: Set<String> { Set(entries.compactMap { $0.found ? $0.readPath : nil }) }
    public var seenPaths: Set<String> { entries.reduce(into: Set<String>()) { $0.formUnion($1.paths) } }

    /// The lines of an older result worth keeping: the header, lines that mention a keyword, then the first lines.
    public static func digest(_ evidence: Evidence, keywords: [String], limit: Int = digestCharacters) -> String {
        guard evidence.text.count > limit else { return evidence.text }
        let lines = evidence.text.components(separatedBy: "\n")
        var kept: [String] = lines.first.map { [$0] } ?? []
        var used = kept.first?.count ?? 0
        let lowered = keywords.map { $0.lowercased() }
        let matching = lines.dropFirst().filter { line in let l = line.lowercased(); return lowered.contains { l.contains($0) } }
        for line in matching + lines.dropFirst().filter({ !matching.contains($0) }) {
            let clipped = line.count > 220 ? String(line.prefix(220)) + "..." : line
            if used + clipped.count + 1 > limit - 30 { break }
            kept.append(clipped)
            used += clipped.count + 1
        }
        return kept.joined(separator: "\n") + "\n(shortened)"
    }

    /// Numbered findings, oldest first, within `budgetCharacters`. Newest results are kept whole; older ones
    /// are shortened, and the oldest are left out with a note once there is no room.
    public func render(budgetCharacters: Int, keywords: [String]) -> String {
        guard !entries.isEmpty else { return "(nothing yet)" }
        var remaining = budgetCharacters
        var blocks: [(index: Int, text: String)] = []
        var dropped = 0
        for (index, entry) in entries.enumerated().reversed() {
            let header = "[\(index + 1)] \(entry.call) ->\n"
            let full = header + entry.text
            if full.count <= remaining {
                blocks.append((index, full)); remaining -= full.count + 2
                continue
            }
            let short = header + Self.digest(entry, keywords: keywords)
            if short.count <= remaining {
                blocks.append((index, short)); remaining -= short.count + 2
            } else {
                dropped += 1
            }
        }
        var text = blocks.sorted { $0.index < $1.index }.map(\.text).joined(separator: "\n\n")
        if dropped > 0 { text = "(\(dropped) earlier finding\(dropped == 1 ? "" : "s") left out for space)\n\n" + text }
        return text
    }
}
