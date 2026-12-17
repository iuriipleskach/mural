import XCTest
@testable import MuralCore

final class PromptBuilderTests: XCTestCase {
    let builder = PromptBuilder()

    func testBoundedInstructionsSize() {
        let instructions = builder.instructions(
            theme: ConversationTheme.shared.first,
            interests: "Travel, cooking, photography",
            ephemeralDirective: "The learner asked for help."
        )
        let estimator = TokenEstimator()
        let tokenCount = estimator.tokens(in: instructions)
        XCTAssertLessThanOrEqual(tokenCount, 150)
        XCTAssertTrue(instructions.contains("Mural"))
        XCTAssertTrue(instructions.contains("Directive for this turn:"))
    }

    func testEphemeralDirectiveReplacement() {
        let d1 = builder.instructions(ephemeralDirective: "Directive A")
        let d2 = builder.instructions(ephemeralDirective: "Directive B")
        XCTAssertTrue(d1.contains("Directive A"))
        XCTAssertFalse(d1.contains("Directive B"))
        XCTAssertTrue(d2.contains("Directive B"))
        XCTAssertFalse(d2.contains("Directive A"))
    }

    func testRenderOutputStructure() {
        let prompt = RoleplayPrompt(
            instructions: "You are Mural.",
            history: ConversationHistory(
                summary: "Discussed coffee",
                exchanges: [ConversationExchange(index: 0, learner: "Hi", partner: "Hello!")]
            ),
            learnerUtterance: "I'd like an espresso."
        )
        let rendered = builder.render(prompt)
        XCTAssertTrue(rendered.contains("You are Mural."))
        XCTAssertTrue(rendered.contains("Earlier in this conversation (condensed): Discussed coffee"))
        XCTAssertTrue(rendered.contains("Learner: Hi"))
        XCTAssertTrue(rendered.contains("Mural: Hello!"))
        XCTAssertTrue(rendered.contains("Learner: I'd like an espresso."))
        XCTAssertTrue(rendered.contains("Respond with the next structured turn."))
    }

    func testRenderDeduplicatesInstructionsWhenRequested() {
        let prompt = RoleplayPrompt(
            instructions: "You are Mural English Assistant.",
            history: ConversationHistory(
                summary: nil,
                exchanges: [ConversationExchange(index: 0, learner: "Hi", partner: "Hello!")]
            ),
            learnerUtterance: "What is your name?"
        )
        let renderedWithout = builder.render(prompt, includeInstructions: false)
        XCTAssertFalse(renderedWithout.contains("You are Mural English Assistant."))
        XCTAssertTrue(renderedWithout.contains("Learner: Hi"))
        XCTAssertTrue(renderedWithout.contains("Mural: Hello!"))
        XCTAssertTrue(renderedWithout.contains("Learner: What is your name?"))

        let renderedWith = builder.render(prompt, includeInstructions: true)
        XCTAssertTrue(renderedWith.contains("You are Mural English Assistant."))
    }

    func testInstructionsIncludeLearnerLevelGoalAndStayUnder150Tokens() {
        let pastDue = Date.now.addingTimeInterval(-3600)
        let dueWords = ["journey", "bakery", "commute", "schedule", "neighbor"].enumerated().map { idx, lemma in
            WordState(
                id: "en|\(lemma)|sense",
                lemma: lemma,
                meaning: "sense",
                form: lemma,
                example: "Example \(idx)",
                bars: 1,
                understandingCount: 1,
                independentCount: 1,
                lastSeen: pastDue,
                dueAt: pastDue
            )
        }
        let learner = LearnerState(
            challenge: 3,
            observationCount: 6,
            nextGoal: "Practice linking past events with natural time expressions in short stories.",
            capabilities: ["Describes daily routines"],
            words: dueWords
        )
        let instructions = builder.instructions(
            theme: ConversationTheme.shared.first,
            learner: learner,
            interests: "Specialty coffee, trail running, architecture, photography",
            ephemeralDirective: "Keep pace gentle and ask one follow-up question."
        )
        let estimator = TokenEstimator()
        XCTAssertLessThanOrEqual(estimator.tokens(in: instructions), 150)
        XCTAssertTrue(instructions.contains("3/5"))
        XCTAssertTrue(instructions.contains("Goal:"))
    }

    func testStatefulSessionPlanAlternationActivePromptsAndReuseRules() {
        let exchanges = [
            ConversationExchange(index: 0, learner: "", partner: "Hi! How is your morning going?"),
            ConversationExchange(index: 1, learner: "Pretty good, I walked my dog.", partner: "Lovely! Where did you walk?")
        ]
        let history = ConversationHistory(summary: "L: Hi / M: Welcome", exchanges: exchanges)
        let prompt = RoleplayPrompt(
            baseInstructions: "You are Mural.",
            ephemeralDirective: "Use gentle pace.",
            history: history,
            learnerUtterance: "Around the river trail."
        )

        let sys = builder.sessionInstructions(for: prompt)
        XCTAssertEqual(sys, "You are Mural.\nEarlier in this conversation (condensed): L: Hi / M: Welcome")

        let pairs = builder.transcriptPairs(for: history)
        XCTAssertEqual(pairs.count, 2)
        XCTAssertEqual(pairs[0].prompt, PromptBuilder.cuePlaceholder)
        XCTAssertEqual(pairs[0].response, "Hi! How is your morning going?")
        XCTAssertEqual(pairs[1].prompt, "Pretty good, I walked my dog.")
        XCTAssertEqual(pairs[1].response, "Lovely! Where did you walk?")

        XCTAssertEqual(
            builder.activeTurnPrompt(for: prompt),
            "[Tutor directive for this turn: Use gentle pace.]\nAround the river trail."
        )

        let plainPrompt = RoleplayPrompt(baseInstructions: "You are Mural.", ephemeralDirective: nil, history: history, learnerUtterance: "Around the river trail.")
        XCTAssertEqual(builder.activeTurnPrompt(for: plainPrompt), "Around the river trail.")

        let cuePrompt = RoleplayPrompt(baseInstructions: "You are Mural.", ephemeralDirective: "Check in gently.", history: history, learnerUtterance: "")
        XCTAssertEqual(builder.activeTurnPrompt(for: cuePrompt), "[System cue: Check in gently.]")

        // Reuse check: matches exact prefix
        XCTAssertTrue(PromptBuilder.canReuseSession(
            cachedBaseInstructions: "You are Mural.",
            cachedSummary: "L: Hi / M: Welcome",
            cachedExchanges: exchanges,
            for: prompt
        ))

        // Rebuild when starting a new session (empty exchanges)
        let initialPrompt = RoleplayPrompt(baseInstructions: "You are Mural.", ephemeralDirective: "Begin.", history: .empty, learnerUtterance: "")
        XCTAssertFalse(PromptBuilder.canReuseSession(
            cachedBaseInstructions: "You are Mural.",
            cachedSummary: nil,
            cachedExchanges: [],
            for: initialPrompt
        ))

        // Rebuild when summary changes or exchanges are rolled back
        XCTAssertFalse(PromptBuilder.canReuseSession(
            cachedBaseInstructions: "You are Mural.",
            cachedSummary: nil,
            cachedExchanges: exchanges,
            for: prompt
        ))
        XCTAssertFalse(PromptBuilder.canReuseSession(
            cachedBaseInstructions: "You are Mural.",
            cachedSummary: "L: Hi / M: Welcome",
            cachedExchanges: Array(exchanges.prefix(1)),
            for: prompt
        ))
    }
}
