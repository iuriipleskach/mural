import XCTest
@testable import MuralCore

final class RepetitionDetectorTests: XCTestCase {
    func testDetectsExactNormalizedMatchInRecentThreeReplies() {
        let recent = [
            "Hello! What are you up to today?",
            "Coffee sounds great! How do you brew it?",
            "Nice! Do you add milk?"
        ]
        XCTAssertTrue(RepetitionDetector.isRepetitive(
            candidate: "coffee sounds great, how do you brew it?",
            recentPartnerReplies: recent
        ))
    }

    func testIgnoresRepliesOlderThanLastThree() {
        let recent = [
            "What kind of music do you enjoy listening to?",
            "Tell me about your morning routine.",
            "Do you cook dinner at home often?",
            "What ingredients do you buy at the market?"
        ]
        XCTAssertFalse(RepetitionDetector.isRepetitive(
            candidate: "What kind of music do you enjoy listening to?",
            recentPartnerReplies: recent
        ))
    }

    func testDetectsHighContentWordOverlapWhenAtLeastFiveContentWords() {
        let previous = "Brewing fresh espresso beans every morning sounds peaceful and energizing."
        let repetitiveCandidate = "Brewing fresh espresso beans every morning feels peaceful and energizing."
        // Content words >= 5 and Jaccard = 8/10 = 0.80 >= 0.65
        XCTAssertTrue(RepetitionDetector.isRepetitive(
            candidate: repetitiveCandidate,
            recentPartnerReplies: [previous]
        ))

        let belowThresholdCandidate = "Brewing fresh espresso beans every morning feels calm and refreshing."
        // Jaccard = 6/12 = 0.50 < 0.65
        XCTAssertFalse(RepetitionDetector.isRepetitive(
            candidate: belowThresholdCandidate,
            recentPartnerReplies: [previous]
        ))
    }

    func testDetectsRepeatedTrailingQuestionEvenWithDifferentOpening() {
        let previous = "That makes sense! What kind of books do you enjoy reading?"
        let candidate = "I completely understand. What kind of books do you enjoy reading?"
        XCTAssertTrue(RepetitionDetector.isRepetitive(
            candidate: candidate,
            recentPartnerReplies: [previous]
        ))
    }

    func testDoesNotFalseTriggerOnShortNaturalRepliesOrDistinctFollowUps() {
        let recent = [
            "That makes sense! Where did you travel last summer?",
            "Sounds fun! Who went with you?"
        ]
        XCTAssertFalse(RepetitionDetector.isRepetitive(
            candidate: "Oh, really? Tell me more!",
            recentPartnerReplies: recent
        ))
        XCTAssertFalse(RepetitionDetector.isRepetitive(
            candidate: "Mountains are lovely! Did you stay in a cabin or a tent?",
            recentPartnerReplies: recent
        ))
    }

    func testBypassesDetectionForHelpDirectiveOrExplicitLearnerRepeatRequest() {
        let recent = ["Could you describe your favorite neighborhood cafe?"]
        let candidate = "Could you describe your favorite neighborhood cafe?"

        XCTAssertTrue(RepetitionDetector.shouldBypass(
            learnerUtterance: "",
            ephemeralDirective: TeachingPolicy.help(language: .english)
        ))
        XCTAssertTrue(RepetitionDetector.shouldBypass(
            learnerUtterance: "Sorry, could you repeat that please?",
            ephemeralDirective: nil
        ))
        XCTAssertFalse(RepetitionDetector.shouldBypass(
            learnerUtterance: "I usually drink tea.",
            ephemeralDirective: ConversationPace().instruction
        ))
        XCTAssertFalse(RepetitionDetector.isRepetitive(
            candidate: candidate,
            recentPartnerReplies: recent,
            bypassForHelpOrRepeat: true
        ))
    }
}
