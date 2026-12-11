import SpeechCore
import AppKit
import Combine

/// Glue for the whole dictation loop:
/// configurable shortcut → record → transcribe → insert into frontmost app.
@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable {
        case loadingModel
        case idle
        case recording
        case transcribing
    }

    struct TranscriptionMetadata: Equatable {
        let modelName: String
        let detectedLanguage: DetectedLanguage

        var displaySummary: String {
            if detectedLanguage == .unknown {
                return modelName
            }
            return "\(modelName) · \(detectedLanguage.shortLabel)"
        }
    }

    @Published var phase: Phase = .loadingModel
    @Published var lastTranscription: String = ""
    @Published var lastTranscriptionMeta: TranscriptionMetadata?
    @Published var lastError: String?
    @Published private(set) var modelReady = false
    @Published private var storedEngine: Engine
    @Published private var storedLiveEngine: LiveEngine
    @Published private var storedLanguage: DictationLanguage
    @Published private var storedMode: DictationMode
    @Published private(set) var liveTranscription = ""
    var mode: DictationMode {
        get { storedMode }
        set {
            guard canEditSettings, storedMode != newValue else { return }
            storedMode = newValue
            defaults.dictationMode = newValue
            prepareCurrentEngine()
        }
    }
    var engine: Engine {
        get { storedEngine }
        set {
            let resolved = Engine.resolvedForBunuvi(newValue)
            guard canEditSettings, storedEngine != resolved else { return }
            storedEngine = resolved
            defaults.engine = resolved
            prepareCurrentEngine()
        }
    }
    var liveEngine: LiveEngine {
        get { storedLiveEngine }
        set {
            guard canEditSettings, storedLiveEngine != newValue else { return }
            storedLiveEngine = newValue
            defaults.liveEngine = newValue
            if mode == .live { prepareCurrentEngine() }
        }
    }
    var language: DictationLanguage {
        get { storedLanguage }
        set {
            guard canEditSettings, storedLanguage != newValue else { return }
            storedLanguage = newValue
            defaults.language = newValue
            if mode == .live { prepareCurrentEngine() }
        }
    }
    @Published var holdShortcut: KeyboardShortcut {
        didSet {
            defaults.holdShortcut = holdShortcut
            hotkey.holdShortcut = holdShortcut
        }
    }
    @Published var handsFreeShortcut: KeyboardShortcut {
        didSet {
            defaults.handsFreeShortcut = handsFreeShortcut
            hotkey.handsFreeShortcut = handsFreeShortcut
        }
    }
    @Published var teachWordShortcut: KeyboardShortcut {
        didSet {
            defaults.teachWordShortcut = teachWordShortcut
            hotkey.teachWordShortcut = teachWordShortcut
        }
    }
    @Published var shortcutCaptureTarget: ShortcutTarget?
    @Published var shortcutError: String?
    @Published var accessibilityGranted = Permissions.accessibilityGranted()
    @Published var microphoneGranted = Permissions.microphoneGranted
    let dictionary: CorrectionDictionary
    private let correctionMonitor: CorrectionMonitor

    var canEditSettings: Bool { phase == .idle && shortcutCaptureTarget == nil }
    var canCaptureShortcut: Bool { canEditSettings && accessibilityGranted }

    private let defaults: UserDefaults
    private let hotkey = HotkeyMonitor()
    private let recorder: any DictationAudioRecording
    private let overlay = RecordingOverlay()
    private let sharedCohereNano: any Transcriber
    private let autoTranscriber: AutoTranscriber
    private var activeLiveModelName = Engine.cohereTranscribe2Nano.shortDisplayName
    private var levelSubscription: AnyCancellable?
    private var vocabularySubscription: AnyCancellable?
    private var permissionMonitorTask: Task<Void, Never>?
    private var modelPreparationTask: Task<Void, Never>?
    private var liveTranscriber: LiveStreamingTranscriber?
    private var liveTask: Task<String, Error>?
    private var liveInput: AsyncThrowingStream<[Float], Error>.Continuation?
    private var liveSessionID: UUID?
    private var liveInsertion: LiveTextInsertion?
    private var liveSegments = LiveTranscriptSegments()
    private var liveInsertionGeneration = 0
    private var liveRebindTask: Task<Void, Never>?
    private let captureLiveInsertion: @MainActor () -> LiveTextInsertion?
    private var recordingLimitTask: Task<Void, Never>?
    private var stopTailTask: Task<Void, Never>?
    private var recordingMode: RecordingMode?
    private let stopTailDuration: Duration
    private var hasStarted = false
    private var hotkeyIsRunning = false
    /// Keep capturing briefly after the stop shortcut fires so in-flight mic/HAL
    /// buffers and the tail of the final word aren't clipped.
    nonisolated static let defaultStopTailDuration: Duration = .milliseconds(350)
    private static let minimumSamples = Int(AudioRecorder.sampleRate * 0.3)
    private static let hotkeyUnavailableMessage = "Shortcuts unavailable. Re-enable Bunuvi in Accessibility settings."

    enum ShortcutTarget: Equatable {
        case hold
        case handsFree
        case teachWord

        var displayName: String {
            switch self {
            case .hold: return "Hold to Dictate"
            case .handsFree: return "Hands-Free Dictation"
            case .teachWord: return "Remember Word"
            }
        }
    }
    private enum RecordingMode { case hold, handsFree }

    init(defaults: UserDefaults = .standard, recorder: any DictationAudioRecording = AudioRecorder(),
         autoTranscriber: AutoTranscriber? = nil,
         stopTailDuration: Duration = defaultStopTailDuration,
         captureLiveInsertion: @escaping @MainActor () -> LiveTextInsertion? = { LiveTextInsertion() }) {
        self.defaults = defaults
        self.recorder = recorder
        self.stopTailDuration = stopTailDuration
        let nano = CohereTranscriber(variant: .nano)
        self.sharedCohereNano = nano
        self.autoTranscriber = autoTranscriber ?? AutoTranscriber(nano: nano, ultra: UltraTranscriber())
        self.captureLiveInsertion = captureLiveInsertion
        let dictionary = CorrectionDictionary(defaults: defaults)
        self.dictionary = dictionary
        correctionMonitor = CorrectionMonitor(dictionary: dictionary)
        storedEngine = defaults.engine
        storedLiveEngine = defaults.liveEngine
        storedLanguage = defaults.language
        storedMode = defaults.dictationMode
        holdShortcut = defaults.holdShortcut
        handsFreeShortcut = defaults.handsFreeShortcut
        teachWordShortcut = defaults.teachWordShortcut
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        levelSubscription = recorder.levelPublisher.sink { [weak self] level in
            self?.overlay.update(level: level)
        }
        vocabularySubscription = dictionary.$vocabulary
            .combineLatest(dictionary.$rules)
            .sink { [weak self] _, _ in
                self?.syncVocabularyToEngines()
            }
        hotkey.holdShortcut = holdShortcut
        hotkey.handsFreeShortcut = handsFreeShortcut
        hotkey.teachWordShortcut = teachWordShortcut
        hotkey.onHoldPress = { [weak self] in self?.holdShortcutPressed() }
        hotkey.onHoldRelease = { [weak self] in self?.holdShortcutReleased() }
        hotkey.onHandsFreeToggle = { [weak self] in self?.toggleHandsFree() }
        hotkey.onTeachWord = { [weak self] in self?.teachSelectedWord() }
        hotkey.onShortcutCaptured = { [weak self] shortcut in self?.finishShortcutCapture(shortcut) }
        hotkey.onPaste = { TextInserter.restorePendingClipboardAfterPaste() }
        hotkey.onUserInteraction = { [weak self] in self?.beginLiveInsertionSegment() }
        correctionMonitor.onLearned = { [weak self] word in
            self?.overlay.flash("Saved \"\(word)\"")
        }
        refreshPermissions()
        monitorPermissions()
        Log.app.info("launch: mic=\(self.microphoneGranted, privacy: .public) accessibility=\(self.accessibilityGranted, privacy: .public) mode=\(self.mode.rawValue, privacy: .public) routing=auto")
        prepareCurrentEngine()
    }

    func refreshPermissions() {
        let accessibility = Permissions.accessibilityGranted()
        let microphone = Permissions.microphoneGranted
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        if microphoneGranted != microphone { microphoneGranted = microphone }
        guard hasStarted else { return }

        if !accessibility {
            if shortcutCaptureTarget != nil { cancelShortcutCapture() }
            if hotkeyIsRunning {
                hotkey.stop()
                hotkeyIsRunning = false
            }
        } else if !hotkeyIsRunning {
            hotkeyIsRunning = hotkey.start()
            if hotkeyIsRunning {
                if shortcutError == Self.hotkeyUnavailableMessage { shortcutError = nil }
                Log.app.info("keyboard shortcut monitoring enabled")
            } else if shortcutError == nil {
                shortcutError = Self.hotkeyUnavailableMessage
            }
        }

        // Losing the event tap must not leave a held recording waiting for a
        // key release that can no longer arrive.
        if phase == .recording, !accessibility || !microphone { endRecording(immediate: true) }
    }

    private func monitorPermissions() {
        guard permissionMonitorTask == nil else { return }
        permissionMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard let self else { return }
                self.refreshPermissions()
            }
        }
    }

    func captureShortcut(for target: ShortcutTarget) {
        refreshPermissions()
        guard canCaptureShortcut, hotkeyIsRunning else { return }
        shortcutCaptureTarget = target
        shortcutError = nil
        hotkey.captureNextShortcut()
    }

    func cancelShortcutCapture() {
        shortcutCaptureTarget = nil
        shortcutError = nil
        hotkey.cancelCapture()
    }

    func restoreDefaultShortcuts() {
        guard canEditSettings else { return }
        cancelShortcutCapture()
        holdShortcut = .rightOption
        handsFreeShortcut = .functionSpace
        teachWordShortcut = .controlOptionW
    }

    private func finishShortcutCapture(_ shortcut: KeyboardShortcut?) {
        guard let target = shortcutCaptureTarget else { return }
        shortcutCaptureTarget = nil
        guard let shortcut else { return }
        guard shortcut.isValid else {
            shortcutError = "Shortcuts must include a modifier key."
            return
        }
        guard target == .hold || shortcut.keyCode != nil else {
            shortcutError = "\(target.displayName) needs a modifier and another key."
            return
        }
        let others: [KeyboardShortcut] = switch target {
        case .hold: [handsFreeShortcut, teachWordShortcut]
        case .handsFree: [holdShortcut, teachWordShortcut]
        case .teachWord: [holdShortcut, handsFreeShortcut]
        }
        guard !others.contains(shortcut) else {
            shortcutError = "Shortcuts must be different."
            return
        }
        switch target {
        case .hold: holdShortcut = shortcut
        case .handsFree: handsFreeShortcut = shortcut
        case .teachWord: teachWordShortcut = shortcut
        }
        shortcutError = nil
    }

    /// Reads the highlighted word/phrase from the frontmost app and saves it to My Words.
    func teachSelectedWord() {
        guard phase == .idle, shortcutCaptureTarget == nil else { return }
        Task { @MainActor in
            guard let raw = await TextInserter.readSelectedText() else {
                overlay.flash("Highlight a word first")
                return
            }
            let cleaned = CorrectionDictionary.cleanWord(raw)
            let wordCount = cleaned.split(whereSeparator: \.isWhitespace).count
            guard cleaned.count >= 2 else {
                overlay.flash("Highlight a word first")
                return
            }
            guard cleaned.count <= 60, wordCount <= 4 else {
                overlay.flash("Highlight a word or short phrase")
                return
            }
            if let saved = dictionary.addVocabulary(cleaned) {
                overlay.flash("Saved \"\(saved)\"")
            }
        }
    }

    /// Pre-warm automatic dictation models so hotkey-release → text is pure inference.
    private func prepareCurrentEngine() {
        guard modelPreparationTask == nil, phase == .idle || phase == .loadingModel else { return }
        let selectedMode = mode
        let previousLiveTranscriber = liveTranscriber
        liveTranscriber = nil
        modelReady = false
        lastError = nil
        phase = .loadingModel
        let sharedNano = sharedCohereNano
        let router = autoTranscriber
        modelPreparationTask = Task { [weak self] in
            await previousLiveTranscriber?.cleanup()
            guard let self else { return }
            let failure: String?
            do {
                if selectedMode == .live {
                    let cohereStreaming = LiveStreamingTranscriber(
                        engine: CohereStreamingTranscriber(language: .auto, transcriber: sharedNano))
                    do {
                        try await cohereStreaming.prepare()
                        self.liveTranscriber = cohereStreaming
                        self.activeLiveModelName = Engine.cohereTranscribe2Nano.shortDisplayName
                    } catch {
                        Log.asr.error("Cohere Nano live streaming unavailable, falling back to Nemotron: \(error.localizedDescription, privacy: .public)")
                        let fallback = LiveStreamingTranscriber(engine: NemotronStreamingTranscriber())
                        try await fallback.prepare()
                        self.liveTranscriber = fallback
                        self.activeLiveModelName = "Nemotron 3.5"
                    }
                } else {
                    try await router.prepare()
                }
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            guard self.mode == selectedMode else { return }
            self.modelPreparationTask = nil
            self.modelReady = failure == nil
            self.lastError = failure
            self.phase = .idle
            if failure == nil {
                self.syncVocabularyToEngines()
            }
        }
    }

    private func syncVocabularyToEngines() {
        let terms = dictionary.effectiveVocabulary
        let router = autoTranscriber
        Task {
            await router.updateVocabulary(terms)
        }
    }

    func retryModelPreparation() {
        guard canEditSettings, !modelReady else { return }
        prepareCurrentEngine()
    }

    func holdShortcutPressed() {
        if mode == .live {
            toggleHandsFree()
        } else {
            beginRecording(mode: .hold)
        }
    }

    func holdShortcutReleased() {
        guard mode == .standard, recordingMode == .hold else { return }
        endRecording()
    }

    private func toggleHandsFree() {
        if phase == .recording, recordingMode == .handsFree || mode == .live {
            endRecording()
        } else if phase == .idle {
            beginRecording(mode: .handsFree)
        }
    }

    private func beginRecording(mode: RecordingMode) {
        guard phase == .idle, shortcutCaptureTarget == nil else {
            Log.app.info("hotkey press ignored: phase=\(String(describing: self.phase), privacy: .public)")
            if phase == .loadingModel { overlay.flash("Model still loading…") }
            return
        }
        guard modelReady else {
            overlay.flash("Open Bunuvi to retry loading the model")
            return
        }
        refreshPermissions()
        guard microphoneGranted, accessibilityGranted else {
            Log.app.error("dictation permission missing")
            overlay.flash("Open Bunuvi to enable dictation permissions")
            return
        }
        do {
            correctionMonitor.stop()
            liveTranscription = ""
            if self.mode == .live {
                liveRebindTask?.cancel()
                liveRebindTask = nil
                liveSegments = LiveTranscriptSegments()
                liveInsertionGeneration += 1
                liveInsertion = captureLiveInsertion()
                guard let liveTranscriber else {
                    throw TranscriberError.modelLoadFailed("Live streaming is not prepared")
                }
                let id = UUID()
                liveSessionID = id
                let (audio, input) = AsyncThrowingStream<[Float], Error>.makeStream(
                    bufferingPolicy: .bufferingOldest(32))
                liveInput = input
                liveTask = Task { [weak self] in
                    do {
                        return try await liveTranscriber.transcribe(audio, partial: { [weak self] text in
                            Task { @MainActor [weak self] in
                                guard let self, self.liveSessionID == id, self.phase == .recording else { return }
                                await self.receiveLiveTranscription(text)
                            }
                        })
                    } catch {
                        self?.streamingFailed(error, sessionID: id)
                        throw error
                    }
                }
                try recorder.start { samples in
                    if case .dropped = input.yield(samples) {
                        input.finish(throwing: TranscriberError.inferenceFailed("Streaming could not keep up with microphone audio; stopped rather than dropping samples."))
                    }
                }
            } else {
                try recorder.start(onSamples: nil)
            }
            lastError = nil
            recordingMode = mode
            phase = .recording
            overlay.show(phase: .recording, live: self.mode == .live)
            recordingLimitTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                self?.endRecording(immediate: true)
            }
        } catch {
            Log.app.error("recorder start failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            discardLiveRecording(message: "Cannot start: \(error.localizedDescription)")
        }
    }

    /// Commit words already recognized, then let the native key/click finish
    /// moving the cursor before binding another insertion range.
    func beginLiveInsertionSegment() {
        guard mode == .live, phase == .recording || phase == .transcribing else { return }
        liveInsertionGeneration += 1
        let generation = liveInsertionGeneration
        let previous = liveInsertion
        previous?.cancel()
        liveInsertion = nil
        liveSegments.beginSegment()
        liveRebindTask?.cancel()
        liveRebindTask = Task { [weak self] in
            await previous?.waitForPendingUpdate()
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, !Task.isCancelled, self.liveInsertionGeneration == generation,
                  self.phase == .recording || self.phase == .transcribing else { return }
            self.liveInsertion = self.captureLiveInsertion()
            self.liveRebindTask = nil
        }
    }

    func receiveLiveTranscription(_ text: String) async {
        guard phase == .recording, mode == .live,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        liveTranscription = text
        _ = await deliverLiveTranscription(text)
    }

    private func deliverLiveTranscription(_ text: String) async -> Bool {
        if let insertion = liveInsertion, !insertion.hasSameFocus {
            beginLiveInsertionSegment()
        }
        let segmentText = liveSegments.receive(text)
        // Speech recognized while typing or while no input is focused becomes
        // committed, rather than being dumped into a field when focus returns.
        if liveRebindTask != nil {
            liveSegments.beginSegment()
            return segmentText.isEmpty
        }
        if liveInsertion == nil { liveInsertion = captureLiveInsertion() }
        guard let insertion = liveInsertion else {
            liveSegments.beginSegment()
            lastError = "Waiting for a text field. Still listening."
            return false
        }
        guard !segmentText.isEmpty else { return true }
        let generation = liveInsertionGeneration
        let delivered = await insertion.update(segmentText)
        guard liveInsertionGeneration == generation else { return false }
        if delivered {
            lastError = nil
        } else {
            // A stale range ends only this insertion segment, never the recording.
            beginLiveInsertionSegment()
            lastError = "Waiting for the cursor. Still listening."
        }
        return delivered
    }

    private func endRecording(immediate: Bool = false) {
        guard phase == .recording else { return }
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        recordingMode = nil
        phase = .transcribing
        overlay.show(phase: .transcribing)

        if immediate || stopTailDuration <= .zero {
            finalizeStoppedRecording()
            return
        }

        let tail = stopTailDuration
        stopTailTask?.cancel()
        stopTailTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: tail)
            guard let self else { return }
            self.stopTailTask = nil
            self.finalizeStoppedRecording()
        }
    }

    private func finalizeStoppedRecording() {
        let samples = recorder.stop()
        let peak = recorder.peak
        guard samples.count >= Self.minimumSamples else {
            Log.app.info("discarding: only \(samples.count, privacy: .public) samples")
            discardLiveRecording()
            return
        }
        guard peak > 0.005 else {
            Log.app.error("captured silence (peak \(peak, privacy: .public)) — mic delivering no signal")
            discardLiveRecording(message: "Heard nothing — check mic input device")
            return
        }
        liveInput?.finish()
        liveInput = nil
        let streamingTask = liveTask
        liveTask = nil

        let router = autoTranscriber
        let liveModelName = activeLiveModelName
        Task {
            do {
                let start = ContinuousClock.now
                let rawText: String
                let usedModelName: String
                let detectedLanguage: DetectedLanguage
                if let streamingTask {
                    rawText = try await streamingTask.value
                    usedModelName = liveModelName
                    detectedLanguage = LanguageDetector.detect(in: rawText)
                } else {
                    let outcome = try await router.transcribeAuto(samples)
                    rawText = outcome.text
                    usedModelName = outcome.engine.shortDisplayName
                    detectedLanguage = outcome.detectedLanguage
                }
                liveSessionID = nil
                let text = dictionary.apply(to: rawText)
                Log.asr.info("transcribed \(text.count, privacy: .public) chars via \(usedModelName, privacy: .public) (\(detectedLanguage.shortLabel, privacy: .public)) in \(String(describing: ContinuousClock.now - start), privacy: .public)")
                guard !text.isEmpty else {
                    phase = .idle
                    liveRebindTask?.cancel()
                    liveRebindTask = nil
                    liveInsertionGeneration += 1
                    liveInsertion?.cancel()
                    liveInsertion = nil
                    overlay.flash("No speech recognized")
                    return
                }
                lastTranscription = text
                lastTranscriptionMeta = TranscriptionMetadata(modelName: usedModelName, detectedLanguage: detectedLanguage)
                lastError = nil
                if streamingTask != nil {
                    await liveRebindTask?.value
                    let delivered = await deliverLiveTranscription(text)
                    let insertion = liveInsertion
                    let segmentText = liveSegments.currentText
                    liveRebindTask?.cancel()
                    liveRebindTask = nil
                    liveInsertion = nil
                    if delivered {
                        overlay.hide()
                        if !segmentText.isEmpty {
                            correctionMonitor.watch(segmentText, destination: insertion?.destination)
                        }
                    } else {
                        lastError = "Some live text could not be inserted. Copy the final text from Bunuvi."
                        overlay.flash("Final text is in Bunuvi")
                    }
                    phase = .idle
                    return
                }
                phase = .idle
                let correctionDestination = CorrectionMonitor.Destination.capture()
                if Permissions.accessibilityGranted() {
                    if TextInserter.insert(text) {
                        Log.app.info("inserting via synthetic paste")
                        overlay.hide()
                    } else {
                        Log.app.info("no editable element focused — copied to clipboard instead")
                        overlay.flash("Copied — no text field focused")
                    }
                } else {
                    // Can't synthesize ⌘V without Accessibility — leave the
                    // text on the clipboard instead.
                    Log.app.error("accessibility not granted — copied to clipboard instead")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    accessibilityGranted = false
                    overlay.flash("Copied — enable Accessibility to insert text")
                }
                correctionMonitor.watch(text, destination: correctionDestination)
            } catch {
                liveSessionID = nil
                liveRebindTask?.cancel()
                liveRebindTask = nil
                liveInsertionGeneration += 1
                liveInsertion?.cancel()
                liveInsertion = nil
                Log.asr.error("transcription failed: \(error.localizedDescription, privacy: .public)")
                lastError = error.localizedDescription
                phase = .idle
                overlay.flash("Error: \(error.localizedDescription)")
            }
        }
    }

    private func discardLiveRecording(message: String? = nil) {
        let task = liveTask
        liveSessionID = nil
        liveRebindTask?.cancel()
        liveRebindTask = nil
        liveInsertionGeneration += 1
        liveInsertion?.cancel()
        liveInsertion = nil
        liveTask = nil
        liveInput?.finish(throwing: CancellationError())
        liveInput = nil
        task?.cancel()
        phase = task == nil ? .idle : .transcribing
        if let message { overlay.flash(message) } else { overlay.hide() }
        if let task {
            Task {
                _ = try? await task.value
                phase = .idle
            }
        }
    }

    private func streamingFailed(_ error: Error, sessionID: UUID) {
        guard liveSessionID == sessionID, phase == .recording else { return }
        _ = recorder.stop()
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        recordingMode = nil
        liveInput?.finish(throwing: error)
        liveInput = nil
        liveTask = nil
        liveSessionID = nil
        liveRebindTask?.cancel()
        liveRebindTask = nil
        liveInsertionGeneration += 1
        liveInsertion?.cancel()
        liveInsertion = nil
        if !liveTranscription.isEmpty {
            lastTranscription = liveTranscription
            lastTranscriptionMeta = TranscriptionMetadata(
                modelName: activeLiveModelName,
                detectedLanguage: LanguageDetector.detect(in: liveTranscription)
            )
        }
        phase = .idle
        lastError = error.localizedDescription
        overlay.flash("Streaming error: \(error.localizedDescription)")
    }
}
