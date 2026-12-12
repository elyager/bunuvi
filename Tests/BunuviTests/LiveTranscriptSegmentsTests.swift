import XCTest
@testable import Bunuvi

final class LiveTranscriptSegmentsTests: XCTestCase {
    func testInitialStreamEmitsFullTextAndTracksCurrentText() {
        var segments = LiveTranscriptSegments()
        XCTAssertEqual(segments.currentText, "")
        XCTAssertEqual(segments.receive("Hello world"), "Hello world")
        XCTAssertEqual(segments.currentText, "Hello world")
        XCTAssertEqual(segments.receive("Hello world again"), "Hello world again")
        XCTAssertEqual(segments.currentText, "Hello world again")
    }

    func testBeginSegmentSplitsCumulativeStreamAtCursorMove() {
        var segments = LiveTranscriptSegments()
        XCTAssertEqual(segments.receive("First sentence"), "First sentence")

        segments.beginSegment()
        XCTAssertEqual(segments.currentText, "")

        // Same text yields nothing new for the new segment.
        XCTAssertEqual(segments.receive("First sentence"), "")
        // Appended words appear only in the new segment, preserving original casing/punctuation.
        XCTAssertEqual(segments.receive("First sentence, Second part!"), "Second part!")
    }

    func testBoundaryMapsAcrossInsertionsDeletionsAndSubstitutionsBeforeCursor() {
        var segments = LiveTranscriptSegments()
        _ = segments.receive("I went to store")
        segments.beginSegment()

        // Insertion before boundary: "the" inserted into the already-committed prefix.
        XCTAssertEqual(
            segments.receive("I went to the store and bought milk"),
            "and bought milk"
        )

        // Substitution + punctuation/case revision before boundary.
        XCTAssertEqual(
            segments.receive("I walked to the store, and bought almond milk."),
            "and bought almond milk."
        )

        // Deletion before boundary: "the" dropped.
        XCTAssertEqual(
            segments.receive("I walked to store and bought almond milk today"),
            "and bought almond milk today"
        )
    }

    func testShrinkingHypothesisClampsToEmptyAndEmptyResetStartsFresh() {
        var segments = LiveTranscriptSegments()
        _ = segments.receive("one two three four")
        segments.beginSegment()

        // Recognition shrinks to fewer words than the old prefix -> boundary clamps to 2.
        XCTAssertEqual(segments.receive("one two"), "")
        // Subsequent words appended after the shrunken prefix emit only the new tail.
        XCTAssertEqual(segments.receive("one two five six"), "five six")

        // Full reset to empty drops boundary to 0 so new speech starts fresh.
        XCTAssertEqual(segments.receive(""), "")
        XCTAssertEqual(segments.receive("fresh start"), "fresh start")
    }

    func testMultipleSegmentsAndRepeatedWords() {
        var segments = LiveTranscriptSegments()
        XCTAssertEqual(segments.receive("test test"), "test test")

        segments.beginSegment()
        XCTAssertEqual(segments.receive("test test alpha"), "alpha")

        segments.beginSegment()
        XCTAssertEqual(segments.receive("test test alpha beta gamma"), "beta gamma")
    }

    func testCommitCurrentSegmentFreezesPrefixAndAddsLeadingSpaceForNextUtterance() {
        var segments = LiveTranscriptSegments()
        XCTAssertEqual(segments.receive("First sentence."), "First sentence.")
        segments.commitCurrentSegment()
        XCTAssertEqual(segments.currentText, "")

        // Next utterance in the same cursor gets a leading space separator.
        XCTAssertEqual(segments.receive("First sentence. Second"), " Second")
        XCTAssertEqual(segments.receive("First sentence. Second sentence."), " Second sentence.")

        // Moving to a new field clears needsLeadingSpace so the new field starts clean.
        segments.beginSegment()
        XCTAssertEqual(segments.receive("First sentence. Second sentence. Third field"), "Third field")
    }

    func testCommonPrefixOptimizationHandlesLongTranscriptQuickly() {
        var segments = LiveTranscriptSegments()
        let prefix = (0..<3000).map { "word\($0)" }.joined(separator: " ")
        _ = segments.receive(prefix)
        segments.commitCurrentSegment()

        let extended = prefix + " fresh tail words"
        XCTAssertEqual(segments.receive(extended), " fresh tail words")
    }
}
