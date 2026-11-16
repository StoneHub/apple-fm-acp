import Foundation

/// A run of whole lines, rendered as `number: text`.
public struct Chunk: Sendable, Equatable {
    public let first: Int
    public let last: Int
    public let text: String
}

public enum Chunker {
    /// Lines longer than this are cut inside a chunk; one minified line must not fill the window.
    public static let maxLineCharacters = 1_200

    static func row(_ number: Int, _ line: String) -> String {
        line.count > maxLineCharacters ? "\(number): \(line.prefix(maxLineCharacters))..." : "\(number): \(line)"
    }

    /// Split numbered lines on line boundaries into chunks of about `targetTokens`, measured with `counter`.
    /// Stops after `maxChunks`; `covered` is the last line included.
    public static func split(
        lines: [String], firstLine: Int = 1, targetTokens: Int, maxChunks: Int = .max, counter: any TokenCounter
    ) async -> (chunks: [Chunk], covered: Int) {
        var chunks: [Chunk] = []
        var start = 0
        // Learned from each measurement, so later chunks land near the target on the first try.
        var bytesPerToken = 3.2
        while start < lines.count, chunks.count < maxChunks {
            var count = take(lines, from: start, firstLine: firstLine, bytes: Int(Double(targetTokens) * bytesPerToken))
            var text = render(lines, start, count, firstLine)
            var measured = max(await counter.count(text), 1)
            bytesPerToken = min(max(Double(text.utf8.count) / Double(measured), 1.5), 8)
            if measured < targetTokens * 4 / 5, start + count < lines.count {
                // The estimate was too cautious: retake with the measured ratio.
                count = take(lines, from: start, firstLine: firstLine, bytes: Int(Double(targetTokens) * bytesPerToken))
                text = render(lines, start, count, firstLine)
                measured = max(await counter.count(text), 1)
            }
            while measured > targetTokens * 6 / 5, count > 1 {
                count = max(1, count * targetTokens / measured)
                text = render(lines, start, count, firstLine)
                measured = max(await counter.count(text), 1)
            }
            chunks.append(Chunk(first: firstLine + start, last: firstLine + start + count - 1, text: text))
            start += count
        }
        return (chunks, firstLine + start - 1)
    }

    private static func take(_ lines: [String], from start: Int, firstLine: Int, bytes: Int) -> Int {
        var used = 0
        var count = 0
        while start + count < lines.count {
            let size = row(firstLine + start + count, lines[start + count]).utf8.count + 1
            if count > 0, used + size > bytes { break }
            used += size
            count += 1
        }
        return count
    }

    private static func render(_ lines: [String], _ start: Int, _ count: Int, _ firstLine: Int) -> String {
        (start..<(start + count)).map { row(firstLine + $0, lines[$0]) }.joined(separator: "\n")
    }
}

/// A line the model says helps answer the question.
public struct Quote: Sendable, Equatable {
    public let line: Int
    public let text: String
    public init(line: Int, text: String) { self.line = line; self.text = text }
}

public enum QuoteCheck {
    static func normalize(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The model often copies the "123: " prefix along with the line.
        if let range = t.range(of: #"^\d+:\s?"#, options: .regularExpression) { t.removeSubrange(range) }
        return t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func matches(_ quote: String, _ line: String) -> Bool {
        guard quote.count >= 4, !line.isEmpty else { return false }
        if line.contains(quote) { return true }
        if line.count >= 8, quote.contains(line) { return true }
        // A long line is often quoted only at its start.
        return quote.count >= 24 && line.contains(quote.prefix(24))
    }

    /// Keep only quotes that really occur in `lines` (the file's lines; `range` is the chunk the model saw).
    /// Each result carries the real line number and the real text, so nothing the model wrote reaches the digest.
    public static func verify(_ quotes: [Quote], lines: [String], range: ClosedRange<Int>) -> [Quote] {
        var kept: [Int: String] = [:]
        let lower = max(range.lowerBound, 1), upper = min(range.upperBound, lines.count)
        guard lower <= upper else { return [] }
        for quote in quotes {
            let wanted = normalize(quote.text)
            var found: Int?
            if (lower...upper).contains(quote.line), matches(wanted, normalize(lines[quote.line - 1])) {
                found = quote.line
            } else {
                found = (lower...upper).first { matches(wanted, normalize(lines[$0 - 1])) }
            }
            if let found { kept[found] = lines[found - 1] }
        }
        return kept.keys.sorted().map { Quote(line: $0, text: kept[$0]!) }
    }
}
