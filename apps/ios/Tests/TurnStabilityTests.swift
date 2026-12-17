import XCTest
@testable import MuralCore

private struct StubModel: RoleplayModelProviding {
    func generateReply(for prompt: RoleplayPrompt) async throws -> String { "stub" }
    func extractCorrection(previousPartnerTurn: String?, learnerUtterance: String) async throws -> CorrectionSuggestion? { nil }
}

final class TurnStabilityTests: XCTestCase {
    private func history(_ n: Int, summary: String? = "s") -> ConversationHistory {
        ConversationHistory(summary: summary, exchanges: (0..<n).map { ConversationExchange(index: $0, learner: "l\($0)", partner: "p\($0)") })
    }

    func testEmergencyReductionConvergesToEmpty() {
        for n in [0, 1, 2, 3, 7, 40] {
            var h = history(n)
            var steps = 0
            while h != .empty {
                let next = h.emergencyReduced()
                XCTAssertNotEqual(next, h, "must strictly shrink")
                h = next
                steps += 1
                XCTAssertLessThan(steps, 20)
            }
            XCTAssertEqual(h.emergencyReduced(), .empty)
        }
        XCTAssertNil(history(3).emergencyReduced().summary)
    }

    func testDefaultReplyOutcomeReturnsPromptHistory() async throws {
        let h = history(2)
        let prompt = RoleplayPrompt(baseInstructions: "b", ephemeralDirective: nil, history: h, learnerUtterance: "hi")
        let outcome = try await StubModel().generateReplyOutcome(for: prompt)
        XCTAssertEqual(outcome, RoleplayReplyOutcome(reply: "stub", effectiveHistory: h))
    }

    func testSameSpeakerTurnsSeparateBeyondPassageWindowButUtteranceMerges() {
        var t = TurnTimeline()
        var frags: [Fragment] = []
        func add(_ r: (startMS: Int, endMS: Int), _ text: String) {
            frags.append(Fragment(speaker: .user, text: text, startMS: r.startMS, endMS: r.endMS))
        }
        // One utterance: partial deltas merge.
        add(t.nextRange(for: .user, elapsedMS: 0, estimatedDurationMS: 300, completesTurn: false), "hello")
        add(t.nextRange(for: .user, elapsedMS: 0, estimatedDurationMS: 300, completesTurn: false), " there")
        XCTAssertEqual(Transcript.passages(frags).count, 1)
        // Turn boundary, same speaker immediately again.
        t.markTurnBoundary()
        let second = t.nextRange(for: .user, elapsedMS: 0, estimatedDurationMS: 300, completesTurn: false)
        XCTAssertGreaterThan(second.startMS - frags.last!.endMS, 2200)
        add(second, "again")
        XCTAssertEqual(Transcript.passages(frags).count, 2)
    }

    func testResetClearsGapState() {
        var t = TurnTimeline()
        _ = t.nextRange(for: .assistant, elapsedMS: 0, estimatedDurationMS: 500, completesTurn: true)
        t.reset()
        XCTAssertEqual(t, TurnTimeline())
    }
}
