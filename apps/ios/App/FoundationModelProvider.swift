import Foundation
import MuralCore

#if canImport(FoundationModels)
import FoundationModels

@Generable
public struct AFMCorrectionCheck: Sendable, Equatable {
    @Guide(description: "True ONLY if the learner's utterance contains a clear English grammar, vocabulary, or register error; false if the utterance is already natural or acceptable spoken English.")
    public var hasError: Bool

    @Guide(description: "Exact substring from the learner's utterance that contained the error, or nil when hasError is false.")
    public var correctionOriginal: String?

    @Guide(description: "Corrected English phrasing for correctionOriginal, or nil when hasError is false.")
    public var correctionCorrected: String?

    @Guide(description: "Category of the correction: 'grammar', 'vocab', or 'register', or nil when hasError is false.")
    public var correctionCategory: String?

    public init(
        hasError: Bool,
        correctionOriginal: String? = nil,
        correctionCorrected: String? = nil,
        correctionCategory: String? = nil
    ) {
        self.hasError = hasError
        self.correctionOriginal = correctionOriginal
        self.correctionCorrected = correctionCorrected
        self.correctionCategory = correctionCategory
    }
}

@Generable
public struct AFMWordEvidence: Sendable, Equatable {
    @Guide(description: "Citation lemma in lowercase singular or base form, for example 'journey' or 'go'.")
    public var lemma: String
    @Guide(description: "Brief English sense/meaning of the word, for example 'a trip or travel'.")
    public var meaning: String
    @Guide(description: "Exact form observed in the utterance.")
    public var form: String
    @Guide(description: "Whether the word was used well or needed help: 'usedWell' or 'neededHelp'.")
    public var status: String

    public init(lemma: String, meaning: String, form: String, status: String) {
        self.lemma = lemma
        self.meaning = meaning
        self.form = form
        self.status = status
    }
}

@Generable
public struct AFMSessionAssessment: Sendable, Equatable {
    @Guide(description: "Provisional 0 to 5 challenge level recommendation.")
    public var suggestedLevel: Int
    @Guide(description: "Compact next English teaching goal (1 short sentence).")
    public var nextGoal: String
    @Guide(description: "English can-do capability descriptor, for example 'Can order coffee and describe preferences'.")
    public var capability: String
    @Guide(description: "Up to 6 practiced English words or phrases.")
    public var words: [AFMWordEvidence]

    public init(suggestedLevel: Int, nextGoal: String, capability: String, words: [AFMWordEvidence]) {
        self.suggestedLevel = suggestedLevel
        self.nextGoal = nextGoal
        self.capability = capability
        self.words = words
    }
}

/// Process-wide non-reentrant FIFO gate serializing all on-device Apple FoundationModels ANE invocations
/// across conversational turns, async grammar checks, and post-session vocabulary assessments.
private actor AFMExecutionGate {
    static let shared = AFMExecutionGate()

    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }

    func withExclusiveAccess<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }
}

private actor AFMSessionManager {
    private let promptBuilder = PromptBuilder()
    private var session: LanguageModelSession?
    private var cachedBaseInstructions: String?
    private var cachedSummary: String?
    private var cachedExchanges: [ConversationExchange] = []
    private var forceRebuildNextTurn = false

    func generateReply(for prompt: RoleplayPrompt) async throws -> String {
        try Task.checkCancellation()

        let canReuse = !forceRebuildNextTurn
            && session != nil
            && PromptBuilder.canReuseSession(
                cachedBaseInstructions: cachedBaseInstructions,
                cachedSummary: cachedSummary,
                cachedExchanges: cachedExchanges,
                for: prompt
            )

        var workingHistory = prompt.history
        var activeSession: LanguageModelSession
        if canReuse, let existing = session {
            activeSession = existing
        } else {
            activeSession = makeSession(for: prompt, history: workingHistory)
        }

        // Disarm cached session state BEFORE calling `respond`, because `LanguageModelSession.respond`
        // mutates `activeSession.transcript` in place. If any error or cancellation escapes, the mutated
        // session will never be reused on a subsequent turn.
        self.session = nil
        self.cachedBaseInstructions = nil
        self.cachedSummary = nil
        self.cachedExchanges = []
        self.forceRebuildNextTurn = true

        let firstPromptText = promptBuilder.activeTurnPrompt(for: prompt)
        let firstOptions = GenerationOptions(temperature: 0.75, maximumResponseTokens: 160)

        let firstRaw: String
        do {
            let response = try await activeSession.respond(to: firstPromptText, options: firstOptions)
            firstRaw = response.content
        } catch where Self.isContextSizeExceeded(error) {
            try Task.checkCancellation()
            workingHistory = Self.emergencyReducedHistory(workingHistory)
            activeSession = makeSession(for: prompt, history: workingHistory)
            let response = try await activeSession.respond(to: firstPromptText, options: firstOptions)
            firstRaw = response.content
        }

        try Task.checkCancellation()

        var finalRaw = firstRaw
        var finalReply = ReplySanitizer.sanitize(firstRaw)

        let recentPartnerReplies = Array(workingHistory.exchanges.suffix(3).map(\.partner))
        let bypassRepetition = RepetitionDetector.shouldBypass(
            learnerUtterance: prompt.learnerUtterance,
            ephemeralDirective: prompt.ephemeralDirective
        )

        if RepetitionDetector.isRepetitive(
            candidate: finalReply,
            recentPartnerReplies: recentPartnerReplies,
            bypassForHelpOrRepeat: bypassRepetition
        ) {
            // Roll back the rejected duplicate response by rebuilding the transcript before retrying
            // so the duplicate output never poisons the LanguageModelSession KV cache.
            activeSession = makeSession(for: prompt, history: workingHistory)

            let retryPromptText = promptBuilder.activeTurnPrompt(
                for: prompt,
                additionalDirective: RepetitionDetector.antiRepetitionDirective
            )
            let retryOptions = GenerationOptions(temperature: 0.9, maximumResponseTokens: 160)

            do {
                let retryResponse = try await activeSession.respond(to: retryPromptText, options: retryOptions)
                let retrySanitized = ReplySanitizer.sanitize(retryResponse.content)
                if !retrySanitized.isEmpty {
                    finalRaw = retryResponse.content
                    finalReply = retrySanitized
                } else {
                    // Retry yielded empty output while activeSession absorbed the retry turn; force rebuild next turn.
                    finalRaw = ""
                }
            } catch where Self.isContextSizeExceeded(error) {
                try Task.checkCancellation()
                workingHistory = Self.emergencyReducedHistory(workingHistory)
                activeSession = makeSession(for: prompt, history: workingHistory)

                let retryResponse = try await activeSession.respond(to: retryPromptText, options: retryOptions)
                let retrySanitized = ReplySanitizer.sanitize(retryResponse.content)
                if !retrySanitized.isEmpty {
                    finalRaw = retryResponse.content
                    finalReply = retrySanitized
                } else {
                    finalRaw = ""
                }
            }
        }

        try Task.checkCancellation()

        if finalReply.isEmpty {
            finalReply = "Could you tell me a little more about that?"
            return finalReply
        }

        let transcriptMatchesExact = finalReply == finalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if transcriptMatchesExact {
            let nextIndex = (workingHistory.exchanges.last?.index ?? -1) + 1
            var committedExchanges = workingHistory.exchanges
            committedExchanges.append(ConversationExchange(
                index: nextIndex,
                learner: prompt.learnerUtterance,
                partner: finalReply
            ))
            self.session = activeSession
            self.cachedBaseInstructions = prompt.baseInstructions
            self.cachedSummary = workingHistory.summary
            self.cachedExchanges = committedExchanges
            self.forceRebuildNextTurn = false
        }

        return finalReply
    }

    private static func emergencyReducedHistory(_ history: ConversationHistory) -> ConversationHistory {
        let keepCount = history.exchanges.count <= 1 ? 0 : max(1, history.exchanges.count / 2)
        let trimmed = keepCount == 0 ? [] : Array(history.exchanges.suffix(keepCount))
        return ConversationHistory(summary: nil, exchanges: trimmed)
    }

    private func makeSession(for prompt: RoleplayPrompt, history: ConversationHistory) -> LanguageModelSession {
        let effectivePrompt = RoleplayPrompt(
            baseInstructions: prompt.baseInstructions,
            ephemeralDirective: prompt.ephemeralDirective,
            history: history,
            learnerUtterance: prompt.learnerUtterance
        )
        let systemText = promptBuilder.sessionInstructions(for: effectivePrompt)

        var entries: [FoundationModels.Transcript.Entry] = [
            .instructions(
                FoundationModels.Transcript.Instructions(
                    segments: [.text(FoundationModels.Transcript.TextSegment(content: systemText))],
                    toolDefinitions: []
                )
            )
        ]

        for pair in promptBuilder.transcriptPairs(for: history) {
            let promptEntry = FoundationModels.Transcript.Prompt(
                segments: [.text(FoundationModels.Transcript.TextSegment(content: pair.prompt))],
                options: GenerationOptions(),
                responseFormat: nil
            )
            let responseEntry = FoundationModels.Transcript.Response(
                assetIDs: [],
                segments: [.text(FoundationModels.Transcript.TextSegment(content: pair.response))]
            )
            entries.append(.prompt(promptEntry))
            entries.append(.response(responseEntry))
        }

        let transcript = FoundationModels.Transcript(entries: entries)
        return LanguageModelSession(model: .default, tools: [], transcript: transcript)
    }

    private static func isContextSizeExceeded(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.exceededContextWindowSize = error {
            return true
        }
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *),
           case LanguageModelError.contextSizeExceeded = error {
            return true
        }
        return false
    }
}
#endif

public protocol RoleplayModelProviding: Sendable {
    func generateReply(for prompt: RoleplayPrompt) async throws -> String
    func extractCorrection(previousPartnerTurn: String?, learnerUtterance: String) async throws -> CorrectionSuggestion?
    func generateTurn(for prompt: RoleplayPrompt) async throws -> RoleplayTurn
}

extension RoleplayModelProviding {
    public func generateTurn(for prompt: RoleplayPrompt) async throws -> RoleplayTurn {
        let reply = try await generateReply(for: prompt)
        let correction = try await extractCorrection(
            previousPartnerTurn: prompt.history.exchanges.last?.partner,
            learnerUtterance: prompt.learnerUtterance
        )
        return RoleplayTurn(reply: reply, correction: correction)
    }
}

public protocol SessionAssessmentProviding: Sendable {
    func assessSession(passage: Passage, context: String, languageID: String) async throws -> Assessment
}

public struct FoundationModelProvider: RoleplayModelProviding, SessionAssessmentProviding {
    #if canImport(FoundationModels)
    private let sessionManager = AFMSessionManager()
    #endif

    public init() {}

    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability {
            return true
        }
        #endif
        return false
    }

    public func generateReply(for prompt: RoleplayPrompt) async throws -> String {
        #if canImport(FoundationModels)
        if Self.isAvailable {
            let manager = sessionManager
            return try await AFMExecutionGate.shared.withExclusiveAccess {
                try await manager.generateReply(for: prompt)
            }
        }
        #endif
        return try await MockRoleplayModel().generateReply(for: prompt)
    }

    public func extractCorrection(
        previousPartnerTurn: String?,
        learnerUtterance: String
    ) async throws -> CorrectionSuggestion? {
        guard CorrectionGate.shouldEvaluateUtterance(learnerUtterance) else {
            return nil
        }

        #if canImport(FoundationModels)
        if Self.isAvailable {
            let raw = try await AFMExecutionGate.shared.withExclusiveAccess {
                let instructions = """
                Check the learner's English utterance for at most one clear grammar, vocabulary, or register error. \
                Ignore punctuation, capitalization, and valid casual spoken English. \
                Set hasError to false when the utterance is already acceptable.
                """
                let session = LanguageModelSession(instructions: instructions)
                var inputLines: [String] = []
                if let previous = previousPartnerTurn?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !previous.isEmpty {
                    inputLines.append("Previous partner turn: \(previous)")
                }
                inputLines.append("Learner utterance: \(learnerUtterance)")

                let options = GenerationOptions(temperature: 0.1, maximumResponseTokens: 80)
                let response = try await session.respond(
                    to: inputLines.joined(separator: "\n"),
                    generating: AFMCorrectionCheck.self,
                    options: options
                )
                return response.content
            }

            guard raw.hasError,
                  let orig = raw.correctionOriginal?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let corr = raw.correctionCorrected?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !orig.isEmpty, !corr.isEmpty else {
                return nil
            }
            let catRaw = raw.correctionCategory?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? "grammar"
            let cat = CorrectionCategory(rawValue: catRaw) ?? .grammar
            return CorrectionSuggestion(originalSpan: orig, correctedSpan: corr, category: cat)
        }
        #endif

        return try await MockRoleplayModel().extractCorrection(
            previousPartnerTurn: previousPartnerTurn,
            learnerUtterance: learnerUtterance
        )
    }

    public func assessSession(passage: Passage, context: String, languageID: String = "en") async throws -> Assessment {
        #if canImport(FoundationModels)
        if Self.isAvailable {
            let passageText = passage.text
            let shownCorrection: (original: String, corrected: String)? = {
                guard let correction = passage.correction, correction.isShown else { return nil }
                return (correction.original, correction.corrected)
            }()

            let raw = try await AFMExecutionGate.shared.withExclusiveAccess {
                let instructions = TeachingPolicy.assessment(language: .english)
                let session = LanguageModelSession(instructions: instructions)
                var input = "Context:\n\(context)\nTarget Passage: \(passageText)"
                if let shownCorrection {
                    input += "\nObserved Correction: '\(shownCorrection.original)' -> '\(shownCorrection.corrected)'"
                }
                let response = try await session.respond(to: input, generating: AFMSessionAssessment.self)
                return response.content
            }

            let proposals = raw.words.prefix(6).map { w -> WordProposal in
                let kind: EvidenceKind = (w.status.lowercased() == "neededhelp") ? .assisted : .independent
                return WordProposal(
                    lemma: w.lemma.lowercased(),
                    meaning: w.meaning,
                    form: w.form,
                    kind: kind,
                    confidence: 0.95,
                    sourceIDs: passage.fragments.map(\.id),
                    quote: passage.text,
                    language: languageID
                )
            }

            return Assessment(
                passageID: passage.id,
                revisionKey: passage.revisionKey,
                outcome: .success,
                suggestedLevel: min(max(raw.suggestedLevel, 0), 5),
                nextGoal: raw.nextGoal,
                capability: raw.capability,
                words: Array(proposals),
                context: context
            )
        }
        #endif
        return try await MockSessionAssessmentModel().assessSession(passage: passage, context: context, languageID: languageID)
    }
}

public struct MockRoleplayModel: RoleplayModelProviding {
    public init() {}

    public func generateReply(for prompt: RoleplayPrompt) async throws -> String {
        let learner = prompt.learnerUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        if learner.isEmpty {
            if let directive = prompt.ephemeralDirective?.lowercased(),
               directive.contains("asks for help") {
                return "Let me put that more simply: tell me about one thing you enjoyed doing today."
            }
            return "Hello! It's great to talk with you. What are you up to today?"
        }

        let lower = learner.lowercased()
        let reply: String
        if lower.contains("coffee") {
            reply = "Coffee is wonderful! Do you prefer espresso or a flat white?"
        } else if lower.contains("weather") || lower.contains("rain") || lower.contains("sun") {
            reply = "The weather can really change your day. What kind of day is it where you are?"
        } else if lower.contains("book") || lower.contains("read") {
            reply = "Reading is a great way to explore ideas. What's a book that stayed with you?"
        } else {
            reply = "That's interesting! Could you tell me a little more about that?"
        }
        return ReplySanitizer.sanitize(reply)
    }

    public func extractCorrection(
        previousPartnerTurn: String?,
        learnerUtterance: String
    ) async throws -> CorrectionSuggestion? {
        guard CorrectionGate.shouldEvaluateUtterance(learnerUtterance) else {
            return nil
        }
        let lower = learnerUtterance.lowercased()
        if lower.contains("i goed") {
            return CorrectionSuggestion(originalSpan: "I goed", correctedSpan: "I went", category: .grammar)
        } else if lower.contains("i have 20 years") {
            return CorrectionSuggestion(originalSpan: "I have 20 years", correctedSpan: "I am 20 years old", category: .vocab)
        }
        return nil
    }
}

public struct MockSessionAssessmentModel: SessionAssessmentProviding {
    public init() {}

    public func assessSession(passage: Passage, context: String, languageID: String = "en") async throws -> Assessment {
        let text = passage.text
        var words: [WordProposal] = []
        let tokens = text.split(whereSeparator: { !$0.isLetter }).map(String.init)
        if let firstWord = tokens.first(where: { $0.count >= 4 }) {
            words.append(WordProposal(
                lemma: firstWord.lowercased(),
                meaning: "practiced word",
                form: firstWord,
                kind: .independent,
                confidence: 0.95,
                sourceIDs: passage.fragments.map(\.id),
                quote: text,
                language: languageID
            ))
        }

        return Assessment(
            passageID: passage.id,
            revisionKey: passage.revisionKey,
            outcome: .success,
            suggestedLevel: 2,
            nextGoal: "Keep practising everyday English conversation.",
            capability: "Communicates everyday ideas in English",
            words: words,
            context: context
        )
    }
}

public enum ModelProviderFactory {
    public static func makeRoleplayModel() -> any RoleplayModelProviding {
        FoundationModelProvider()
    }

    public static func makeAssessmentModel() -> any SessionAssessmentProviding {
        FoundationModelProvider()
    }
}
