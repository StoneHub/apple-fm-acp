import Foundation

/// What the agent knows about itself, and how it tells a question about itself from a question about the project.
///
/// Left to the step loop, "are you offline?" or "what model are you?" gets searched for in the project's files,
/// and the answer then describes whatever those files say. The harness routes these questions to a plain reply
/// that carries the facts below.
public enum AboutAgent {
    /// Phrases that ask about the assistant whatever else the message says.
    static let directPhrases = [
        "who are you", "what are you", "who made you", "who built you", "who created you", "who trained you",
        "what model are you", "which model are you", "what model is this", "which model is this",
        "what model do you use", "which model do you use", "what model is running", "which model is running",
        "are you offline", "are you online", "are you local", "are you running locally", "are you on device",
        "are you on-device", "are you connected", "are you using the internet", "do you use the internet",
        "do you need the internet", "do you need internet", "do you work offline", "can you work offline",
        "does this work offline", "is this offline", "is this running locally", "is this local",
        "what's your name", "what is your name", "how big are you", "how smart are you",
        "what can you do", "what are your limits", "how much context", "your context window",
        "do you send", "does this send", "is my code sent", "leave my mac", "leave this mac", "phone home"
    ]
    /// Topics that, asked in the second person ("you", "your"), are about the assistant.
    static let topics = [
        "model", "llm", "offline", "online", "internet", "network", "wifi", "wi-fi", "on-device", "on device",
        "locally", "local", "cloud", "apple intelligence", "context window", "context size", "tokens", "parameters"
    ]
    /// Words that mean the person wants something looked up in the project, which the step loop should handle.
    static let projectCues = [
        "find", "where", "file", "code", "function", "class", "struct", "defined", "implement", "handle",
        "handles", "show me", "search", "look", "read", "project", "repo", "readme", ".swift", ".ts", ".py"
    ]

    /// True when `message` asks about the assistant itself (which model it is, whether it works offline, what it
    /// can do) rather than about the project's files.
    public static func isAboutAgent(_ message: String) -> Bool {
        let text = " " + message.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ") + " "
        if directPhrases.contains(where: { text.contains($0) }) { return true }
        let words = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        guard !words.isDisjoint(with: ["you", "your", "yourself", "you're", "youre"]) else { return false }
        guard topics.contains(where: { topic in
            topic.contains(" ") || topic.contains("-") ? text.contains(topic) : words.contains(topic)
        }) else { return false }
        return !projectCues.contains(where: { cue in
            cue.contains(" ") || cue.hasPrefix(".") ? text.contains(cue) : words.contains(cue)
        })
    }

    /// Words that make up greetings, thanks and other small talk.
    static let smallTalkWords: Set<String> = [
        "hey", "heya", "hi", "hiya", "hello", "helo", "yo", "sup", "howdy", "greetings", "there", "again", "all",
        "thanks", "thank", "thx", "ty", "cheers", "please", "ok", "okay", "k", "cool", "nice", "great", "awesome",
        "good", "morning", "afternoon", "evening", "night", "bye", "goodbye", "later", "see", "ya", "you", "u",
        "how", "how's", "are", "r", "is", "it", "going", "doing", "what's", "whats", "up", "test", "testing", "ping",
        "anyone", "home", "lol", "hmm", "so", "well", "oh", "ah", "wow", "yes", "no", "yep", "nope", "sure", "much"
    ]

    /// True when `message` is a greeting, thanks or other small talk with nothing to look up.
    public static func isSmallTalk(_ message: String) -> Bool {
        let words = message.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        // A message with no words at all ("?", "...") has nothing to search for either.
        guard words.count <= 6 else { return false }
        return words.allSatisfy(smallTalkWords.contains)
    }

    /// True when the message should get a plain reply instead of a project search.
    public static func wantsPlainReply(_ message: String) -> Bool {
        isSmallTalk(message) || isAboutAgent(message)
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
