import FluidAudio
@testable import SpeechCore
import XCTest
import AppKit
@testable import Bunuvi

@MainActor
final class CorrectionDictionaryTests: XCTestCase {
    func testLearnsSpellingCapitalizationAndShortPhrases() async throws {
        XCTAssertEqual(CorrectionDictionary.inferCorrection(original: "Please open notion notes today.", corrected: "Please open Notion Notes today."),
                       CorrectionRule(original: "notion notes", replacement: "Notion Notes"))
        XCTAssertEqual(CorrectionDictionary.inferCorrection(original: "Ask yager about this", corrected: "Ask Yager about this"),
                       CorrectionRule(original: "yager", replacement: "Yager"))
        XCTAssertEqual(CorrectionDictionary.inferCorrection(original: "Habla con Javier mañana", corrected: "Habla con Yager mañana"),
                       CorrectionRule(original: "Javier", replacement: "Yager"))
    }

    func testRejectsDeletionAppendRewriteNumbersAndPunctuationOnly() async throws {
        for (original, corrected) in [
            ("Please call John tomorrow", "Please call tomorrow"),
            ("Please call John", "Please call John tomorrow"),
            ("Please call John tomorrow", "Send an email instead"),
            ("Meet at 5 tomorrow", "Meet at 6 tomorrow"),
            ("Hello John.", "Hello, John!"),
            ("John", "Bob")
        ] {
            XCTAssertNil(CorrectionDictionary.inferCorrection(original: original, corrected: corrected), "\(original) → \(corrected)")
        }
    }

    func testSingleWordLearningRequiresVerifiedSource() async throws {
        XCTAssertNil(CorrectionDictionary.inferCorrection(original: "Jager", corrected: "Yager"))
        XCTAssertEqual(CorrectionDictionary.inferCorrection(original: "Jager", corrected: "Yager", allowSingleWord: true),
                       CorrectionRule(original: "Jager", replacement: "Yager"))
    }

    func testOnlyExtractsTheAnchoredInsertionIncludingUnicode() async throws {
        let destination = CorrectionMonitor.Destination(element: AXUIElementCreateSystemWide(),
                                                       prefix: "📝 Antes: ", suffix: " Después.")
        XCTAssertEqual(destination.insertedText(in: "📝 Antes: Habla con Yager mañana Después."), "Habla con Yager mañana")
        XCTAssertNil(destination.insertedText(in: "Other document: Habla con Yager mañana Después."))
        XCTAssertNil(destination.insertedText(in: "📝 Antes: Habla con Yager mañana Changed suffix."))
    }

    func testLiteralWholeWordRulesPersistAndCanBeForgotten() async throws {
        try withDictionary { dictionary, defaults in
            dictionary.learn(original: "Please ask don today", corrected: "Please ask Dawn today")
            XCTAssertEqual(dictionary.apply(to: "DON, donald, don't, don’t, don."), "Dawn, donald, don't, don’t, Dawn.")
            dictionary.learn(original: "Please ask Dawn today", corrected: "Please ask Donna today")
            XCTAssertEqual(dictionary.apply(to: "Ask don and Dawn."), "Ask Donna and Donna.")
            let restored = CorrectionDictionary(defaults: defaults)
            XCTAssertEqual(restored.rules, dictionary.rules)
            restored.remove(try XCTUnwrap(restored.rules.first(where: { $0.original == "don" })))
            XCTAssertEqual(restored.apply(to: "Ask don."), "Ask don.")
        }
    }

    func testReplacementsUseOnePassAndLongestPhraseFirst() async throws {
        try withDictionary { dictionary, _ in
            dictionary.learn(original: "Please use alpha here", corrected: "Please use beta here")
            dictionary.learn(original: "Please use beta here", corrected: "Please use gamma here")
            // The first rule is intentionally updated when its output is corrected.
            XCTAssertEqual(dictionary.apply(to: "alpha beta"), "gamma gamma")
            dictionary.learn(original: "Please open notion today", corrected: "Please open Notion today")
            dictionary.learn(original: "Please open notion notes today", corrected: "Please open Notion Notes today")
            XCTAssertEqual(dictionary.apply(to: "notion notes and notion"), "Notion Notes and Notion")
            dictionary.learn(original: "Please use gamma here", corrected: "Please use $1 here")
            XCTAssertEqual(dictionary.apply(to: "alpha"), "gamma") // Numeric edits are ignored.
        }
    }

    func testDisabledLearningKeepsExistingRulesButAddsNothing() async throws {
        try withDictionary { dictionary, defaults in
            dictionary.learn(original: "Please call Jager today", corrected: "Please call Yager today")
            dictionary.learnsCorrections = false
            dictionary.learn(original: "Please call John today", corrected: "Please call Bob today")
            XCTAssertEqual(dictionary.rules.count, 1)
            XCTAssertEqual(dictionary.apply(to: "Call Jager."), "Call Yager.")
            XCTAssertFalse(CorrectionDictionary(defaults: defaults).learnsCorrections)
        }
    }

    func testManualVocabularyPersistsAndMergesWithLearnedTargets() async throws {
        try withDictionary { dictionary, defaults in
            dictionary.addVocabulary("Bunuvi")
            dictionary.addVocabulary("SwiftUI")
            dictionary.addVocabulary("bunuvi") // Replaces case-insensitively without duplicating
            dictionary.learn(original: "Please ask Jager today", corrected: "Please ask Yager today")
            dictionary.learn(original: "Please open swiftui today", corrected: "Please open SwiftUI today")

            XCTAssertEqual(dictionary.vocabulary, ["SwiftUI", "bunuvi"])
            XCTAssertEqual(dictionary.effectiveVocabulary, ["SwiftUI", "bunuvi", "Yager"])

            let restored = CorrectionDictionary(defaults: defaults)
            XCTAssertEqual(restored.vocabulary, ["SwiftUI", "bunuvi"])
            XCTAssertEqual(restored.savedWords, ["SwiftUI", "bunuvi", "Yager"])
            restored.removeWord("Yager")
            XCTAssertEqual(restored.savedWords, ["SwiftUI", "bunuvi"])
            XCTAssertTrue(restored.rules.allSatisfy { $0.replacement != "Yager" })
            restored.removeWord("BUNUVI")
            XCTAssertEqual(restored.vocabulary, ["SwiftUI"])
            XCTAssertEqual(CorrectionDictionary.cleanWord("  \"Bunuvi,\" "), "Bunuvi")
        }
    }

    func testConfidenceVocabularyRescorerFixesSplitAccentsAndLowConfidenceMatches() async throws {
        let rescorer = ConfidenceVocabularyRescorer(terms: [
            "déjà vu", "SwiftUI", "ChatGPT", "Bunuvi", "Yager"
        ])
        // Split compounds and accents
        XCTAssertEqual(
            rescorer.rescore(text: "Expresiones como Deja Vu, Swift UI y chat GPT.", tokenTimings: nil),
            "Expresiones como déjà vu, SwiftUI y ChatGPT."
        )

        // Low-confidence fuzzy snap vs high-confidence protection
        let timings = [
            TokenTiming(token: "▁Open", tokenId: 1, startTime: 0.0, endTime: 0.2, confidence: 0.99),
            TokenTiming(token: "▁Bon", tokenId: 2, startTime: 0.2, endTime: 0.3, confidence: 0.62),
            TokenTiming(token: "ovi", tokenId: 3, startTime: 0.3, endTime: 0.5, confidence: 0.58),
            TokenTiming(token: "▁for", tokenId: 4, startTime: 0.5, endTime: 0.6, confidence: 0.99),
            TokenTiming(token: "▁Jager", tokenId: 5, startTime: 0.6, endTime: 0.9, confidence: 0.71),
        ]
        XCTAssertEqual(
            rescorer.rescore(text: "Open Bonovi for Jager.", tokenTimings: timings),
            "Open Bunuvi for Yager."
        )

        // High-confidence common word and punctuation boundaries should NOT be overwritten
        let highConfTimings = [
            TokenTiming(token: "▁JavaScript.", tokenId: 1, startTime: 0.0, endTime: 0.2, confidence: 0.99),
            TokenTiming(token: "▁Lo", tokenId: 2, startTime: 0.2, endTime: 0.3, confidence: 0.99),
            TokenTiming(token: "▁code", tokenId: 3, startTime: 0.3, endTime: 0.5, confidence: 0.99),
        ]
        let guardedRescorer = ConfidenceVocabularyRescorer(terms: ["JavaScript", "Codex", "Combine"])
        XCTAssertEqual(
            guardedRescorer.rescore(text: "JavaScript. Lo code.", tokenTimings: highConfTimings),
            "JavaScript. Lo code."
        )
    }

    private func withDictionary(_ body: (CorrectionDictionary, UserDefaults) throws -> Void) throws {
        let name = "CorrectionDictionaryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(CorrectionDictionary(defaults: defaults), defaults)
    }
}
