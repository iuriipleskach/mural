import Foundation

public struct SpeechVoiceCandidate: Sendable, Equatable {
    public let identifier: String
    public let name: String
    public let language: String
    public let qualityRank: Int
    public let isNovelty: Bool
    public let isPersonal: Bool

    public init(
        identifier: String,
        name: String,
        language: String,
        qualityRank: Int,
        isNovelty: Bool = false,
        isPersonal: Bool = false
    ) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.qualityRank = qualityRank
        self.isNovelty = isNovelty
        self.isPersonal = isPersonal
    }
}

public enum SpeechVoiceSelector {
    /// Selects the highest-quality upgraded English voice identifier (`.enhanced` or `.premium`),
    /// preferring `en-US` within the same quality tier and excluding novelty or personal voices.
    /// Returns `nil` when only default/compact voices are available so callers fall back to the OS default.
    public static func selectBestVoiceIdentifier(from candidates: [SpeechVoiceCandidate]) -> String? {
        let eligible = candidates.filter { candidate in
            guard candidate.qualityRank >= 2, !candidate.isNovelty, !candidate.isPersonal else { return false }
            let lang = candidate.language.lowercased()
            return lang == "en" || lang.hasPrefix("en-") || lang.hasPrefix("en_")
        }

        return eligible.max { lhs, rhs in
            if lhs.qualityRank != rhs.qualityRank {
                return lhs.qualityRank < rhs.qualityRank
            }
            let lhsIsUS = lhs.language.caseInsensitiveCompare("en-US") == .orderedSame
            let rhsIsUS = rhs.language.caseInsensitiveCompare("en-US") == .orderedSame
            if lhsIsUS != rhsIsUS {
                return !lhsIsUS && rhsIsUS
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedDescending
        }?.identifier
    }
}
