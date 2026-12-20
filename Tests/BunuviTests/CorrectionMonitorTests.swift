import AppKit
import XCTest
@testable import Bunuvi

@MainActor
final class CorrectionMonitorTests: XCTestCase {
    private func makeDictionary() throws -> CorrectionDictionary {
        let suite = "CorrectionMonitorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return CorrectionDictionary(defaults: defaults)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testLearnsVerifiedEditAfterStabilityWindow() async throws {
        let dictionary = try makeDictionary()

        var fieldText = "Please call Jager tomorrow"
        var learnedWords: [String] = []
        let dest = CorrectionMonitor.Destination(element: AXUIElementCreateSystemWide(), prefix: "", suffix: "")

        var config = CorrectionMonitor.Configuration()
        config.pollInterval = .milliseconds(10)
        config.verifyWindow = 0.2
        config.stabilityWindow = 0.05
        config.readDestination = { _ in fieldText }

        let monitor = CorrectionMonitor(dictionary: dictionary, configuration: config)
        monitor.onLearned = { learnedWords.append($0) }

        monitor.watch("Please call Jager tomorrow", destination: dest)
        // Wait briefly so initial insertion is verified, then user corrects the word.
        try await Task.sleep(for: .milliseconds(25))
        fieldText = "Please call Yager tomorrow"

        try await waitUntil { learnedWords == ["Yager"] }
        XCTAssertEqual(dictionary.apply(to: "Call Jager."), "Call Yager.")
        monitor.stop()
    }

    func testStopFlushesVerifiedEditImmediately() async throws {
        let dictionary = try makeDictionary()

        var fieldText = "Jager"
        var learnedWords: [String] = []
        let dest = CorrectionMonitor.Destination(element: AXUIElementCreateSystemWide(), prefix: "", suffix: "")

        var config = CorrectionMonitor.Configuration()
        config.pollInterval = .milliseconds(10)
        config.verifyWindow = 0.5
        config.stabilityWindow = 10.0 // Never reaches stability via polling
        config.readDestination = { _ in fieldText }

        let monitor = CorrectionMonitor(dictionary: dictionary, configuration: config)
        monitor.onLearned = { learnedWords.append($0) }

        monitor.watch("Jager", destination: dest)
        try await Task.sleep(for: .milliseconds(30)) // verifiedInsertion becomes true
        fieldText = "Yager"

        // Calling stop() flushes the verified single-word edit immediately.
        monitor.stop()
        XCTAssertEqual(learnedWords, ["Yager"])
        XCTAssertEqual(dictionary.apply(to: "Jager"), "Yager")
    }

    func testClipboardChangesNeverLeakIntoDictionary() async throws {
        let dictionary = try makeDictionary()
        let pasteboard = NSPasteboard(name: .init("CorrectionMonitorTests.\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.clearContents()

        var learnedWords: [String] = []
        var config = CorrectionMonitor.Configuration()
        config.pollInterval = .milliseconds(10)
        config.readDestination = { _ in nil }

        let monitor = CorrectionMonitor(dictionary: dictionary, configuration: config)
        monitor.onLearned = { learnedWords.append($0) }

        monitor.watch("Please call Jager tomorrow", destination: nil)
        try await Task.sleep(for: .milliseconds(25))

        pasteboard.clearContents()
        pasteboard.setString("Please call SuperSecretPass tomorrow", forType: .string)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(learnedWords.isEmpty)
        XCTAssertTrue(dictionary.rules.isEmpty)
        XCTAssertTrue(dictionary.vocabulary.isEmpty)
        monitor.stop()
    }
}
