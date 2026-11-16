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
    /// The start of each embedded file's text, by path, for files the tools cannot open (see `question(opening:)`).
    public var embeddedText: [String: String] = [:]

    /// The text the step loop works from: the message, plus the attached files it may open.
    public var question: String { question(quoting: { _ in false }, budget: 0) }

    /// The message plus attachments. Embedded files `shouldQuote` picks (ones the tools cannot open) are quoted in
    /// order, sharing `budget` characters in all, so the question stays within what the model can take.
    public func question(quoting shouldQuote: (String) -> Bool, budget: Int) -> String {
        guard !attachments.isEmpty else { return message }
        var text = message + "\n(Attached: " + attachments.prefix(5).joined(separator: ", ") + ")"
        var left = budget
        for path in attachments.prefix(5) where left > 0 && shouldQuote(path) {
            guard let excerpt = embeddedText[path] else { continue }
            let quoted = String(excerpt.prefix(left))
            text += "\n[Attached file: \(path)]\n" + quoted
            left -= quoted.count
        }
        return text
    }
}

public enum PromptReader {
    /// Tag names clients use to wrap the person's own words. Only read in an over-long single block, so a tag the
    /// person typed (`<input>`, `<message>`) is never taken for one.
    static let messageTags = ["user_query", "user-query", "userquery", "user_message", "user-message",
                              "user_request", "user-request"]
    /// A last paragraph longer than this is not treated as the message on its own.
    static let paragraphLimit = 600

    /// Read the content blocks of a prompt. `cap` is the most message characters the model can take.
    public static func read(_ blocks: [JSONValue], cap: Int) -> UserPrompt {
        var texts: [String] = []
        var attachments: [String] = []
        var dropped = 0
        var kinds: [String] = []
        var embedded: [String: String] = [:]
        // Text and file mentions in order, so text split around a mention can be put back together.
        var pieces: [(text: String, isFile: Bool)] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text":
                let text = block["text"]?.stringValue ?? ""
                texts.append(text)
                kinds.append("text \(text.count)")
                pieces.append((text.trimmingCharacters(in: .whitespacesAndNewlines), false))
            case "resource_link":
                if let uri = block["uri"]?.stringValue {
                    attachments.append(displayPath(uri))
                    pieces.append((block["name"]?.stringValue ?? (displayPath(uri) as NSString).lastPathComponent, true))
                }
                kinds.append("link")
            case "resource":
                let resource = block["resource"]
                let path = displayPath(resource?["uri"]?.stringValue ?? "attachment")
                attachments.append(path)
                pieces.append(((path as NSString).lastPathComponent, true))
                let size = resource?["text"]?.stringValue?.count ?? 0
                if let body = resource?["text"]?.stringValue { embedded[path] = String(body.prefix(3_000)) }
                dropped += size
                kinds.append("resource \(size)")
            case let other:
                kinds.append(other ?? "untyped")
            }
        }

        let nonEmpty = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        // A file mention between text blocks means the person's text was split around it ("Explain ", @file, " in detail").
        let splitAroundFiles = kinds.dropFirst().dropLast().contains { $0 == "link" || $0.hasPrefix("resource") }
        var message = nonEmpty.last ?? ""
        var keptLast = false
        var tagNames: [String] = []
        if nonEmpty.count > 1 {
            if splitAroundFiles {
                // The person's text was split around file mentions ("Explain ", @file, " in detail"): put it back
                // together with each file's name where it sat. Only a long block ahead of everything is context.
                var parts = pieces.filter { !$0.text.isEmpty }
                if let first = parts.first, !first.isFile, first.text.count > paragraphLimit {
                    dropped += first.text.count
                    parts.removeFirst()
                }
                message = parts.map(\.text).joined(separator: " ")
            } else {
                // Several text blocks: the last holds the person's words and earlier ones are the client's context.
                dropped += nonEmpty.dropLast().reduce(0) { $0 + $1.count }
            }
        } else if message.count > cap {
            // One block too long to use whole. A client may have wrapped its context, or the person's words, in
            // tags; failing that, the words that ask something come last.
            let original = message.count
            var rest = message
            var tagged: String?
            for section in sections(in: message) {
                tagNames.append(section.name)
                if messageTags.contains(section.name.lowercased()), !section.body.isEmpty {
                    tagged = section.body
                } else if section.body.count > 200 {
                    rest = rest.replacingOccurrences(of: section.whole, with: "")
                }
            }
            rest = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if let tagged {
                message = tagged
            } else if !rest.isEmpty {
                message = rest
            }
            if message.count > cap, let last = paragraphs(message).last, last.count <= paragraphLimit, last.count < message.count {
                message = last
                keptLast = true
            }
            dropped += original - message.count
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
        var prompt = UserPrompt(message: message, attachments: attachments, droppedCharacters: dropped,
                                keptLastParagraph: keptLast, truncated: truncated, shape: shape)
        prompt.embeddedText = embedded
        return prompt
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
        guard uri.hasPrefix("file:") else { return uri }
        if let url = URL(string: uri) { return url.path }
        // An unencoded URI ("file:///My Project/a.swift") is not a valid URL; strip the scheme instead.
        let path = uri.replacingOccurrences(of: "^file://(localhost)?", with: "", options: .regularExpression)
        return path.removingPercentEncoding ?? path
    }
}
