import XCTest
@testable import MuralCore

final class TranscriptCondenserTests: XCTestCase {
    func testDeterministicSummarizerCapsLength() async throws {
        let summarizer = DeterministicSummarizer(maxSummaryCharacters: 100)
        let exchanges = [
            ConversationExchange(index: 0, learner: "Hello, how are you doing today?", partner: "I am doing well, thank you! How about you?"),
            ConversationExchange(index: 1, learner: "I went to the store and bought some coffee.", partner: "That sounds wonderful, what kind of coffee?")
        ]
        let summary = try await summarizer.summarize(existingSummary: nil, exchanges: exchanges)
        XCTAssertLessThanOrEqual(summary.count, 100)
        XCTAssertTrue(summary.contains("L:") || summary.contains("M:"))
    }

    func testCondenserPassesThroughWhenUnderBudget() async {
        let condenser = TranscriptCondenser()
        let history = ConversationHistory(summary: nil, exchanges: [
            ConversationExchange(index: 0, learner: "Hi", partner: "Hello")
        ])
        let outcome = await condenser.condenseIfNeeded(
            instructions: "Short instructions",
            history: history,
            pendingUtterance: "How are you?"
        )
        XCTAssertNil(outcome.record)
        XCTAssertEqual(outcome.history.exchanges.count, 1)
    }

    func testCondenserDegradationWhenExceedingBudget() async {
        guard let smallBudget = TokenBudget(contextWindow: 100, callBudget: 50, responseReserve: 20) else {
            XCTFail("Failed to build budget")
            return
        }
        let condenser = TranscriptCondenser(budget: smallBudget, keepRecentExchanges: 2)
        var exchanges: [ConversationExchange] = []
        for i in 0..<10 {
            exchanges.append(ConversationExchange(
                index: i,
                learner: "This is a long sentence from the learner number \(i).",
                partner: "This is a long response from Mural number \(i)."
            ))
        }
        let history = ConversationHistory(summary: nil, exchanges: exchanges)
        let outcome = await condenser.condenseIfNeeded(
            instructions: "Instructions",
            history: history,
            pendingUtterance: "What's next?"
        )
        XCTAssertNotNil(outcome.record)
        XCTAssertLessThan(outcome.history.exchanges.count, exchanges.count)
        XCTAssertTrue(smallBudget.fits(promptTokens: outcome.record!.tokensAfter))
    }

    func testCondenserHysteresisBatchFoldsOnlyAboveMaxRecentExchangesUnderBudget() async {
        let condenser = TranscriptCondenser()
        XCTAssertEqual(condenser.keepRecentExchanges, 8)
        XCTAssertEqual(condenser.maxRecentExchanges, 12)

        // Turns 9..12 (exchanges.count == 10 <= 12) must pass through untouched so the AFM KV cache is preserved
        let tenExchanges = (0..<10).map { i in
            ConversationExchange(
                index: i,
                learner: "Learner turn \(i) about hiking.",
                partner: "Partner reply \(i) about trails."
            )
        }
        let passThrough = await condenser.condenseIfNeeded(
            instructions: "Short instructions",
            history: ConversationHistory(summary: nil, exchanges: tenExchanges),
            pendingUtterance: "Tell me more."
        )
        XCTAssertNil(passThrough.record)
        XCTAssertEqual(passThrough.history.exchanges.count, 10)

        // At 13 exchanges (> maxRecentExchanges == 12), condenser folds a batch of 5 (0...4) down to keepRecentExchanges (8)
        let thirteenExchanges = (0..<13).map { i in
            ConversationExchange(
                index: i,
                learner: "Learner turn \(i) about hiking.",
                partner: "Partner reply \(i) about trails."
            )
        }
        let folded = await condenser.condenseIfNeeded(
            instructions: "Short instructions",
            history: ConversationHistory(summary: nil, exchanges: thirteenExchanges),
            pendingUtterance: "Tell me more."
        )

        XCTAssertNotNil(folded.record)
        XCTAssertEqual(folded.record?.replacedExchangeRange, 0...4)
        XCTAssertEqual(folded.record?.degradedToDrop, false)
        XCTAssertEqual(folded.history.exchanges.count, 8)
        XCTAssertEqual(folded.history.exchanges.map(\.index), Array(5..<13))
        XCTAssertNotNil(folded.history.summary)
        XCTAssertTrue(folded.history.summary?.contains("Learner turn 0") == true)
        XCTAssertTrue(folded.history.summary?.contains("Learner turn 4") == true)

        // Next turn after batch fold (9 exchanges <= 12) again passes through without churning the KV cache
        let nextHistory = folded.history.appending(
            ConversationExchange(index: 13, learner: "Learner turn 13", partner: "Partner reply 13")
        )
        let afterBatch = await condenser.condenseIfNeeded(
            instructions: "Short instructions",
            history: nextHistory,
            pendingUtterance: "And after that?"
        )
        XCTAssertNil(afterBatch.record)
        XCTAssertEqual(afterBatch.history.exchanges.count, 9)
    }
}
