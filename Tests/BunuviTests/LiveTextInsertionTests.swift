import XCTest
@testable import Bunuvi

final class LiveTextInsertionTests: XCTestCase {
    func testVerifiesDeliveryMatchesExactAndFirstPasteAtStartQuirks() {
        // Exact match always verifies.
        XCTAssertTrue(LiveTextInsertion.verifiesDelivery(
            actual: "Prefix Hello Suffix",
            expected: "Prefix Hello Suffix",
            text: "Hello",
            firstPasteAtStart: false
        ))

        // Mismatch when not firstPasteAtStart is rejected.
        XCTAssertFalse(LiveTextInsertion.verifiesDelivery(
            actual: "Hello",
            expected: "PlaceholderHello",
            text: "Hello",
            firstPasteAtStart: false
        ))

        // First paste at start accepts placeholder-cleared exact text or trailing newline.
        XCTAssertTrue(LiveTextInsertion.verifiesDelivery(
            actual: "Hello",
            expected: "HelloPlaceholder",
            text: "Hello",
            firstPasteAtStart: true
        ))
        XCTAssertTrue(LiveTextInsertion.verifiesDelivery(
            actual: "Hello\n",
            expected: "HelloPlaceholder",
            text: "Hello",
            firstPasteAtStart: true
        ))
        XCTAssertFalse(LiveTextInsertion.verifiesDelivery(
            actual: "Hello\n\n",
            expected: "HelloPlaceholder",
            text: "Hello",
            firstPasteAtStart: true
        ))
    }

    func testKeyboardDiffComputesMinimalSharedPrefixDeletionAndSuffix() {
        // Pure append: zero deletions.
        let append = LiveTextInsertion.keyboardDiff(previous: "Hello", next: "Hello world")
        XCTAssertEqual(append.deleteCount, 0)
        XCTAssertEqual(append.insertSuffix, " world")

        // Mid-word correction: deletes only diverging tail.
        let revise = LiveTextInsertion.keyboardDiff(previous: "Hello wrld", next: "Hello world")
        XCTAssertEqual(revise.deleteCount, 3)
        XCTAssertEqual(revise.insertSuffix, "orld")

        // Truncation: deletes tail with empty suffix (triggers Delete key).
        let shrink = LiveTextInsertion.keyboardDiff(previous: "Hello world", next: "Hello")
        XCTAssertEqual(shrink.deleteCount, 6)
        XCTAssertEqual(shrink.insertSuffix, "")

        // Full replacement with Unicode characters counts grapheme clusters, not UTF-8 bytes.
        let unicode = LiveTextInsertion.keyboardDiff(previous: "café", next: "caña")
        XCTAssertEqual(unicode.deleteCount, 2)
        XCTAssertEqual(unicode.insertSuffix, "ña")
    }
}
