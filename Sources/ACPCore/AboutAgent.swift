import Foundation

/// What the agent knows about itself, and how it tells a question about itself from a question about the project.
///
/// Left to the step loop, "are you offline?" or "what model are you?" gets searched for in the project's files,
/// and the answer then describes whatever those files say. The harness routes these questions to a plain reply
/// that carries the facts below.
public enum AboutAgent {
    /// Patterns that ask about the assistant. Each ties the topic to "you", "your" or a whole short question, so
    /// "Can you explain the User model?" or "is this local variable used?" stay with the step loop.
    static let patterns: [NSRegularExpression] = [
        #"\b(who|what) are you\b"#,
        #"\bwho (made|built|created|trained) you\b"#,
        #"\b(what|which) (ai |language |model |afm )?(model|llm|ai|tier|version)( of [a-z ]+)? (are|r) (you|u)\b"#,
        #"\b(what|which) (ai |language )?(model|llm|ai|tier) (do|did) you (use|run)\b"#,
        #"\b(what|which) (ai |language )?(model|llm|ai|tier) (is|are) (running|this|you)\s*[?.!]*$"#,
        #"\bare (you|u) (an? |the |running |using |working |still |really |fully |completely |connected to )*(offline|online|local|locally|on[- ]device|private|connected|apple intelligence|afm|llm|ai|model|apple's)\b"#,
        #"\b(do|can|will|does|could) you (\w+ ){0,2}(offline|online|locally|on[- ]device|the internet|internet|the network|wi-?fi|the cloud)\b"#,
        #"\b(do|does|will|would) you (ever )?(send|upload|share|collect|track|phone home|need an? (account|api key|key))\b"#,
        #"\byour (model|llm|context window|context size|context|tier|name|limits|limitations|version|privacy)\b"#,
        #"\bhow (big|smart|large|capable) are you\b"#,
        #"\bwhat can you do\s*[?.!]*$"#,
        // Whole short questions about "this" or "it": the assistant, not a variable or view.
        #"^(is|does) (this|it) (\w+ ){0,2}(offline|on[- ]device|apple intelligence|afm|local|locally|private|the internet|the cloud)\s*[?.!]*$"#,
        #"^(what|which) (afm )?(tier|afm)\b[^?]{0,30}\??$"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Words that mean the person wants something in the project looked up or explained.
    static let projectCues: Set<String> = [
        "find", "where", "file", "files", "function", "method", "class", "struct", "enum", "protocol", "defined",
        "implement", "implemented", "handle", "handles", "handled", "search", "look", "read", "project", "repo",
        "readme", "explain", "module", "database", "app", "view", "variable", "layer", "cache", "auth", "sync",
        "parser", "test", "tests", "crash", "bug", "error", "build", "package", "swift", "ts", "py", "js", "json"
    ]

    static func normalized(_ message: String) -> String {
        message.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// True when `message` asks about the assistant itself (which model it is, whether it works offline, what it
    /// can do) rather than about the project's files.
    public static func isAboutAgent(_ message: String) -> Bool {
        let text = normalized(message)
        let words = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        guard words.isDisjoint(with: projectCues) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    /// Words that make up greetings, thanks and other small talk.
    static let smallTalkWords: Set<String> = [
        "hey", "heya", "hi", "hiya", "hello", "helo", "yo", "sup", "howdy", "greetings", "there", "again", "all",
        "thanks", "thank", "thx", "ty", "cheers", "please", "ok", "okay", "cool", "nice", "great", "awesome",
        "good", "morning", "afternoon", "evening", "night", "bye", "goodbye", "later", "see", "ya", "you", "u",
        "how", "how's", "are", "r", "is", "it", "going", "doing", "what's", "whats", "up", "ping", "anyone",
        "lol", "so", "well", "oh", "ah", "wow", "much", "very"
    ]
    /// At least one of these must be present, so "is it up?" or "yes please" is not taken for a greeting.
    static let smallTalkAnchors: Set<String> = [
        "hey", "heya", "hi", "hiya", "hello", "helo", "yo", "sup", "howdy", "greetings", "thanks", "thank", "thx",
        "ty", "cheers", "cool", "nice", "great", "awesome", "morning", "afternoon", "evening", "bye", "goodbye",
        "going", "doing", "ping"
    ]

    /// True when `message` is a greeting, thanks or other small talk with nothing to look up.
    public static func isSmallTalk(_ message: String) -> Bool {
        let words = normalized(message)
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        // A message with no words at all ("?", "...") has nothing to search for either.
        guard !words.isEmpty else { return true }
        guard words.count <= 6, words.allSatisfy(smallTalkWords.contains) else { return false }
        return words.contains(where: smallTalkAnchors.contains)
    }

    public enum PlainReply: Sendable, Equatable { case smallTalk, aboutAgent }

    /// The kind of plain reply `message` should get, or nil when the step loop should search the project.
    /// A message that comes with attached files is never small talk: the files are what it is about.
    public static func plainReply(for message: String, hasAttachments: Bool = false) -> PlainReply? {
        if isAboutAgent(message) { return .aboutAgent }
        if !hasAttachments && isSmallTalk(message) { return .smallTalk }
        return nil
    }

    /// Facts the model is given when it talks about itself.
    public static func facts(contextTokens: Int, variant: String?, version: String, client: String?) -> String {
        let host = client.map { " inside \($0)" } ?? ""
        let tier = variant.map { " The version macOS chose for this Mac is \($0)." } ?? ""
        return """
        About you: you are Apple's on-device foundation model, the language model built into macOS as part of Apple \
        Intelligence.\(tier) You run entirely on this Mac through apple-fm-acp \(version), an Agent Client Protocol agent\(host). \
        You work offline: nothing you read or write is sent over the internet, and no account or API key is used. \
        Your context window is \(contextTokens) tokens, so you see only a small part of a project at a time. \
        You can search, list and read the open project's files. You cannot edit files, run commands or use the web. \
        macOS picks the on-device model version from the Mac's hardware; this agent cannot switch to a larger or cloud model.
        """
    }
}
