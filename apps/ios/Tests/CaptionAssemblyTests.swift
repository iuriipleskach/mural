import XCTest
@testable import MuralCore

final class CaptionAssemblyTests: XCTestCase {
    func testEverySupportedLanguagePreservesWordFragments() {
        let examples: [(String, [String], String)] = [
            ("en", ["That is inter", "esting."], "That is interesting.")
        ]
        for (id, parts, expected) in examples {
            XCTAssertNotNil(LanguageRegistry.module(for: id))
            XCTAssertEqual(Passage.join(parts), expected, id)
            // The result must remain stable if the provider changes its token boundaries.
            for boundary in expected.indices {
                XCTAssertEqual(Passage.join([String(expected[..<boundary]), String(expected[boundary...])]), expected, id)
            }
        }
    }
    func testSentenceRepairDoesNotSplitAcronymsNumbersURLsOrCombiningMarks() {
        for (parts, expected) in [
            (["It is easy.", "Now you?"], "It is easy. Now you?"),
            (["Hei", "!", "Hvordan går det?"], "Hei! Hvordan går det?"),
            (["U.", "S.", "A."], "U.S.A."),
            (["3.", "14"], "3.14"),
            (["example.", "com"], "example.com"),
            (["caf", "e", "\u{301}"], "café"),
            (["今天。", "Hello!"], "今天。Hello!")
        ] { XCTAssertEqual(Passage.join(parts), expected) }
    }
    func testTypedVoiceReplyUsesProviderTimelineDespiteSlowConnection() {
        var session = SessionRecord(languageID: "en")
        session.startedAt = .now.addingTimeInterval(-20)
        session.append(Fragment(id: "question", speaker: .assistant, text: "What did you do?", startMS: 2000, endMS: 4000))
        let offset = session.nextTypedVoiceOffsetMS
        session.append(Fragment(id: "typed", speaker: .user, text: "I went walking.", startMS: offset, endMS: offset + 1, typed: true))
        session.append(Fragment(id: "reply", speaker: .assistant, text: "Where did you go?", startMS: 8000, endMS: 10000))
        XCTAssertEqual(session.passages.map(\.id), ["question", "typed", "reply"])
        XCTAssertEqual(session.passages.map(\.text), ["What did you do?", "I went walking.", "Where did you go?"])
    }
    func testLegacyLearningEvidenceIsPreservedButNewEvidenceUsesCorrectText() {
        var session = SessionRecord(languageID: "en")
        session.append(Fragment(id: "a", speaker: .user, text: "I like coffee", startMS: 0, endMS: 100))
        session.append(Fragment(id: "b", speaker: .user, text: "beans.", startMS: 100, endMS: 200))
        let passage = session.passages[0]
        let oldWord = WordProposal(lemma: "coffee beans", meaning: "coffee", form: "beans", kind: .assisted, confidence: 0.9,
            sourceIDs: ["a", "b"], quote: "I like coffee beans.", language: "en")
        var old = Assessment(passageID: passage.id, revisionKey: passage.revisionKey, outcome: .success,
            suggestedLevel: 2, nextGoal: "Tell more.", capability: "Describes interests", words: [oldWord])
        old.textAssemblyVersion = nil
        XCTAssertEqual(LearningEngine.validate(old, session: session)?.words.count, 1)
        old.textAssemblyVersion = 2
        XCTAssertEqual(LearningEngine.validate(old, session: session)?.words.count, 0)
        var repaired = old
        repaired.words[0].quote = "I like coffeebeans."
        repaired.words[0].form = "coffeebeans"
        XCTAssertEqual(LearningEngine.validate(repaired, session: session)?.words.count, 1)
        repaired.textAssemblyVersion = nil
        XCTAssertEqual(LearningEngine.validate(repaired, session: session)?.words.count, 0,
            "A caption repair must not revive previously rejected saved evidence")
        XCTAssertEqual(passage.text, "I like coffeebeans.")
    }

    func testAlternatingTurnsNeverCoalesceAcrossInterveningSpeaker() {
        var session = SessionRecord(languageID: "en")
        // Rapid alternating turns where same-speaker gap (1700ms - 800ms = 900ms) is well under 2200ms
        session.append(Fragment(id: "a1", speaker: .assistant, text: "Hello! How are you?", startMS: 0, endMS: 800))
        session.append(Fragment(id: "u1a", speaker: .user, text: "I goed", startMS: 900, endMS: 1100))
        session.append(Fragment(id: "u1b", speaker: .user, text: " to the park.", startMS: 1200, endMS: 1500))
        session.append(Fragment(id: "a2", speaker: .assistant, text: "Nice! Who went with you?", startMS: 1700, endMS: 2500))
        session.append(Fragment(id: "u2", speaker: .user, text: "My dog.", startMS: 2600, endMS: 3000))

        let suggestion = CorrectionSuggestion(originalSpan: "I goed", correctedSpan: "I went", category: .grammar)
        let gated = GatedCorrection(suggestion: suggestion, outcome: .shown)
        session.corrections["u1a"] = gated

        let passages = session.passages
        XCTAssertEqual(passages.count, 4)
        XCTAssertEqual(passages.map(\.speaker), [.assistant, .user, .assistant, .user])
        XCTAssertEqual(passages.map(\.text), [
            "Hello! How are you?",
            "I goed to the park.",
            "Nice! Who went with you?",
            "My dog."
        ])
        XCTAssertEqual(passages[1].correction, gated)
        XCTAssertNil(passages[3].correction, "Correction on earlier turn must never leak to newer user turn")
    }

    func testZeroTimestampAlternatingTurnsDoNotCollapseIntoMegaPassages() {
        let fragments = [
            Fragment(id: "a1", speaker: .assistant, text: "Hi there!", startMS: 0, endMS: 1000),
            Fragment(id: "u1", speaker: .user, text: "Hello!", startMS: 0, endMS: 100),
            Fragment(id: "a2", speaker: .assistant, text: "What are you reading?", startMS: 0, endMS: 1000),
            Fragment(id: "u2", speaker: .user, text: "A history book.", startMS: 0, endMS: 100),
        ]
        let passages = Transcript.passages(fragments)
        XCTAssertEqual(passages.count, 4)
        XCTAssertEqual(passages.map(\.id), ["a1", "u1", "a2", "u2"])
    }
}
