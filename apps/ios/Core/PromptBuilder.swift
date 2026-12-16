import Foundation

/// One exchange already completed in this session, as fed back to the model.
public struct ConversationExchange: Sendable, Codable, Equatable {
    public let index: Int
    public let learner: String
    public let partner: String

    public init(index: Int, learner: String, partner: String) {
        self.index = index
        self.learner = learner
        self.partner = partner
    }
}

/// The condensed conversation history that accompanies model calls.
public struct ConversationHistory: Sendable, Equatable {
    public let summary: String?
    public let exchanges: [ConversationExchange]

    public static let empty = ConversationHistory(summary: nil, exchanges: [])

    public init(summary: String?, exchanges: [ConversationExchange]) {
        self.summary = summary
        self.exchanges = exchanges
    }

    public func appending(_ exchange: ConversationExchange) -> ConversationHistory {
        ConversationHistory(summary: summary, exchanges: exchanges + [exchange])
    }

    /// Drops any condensed summary and halves remaining exchanges (always shedding at least one exchange
    /// when non-empty) so emergency context-window recovery converges strictly to `.empty`.
    public func emergencyReduced() -> ConversationHistory {
        let keepCount = exchanges.count <= 1 ? 0 : max(1, exchanges.count / 2)
        let trimmed = keepCount == 0 ? [] : Array(exchanges.suffix(keepCount))
        return ConversationHistory(summary: nil, exchanges: trimmed)
    }
}

/// Spoken reply alongside the effective history retained by the model session (after any emergency overflow trim).
public struct RoleplayReplyOutcome: Sendable, Equatable {
    public let reply: String
    public let effectiveHistory: ConversationHistory

    public init(reply: String, effectiveHistory: ConversationHistory) {
        self.reply = reply
        self.effectiveHistory = effectiveHistory
    }
}

/// Input prompt passed to the conversation model.
public struct RoleplayPrompt: Sendable, Equatable {
    public let instructions: String
    public let baseInstructions: String
    public let ephemeralDirective: String?
    public let history: ConversationHistory
    public let learnerUtterance: String

    public init(instructions: String, history: ConversationHistory, learnerUtterance: String) {
        self.instructions = instructions
        self.baseInstructions = instructions
        self.ephemeralDirective = nil
        self.history = history
        self.learnerUtterance = learnerUtterance
    }

    public init(
        baseInstructions: String,
        ephemeralDirective: String? = nil,
        history: ConversationHistory,
        learnerUtterance: String
    ) {
        let trimmed = ephemeralDirective?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDirective = (trimmed?.isEmpty == false) ? trimmed : nil
        self.baseInstructions = baseInstructions
        self.ephemeralDirective = cleanDirective
        if let cleanDirective {
            self.instructions = baseInstructions.isEmpty
                ? "Directive for this turn: \(cleanDirective)"
                : "\(baseInstructions)\nDirective for this turn: \(cleanDirective)"
        } else {
            self.instructions = baseInstructions
        }
        self.history = history
        self.learnerUtterance = learnerUtterance
    }
}

/// Builds bounded (~150 token) prompts for on-device English conversation.
public struct PromptBuilder: Sendable, Equatable {
    public static let cuePlaceholder = "[System cue: start or continue conversation]"

    public init() {}

    /// Construct bounded <= 150-token English system instructions with compact learner level/goal context.
    public func instructions(
        theme: ConversationTheme? = nil,
        learner: LearnerState? = nil,
        interests: String = "",
        ephemeralDirective: String? = nil
    ) -> String {
        var lines: [String] = []

        // 1. Role & Register
        lines.append("You are Mural, a warm English conversation partner. Speak natural English (1-3 short sentences, at most one question; no grammar lectures).")

        // 2. Theme Situation
        if let theme {
            lines.append("Situation: \(Self.clip(theme.situation, maxBytes: 90))")
        } else {
            lines.append("Situation: Free conversation; follow the learner's lead.")
        }

        // 3. Learner Context (interests, challenge 0...5, compact nextGoal, due lemmas)
        let trimmedInterests = interests.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedInterests.isEmpty {
            lines.append("Learner interests: \(Self.clip(trimmedInterests, maxBytes: 50))")
        }
        if let learner {
            let level = min(max(learner.challenge, 0), 5)
            let goal = learner.nextGoal.trimmingCharacters(in: .whitespacesAndNewlines)
            if !goal.isEmpty {
                lines.append("Learner level \(level)/5. Goal: \(Self.clip(goal, maxBytes: 55))")
            } else {
                lines.append("Learner level \(level)/5.")
            }
            if learner.observationCount > 0 {
                let dueWords = learner.words.filter { $0.dueAt < .now }.prefix(4).map(\.lemma)
                if !dueWords.isEmpty {
                    lines.append("Words to revisit: \(Self.clip(dueWords.joined(separator: ", "), maxBytes: 36))")
                }
            }
        }

        // 4. Ephemeral Turn Directive (single replaceable slot, never an unbounded log)
        if let ephemeralDirective {
            let clean = ephemeralDirective.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                let prefix = "Directive for this turn: "
                let usedBytes = lines.joined(separator: "\n").utf8.count + 1 + prefix.utf8.count
                let remainingBytes = max(24, 447 - usedBytes)
                lines.append(prefix + Self.clip(clean, maxBytes: remainingBytes))
            }
        }

        return Self.clip(lines.joined(separator: "\n"), maxBytes: 447)
    }

    /// Combines stable base instructions with any condensed history summary for `LanguageModelSession` `.instructions`.
    public func sessionInstructions(for prompt: RoleplayPrompt) -> String {
        guard let summary = prompt.history.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
              !summary.isEmpty else {
            return prompt.baseInstructions
        }
        if prompt.baseInstructions.isEmpty {
            return "Earlier in this conversation (condensed): \(summary)"
        }
        return "\(prompt.baseInstructions)\nEarlier in this conversation (condensed): \(summary)"
    }

    /// Produces strict alternating `(prompt, response)` plain-text turn pairs for `FoundationModels.Transcript`.
    public func transcriptPairs(for history: ConversationHistory) -> [(prompt: String, response: String)] {
        history.exchanges.map { exchange in
            let trimmedLearner = exchange.learner.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptText = trimmedLearner.isEmpty ? Self.cuePlaceholder : trimmedLearner
            return (prompt: promptText, response: exchange.partner)
        }
    }

    /// Formats the active turn prompt sent to `LanguageModelSession.respond(to:options:)`.
    public func activeTurnPrompt(for prompt: RoleplayPrompt, additionalDirective: String? = nil) -> String {
        let directiveParts = [prompt.ephemeralDirective, additionalDirective]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let combinedDirective = directiveParts.isEmpty ? nil : directiveParts.joined(separator: " ")
        let utterance = prompt.learnerUtterance.trimmingCharacters(in: .whitespacesAndNewlines)

        if !utterance.isEmpty {
            if let combinedDirective {
                return "[Tutor directive for this turn: \(combinedDirective)]\n\(utterance)"
            }
            return utterance
        }
        return "[System cue: \(combinedDirective ?? "Continue naturally.")]"
    }

    /// Determines whether an existing stateful `LanguageModelSession` KV cache matches `prompt`'s prefix.
    public static func canReuseSession(
        cachedBaseInstructions: String?,
        cachedSummary: String?,
        cachedExchanges: [ConversationExchange],
        for prompt: RoleplayPrompt
    ) -> Bool {
        guard !prompt.history.exchanges.isEmpty else { return false }
        guard cachedBaseInstructions == prompt.baseInstructions,
              cachedSummary == prompt.history.summary,
              cachedExchanges.count == prompt.history.exchanges.count else {
            return false
        }
        return zip(cachedExchanges, prompt.history.exchanges).allSatisfy { lhs, rhs in
            lhs.learner == rhs.learner && lhs.partner == rhs.partner
        }
    }

    /// Renders instructions + condensed summary + recent exchanges + pending utterance.
    /// When `includeInstructions` is false, omits system instructions (e.g. for `LanguageModelSession` which receives instructions separately).
    public func render(_ prompt: RoleplayPrompt, includeInstructions: Bool = true) -> String {
        var sections: [String] = []
        if includeInstructions && !prompt.instructions.isEmpty {
            sections.append(prompt.instructions)
        }
        if let summary = prompt.history.summary, !summary.isEmpty {
            sections.append("Earlier in this conversation (condensed): \(summary)")
        }
        for exchange in prompt.history.exchanges {
            sections.append("Learner: \(exchange.learner)")
            sections.append("Mural: \(exchange.partner)")
        }
        if !prompt.learnerUtterance.isEmpty {
            sections.append("Learner: \(prompt.learnerUtterance)")
        }
        sections.append("Respond with the next structured turn.")
        return sections.joined(separator: "\n")
    }

    private static func clip(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var result = ""
        var count = 0
        for ch in text {
            let chBytes = ch.utf8.count
            if count + chBytes > maxBytes { break }
            result.append(ch)
            count += chBytes
        }
        return result
    }
}
