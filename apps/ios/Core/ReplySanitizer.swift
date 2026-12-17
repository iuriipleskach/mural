import Foundation

/// Cleans raw plain-text conversational replies before display and TTS synthesis.
public enum ReplySanitizer {
    private static let speakerLabels = ["mural:", "partner:", "assistant:", "tutor:"]
    private static let terminalPunctuation: Set<Character> = [".", "!", "?", "…"]
    private static let trailingClosers: Set<Character> = ["\"", "”", "'", "’", ")"]
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "eg", "ie"
    ]

    public static func sanitize(_ raw: String) -> String {
        var text = collapseWhitespace(raw)
        guard !text.isEmpty else { return "" }

        // Repeatedly strip outer wrapping quotes and leading speaker labels (e.g. `"Mural: Hello!"` or `Mural: "Hello!"`).
        var changed = true
        while changed && !text.isEmpty {
            changed = false
            let unwrapped = stripOuterQuotes(text)
            if unwrapped != text {
                text = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
            let unlabeled = stripLeadingSpeakerLabel(text)
            if unlabeled != text {
                text = unlabeled.trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
        }

        guard !text.isEmpty else { return "" }

        if endsWithCompleteSentence(text) {
            return text
        }

        // If truncated mid-sentence at the token cap, trim back to the last complete sentence boundary.
        if let boundaryEnd = lastCompleteSentenceEnd(in: text) {
            let trimmed = String(text[..<boundaryEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        return text
    }

    private static func collapseWhitespace(_ input: String) -> String {
        input
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripLeadingSpeakerLabel(_ text: String) -> String {
        let lower = text.lowercased()
        for label in speakerLabels where lower.hasPrefix(label) {
            let dropCount = label.count
            let idx = text.index(text.startIndex, offsetBy: dropCount)
            return String(text[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func stripOuterQuotes(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, let last = text.last else { return text }
        let pairs: [(Character, Character)] = [
            ("\"", "\""),
            ("“", "”")
        ]
        for (open, close) in pairs where first == open && last == close {
            let innerStart = text.index(after: text.startIndex)
            let innerEnd = text.index(before: text.endIndex)
            let inner = text[innerStart..<innerEnd]
            if !inner.contains(close) && !inner.contains(open) {
                return String(inner)
            }
        }
        return text
    }

    private static func endsWithCompleteSentence(_ text: String) -> Bool {
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            let ch = text[prev]
            if trailingClosers.contains(ch) {
                idx = prev
                continue
            }
            return terminalPunctuation.contains(ch)
        }
        return false
    }

    private static func lastCompleteSentenceEnd(in text: String) -> String.Index? {
        var lastEnd: String.Index? = nil
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if terminalPunctuation.contains(ch) && isSentenceBoundary(at: idx, in: text) {
                var endIdx = text.index(after: idx)
                while endIdx < text.endIndex && trailingClosers.contains(text[endIdx]) {
                    endIdx = text.index(after: endIdx)
                }
                // Only treat as an earlier complete sentence if followed by whitespace before the truncated tail.
                if endIdx < text.endIndex && text[endIdx].isWhitespace {
                    lastEnd = endIdx
                }
            }
            idx = text.index(after: idx)
        }

        return lastEnd
    }

    private static func isSentenceBoundary(at punctIndex: String.Index, in text: String) -> Bool {
        let ch = text[punctIndex]
        if ch == "!" || ch == "?" || ch == "…" {
            return true
        }
        guard ch == "." else { return false }

        // Collect preceding alphabetic token (ignoring dots for abbreviations like e.g. / U.S.)
        var wordChars: [Character] = []
        var cursor = punctIndex
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let c = text[prev]
            if c.isLetter {
                wordChars.append(c)
                cursor = prev
            } else if c == "." {
                // Acronym / dotted abbreviation like "U.S." or "e.g."
                return false
            } else if c.isNumber {
                // Decimal or numbered item
                return false
            } else {
                break
            }
        }

        guard wordChars.count >= 2 else { return false }
        let precedingWord = String(wordChars.reversed()).lowercased()
        return !abbreviations.contains(precedingWord)
    }
}
