@testable import Bunuvi
import Combine
@testable import SpeechCore
import XCTest

@MainActor
final class DictationHistoryTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        suiteName = "com.bunuvi.history-tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testDefaultsUseTwentyFiveCapAndKeepHistoryAcrossQuits() {
        XCTAssertEqual(defaults.dictationHistoryLimit, .twentyFive)
        XCTAssertFalse(defaults.clearHistoryOnQuit)
    }

    func testHistoryStoreEnforcesCapDeduplicatesAndPersists() {
        var entries: [DictationHistoryEntry] = []
        for i in 1...30 {
            entries = DictationHistoryStore.record(
                text: "Transcript \(i)",
                languageLabel: "EN",
                into: entries,
                limit: .twentyFive,
                defaults: defaults
            )
        }
        XCTAssertEqual(entries.count, 25)
        XCTAssertEqual(entries.first?.text, "Transcript 30")
        XCTAssertEqual(entries.last?.text, "Transcript 6")

        // Re-recording an existing item promotes it to the top without duplicating.
        entries = DictationHistoryStore.record(
            text: "Transcript 10",
            languageLabel: "EN",
            into: entries,
            limit: .twentyFive,
            defaults: defaults
        )
        XCTAssertEqual(entries.count, 25)
        XCTAssertEqual(entries.first?.text, "Transcript 10")
        XCTAssertEqual(entries.filter { $0.text == "Transcript 10" }.count, 1)

        // Shrinking cap to 10 truncates persisted history cleanly.
        let narrowed = DictationHistoryStore.enforcingLimit(.ten, on: entries, defaults: defaults)
        XCTAssertEqual(narrowed.count, 10)
        XCTAssertEqual(DictationHistoryStore.load(from: defaults, limit: .ten).count, 10)

        // Turning off clears persisted history.
        let cleared = DictationHistoryStore.enforcingLimit(.off, on: narrowed, defaults: defaults)
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertNil(defaults.data(forKey: DictationHistoryStore.storageKey))
    }

    func testControllerRecordsHistorySupportsReinsertAndRespectsClearOnQuit() async throws {
        var inserted: [String] = []
        var copied: [String] = []
        let recorder = HistoryFakeRecorder()
        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: HistoryFakeTranscriber(text: "Meet at 4pm"),
            autoTranscriber: AutoTranscriber(
                nano: HistoryFakeTranscriber(text: "Meet at 4pm"),
                ultra: HistoryFakeTranscriber(text: "fallback")
            ),
            stopTailDuration: .zero,
            silenceTimeout: .seconds(5),
            system: DictationController.SystemBridge(
                accessibilityGranted: { true },
                microphoneGranted: { true },
                insertText: { inserted.append($0); return true },
                copyToClipboard: { copied.append($0) },
                readSelectedText: { nil },
                captureCorrectionDestination: { nil }
            )
        )
        controller.start()
        try await waitUntil { controller.modelReady }

        controller.holdShortcutPressed()
        try? await Task.sleep(for: .milliseconds(30))
        controller.holdShortcutReleased()
        try await waitUntil { !controller.dictationHistory.isEmpty && controller.phase == .idle }

        XCTAssertEqual(controller.dictationHistory.map(\.text), ["Meet at 4pm"])
        XCTAssertEqual(inserted, ["Meet at 4pm"])

        // Click-to-reinsert puts it back at the cursor cleanly.
        let entry = try XCTUnwrap(controller.dictationHistory.first)
        XCTAssertTrue(controller.reinsertHistoryEntry(entry))
        XCTAssertEqual(inserted, ["Meet at 4pm", "Meet at 4pm"])

        // Copy updates clipboard bridge.
        controller.copyHistoryEntry(entry)
        XCTAssertEqual(copied, ["Meet at 4pm"])

        // Clear on quit wipes entries only when toggle is enabled.
        controller.clearHistoryIfConfiguredOnQuit()
        XCTAssertEqual(controller.dictationHistory.count, 1)

        controller.clearHistoryOnQuit = true
        controller.clearHistoryIfConfiguredOnQuit()
        XCTAssertTrue(controller.dictationHistory.isEmpty)
        XCTAssertTrue(controller.lastTranscription.isEmpty)
        XCTAssertNil(defaults.data(forKey: DictationHistoryStore.storageKey))
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private final class HistoryFakeRecorder: DictationAudioRecording {
        var peak: Float = 0.3
        private let subject = PassthroughSubject<Float, Never>()
        var levelPublisher: AnyPublisher<Float, Never> { subject.eraseToAnyPublisher() }

        func start(onSamples: (@Sendable ([Float]) -> Void)?) throws {}
        func start(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) throws {}
        func stop() -> [Float] { [Float](repeating: 0.2, count: 8000) }
        func stopRecording() -> RecordedAudio { RecordedAudio(samples: [Float](repeating: 0.2, count: 8000)) }
    }

    private actor HistoryFakeTranscriber: Transcriber {
        let text: String
        init(text: String) { self.text = text }
        func prepare() async throws {}
        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String { text }
    }
}
