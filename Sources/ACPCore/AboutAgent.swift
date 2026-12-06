import Foundation

/// Short messages that need a plain reply rather than a project search: greetings, and questions about the agent
/// itself. Left to the step loop, "Hey?" or "are you offline?" gets searched for in the project's files.
public enum AboutAgent {
    static let greetingWords: Set<String> = ["hey", "hi", "hello", "yo", "sup", "howdy", "thanks", "thank", "thx", "morning", "bye"]
    static let selfWords: Set<String> = ["model", "llm", "offline", "online", "internet", "local", "locally", "cloud", "device",
                                         "afm", "tier", "name", "made", "built", "trained", "claude", "gpt", "context"]
    static let youWords: Set<String> = ["you", "your", "u", "yourself"]
    /// Words that point at the project; any of them sends the message to the step loop.
    static let projectWords: Set<String> = ["file", "files", "function", "class", "struct", "defined", "where", "find", "code",
                                            "project", "repo", "app", "view", "test", "tests", "build", "swift", "error", "parser"]
    static let capabilityPhrases = [
        "can you edit files", "could you edit files", "can you edit code", "can you modify files",
        "can you write files", "can you run commands", "could you run commands"
    ]

    /// True when `message` should get a plain reply instead of a project search. Only short messages that name
    /// nothing in the project qualify; anything else goes to the step loop, which can still choose to chat.
    public static func wantsPlainReply(_ message: String) -> Bool {
        let text = message.lowercased()
        if text.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789._/")) != nil { return false }
        let words = Set(text.components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty })
        guard words.count <= 8, words.isDisjoint(with: projectWords) else { return false }
        return words.isEmpty || !words.isDisjoint(with: greetingWords)
            || (!words.isDisjoint(with: youWords) && !words.isDisjoint(with: selfWords))
    }

    /// Short questions about what the agent itself can do ("What model are you and can you edit files?").
    /// Checked after overview and code-identifier checks so questions naming a symbol still search the project.
    public static func asksAboutCapabilities(_ message: String) -> Bool {
        let text = message.lowercased()
        if text.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789._/")) != nil { return false }
        let words = text.components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
        guard words.count <= 12 else { return false }
        let normalized = words.joined(separator: " ")
        return capabilityPhrases.contains(where: normalized.contains)
    }

    static let overviewPhrases = [
        "this project", "this repo", "this codebase", "this workspace", "the project about", "the repo about",
        "overview", "summarize the project", "summarise the project", "what's in here", "what is in here"
    ]
    static let overviewAsks = ["about", "overview", "summar", "purpose", "what is", "what's", "explain", "describe", "does"]

    /// "What is this project about?" and the like: answered from the project's own docs, not a search for the sentence.
    public static func asksForOverview(_ message: String) -> Bool {
        let text = message.lowercased()
        guard text.count <= 120, overviewPhrases.contains(where: text.contains) else { return false }
        return text.contains("overview") || overviewAsks.contains(where: text.contains)
    }

    static let questionStarts: Set<String> = ["what", "what's", "whats", "where", "where's", "which", "who", "why", "how",
        "when", "is", "are", "does", "do", "can", "could", "should", "will", "would", "did", "explain", "show", "find", "list", "tell"]

    /// A question or a request to look something up, as opposed to a statement like "my horse is named Juniper".
    public static func isQuestion(_ message: String) -> Bool {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix("?") { return true }
        let first = text.split(whereSeparator: { $0 == " " || $0 == "," }).first.map(String.init) ?? ""
        return questionStarts.contains(first)
    }

    /// Facts the model is given when it talks about itself.
    public static func facts(contextTokens: Int, variant: String?, client: String?) -> String {
        """
        You are Apple's on-device foundation model\(variant.map { " (\($0))" } ?? ""), running offline on this Mac\
        \(client.map { " inside \($0)" } ?? "") through apple-fm-acp. Nothing is sent over the internet. \
        Your context window is \(contextTokens) tokens. What you can do: search and read the project's files, explain and \
        find code, answer questions about the project, brainstorm and draft text, and remember this conversation, even \
        after the app restarts. What you cannot do: edit files, run commands or use the web. macOS picks the model from \
        the Mac's hardware; there is no larger offline model.
        """
    }
}
