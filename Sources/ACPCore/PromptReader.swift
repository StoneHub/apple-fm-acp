import Foundation

/// The person's message from a `session/prompt`, without the context a client attaches around it.
///
/// Xcode puts its own guidance ahead of the message; with an 8,192-token window that crowded out a bare "Hey?".
/// Long text blocks ahead of the last one are dropped, and attached files become paths the tools can open
/// (their embedded text is never quoted, which also keeps secret files out of the prompt).
public struct UserPrompt: Sendable, Equatable {
    public let message: String
    public let attachments: [String]
    /// True when the message itself was too long and was cut.
    public let truncated: Bool
    /// Block kinds and sizes, never content. Safe for stderr.
    public let shape: String

    /// The text the step loop works from: the message, plus the attached files it may open.
    public var question: String {
        attachments.isEmpty ? message : message + "\n(Attached: " + attachments.prefix(5).joined(separator: ", ") + ")"
    }
}

public enum PromptReader {
    /// A text block longer than this, ahead of the last text block, is the client's context.
    static let contextLength = 600

    public static func read(_ blocks: [JSONValue], cap: Int) -> UserPrompt {
        var pieces: [String] = []
        var attachments: [String] = []
        var kinds: [String] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text":
                let text = (block["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                kinds.append("text \(text.count)")
                if blocks.count > 1, text.hasPrefix("<runtime_info>In case you're asked: you are running in T3 Code through "),
                   text.contains("</runtime_info>") { continue }
                if !text.isEmpty { pieces.append(withoutT3SenderNote(t3UserRequest(in: text))) }
            case "resource_link", "resource":
                let uri = block["uri"]?.stringValue ?? block["resource"]?["uri"]?.stringValue ?? "attachment"
                let path = displayPath(uri)
                attachments.append(path)
                kinds.append(block["type"]?.stringValue == "resource" ? "resource" : "link")
                // A file mentioned mid-message keeps its place by name ("Explain Budget.swift in detail").
                pieces.append((path as NSString).lastPathComponent)
            case let other:
                kinds.append(other ?? "untyped")
            }
        }
        // Text blocks ahead of the last one are the client's context: Xcode sends its guidance, then the project
        // structure, then what the person typed. Only when files are mentioned is the text split around them, and
        // then long text ahead of everything is still dropped.
        if attachments.isEmpty {
            pieces = Array(pieces.suffix(1))
        } else {
            while pieces.count > 1, pieces[0].count > contextLength { pieces.removeFirst() }
        }
        var message = pieces.joined(separator: " ")
        let truncated = message.count > cap
        if truncated { message = String(message.prefix(cap)) }
        let shape = "\(blocks.count) blocks [\(kinds.joined(separator: ", "))], message \(message.count)"
        return UserPrompt(message: message, attachments: attachments, truncated: truncated, shape: shape)
    }

    // T3 can wrap the user text in its own guidance and append a separate runtime block.
    // Neither is the user's message; Xcode's leading blocks still follow the rules above.
    private static func t3UserRequest(in text: String) -> String {
        let separator = "</t3_code_instructions>\n\n<user_request>\n"
        let end = "\n</user_request>"
        guard text.hasPrefix("<t3_code_instructions>"), text.hasSuffix(end),
              let boundary = text.range(of: separator) else { return text }
        return String(text[boundary.upperBound...].dropLast(end.count))
    }

    /// T3 marks a message another agent thread sent with "[T3 Code: … not the user.]". The small model took that to
    /// mean the facts in it belonged to someone else, and the note was saved into the conversation memory.
    static func withoutT3SenderNote(_ text: String) -> String {
        guard text.hasPrefix("[T3 Code: "), let close = text.range(of: "]\n") else { return text }
        let note = text[..<close.lowerBound]
        guard note.hasSuffix("not the user."), !note.contains("\n") else { return text }
        return text[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func displayPath(_ uri: String) -> String {
        guard uri.hasPrefix("file:") else { return uri }
        if let url = URL(string: uri) { return url.path }
        let path = uri.replacingOccurrences(of: "^file://(localhost)?", with: "", options: .regularExpression)
        return path.removingPercentEncoding ?? path
    }
}
