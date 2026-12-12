@testable import SpeechCore
import XCTest
import Combine
@testable import Bunuvi

@MainActor
final class DictationControllerTests: XCTestCase {
    func testLiveTextUpdateWithoutEditableDestinationDoesNotStopListening() async throws {
        let suite = "LiveListeningTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.dictationMode = .live
        let recorder = FakeRecorder()
        let controller = DictationController(defaults: defaults, recorder: recorder, stopTailDuration: .zero, captureLiveInsertion: { nil })
        controller.phase = .recording

        await controller.receiveLiveTranscription("First words")
        await controller.receiveLiveTranscription("First words and more speech")

        XCTAssertEqual(controller.phase, .recording, "A refused field update must not end live capture")
        XCTAssertEqual(recorder.stops, 0)
        XCTAssertEqual(controller.liveTranscription, "First words and more speech")
        XCTAssertNotNil(controller.lastError)

        controller.holdShortcutReleased()
        XCTAssertEqual(controller.phase, .recording, "Live mode uses press-to-toggle, not hold-to-talk")
        XCTAssertEqual(recorder.stops, 0)

        controller.holdShortcutPressed()
        XCTAssertEqual(recorder.stops, 1, "The next explicit press stops live capture")
        XCTAssertEqual(controller.phase, .idle)
    }

    func testStopTailKeepsRecorderRunningBrieflyToCaptureFinalWord() async throws {
        XCTAssertGreaterThan(DictationController.defaultStopTailDuration, .zero)
        XCTAssertLessThanOrEqual(AudioRecorder.tapBufferSize, 1024)

        let suite = "StopTailTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.dictationMode = .live

        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.5))
        let stub = StubTranscriber(output: "hello world")
        let router = AutoTranscriber(nano: stub, ultra: stub)
        try await router.prepare()
        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            autoTranscriber: router,
            stopTailDuration: .milliseconds(80),
            captureLiveInsertion: { nil }
        )
        controller.phase = .recording

        controller.holdShortcutPressed()
        // UI transitions immediately to .transcribing while the recorder keeps capturing the tail.
        XCTAssertEqual(controller.phase, .transcribing)
        XCTAssertEqual(recorder.stops, 0)

        // Pressing the shortcut again during the tail must not double-stop.
        controller.holdShortcutPressed()
        XCTAssertEqual(recorder.stops, 0)

        // Simulate final-word samples arriving during the tail window.
        recorder.samplesToReturn.append(contentsOf: Array(repeating: 0.3, count: Int(AudioRecorder.sampleRate * 0.1)))

        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(recorder.stoppedSampleCount, Int(AudioRecorder.sampleRate * 0.6))
        let transcribedCount = await stub.lastSampleCount
        XCTAssertEqual(transcribedCount, Int(AudioRecorder.sampleRate * 0.6))
    }

    private actor StubTranscriber: Transcriber {
        let output: String
        private(set) var lastSampleCount = 0
        init(output: String) { self.output = output }
        func prepare() async throws {}
        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            lastSampleCount = samples.count
            return output
        }
    }

    private final class FakeRecorder: DictationAudioRecording {
        var peak: Float = 0.1
        var stops = 0
        var samplesToReturn: [Float] = []
        var stoppedSampleCount = 0
        var levelPublisher: AnyPublisher<Float, Never> { Just(0).eraseToAnyPublisher() }
        func start(onSamples: (@Sendable ([Float]) -> Void)?) { }
        func stop() -> [Float] {
            stops += 1
            stoppedSampleCount = samplesToReturn.count
            return samplesToReturn
        }
    }

    func testBusyDictationPreservesActiveAndSavedConfiguration() async throws {
        try withController { controller, defaults in
            for phase in [DictationController.Phase.loadingModel, .recording, .transcribing] {
                controller.phase = phase
                controller.mode = .live

                XCTAssertEqual(controller.mode, .standard)
                XCTAssertEqual(defaults.dictationMode, .standard)
                XCTAssertEqual(controller.phase, phase)
                XCTAssertFalse(controller.canEditSettings)
                XCTAssertFalse(controller.canCaptureShortcut)
            }
        }
    }

    func testLiveModeRoundTrips() throws {
        let suite = "LiveSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(defaults.dictationMode, .standard)
        defaults.dictationMode = .live
        let controller = DictationController(defaults: defaults)
        XCTAssertEqual(controller.mode, .live)
    }

    func testRecordingRejectsShortcutResetAndCapture() async throws {
        try withController { controller, defaults in
            let hold = controller.holdShortcut
            let handsFree = controller.handsFreeShortcut
            controller.phase = .recording

            controller.restoreDefaultShortcuts()
            controller.captureShortcut(for: .hold)
            controller.captureShortcut(for: .handsFree)

            XCTAssertEqual(controller.phase, .recording)
            XCTAssertNil(controller.shortcutCaptureTarget)
            XCTAssertEqual(controller.holdShortcut, hold)
            XCTAssertEqual(controller.handsFreeShortcut, handsFree)
            XCTAssertEqual(defaults.holdShortcut, hold)
            XCTAssertEqual(defaults.handsFreeShortcut, handsFree)
        }
    }

    func testCancelCaptureClearsInlineStateWithoutChangingDictation() async throws {
        try withController { controller, defaults in
            let hold = controller.holdShortcut
            let handsFree = controller.handsFreeShortcut
            for phase in [DictationController.Phase.idle, .recording, .transcribing] {
                controller.phase = phase
                controller.shortcutCaptureTarget = .hold
                controller.shortcutError = "Previous capture error"

                controller.cancelShortcutCapture()

                XCTAssertNil(controller.shortcutCaptureTarget)
                XCTAssertNil(controller.shortcutError)
                XCTAssertEqual(controller.phase, phase)
                XCTAssertEqual(defaults.holdShortcut, hold)
                XCTAssertEqual(defaults.handsFreeShortcut, handsFree)
            }
        }
    }

    func testTranscriptionMetadataFormatsSummaryAndPopulatesAfterTranscription() async throws {
        let withLanguage = DictationController.TranscriptionMetadata(
            modelName: "Cohere 2.0 Nano",
            detectedLanguage: .english
        )
        XCTAssertEqual(withLanguage.displaySummary, "Cohere 2.0 Nano · EN")

        let unknownLanguage = DictationController.TranscriptionMetadata(
            modelName: "Parakeet Ultra",
            detectedLanguage: .unknown
        )
        XCTAssertEqual(unknownLanguage.displaySummary, "Parakeet Ultra")

        let suite = "MetadataTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.dictationMode = .live

        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let stub = StubTranscriber(output: "This is a quick English test.")
        let router = AutoTranscriber(nano: stub, ultra: stub)
        try await router.prepare()
        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            autoTranscriber: router,
            stopTailDuration: .zero,
            captureLiveInsertion: { nil }
        )
        controller.phase = .recording
        controller.holdShortcutPressed()

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.lastTranscription, "This is a quick English test.")
        XCTAssertEqual(controller.lastTranscriptionMeta?.modelName, Engine.cohereTranscribe2Nano.shortDisplayName)
        XCTAssertEqual(controller.lastTranscriptionMeta?.detectedLanguage, .english)
    }

    private func withController(_ body: (DictationController, UserDefaults) throws -> Void) throws {
        let suiteName = "DictationControllerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.holdShortcut = KeyboardShortcut(modifierKeyCodes: [59], keyCode: 36)
        defaults.handsFreeShortcut = KeyboardShortcut(modifierKeyCodes: [55, 58], keyCode: 49)

        // Deliberately do not call start(): these guards need no models,
        // microphone capture, permission prompts, or global event tap.
        try body(DictationController(defaults: defaults), defaults)
    }
}
