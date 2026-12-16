import XCTest
@testable import MuralCore

@MainActor final class FinalAssessmentTests: XCTestCase {
    @MainActor private final class Provider {
        var pending: [(SessionRecord, Passage, CheckedContinuation<FinalAssessmentResult, Error>)] = []
        func assess(_ session: SessionRecord, _ passage: Passage) async throws -> FinalAssessmentResult {
            // Ignore cancellation deliberately, like a response already in flight.
            try await withCheckedThrowingContinuation { pending.append((session, passage, $0)) }
        }
        func finish() {
            let (session, passage, continuation) = pending.removeFirst()
            let assessment = Assessment(passageID: passage.id, revisionKey: passage.revisionKey, outcome: .success,
                suggestedLevel: 1, nextGoal: "Una pregunta más.", capability: "Names an object",
                words: [WordProposal(lemma: "la radio", meaning: "radio", form: "radio", kind: .independent, confidence: 0.95,
                    sourceIDs: passage.fragments.map(\.id), quote: passage.text, language: session.languageID)])
            continuation.resume(returning: FinalAssessmentResult(sessionID: session.id, languageID: session.languageID,
                assessment: assessment, inputTokens: 100, outputTokens: 20))
        }
        func finishWrongLanguage() {
            let (session, passage, continuation) = pending.removeFirst()
            let assessment = Assessment(passageID: passage.id, revisionKey: passage.revisionKey, outcome: .success,
                suggestedLevel: 1, nextGoal: "x", capability: "x", words: [])
            continuation.resume(returning: FinalAssessmentResult(sessionID: session.id, languageID: "fr",
                assessment: assessment, inputTokens: 1, outputTokens: 1))
        }
    }
    private func ended(_ languageID: String = "en") -> SessionRecord {
        var session = SessionRecord(languageID: languageID)
        session.append(Fragment(speaker: .user, text: "radio", startMS: 0, endMS: 1000))
        session.endedAt = .now
        return session
    }
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let limit = Date().addingTimeInterval(1)
        while !condition(), Date() < limit { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testResetAndNewLanguageDoNotRedirectResultsToTheNewSession() async {
        let old = ended(), new = ended("en"), provider = Provider()
        var records = [old.id: old, new.id: new]
        var visible: SessionRecord? = old
        let queue = FinalAssessmentQueue(assess: provider.assess)
        queue.onResult = { result in
            if let updated = result.applying(to: records[result.sessionID]) { records[updated.id] = updated }
            if visible?.id == result.sessionID { visible = records[result.sessionID] }
        }
        XCTAssertTrue(queue.submit(old))
        await waitUntil { provider.pending.count == 1 }
        visible = nil // Automatic reset.
        visible = new // A fresh conversation, after switching language.
        provider.finish()
        await waitUntil { !queue.isPending(old.id) }
        XCTAssertEqual(records[old.id]?.assessments.count, 1)
        XCTAssertEqual(records[old.id]?.inputTokens, 100)
        XCTAssertTrue(records[new.id]!.assessments.isEmpty)
        XCTAssertEqual(visible?.id, new.id)
        XCTAssertTrue(visible!.assessments.isEmpty)
    }

    func testDeletedSessionIsNeverRecreatedByALateResult() async {
        let session = ended(), provider = Provider()
        var records = [session.id: session]
        let queue = FinalAssessmentQueue(assess: provider.assess)
        queue.onResult = { result in
            if let updated = result.applying(to: records[result.sessionID]) { records[updated.id] = updated }
        }
        queue.submit(session)
        await waitUntil { provider.pending.count == 1 }
        records.removeValue(forKey: session.id)
        provider.finish()
        await waitUntil { !queue.isPending(session.id) }
        XCTAssertTrue(records.isEmpty)
    }

    func testCancellationAndDeadlineRejectResponsesThatIgnoreCancellation() async {
        for explicitlyCancel in [true, false] {
            let session = ended(), provider = Provider()
            var received = 0
            let queue = FinalAssessmentQueue(timeout: 0.03, assess: provider.assess)
            queue.onResult = { _ in received += 1 }
            queue.submit(session)
            await waitUntil { provider.pending.count == 1 }
            if explicitlyCancel { queue.cancel(session.id) }
            await waitUntil { !queue.isPending(session.id) }
            provider.finish()
            try? await Task.sleep(for: .milliseconds(5))
            XCTAssertEqual(received, 0)
        }
    }

    func testWithdrawalCancelsAllPendingAssessmentsAndRejectsLateResults() async {
        let first = ended(), second = ended("fr"), provider = Provider()
        var received = 0
        let queue = FinalAssessmentQueue(assess: provider.assess)
        queue.onResult = { _ in received += 1 }
        XCTAssertTrue(queue.submit(first)); XCTAssertTrue(queue.submit(second))
        await waitUntil { provider.pending.count == 2 }
        queue.cancelAll()
        XCTAssertFalse(queue.isPending(first.id)); XCTAssertFalse(queue.isPending(second.id))
        provider.finish(); provider.finish()
        try? await Task.sleep(for: .milliseconds(5))
        XCTAssertEqual(received, 0)
    }

    func testCorrectedTranscriptRejectsTheOriginalAssessment() async {
        var session = ended()
        let provider = Provider(), queue = FinalAssessmentQueue(assess: provider.assess)
        var applied = false
        queue.onResult = { result in applied = result.applying(to: session) != nil }
        queue.submit(session)
        await waitUntil { provider.pending.count == 1 }
        session.correctFragment(id: session.fragments[0].id, text: "televisión")
        provider.finish()
        await waitUntil { !queue.isPending(session.id) }
        XCTAssertFalse(applied)
    }

    func testAlreadyAssessedAndPendingPassagesDoNotStartDuplicateRequests() async {
        var session = ended()
        let provider = Provider(), queue = FinalAssessmentQueue(assess: provider.assess)
        queue.onResult = { result in session = result.applying(to: session)! }
        XCTAssertTrue(queue.submit(session))
        XCTAssertFalse(queue.submit(session))
        await waitUntil { provider.pending.count == 1 }
        provider.finish()
        await waitUntil { !queue.isPending(session.id) }
        XCTAssertFalse(queue.submit(session))
        XCTAssertEqual(session.assessments.count, 1)
        XCTAssertEqual(session.outputTokens, 20)
    }

    func testRejectedResultClearsThePendingJob() async {
        let session = ended(), provider = Provider()
        var received = 0
        let queue = FinalAssessmentQueue(timeout: 15, assess: provider.assess)
        queue.onResult = { _ in received += 1 }
        XCTAssertTrue(queue.submit(session))
        await waitUntil { provider.pending.count == 1 }
        provider.finishWrongLanguage()
        await waitUntil { !queue.isPending(session.id) }
        XCTAssertEqual(received, 0)
        XCTAssertTrue(queue.submit(session))
    }

    func testMultiTurnSessionEndingWithByeOrOKStillAssessesEarlierSubstantiveTurns() async {
        for closingTurn in ["OK", "Bye!"] {
            var session = SessionRecord(languageID: "en")
            session.append(Fragment(id: "a1", speaker: .assistant, text: "What did you do this morning?", startMS: 0, endMS: 1000))
            session.append(Fragment(id: "u1", speaker: .user, text: "I brewed fresh coffee in the kitchen.", startMS: 1200, endMS: 3000))
            session.append(Fragment(id: "a2", speaker: .assistant, text: "Nice! Did you read anything?", startMS: 3500, endMS: 4500))
            session.append(Fragment(id: "u2", speaker: .user, text: "I finished a wonderful mystery novel.", startMS: 4800, endMS: 6800))
            session.append(Fragment(id: "a3", speaker: .assistant, text: "Have a great afternoon!", startMS: 7200, endMS: 8200))
            session.append(Fragment(id: "u3", speaker: .user, text: closingTurn, startMS: 8500, endMS: 9000))
            session.endedAt = .now

            var assessedPassageIDs: [String] = []
            let queue = FinalAssessmentQueue { snapshot, passage in
                assessedPassageIDs.append(passage.id)
                let firstWord = passage.text.split(whereSeparator: { !$0.isLetter }).map(String.init).first(where: { $0.count >= 4 }) ?? "word"
                let assessment = Assessment(
                    passageID: passage.id,
                    revisionKey: passage.revisionKey,
                    outcome: .success,
                    suggestedLevel: 3,
                    nextGoal: "Expand with past-tense connectors.",
                    capability: "Describes daily activities",
                    words: [WordProposal(
                        lemma: firstWord.lowercased(),
                        meaning: "practiced vocabulary",
                        form: firstWord,
                        kind: .independent,
                        confidence: 0.95,
                        sourceIDs: passage.fragments.map(\.id),
                        quote: passage.text,
                        language: snapshot.languageID
                    )]
                )
                return FinalAssessmentResult(sessionID: snapshot.id, languageID: snapshot.languageID, assessment: assessment)
            }
            queue.onResult = { result in
                if let updated = result.applying(to: session) {
                    session = updated
                }
            }

            XCTAssertTrue(queue.submit(session))
            await waitUntil { !queue.isPending(session.id) }

            XCTAssertEqual(assessedPassageIDs, ["u1", "u2"], "Closing turn '\(closingTurn)' must not replace substantive turns")
            XCTAssertEqual(session.assessments.map(\.passageID), ["u1", "u2"])
        }
    }

    func testLongMultiTurnSessionSelectsUpToThreeDistributedLongestSubstantiveTurns() {
        var session = SessionRecord(languageID: "en")
        let utterances = [
            "I like tea.",                                                      // u0: 3 words (bucket 0)
            "Every morning I brew loose leaf green tea before work.",           // u1: 10 words (bucket 0 best)
            "Sometimes I add honey.",                                           // u2: 4 words (bucket 1)
            "Last weekend my sister brought roasted oolong leaves from Taipei.", // u3: 10 words (bucket 1 best)
            "It tasted floral and smooth.",                                     // u4: 5 words (bucket 2)
            "Next month we plan to attend a traditional tea tasting workshop.", // u5: 11 words (bucket 2 best)
            "Bye!"                                                              // u6: 1 word (excluded)
        ]
        var clock = 0
        for (idx, text) in utterances.enumerated() {
            session.append(Fragment(id: "a\(idx)", speaker: .assistant, text: "Prompt \(idx)", startMS: clock, endMS: clock + 500))
            clock += 600
            session.append(Fragment(id: "u\(idx)", speaker: .user, text: text, startMS: clock, endMS: clock + 800))
            clock += 1000
        }
        session.endedAt = .now

        let selected = FinalAssessmentQueue.selectPassages(for: session)
        XCTAssertEqual(selected.map(\.id), ["u1", "u3", "u5"])
    }
}
