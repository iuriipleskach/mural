import XCTest
@testable import MuralCore

final class ReplySanitizerTests: XCTestCase {
    func testStripsLeadingSpeakerLabelsAndOuterQuotes() {
        XCTAssertEqual(
            ReplySanitizer.sanitize("Mural: \"Hello! How is your morning going?\""),
            "Hello! How is your morning going?"
        )
        XCTAssertEqual(
            ReplySanitizer.sanitize("“Partner: That sounds delicious! What spices did you use?”"),
            "That sounds delicious! What spices did you use?"
        )
        XCTAssertEqual(
            ReplySanitizer.sanitize("  Assistant:   I love rainy days too.  \n"),
            "I love rainy days too."
        )
    }

    func testPreservesSeparateQuotedPhrasesInsideSentence() {
        let input = "\"Morning\" and \"evening\" are my favorite times to walk."
        XCTAssertEqual(ReplySanitizer.sanitize(input), input)
    }

    func testTrimsTruncatedHalfSentenceBackToLastCompleteSentence() {
        let truncated = "That sounds like a wonderful walk in the park. Do you usually bring your dog or do you go"
        XCTAssertEqual(
            ReplySanitizer.sanitize(truncated),
            "That sounds like a wonderful walk in the park."
        )
    }

    func testDoesNotMistakeCommonAbbreviationsForSentenceEndWhenTruncated() {
        let truncatedWithTitle = "I met Dr. Rivera yesterday! We talked about architecture and then we"
        XCTAssertEqual(
            ReplySanitizer.sanitize(truncatedWithTitle),
            "I met Dr. Rivera yesterday!"
        )

        let singleIncompleteClause = "I met Dr. Rivera near the station and"
        XCTAssertEqual(
            ReplySanitizer.sanitize(singleIncompleteClause),
            "I met Dr. Rivera near the station and"
        )
    }
}
