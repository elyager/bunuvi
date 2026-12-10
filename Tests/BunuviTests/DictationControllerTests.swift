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
        let controller = DictationController(defaults: defaults, recorder: recorder, captureLiveInsertion: { nil })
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

    private final class FakeRecorder: DictationAudioRecording {
        var peak: Float = 0.1
        var stops = 0
        var levelPublisher: AnyPublisher<Float, Never> { Just(0).eraseToAnyPublisher() }
        func start(onSamples: (@Sendable ([Float]) -> Void)?) { }
        func stop() -> [Float] { stops += 1; return [] }
    }

    func testBusyDictationPreservesActiveAndSavedConfiguration() async throws {
        try withController { controller, defaults in
            for phase in [DictationController.Phase.loadingModel, .recording, .transcribing] {
                controller.phase = phase

                controller.engine = .cohereTranscribe2Nano
                controller.liveEngine = .cohereTranscribe2Nano
                controller.language = .en
                controller.mode = .live

                XCTAssertEqual(controller.engine, .parakeetUltra)
                XCTAssertEqual(controller.liveEngine, .native)
                XCTAssertEqual(controller.language, .es)
                XCTAssertEqual(defaults.engine, .parakeetUltra)
                XCTAssertEqual(defaults.liveEngine, .native)
                XCTAssertEqual(defaults.language, .es)
                XCTAssertEqual(controller.mode, .standard)
                XCTAssertEqual(defaults.dictationMode, .standard)
                XCTAssertEqual(controller.phase, phase)
                XCTAssertFalse(controller.canEditSettings)
                XCTAssertFalse(controller.canCaptureShortcut)
            }
        }
    }

    func testLiveModeRoundTripsWithoutChangingSavedBatchModelOrLanguage() throws {
        let suite = "LiveSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.engine = .parakeetUltra
        defaults.language = .es
        XCTAssertEqual(defaults.dictationMode, .standard)
        defaults.dictationMode = .live
        defaults.liveEngine = .cohereTranscribe2Nano
        let controller = DictationController(defaults: defaults)
        XCTAssertEqual(controller.mode, .live)
        XCTAssertEqual(controller.engine, .parakeetUltra)
        XCTAssertEqual(controller.liveEngine, .cohereTranscribe2Nano)
        XCTAssertEqual(controller.language, .es)
        XCTAssertTrue(LiveEngine.cohereTranscribe2Nano.summary(for: .auto).contains("Cohere 2.0 Nano"))
        XCTAssertTrue(LiveEngine.cohereTranscribe2Nano.summary(for: .es).contains("Español"))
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

    private func withController(_ body: (DictationController, UserDefaults) throws -> Void) throws {
        let suiteName = "DictationControllerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.engine = .parakeetUltra
        defaults.language = .es
        defaults.holdShortcut = KeyboardShortcut(modifierKeyCodes: [59], keyCode: 36)
        defaults.handsFreeShortcut = KeyboardShortcut(modifierKeyCodes: [55, 58], keyCode: 49)

        // Deliberately do not call start(): these guards need no models,
        // microphone capture, permission prompts, or global event tap.
        try body(DictationController(defaults: defaults), defaults)
    }
}
