import Foundation

/// Conservative repetition detector preventing on-device conversational loops without
/// penalizing short natural acknowledgments or requested repetitions/simplifications.
public enum RepetitionDetector {
    public static let antiRepetitionDirective =
        "Do not repeat your previous phrasing or question. Acknowledge the learner's latest point and advance the conversation from a fresh angle."

    private static let stopwords: Set<String> = [
        "a", "an", "the", "i", "you", "he", "she", "it", "we", "they",
        "me", "him", "her", "us", "them", "my", "your", "his", "its", "our", "their",
        "is", "am", "are", "was", "were", "be", "been", "being",
        "have", "has", "had", "do", "does", "did",
        "will", "would", "shall", "should", "can", "could", "may", "might", "must",
        "to", "of", "in", "on", "at", "for", "with", "about", "from", "by", "as",
        "into", "like", "through", "after", "over", "between", "out", "against",
        "during", "without", "before", "under", "around", "among",
        "and", "but", "or", "so", "if", "because", "while",
        "when", "where", "what", "which", "who", "whom", "how", "why",
        "that", "this", "these", "those", "there", "here",
        "very", "really", "just", "also", "too", "well", "oh", "yes", "yeah", "no", "not",
        "don't", "doesn't", "didn't", "it's", "that's", "i'm", "you're", "we're", "they're"
    ]

    private static let repeatRequestPhrases: [String] = [
        "say that again",
        "say it again",
        "can you repeat",
        "could you repeat",
        "please repeat",
        "repeat that",
        "come again",
        "what did you say",
        "one more time",
        "didn't catch that",
        "did not catch that",
        "pardon"
    ]

    public static func shouldBypass(learnerUtterance: String, ephemeralDirective: String?) -> Bool {
        if let directive = ephemeralDirective?.lowercased() {
            if directive.contains("asks for help") || directive.contains("restate the last idea") {
                return true
            }
        }
        let lowerUtterance = learnerUtterance
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if lowerUtterance == "repeat" || lowerUtterance == "repeat?" || lowerUtterance == "again?" {
            return true
        }
        return repeatRequestPhrases.contains { lowerUtterance.contains($0) }
    }

    public static func isRepetitive(
        candidate: String,
        recentPartnerReplies: [String],
        bypassForHelpOrRepeat: Bool = false
    ) -> Bool {
        guard !bypassForHelpOrRepeat else { return false }

        let candidateTokens = normalizedTokens(in: candidate)
        guard !candidateTokens.isEmpty else { return false }

        let candidateNormalized = candidateTokens.joined(separator: " ")
        let candidateContent = contentWords(from: candidateTokens)
        let candidateQuestion = trailingQuestionTokens(in: candidate)

        for recent in recentPartnerReplies.suffix(3) {
            let recentTokens = normalizedTokens(in: recent)
            guard !recentTokens.isEmpty else { continue }

            // 1. Exact normalized full-reply match
            if candidateNormalized == recentTokens.joined(separator: " ") {
                return true
            }

            // 2. Both have >= 5 content words and content-word Jaccard >= 0.65
            let recentContent = contentWords(from: recentTokens)
            if candidateContent.count >= 5 && recentContent.count >= 5 {
                if jaccard(Set(candidateContent), Set(recentContent)) >= 0.65 {
                    return true
                }
            }

            // 3. Both end with a question (?) of >= 4 words and question-token Jaccard >= 0.80
            if let cq = candidateQuestion, cq.count >= 4,
               let rq = trailingQuestionTokens(in: recent), rq.count >= 4 {
                if jaccard(Set(cq), Set(rq)) >= 0.80 {
                    return true
                }
            }
        }

        return false
    }

    // MARK: - Helpers

    private static func normalizedTokens(in text: String) -> [String] {
        let unified = text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
        return unified
            .split(whereSeparator: { !$0.isLetter && $0 != "'" })
            .map { token in
                token.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            }
            .filter { $0.contains(where: \.isLetter) }
    }

    private static func contentWords(from tokens: [String]) -> [String] {
        tokens.filter { !stopwords.contains($0) }
    }

    private static func trailingQuestionTokens(in text: String) -> [String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"”')’"))
        guard trimmed.hasSuffix("?") else { return nil }

        let body = trimmed.dropLast()
        let boundaryChars: Set<Character> = [".", "!", "?", "…"]
        if let lastBoundary = body.lastIndex(where: { boundaryChars.contains($0) }) {
            let questionSlice = String(body[body.index(after: lastBoundary)...])
            return normalizedTokens(in: questionSlice)
        }
        return normalizedTokens(in: String(body))
    }

    private static func jaccard(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        let unionCount = lhs.union(rhs).count
        guard unionCount > 0 else { return 0 }
        return Double(lhs.intersection(rhs).count) / Double(unionCount)
    }
}
