import XCTest
@testable import SpeechCore

final class CavemanCompressorTests: XCTestCase {
    func testEmptyAndVeryShortPromptsPassThrough() async {
        let empty = await CavemanCompressor.compress("   ")
        XCTAssertEqual(empty.compressed, "")
        XCTAssertEqual(empty.backend, .passthrough)

        let short = await CavemanCompressor.compress("rebuild and relaunch")
        XCTAssertEqual(short.compressed, "rebuild and relaunch")
        XCTAssertEqual(short.backend, .passthrough)
    }

    func testSurgicalFillerCleanupRemovesFillersAndStuttersWithoutLosingIntent() {
        let input = "Okay, so um I want you to check the, the git status and, uh, make sure we don't lose any files."
        let output = CavemanCompressor.surgicalFillerCleanup(input)

        XCTAssertLessThan(output.count, input.count)
        XCTAssertTrue(output.localizedCaseInsensitiveContains("git status"))
        XCTAssertTrue(output.localizedCaseInsensitiveContains("don't"))
        XCTAssertFalse(output.lowercased().contains(" um "))
        XCTAssertFalse(output.lowercased().contains("the, the"))
    }

    func testIntentPreservationGuardCatchesDroppedProperNounsNegationsAndFraming() {
        let orig = "Show an image comparing models and explain how Banobi is better without touching the UI."
        let bad = "What image compares models?"
        let issues = IntentPreservationGuard.check(original: orig, candidate: bad)

        XCTAssertFalse(issues.isEmpty)
        XCTAssertTrue(issues.contains { $0.contains("question") })
        XCTAssertTrue(issues.contains { $0.contains("negation") })
        XCTAssertTrue(issues.contains { $0.contains("Banobi") })
    }

    func testRuleBasedFallbackRemovesFillersAndKeepsCoreTermsAndNegations() {
        let input = "Okay, so um I really don't want any mention of the models on the UI in Sources/Bunuvi/DictationPanel.swift"
        let output = CavemanCompressor.ruleBasedCompress(input)

        XCTAssertLessThan(output.count, input.count)
        XCTAssertTrue(output.localizedCaseInsensitiveContains("don't"))
        XCTAssertTrue(output.localizedCaseInsensitiveContains("models"))
        XCTAssertTrue(output.localizedCaseInsensitiveContains("UI"))
        XCTAssertTrue(output.contains("Sources/Bunuvi/DictationPanel.swift"))
        XCTAssertFalse(output.lowercased().split(separator: " ").contains("um"))
        XCTAssertFalse(output.lowercased().split(separator: " ").contains("okay"))
    }

    func testTelegraphicGlueStripRemovesArticlesAndLetsWhileKeepingCoreWords() {
        let input = "Yeah, let's run the apples to apples comparison. Let's run the same test that I can run for Bonobi."
        let output = CavemanCompressor.telegraphicGlueStrip(input)

        XCTAssertLessThan(output.count, input.count)
        XCTAssertTrue(output.localizedCaseInsensitiveContains("apples to apples comparison"))
        XCTAssertTrue(output.localizedCaseInsensitiveContains("same test"))
        XCTAssertTrue(output.contains("Bonobi"))
        XCTAssertFalse(output.lowercased().contains("let's"))
    }

    func testMediumGuardProtectsConditionalsGoalsAndStatusContractions() {
        // 1. Optional permission ("if" + "you can") must not become a direct command
        let optIssues = IntentPreservationGuard.check(
            original: "You can also use a ready-made animation. If you can search and find free animations, you can use those too.",
            candidate: "Use ready-made animation. Search find free animations, use those too.",
            style: .medium
        )
        XCTAssertFalse(optIssues.isEmpty)

        // 2. Goal + question ("would" + "?") must not become an imperative command
        let goalIssues = IntentPreservationGuard.check(
            original: "I would like to pack the app for TestFlight. What am I missing?",
            candidate: "Pack app for TestFlight. What am I missing?",
            style: .medium
        )
        XCTAssertFalse(goalIssues.isEmpty)

        // 3. Status contraction ("we're") and disjunction ("or") must not be dropped
        let statusIssues = IntentPreservationGuard.check(
            original: "I did change the agents file so we're ready now.",
            candidate: "changed agents file ready now.",
            style: .medium
        )
        XCTAssertFalse(statusIssues.isEmpty)
    }

    func testAppleFoundationModelCompressesDictatedPromptWhenAvailable() async {
        guard CavemanCompressor.isAppleFoundationModelAvailable else {
            return
        }
        let input = "So when I dictate, um, I feel that always the last word is missing because when I press the key to stop the recording, the last piece is not recorded."
        let result = await CavemanCompressor.compress(input, style: .light, allowFallback: false)

        XCTAssertFalse(result.compressed.isEmpty)
        XCTAssertLessThanOrEqual(result.compressed.count, input.count)
    }
}
