import FluidAudio
@testable import SpeechCore
import XCTest

final class ConfidenceVocabularyRescorerTests: XCTestCase {
    func testEmptyAndShortTermsProduceEmptyRescorer() {
        XCTAssertTrue(ConfidenceVocabularyRescorer(terms: []).isEmpty)
        XCTAssertTrue(ConfidenceVocabularyRescorer(terms: ["", "a", "ab", "  !  "]).isEmpty)

        let rescorer = ConfidenceVocabularyRescorer(terms: ["ab"])
        XCTAssertEqual(rescorer.rescore(text: "ab test", tokenTimings: nil), "ab test")
    }

    func testFixesSplitCompoundsHyphensAndAccents() {
        let rescorer = ConfidenceVocabularyRescorer(terms: [
            "déjà vu", "SwiftUI", "ChatGPT", "WhisperKit",
        ])
        XCTAssertEqual(
            rescorer.rescore(text: "Expresiones como Deja Vu, Swift UI, chat-GPT y whisper kit.", tokenTimings: nil),
            "Expresiones como déjà vu, SwiftUI, ChatGPT y WhisperKit."
        )
    }

    func testDoesNotMergeAcrossPunctuationBoundaries() {
        let rescorer = ConfidenceVocabularyRescorer(terms: ["SwiftUI", "ChatGPT"])
        XCTAssertEqual(
            rescorer.rescore(text: "Swift. UI is great, chat, GPT too.", tokenTimings: nil),
            "Swift. UI is great, chat, GPT too."
        )
    }

    func testLowConfidenceFuzzySnapVsHighConfidenceProtection() {
        let rescorer = ConfidenceVocabularyRescorer(terms: ["Bunuvi", "Yager", "Codex"])

        // Subword tokens with ▁, <blank>, <pad> should aggregate to minimum subword confidence.
        let lowConfTimings = [
            TokenTiming(token: "<blank>", tokenId: 0, startTime: 0.0, endTime: 0.05, confidence: 0.1),
            TokenTiming(token: "▁Open", tokenId: 1, startTime: 0.05, endTime: 0.2, confidence: 0.99),
            TokenTiming(token: "▁Bon", tokenId: 2, startTime: 0.2, endTime: 0.3, confidence: 0.62),
            TokenTiming(token: "ovi", tokenId: 3, startTime: 0.3, endTime: 0.5, confidence: 0.58),
            TokenTiming(token: "<pad>", tokenId: 0, startTime: 0.5, endTime: 0.52, confidence: 0.1),
            TokenTiming(token: "▁for", tokenId: 4, startTime: 0.52, endTime: 0.6, confidence: 0.99),
            TokenTiming(token: "▁Jager", tokenId: 5, startTime: 0.6, endTime: 0.9, confidence: 0.71),
        ]
        XCTAssertEqual(
            rescorer.rescore(text: "Open Bonovi for Jager.", tokenTimings: lowConfTimings),
            "Open Bunuvi for Yager."
        )

        // High-confidence words (>= 0.85) must never be fuzzily overwritten.
        let highConfTimings = [
            TokenTiming(token: "▁Open", tokenId: 1, startTime: 0.0, endTime: 0.2, confidence: 0.99),
            TokenTiming(token: "▁Bonovi", tokenId: 2, startTime: 0.2, endTime: 0.5, confidence: 0.92),
            TokenTiming(token: "▁code", tokenId: 3, startTime: 0.5, endTime: 0.8, confidence: 0.95),
        ]
        XCTAssertEqual(
            rescorer.rescore(text: "Open Bonovi code.", tokenTimings: highConfTimings),
            "Open Bonovi code."
        )
    }

    func testModerateConfidenceRequiresHigherSimilarityAndMatchingInitialClass() {
        let rescorer = ConfidenceVocabularyRescorer(terms: ["Bunuvi", "Kubernete", "Sparkle"])

        // At confidence 0.80 (between 0.78 and 0.85), minSimilarity is 0.75:
        // "Bonovi" vs "Bunuvi" has distance 2 / len 6 = similarity 0.667 (< 0.75) -> should NOT snap.
        let midConfTimings = [
            TokenTiming(token: "▁Bonovi", tokenId: 1, startTime: 0.0, endTime: 0.3, confidence: 0.80),
        ]
        XCTAssertEqual(
            rescorer.rescore(text: "Bonovi", tokenTimings: midConfTimings),
            "Bonovi"
        )

        // Incompatible initial phonetic class ('t' vs 's') must NOT snap even at very low confidence.
        let wrongInitialTimings = [
            TokenTiming(token: "▁Tparkle", tokenId: 1, startTime: 0.0, endTime: 0.3, confidence: 0.40),
        ]
        XCTAssertEqual(
            rescorer.rescore(text: "Tparkle", tokenTimings: wrongInitialTimings),
            "Tparkle"
        )

        // Compatible phonetic initial class ('v' and 'b' are in the same group) snaps at low confidence.
        let phoneticTimings = [
            TokenTiming(token: "▁Vunuvi", tokenId: 1, startTime: 0.0, endTime: 0.3, confidence: 0.55),
        ]
        XCTAssertEqual(
            rescorer.rescore(text: "Vunuvi", tokenTimings: phoneticTimings),
            "Bunuvi"
        )
    }
}
