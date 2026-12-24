@testable import SpeechCore
import XCTest
import Combine
@testable import Bunuvi

@MainActor
final class DictationControllerTests: XCTestCase {
    // MARK: - Helpers

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "DictationControllerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (defaults, suite)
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

    private final class TestHarness {
        var accessibilityGranted = true
        var microphoneGranted = true
        var insertedTexts: [String] = []
        var copiedTexts: [String] = []
        var insertShouldSucceed = true
        var selectedText: String?

        var bridge: DictationController.SystemBridge {
            var b = DictationController.SystemBridge()
            b.accessibilityGranted = { [unowned self] in self.accessibilityGranted }
            b.microphoneGranted = { [unowned self] in self.microphoneGranted }
            b.insertText = { [unowned self] text in
                self.insertedTexts.append(text)
                return self.insertShouldSucceed
            }
            b.copyToClipboard = { [unowned self] text in
                self.copiedTexts.append(text)
            }
            b.readSelectedText = { [unowned self] in self.selectedText }
            b.captureCorrectionDestination = { nil }
            b.liveRebindDelay = .zero
            return b
        }
    }

    private actor StubTranscriber: Transcriber {
        let output: String
        let shouldFailPrepare: Bool
        let shouldFailTranscribe: Bool
        private(set) var lastSampleCount = 0
        private(set) var transcribeCount = 0
        private(set) var lastVocabulary: [String] = []

        init(output: String = "", shouldFailPrepare: Bool = false, shouldFailTranscribe: Bool = false) {
            self.output = output
            self.shouldFailPrepare = shouldFailPrepare
            self.shouldFailTranscribe = shouldFailTranscribe
        }

        func prepare() async throws {
            if shouldFailPrepare { throw TranscriberError.modelLoadFailed("stub prepare error") }
        }

        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            transcribeCount += 1
            lastSampleCount = samples.count
            if shouldFailTranscribe { throw TranscriberError.inferenceFailed("stub inference error") }
            return output
        }

        func updateVocabulary(_ terms: [String]) async {
            lastVocabulary = terms
        }
    }

    private final class FakeRecorder: DictationAudioRecording {
        var peak: Float = 0.2
        var starts = 0
        var stops = 0
        var lastStartOptions: AudioCaptureOptions?
        var samplesToReturn: [Float] = []
        var stoppedSampleCount = 0
        var startError: Error?
        var onSamplesCallback: (@Sendable ([Float]) -> Void)?
        let levelSubject = PassthroughSubject<Float, Never>()
        var levelPublisher: AnyPublisher<Float, Never> { levelSubject.eraseToAnyPublisher() }

        func start(onSamples: (@Sendable ([Float]) -> Void)?) throws {
            try start(options: .batch, onSamples: onSamples)
        }

        func start(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) throws {
            if let startError { throw startError }
            starts += 1
            lastStartOptions = options
            onSamplesCallback = onSamples
        }

        func stop() -> [Float] {
            stops += 1
            onSamplesCallback = nil
            stoppedSampleCount = samplesToReturn.count
            return samplesToReturn
        }
    }

    @MainActor
    private final class FakeLiveInsertion: LiveInsertionSession {
        var destination: CorrectionMonitor.Destination?
        var hasSameFocus = true
        var shouldSucceed = true
        private(set) var updates: [String] = []
        private(set) var commits: [String] = []
        private(set) var cancelled = false

        func update(_ text: String) async -> Bool {
            updates.append(text)
            return shouldSucceed
        }

        func commit(_ text: String) async -> Bool {
            commits.append(text)
            updates.append(text)
            return shouldSucceed
        }

        func cancel() { cancelled = true }
        func waitForPendingUpdate() async {}
    }

    private actor FakeStreamingEngine: StreamingTranscriber {
        let shouldFailPrepare: Bool
        let appendError: Error?
        let finishOutput: String
        private var partial: (@Sendable (String) -> Void)?
        private(set) var prepares = 0
        private(set) var appendedSamples = 0
        private(set) var cleanups = 0

        init(shouldFailPrepare: Bool = false, appendError: Error? = nil, finishOutput: String = "final live text") {
            self.shouldFailPrepare = shouldFailPrepare
            self.appendError = appendError
            self.finishOutput = finishOutput
        }

        func prepare(partial: @escaping @Sendable (String) -> Void,
                     utterance: @escaping @Sendable (String) -> Void) async throws {
            prepares += 1
            if shouldFailPrepare { throw TranscriberError.modelLoadFailed("stream prepare failed") }
            self.partial = partial
        }

        func append(_ samples: [Float]) async throws {
            if let appendError { throw appendError }
            appendedSamples += samples.count
            partial?("partial \(appendedSamples)")
        }

        func finish() async throws -> String { finishOutput }
        func cleanup() async { cleanups += 1; partial = nil }
    }

    // MARK: - Standard Mode End-to-End

    func testStandardHoldDictationAppliesDictionaryInsertsTextAndPopulatesMetadata() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let stub = StubTranscriber(output: "Please open jager notes today.")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        controller.dictionary.learn(original: "Please open jager today", corrected: "Please open Yager today")

        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.holdShortcutPressed()
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(recorder.starts, 1)

        controller.holdShortcutReleased()
        try await waitUntil { controller.phase == .idle && !controller.lastTranscription.isEmpty }

        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(controller.lastTranscription, "Please open Yager notes today.")
        XCTAssertEqual(harness.insertedTexts, ["Please open Yager notes today."])
        XCTAssertTrue(harness.copiedTexts.isEmpty)
        XCTAssertEqual(controller.lastTranscriptionMeta?.detectedLanguage, .english)
        XCTAssertEqual(controller.lastTranscriptionMeta?.displaySummary, "EN")
        XCTAssertNil(DictationController.TranscriptionMetadata(detectedLanguage: .unknown).displaySummary)
    }

    func testStandardModeDiscardsShortClipsAndSilenceWithoutCallingTranscriber() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        let stub = StubTranscriber(output: "should not run")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        // 1. Short clip (< 0.3s)
        recorder.samplesToReturn = Array(repeating: 0.2, count: Int(AudioRecorder.sampleRate * 0.1))
        recorder.peak = 0.2
        controller.holdShortcutPressed()
        controller.holdShortcutReleased()
        XCTAssertEqual(controller.phase, .idle)

        // 2. Silence (peak <= 0.005)
        recorder.samplesToReturn = Array(repeating: 0.001, count: Int(AudioRecorder.sampleRate * 0.6))
        recorder.peak = 0.001
        controller.holdShortcutPressed()
        controller.holdShortcutReleased()
        XCTAssertEqual(controller.phase, .idle)

        let calls = await stub.transcribeCount
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(harness.insertedTexts.isEmpty)
    }

    func testStandardModeHandlesAccessibilityLostDuringBatchDeliveryAndInferenceError() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let stub = StubTranscriber(output: "Copied safely to clipboard.")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.holdShortcutPressed()
        // Accessibility revoked before delivery -> copies via bridge instead of inserting.
        harness.accessibilityGranted = false
        controller.holdShortcutReleased()
        try await waitUntil { controller.phase == .idle && !harness.copiedTexts.isEmpty }

        XCTAssertEqual(harness.copiedTexts, ["Copied safely to clipboard."])
        XCTAssertTrue(harness.insertedTexts.isEmpty)
        XCTAssertFalse(controller.accessibilityGranted)

        // Transcription failure recovers to .idle and sets lastError.
        harness.accessibilityGranted = true
        let failingStub = StubTranscriber(shouldFailTranscribe: true)
        let failingRouter = AutoTranscriber(nano: failingStub, ultra: failingStub)
        let failingController = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: failingStub,
            autoTranscriber: failingRouter,
            stopTailDuration: .zero,
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        failingController.prepareCurrentEngine()
        try await waitUntil { failingController.modelReady && failingController.phase == .idle }

        failingController.holdShortcutPressed()
        failingController.holdShortcutReleased()
        try await waitUntil { failingController.phase == .idle && failingController.lastError != nil }
        XCTAssertNotNil(failingController.lastError)
    }

    func testStopTailKeepsRecorderRunningBrieflyToCaptureFinalWord() async throws {
        XCTAssertGreaterThan(DictationController.defaultStopTailDuration, .zero)
        XCTAssertLessThanOrEqual(AudioRecorder.tapBufferSize, 1024)

        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.5))
        let stub = StubTranscriber(output: "hello world")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .milliseconds(60),
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.holdShortcutPressed()
        controller.holdShortcutReleased()

        // UI transitions immediately to .transcribing while the recorder keeps capturing the tail.
        XCTAssertEqual(controller.phase, .transcribing)
        XCTAssertEqual(recorder.stops, 0)

        // Extra release or toggle during tail must not double-stop.
        controller.holdShortcutReleased()
        XCTAssertEqual(recorder.stops, 0)

        // Simulate final-word samples arriving during the tail window.
        recorder.samplesToReturn.append(contentsOf: Array(repeating: 0.3, count: Int(AudioRecorder.sampleRate * 0.1)))

        try await waitUntil { controller.phase == .idle && controller.lastTranscription == "hello world" }
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(recorder.stoppedSampleCount, Int(AudioRecorder.sampleRate * 0.6))
        let transcribedCount = await stub.lastSampleCount
        XCTAssertEqual(transcribedCount, Int(AudioRecorder.sampleRate * 0.6))
    }

    // MARK: - Live Mode End-to-End

    func testLiveModeFallsBackToNemotronDeliversPartialsAndCompletesCleanly() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.dictationMode = .live
        let harness = TestHarness()
        let primaryEngine = FakeStreamingEngine(shouldFailPrepare: true)
        let fallbackEngine = FakeStreamingEngine(finishOutput: "Hello live world, this is a streaming test.")
        var bridge = harness.bridge
        bridge.makePrimaryLiveEngine = { _, _ in primaryEngine }
        bridge.makeFallbackLiveEngine = { _ in fallbackEngine }

        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let insertion = FakeLiveInsertion()

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            stopTailDuration: .zero,
            system: bridge,
            captureLiveInsertion: { insertion }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        // Live mode starts on press and ignores release (press-to-toggle).
        controller.holdShortcutPressed()
        XCTAssertEqual(controller.phase, .recording)
        controller.holdShortcutReleased()
        XCTAssertEqual(controller.phase, .recording)

        // Feed audio samples -> triggers partial delivery into FakeLiveInsertion.
        recorder.onSamplesCallback?(Array(repeating: 0.2, count: 1600))
        try await waitUntil { !insertion.updates.isEmpty }
        XCTAssertEqual(insertion.updates.first, "partial 1600")
        XCTAssertNil(controller.lastError)

        // Next press stops live capture and delivers the final transcript.
        controller.holdShortcutPressed()
        try await waitUntil { controller.phase == .idle && controller.lastTranscription == "Hello live world, this is a streaming test." }

        let fallbackPrepares = await fallbackEngine.prepares
        XCTAssertEqual(fallbackPrepares, 1)
        XCTAssertEqual(controller.lastTranscriptionMeta?.detectedLanguage, .english)
        XCTAssertEqual(controller.lastTranscriptionMeta?.displaySummary, "EN")
        XCTAssertEqual(insertion.updates.last, "Hello live world, this is a streaming test.")
    }

    func testLiveModeWithoutEditableDestinationKeepsListeningAndStreamingErrorPreservesPartial() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.dictationMode = .live
        let harness = TestHarness()
        let failingStream = FakeStreamingEngine(appendError: TranscriberError.inferenceFailed("stream dropped"))
        var bridge = harness.bridge
        bridge.makePrimaryLiveEngine = { _, _ in failingStream }

        let recorder = FakeRecorder()
        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            stopTailDuration: .zero,
            system: bridge,
            captureLiveInsertion: { nil }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.holdShortcutPressed()
        XCTAssertEqual(controller.phase, .recording)

        // Refused live field update sets lastError but keeps listening.
        await controller.receiveLiveTranscription("First partial words")
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(controller.liveTranscription, "First partial words")
        XCTAssertNotNil(controller.lastError)

        // Streaming engine error stops recorder, preserves partial text as lastTranscription, and returns to .idle.
        recorder.onSamplesCallback?(Array(repeating: 0.2, count: 1600))
        try await waitUntil { controller.phase == .idle }

        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(controller.lastTranscription, "First partial words")
        XCTAssertTrue(controller.lastError?.contains("stream dropped") == true)
    }

    func testSilenceAutoStopEndsHandsFreeRecordingAfterInactivity() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.5))
        let stub = StubTranscriber(output: "still speaking")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            silenceTimeout: .milliseconds(120),
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.toggleHandsFree()
        XCTAssertEqual(controller.phase, .recording)

        // Speech activity resets the silence timer.
        try await Task.sleep(for: .milliseconds(60))
        recorder.levelSubject.send(0.2)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(controller.phase, .recording, "Speech activity must reset the silence timer")
        XCTAssertEqual(recorder.stops, 0)

        // Quiet levels do not reset the timer, so it auto-stops after silenceTimeout.
        recorder.levelSubject.send(0.01)
        try await waitUntil { recorder.stops == 1 && controller.phase == .idle }
        XCTAssertEqual(controller.lastTranscription, "still speaking")
    }

    // MARK: - Shortcuts, Settings Guards, and Teach Word

    func testShortcutCaptureValidationRejectsInvalidModifierOnlyAndDuplicateShortcuts() throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let controller = DictationController(defaults: defaults, system: harness.bridge)
        controller.phase = .idle

        // 1. Missing modifier rejected.
        controller.shortcutCaptureTarget = .hold
        controller.finishShortcutCapture(KeyboardShortcut(modifierKeyCodes: [], keyCode: 49))
        XCTAssertEqual(controller.shortcutError, "Shortcuts must include a modifier key.")
        XCTAssertEqual(controller.holdShortcut, .rightOption)

        // 2. Modifier-only rejected for hands-free and teach-word, allowed for hold.
        controller.shortcutCaptureTarget = .handsFree
        controller.finishShortcutCapture(KeyboardShortcut(modifierKeyCodes: [59], keyCode: nil))
        XCTAssertEqual(controller.shortcutError, "Hands-Free Dictation needs a modifier and another key.")

        controller.shortcutCaptureTarget = .teachWord
        controller.finishShortcutCapture(KeyboardShortcut(modifierKeyCodes: [59], keyCode: nil))
        XCTAssertEqual(controller.shortcutError, "Remember Word needs a modifier and another key.")

        // 3. Duplicate shortcut rejected.
        controller.shortcutCaptureTarget = .hold
        controller.finishShortcutCapture(.functionSpace)
        XCTAssertEqual(controller.shortcutError, "Shortcuts must be different.")

        // 4. Valid unique shortcut saved and persisted.
        let custom = KeyboardShortcut(modifierKeyCodes: [59], keyCode: 36)
        controller.shortcutCaptureTarget = .hold
        controller.finishShortcutCapture(custom)
        XCTAssertNil(controller.shortcutError)
        XCTAssertEqual(controller.holdShortcut, custom)
        XCTAssertEqual(defaults.holdShortcut, custom)
    }

    func testTeachSelectedWordEnforcesLengthAndWordCountGuards() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let controller = DictationController(defaults: defaults, system: harness.bridge)
        controller.phase = .idle

        // Empty / too short / too many words -> ignored.
        for invalid in [nil, "a", "one two three four five", String(repeating: "x", count: 61)] as [String?] {
            harness.selectedText = invalid
            controller.teachSelectedWord()
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(controller.dictionary.vocabulary.isEmpty, "Should reject: \(String(describing: invalid))")
        }

        // Valid word with surrounding punctuation is cleaned and saved.
        harness.selectedText = "  \"Bunuvi!\" "
        controller.teachSelectedWord()
        try await waitUntil { controller.dictionary.vocabulary == ["Bunuvi"] }
        XCTAssertEqual(controller.dictionary.vocabulary, ["Bunuvi"])
    }

    func testBusyPhasesBlockModeChangesAndShortcutEdits() throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let controller = DictationController(defaults: defaults, system: harness.bridge)
        let hold = controller.holdShortcut
        let handsFree = controller.handsFreeShortcut

        for phase in [DictationController.Phase.loadingModel, .recording, .transcribing] {
            controller.phase = phase
            controller.mode = .live
            controller.restoreDefaultShortcuts()
            controller.captureShortcut(for: .hold)

            XCTAssertEqual(controller.mode, .standard)
            XCTAssertEqual(defaults.dictationMode, .standard)
            XCTAssertNil(controller.shortcutCaptureTarget)
            XCTAssertEqual(controller.holdShortcut, hold)
            XCTAssertEqual(controller.handsFreeShortcut, handsFree)
            XCTAssertFalse(controller.canEditSettings)
            XCTAssertFalse(controller.canCaptureShortcut)
        }
    }

    func testResetToStandardModeCancelsLivePreparationAndLoadsStandardRouter() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.dictationMode = .live
        let harness = TestHarness()
        let stub = StubTranscriber(output: "standard ok")
        let router = AutoTranscriber(nano: stub, ultra: stub)
        var bridge = harness.bridge
        bridge.makePrimaryLiveEngine = { _, _ in FakeStreamingEngine(shouldFailPrepare: true) }
        bridge.makeFallbackLiveEngine = { _ in FakeStreamingEngine(shouldFailPrepare: true) }

        let controller = DictationController(
            defaults: defaults,
            sharedCohereNano: stub,
            autoTranscriber: router,
            system: bridge
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.phase == .idle && !controller.modelReady }

        controller.resetToStandardMode()
        XCTAssertEqual(controller.mode, .standard)
        XCTAssertEqual(defaults.dictationMode, .standard)
        try await waitUntil { controller.modelReady && controller.phase == .idle }
    }

    func testOverlayElapsedTimeFormatting() {
        XCTAssertEqual(OverlayView.formatElapsed(0), "0:00")
        XCTAssertEqual(OverlayView.formatElapsed(9), "0:09")
        XCTAssertEqual(OverlayView.formatElapsed(65), "1:05")
        XCTAssertEqual(OverlayView.formatElapsed(3600), "60:00")
    }

    func testLiveModeUsesUncappedStreamOnlyRecorderAndFreezesCommittedPrefix() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.dictationMode = .live
        let harness = TestHarness()
        var bridge = harness.bridge
        bridge.makePrimaryLiveEngine = { _, _ in FakeStreamingEngine(finishOutput: "Hello world. Second part.") }

        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let insertion = FakeLiveInsertion()

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            stopTailDuration: .zero,
            system: bridge,
            captureLiveInsertion: { insertion }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.holdShortcutPressed()
        XCTAssertEqual(recorder.lastStartOptions, .liveStream)

        // Commit first utterance -> freezes in insertion and advances segment boundary.
        await controller.receiveLiveTranscription("Hello world.", commit: true)
        XCTAssertEqual(insertion.commits, ["Hello world."])

        // Next partial in same field delivers only the new tail with leading space.
        await controller.receiveLiveTranscription("Hello world. Second part.", commit: false)
        XCTAssertEqual(insertion.updates.last, " Second part.")

        controller.holdShortcutPressed()
        try await waitUntil { controller.phase == .idle }
    }

    func testSilenceTimeoutOptionPersistsAndOffDisablesAutoStop() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        let stub = StubTranscriber(output: "still listening")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        XCTAssertEqual(controller.silenceTimeoutOption, .oneMinute)
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.silenceTimeoutOption = .off
        XCTAssertEqual(defaults.silenceTimeout, .off)

        controller.toggleHandsFree()
        XCTAssertEqual(controller.phase, .recording)
        // Busy phase blocks changing silence timeout.
        controller.silenceTimeoutOption = .thirtySeconds
        XCTAssertEqual(controller.silenceTimeoutOption, .off)

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(recorder.stops, 0)
        controller.toggleHandsFree()
    }

    func testLiveModeSilenceTimeoutResetsOnTranscriptProgressAndIgnoresAmbientNoise() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.dictationMode = .live
        let harness = TestHarness()
        var bridge = harness.bridge
        bridge.makePrimaryLiveEngine = { _, _ in FakeStreamingEngine(finishOutput: "live speech") }

        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let insertion = FakeLiveInsertion()

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            stopTailDuration: .zero,
            silenceTimeout: .milliseconds(120),
            system: bridge,
            captureLiveInsertion: { insertion }
        )
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.holdShortcutPressed()
        XCTAssertEqual(controller.phase, .recording)

        // New live transcript words reset the inactivity timer.
        try await Task.sleep(for: .milliseconds(60))
        await controller.receiveLiveTranscription("still talking")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(controller.phase, .recording)

        // Loud ambient mic levels WITHOUT new transcript words do NOT reset Live inactivity timeout.
        recorder.levelSubject.send(0.5)
        try await waitUntil { recorder.stops == 1 && controller.phase == .idle }
    }

    func testVoiceIsolationSettingPersistsAndFlowsToRecorderOptions() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        let stub = StubTranscriber(output: "isolated speech")
        let router = AutoTranscriber(nano: stub, ultra: stub)

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: harness.bridge,
            captureLiveInsertion: { nil }
        )
        XCTAssertFalse(controller.voiceIsolationEnabled)
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        controller.voiceIsolationEnabled = true
        XCTAssertTrue(defaults.voiceIsolationEnabled)

        controller.holdShortcutPressed()
        XCTAssertEqual(recorder.lastStartOptions?.voiceIsolation, true)
        controller.holdShortcutReleased()
    }

    func testLanguageSettingPersistsAndForwardsToBatchAndLiveEngines() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let stub = StubTranscriber(output: "Merci beaucoup.")
        let router = AutoTranscriber(nano: stub, ultra: stub)
        var capturedLiveLanguages: [DictationLanguage] = []
        var bridge = harness.bridge
        bridge.makePrimaryLiveEngine = { _, lang in
            capturedLiveLanguages.append(lang)
            return FakeStreamingEngine(finishOutput: "Bonjour")
        }

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: bridge,
            captureLiveInsertion: { nil }
        )
        XCTAssertEqual(controller.language, .auto)
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }
        XCTAssertFalse(controller.usingEuropeanOnlyFallback)

        controller.language = .fr
        XCTAssertEqual(defaults.dictationLanguage, .fr)

        controller.holdShortcutPressed()
        controller.holdShortcutReleased()
        try await waitUntil { controller.phase == .idle && controller.lastTranscription == "Merci beaucoup." }
        XCTAssertEqual(controller.lastTranscriptionMeta?.detectedLanguage, .single(.fr))
        XCTAssertEqual(controller.lastTranscriptionMeta?.displaySummary, "FR")

        // Switching to live mode and changing language re-prepares live engine with the new language.
        controller.mode = .live
        try await waitUntil { controller.modelReady && controller.phase == .idle }
        XCTAssertEqual(capturedLiveLanguages, [.fr])

        controller.language = .ja
        try await waitUntil { controller.modelReady && controller.phase == .idle }
        XCTAssertEqual(capturedLiveLanguages, [.fr, .ja])
    }

    func testAICompactModePersistsAndCompressesBatchTranscriptsWhenEnabled() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let stub = StubTranscriber(output: "Yeah, let's run the apples to apples comparison for Bonobi.")
        let router = AutoTranscriber(nano: stub, ultra: stub)
        var bridge = harness.bridge
        bridge.compressForAI = { _ in "run apples to apples comparison Bonobi." }

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: bridge
        )
        XCTAssertFalse(controller.aiCompactEnabled)
        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        // Default off: inserts raw transcript unchanged
        controller.holdShortcutPressed()
        controller.holdShortcutReleased()
        try await waitUntil { controller.phase == .idle && harness.insertedTexts.count == 1 }
        XCTAssertEqual(harness.insertedTexts.last, "Yeah, let's run the apples to apples comparison for Bonobi.")

        // Toggle on: persists in defaults and compresses batch dictation before insertion
        controller.aiCompactEnabled = true
        XCTAssertTrue(defaults.aiCompactEnabled)

        controller.holdShortcutPressed()
        controller.holdShortcutReleased()
        try await waitUntil { controller.phase == .idle && harness.insertedTexts.count == 2 }
        XCTAssertEqual(harness.insertedTexts.last, "run apples to apples comparison Bonobi.")
        XCTAssertEqual(controller.lastTranscription, "run apples to apples comparison Bonobi.")
    }

    func testAICompactShortcutDefaultsToControlOptionCommandSpaceAndCompactsEvenWhenToggleOff() async throws {
        let (defaults, _) = try makeDefaults()
        let harness = TestHarness()
        let recorder = FakeRecorder()
        recorder.samplesToReturn = Array(repeating: 0.25, count: Int(AudioRecorder.sampleRate * 0.6))
        let stub = StubTranscriber(output: "Basically, I want to change the UI to be blue.")
        let router = AutoTranscriber(nano: stub, ultra: stub)
        var bridge = harness.bridge
        bridge.compressForAI = { _ in "change UI blue." }

        let controller = DictationController(
            defaults: defaults,
            recorder: recorder,
            sharedCohereNano: stub,
            autoTranscriber: router,
            stopTailDuration: .zero,
            system: bridge
        )
        XCTAssertEqual(controller.aiCompactShortcut, .controlOptionCommandSpace)
        XCTAssertEqual(controller.aiCompactShortcut.displayName, "Control+Option+Command+Space")
        XCTAssertFalse(controller.aiCompactEnabled)

        controller.prepareCurrentEngine()
        try await waitUntil { controller.modelReady && controller.phase == .idle }

        // Dedicated AI compact shortcut compacts this dictation even while the toggle is off
        controller.toggleAICompactDictation()
        controller.toggleAICompactDictation()
        try await waitUntil { controller.phase == .idle && harness.insertedTexts.count == 1 }
        XCTAssertEqual(harness.insertedTexts.last, "change UI blue.")

        // Next regular dictation still stays uncompacted while toggle is off
        controller.holdShortcutPressed()
        controller.holdShortcutReleased()
        try await waitUntil { controller.phase == .idle && harness.insertedTexts.count == 2 }
        XCTAssertEqual(harness.insertedTexts.last, "Basically, I want to change the UI to be blue.")
    }
}
