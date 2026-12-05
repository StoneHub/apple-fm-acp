import Foundation

/// Catches an answer stuck in a loop. The on-device model sometimes lists the same line pattern
/// ("- PLAN.md:42: `search` (definition)") until it hits the reply limit.
public enum Repetition {
    /// True when at least 5 of the last 6 finished lines are the same once digits are ignored.
    public static func isLooping(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n").dropLast()
            .map { $0.filter { !$0.isNumber }.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 6 else { return false }
        let recent = lines.suffix(6)
        let counts = Dictionary(recent.map { ($0, 1) }, uniquingKeysWith: +)
        return (counts.values.max() ?? 0) >= 5
    }
}
