import Foundation

/// What the agent knows about itself, and how it tells a question about itself from a question about the project.
///
/// Left to the step loop, "are you offline?" or "what model are you?" gets searched for in the project's files,
/// and the answer then describes whatever those files say. The harness routes these questions to a plain reply
/// that carries the facts below.
public enum AboutAgent {
    /// Explicit questions about the assistant. These win even when the message also names project things
    /// ("Are you offline? I keep getting an error").
    static let strongPatterns: [NSRegularExpression] = [
        #"\bwho are (you|u)\b"#,
        #"^(so |ok |and )?what are (you|u)\s*[?.!]*$"#,
        #"\bwho (made|built|created|trained) (you|u)\b"#,
        #"\b(what|which) (ai |language |model |afm )?(model|llm|ai|tier)( of (apple intelligence|afm|the model))? (are|r) (you|u)( running| using| based on| exactly)?\s*([?.!]|$)"#,
        #"\bare (you|u) (an? |the |running |using |working |still |really |fully |completely |connected to |just |able to |able to work |able to run )*(offline|online|local|locally|on[- ]device|the internet|apple intelligence|afm|an? llm|apple's (model|llm|ai|on[- ]device|foundation))\b"#,
        #"\bhow (big|smart|large|capable) are (you|u)\b"#,
        #"\bwhat('s| is) your name\s*[?.!]*$"#,
        #"\bis your model (apple|afm|on[- ]device|local|offline|the )[^?]{0,30}[?.!]*$"#,
        #"\b(what|which) (model|llm|ai) (powers|runs|drives) ((you|u)\b|this( (agent|assistant|tool|thing))?\s*[?.!]*$)"#,
        #"\bis my (code|data|project|question|prompt)s? (sent|uploaded|shared)( anywhere| to (the cloud|apple|anyone|a server|the internet))?\s*[?.!]*$"#,
        // What the agent can do, which a search cannot answer: "can you run tests?" gets "I can't run commands".
        #"^(can|could|will) (you|u) (run|build|edit|execute|compile|commit|push|install|browse)( (the|my|this|these|any))?( (tests?|app|project|code|files?|commands?|it|things|the web|the internet))?\s*[?.!]*$"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Looser questions about the assistant, overruled when the message names project things. The model's own
    /// choice of a plain reply still gets the facts, so a miss here is not fatal.
    static let weakPatterns: [NSRegularExpression] = [
        #"(?<!how )(?<!why )(?<!when )(?<!where )(?<!which )(?<!what )\b(do|can|will|does|could) (you|u) (work|run|need|use|require|go|connect)( to)? (\w+ )?(offline|online|locally|on[- ]device|the internet|internet|the network|wi-?fi|the cloud)\b[^?.!]{0,30}[?.!]*$"#,
        #"(?<!how )(?<!why )(?<!when )(?<!where )(?<!which )(?<!what )\b(do|does|will) (you|u) (ever )?(send|upload|share|collect|track) (anything|any data|telemetry|data|my (code|data|files|questions|prompts|project))?( anywhere| to (the cloud|apple|anyone|a server|the internet))?\s*[?.!]*$"#,
        #"\b(do|does|will) (you|u|it|this) (ever )?phone home\s*[?.!]*$"#,
        #"\b(what|which) (ai |language )?(model|llm|ai|tier) (do|did) you (use|run)\s*([?.!]|$)"#,
        #"\b(what|which) (ai |language )?(model|llm|ai|tier) (is|are) (running|this)\s*[?.!]*$"#,
        #"\byour (llm|tier|context window|context size|limits|limitations)\b"#,
        #"\bwhat can (you|u) do\s*[?.!]*$"#,
        #"^(what|which) version are (you|u)\s*[?.!]*$"#,
        // Whole short questions about "this" or "it": the assistant, not a variable or view.
        #"^(is|does) (this|it) (run|running|work|working|use|using|need|needs) (\w+ )?(offline|locally|on[- ]device|apple intelligence|afm|without (the )?internet|(the )?internet)\s*[?.!]*$"#,
        #"^is (this|it) (apple intelligence|afm|on[- ]device|offline)\s*[?.!]*$"#,
        #"^(what|which) (afm tier|afm|tier)\s*[?.!]*$"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Words that mean the person wants something in the project looked up or explained.
    static let projectCues: Set<String> = [
        "find", "where", "file", "files", "function", "method", "class", "struct", "enum", "protocol", "defined",
        "implement", "implemented", "handle", "handles", "handled", "search", "look", "read", "project", "repo",
        "readme", "explain", "module", "database", "app", "view", "variable", "layer", "cache", "auth", "sync",
        "parser", "test", "tests", "crash", "bug", "error", "build", "package", "swift", "ts", "py", "js", "json",
        "codebase", "support", "mode", "feature", "user", "users", "events", "logs"
    ]

    static func normalized(_ message: String) -> String {
        message.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// True when `message` asks about the assistant itself (which model it is, whether it works offline, what it
    /// can do) rather than about the project's files.
    public static func isAboutAgent(_ message: String) -> Bool {
        let text = normalized(message)
        let range = NSRange(text.startIndex..., in: text)
        func matches(_ list: [NSRegularExpression]) -> Bool { list.contains { $0.firstMatch(in: text, range: range) != nil } }
        if matches(strongPatterns) { return true }
        let words = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        return words.isDisjoint(with: projectCues) && matches(weakPatterns)
    }

    /// Words that make up greetings, thanks and other small talk.
    static let smallTalkWords: Set<String> = [
        "hey", "heya", "hi", "hiya", "hello", "helo", "yo", "sup", "howdy", "greetings", "there", "again", "all",
        "thanks", "thank", "thx", "ty", "cheers", "please", "ok", "okay", "cool", "nice", "great", "awesome",
        "good", "morning", "afternoon", "evening", "night", "bye", "goodbye", "later", "see", "ya", "you", "u",
        "how", "how's", "are", "r", "is", "it", "going", "doing", "what's", "whats", "up", "ping", "anyone", "home",
        "lol", "so", "well", "oh", "ah", "wow", "much", "very"
    ]
    /// At least one of these must be present, so "is it up?" or "yes please" is not taken for a greeting.
    static let smallTalkAnchors: Set<String> = [
        "hey", "heya", "hi", "hiya", "hello", "helo", "yo", "sup", "howdy", "greetings", "thanks", "thank", "thx",
        "ty", "cheers", "cool", "nice", "great", "awesome", "morning", "afternoon", "evening", "bye", "goodbye",
        "ping"
    ]

    /// Whole-message greetings made only of common words ("How are you?", "you there?").
    static let greeting = try! NSRegularExpression(pattern:
        #"^((hey|hi|hello|yo) )?(how are (you|u)( doing)?|how'?s it going|how is it going|what'?s up|(are )?(you|u) there|anyone (there|home))\W*$"#)

    /// True when `message` is a greeting, thanks or other small talk with nothing to look up.
    public static func isSmallTalk(_ message: String) -> Bool {
        let words = normalized(message)
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        // A message with no words at all ("?", "...") has nothing to search for either.
        guard !words.isEmpty else { return message.rangeOfCharacter(from: .decimalDigits) == nil }
        guard words.count <= 6, words.allSatisfy(smallTalkWords.contains) else { return false }
        if words.contains(where: smallTalkAnchors.contains) { return true }
        let text = normalized(message)
        return greeting.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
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
