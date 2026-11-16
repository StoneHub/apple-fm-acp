import Foundation

/// What a `session/prompt` asks, separated from what the client attached around it.
///
/// Editors attach their own context to the person's message: Xcode adds its guidance and project details, and any
/// client can embed whole files. With an 8,192-token window that context crowds out the message itself (a bare
/// "Hey?" from Xcode once arrived as 3,840 characters of Xcode's text and set off a project search). The reader
/// keeps what the person typed, turns attached files into paths the tools can open, and drops the rest.
public struct UserPrompt: Sendable, Equatable {
    /// What the person typed, as well as it can be told apart.
    public let message: String
    /// Files the client attached, as paths or URIs. The step loop can open them with its tools.
    public let attachments: [String]
    /// Characters of client context that were left out.
    public let droppedCharacters: Int
    /// True when the person's own text was too long and only its last paragraph was kept.
    public let keptLastParagraph: Bool
    /// True when the message was still too long and was cut to `cap` characters.
    public let truncated: Bool
    /// Block kinds, sizes and tag names, never content. Safe for stderr.
    public let shape: String

    /// The text the step loop works from: the message, plus the attached files it may open.
    public var question: String {
        guard !attachments.isEmpty else { return message }
        return message + "\n(Attached: " + attachments.prefix(5).joined(separator: ", ") + ")"
    }
}

public enum PromptReader {
    /// Tag names that wrap the person's own words.
    static let messageTags = ["user_query", "user-query", "userquery", "query", "user_message", "user-message",
                              "user_request", "user-request", "request", "question", "message", "prompt", "input", "user"]
    /// A last paragraph longer than this is not treated as the message on its own.
    static let paragraphLimit = 600

    /// Read the content blocks of a prompt. `cap` is the most message characters the model can take.
    public static func read(_ blocks: [JSONValue], cap: Int) -> UserPrompt {
        var texts: [String] = []
        var attachments: [String] = []
        var dropped = 0
        var kinds: [String] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text":
                let text = block["text"]?.stringValue ?? ""
                texts.append(text)
                kinds.append("text \(text.count)")
            case "resource_link":
                if let uri = block["uri"]?.stringValue { attachments.append(displayPath(uri)) }
                kinds.append("link")
            case "resource":
                let resource = block["resource"]
                attachments.append(displayPath(resource?["uri"]?.stringValue ?? "attachment"))
                let size = resource?["text"]?.stringValue?.count ?? 0
                dropped += size
                kinds.append("resource \(size)")
            case let other:
                kinds.append(other ?? "untyped")
            }
        }

        // Tagged sections: a message tag holds the person's words; any other long tagged section is context.
        var tagged: String?
        var tagNames: [String] = []
        var untagged: [String] = []
        for text in texts {
            var rest = text
            for section in sections(in: text) {
                tagNames.append(section.name)
                if messageTags.contains(section.name.lowercased()) {
                    tagged = section.body
                    rest = rest.replacingOccurrences(of: section.whole, with: "")
                } else if section.body.count > 200 {
                    dropped += section.whole.count
                    rest = rest.replacingOccurrences(of: section.whole, with: "")
                }
            }
            let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { untagged.append(trimmed) }
        }

        var message: String
        var keptLast = false
        if let tagged, !tagged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            dropped += untagged.reduce(0) { $0 + $1.count }
            message = tagged
        } else {
            message = untagged.joined(separator: "\n\n")
            if message.isEmpty { message = texts.last ?? "" }
            if message.count > cap {
                // Too long to use whole. The words that ask something come last: a separate short last block,
                // or else the last paragraph.
                let pieces = untagged.count > 1 ? untagged : paragraphs(message)
                if let last = pieces.last, last.count <= paragraphLimit, pieces.count > 1 {
                    dropped += message.count - last.count
                    message = last
                    // Earlier separate blocks are the client's context, dropped quietly. Only cutting the
                    // person's own block down to its last paragraph is worth a note.
                    keptLast = untagged.count == 1
                }
            }
        }
        message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var truncated = false
        if message.count > cap {
            message = String(message.prefix(cap))
            truncated = true
        }

        var shape = "\(blocks.count) block\(blocks.count == 1 ? "" : "s") [\(kinds.joined(separator: ", "))]"
        if !tagNames.isEmpty { shape += " tags [\(Set(tagNames).sorted().joined(separator: ", "))]" }
        shape += ", message \(message.count), dropped \(dropped)"
        return UserPrompt(message: message, attachments: attachments, droppedCharacters: dropped,
                          keptLastParagraph: keptLast, truncated: truncated, shape: shape)
    }

    struct Section { let name: String; let body: String; let whole: String }

    /// Top-level `<name ...>body</name>` sections. Names are letters, digits, `_` and `-`.
    static func sections(in text: String) -> [Section] {
        guard let pattern = try? NSRegularExpression(pattern: "<([A-Za-z][A-Za-z0-9_-]{0,40})(?:\\s[^>]*)?>(.*?)</\\1\\s*>",
                                                     options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            Section(name: ns.substring(with: match.range(at: 1)),
                    body: ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines),
                    whole: ns.substring(with: match.range))
        }
    }

    static func paragraphs(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func displayPath(_ uri: String) -> String {
        if uri.hasPrefix("file:"), let url = URL(string: uri) { return url.path }
        return uri
    }
}
