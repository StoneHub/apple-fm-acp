import Foundation

/// Counts model tokens. The agent uses the on-device model's own counter; tests use the estimate.
public protocol TokenCounter: Sendable {
    func count(_ text: String) async -> Int
}

/// A deliberately high estimate (3.2 bytes per token; measured Swift source is about 4.3), so a cap sized
/// with it is never over the real limit.
public struct EstimatingTokenCounter: TokenCounter {
    public init() {}
    public static func estimate(_ text: String) -> Int { (text.utf8.count * 10 + 31) / 32 }
    public func count(_ text: String) async -> Int { Self.estimate(text) }
}

/// How the 8,192-token context window is shared out. See docs/PLAN.md.
public enum Budget {
    public static let toolResultTokens = 1_200
    public static let chunkTokens = 1_500
    public static let maxChunks = 12
    public static let evidenceTokens = 4_800
    public static let questionTokens = 1_200
    public static let recapTokens = 2_400
    public static let stepReplyTokens = 120
    public static let answerReplyTokens = 700
    public static let marginTokens = 300
    public static let maxSteps = 8

    /// Characters that are sure to fit in `tokens`, by the high estimate.
    public static func characters(forTokens tokens: Int) -> Int { tokens * 32 / 10 }
}
