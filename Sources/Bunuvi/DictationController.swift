import AppKit
import Combine
import SpeechCore

/// Coordinates global shortcuts, audio capture, transcription, and text insertion.
@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable { case loadingModel, idle, recording, transcribing }

    struct TranscriptionMetadata: Equatable {
        let detectedLanguage: DetectedLanguage
        var displaySummary: String? {
            detectedLanguage == .unknown ? nil : detectedLanguage.shortLabel
        }
    }

    enum ShortcutTarget: Equatable {
        case hold, handsFree, aiCompact, teachWord
        var displayName: String {
            switch self {
            case .hold: "Hold to Dictate"
            case .handsFree: "Hands-Free Dictation"
            case .aiCompact: "AI Compact Dictation"
            case .teachWord: "Remember Word"
            }
        }
    }

    struct SystemBridge {
        var accessibilityGranted: () -> Bool = { Permissions.accessibilityGranted() }
        var microphoneGranted: () -> Bool = { Permissions.microphoneGranted }
        var insertText: (String) -> Bool = { TextInserter.insert($0) }
        var copyToClipboard: (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        var readSelectedText: @MainActor () async -> String? = { await TextInserter.readSelectedText() }
        var captureCorrectionDestination: () -> CorrectionMonitor.Destination? = { CorrectionMonitor.Destination.capture() }
        var makePrimaryLiveEngine: (any Transcriber, DictationLanguage) -> any StreamingTranscriber = {
            CohereStreamingTranscriber(language: $1, transcriber: $0, vad: SileroVoiceActivityDetector())
        }
        var makeFallbackLiveEngine: (DictationLanguage) -> any StreamingTranscriber = {
            NemotronStreamingTranscriber(language: $0)
        }
        var compressForAI: @Sendable (String) async -> String = { text in
            await CavemanCompressor.compress(text, style: .medium).compressed
        }
        var liveRebindDelay: Duration = .milliseconds(150)
    }

    private enum RecordingMode { case hold, handsFree }

    @Published var phase: Phase = .loadingModel
    @Published var lastTranscription = ""
    @Published var lastTranscriptionMeta: TranscriptionMetadata?
    @Published private(set) var dictationHistory: [DictationHistoryEntry] = []
    @Published var lastError: String?
    @Published private(set) var modelReady = false
    @Published private(set) var usingEuropeanOnlyFallback = false
    @Published private(set) var liveTranscription = ""
    @Published private var storedMode: DictationMode
    @Published private var storedLanguage: DictationLanguage
    @Published private var storedSilenceTimeout: SilenceTimeoutOption
    @Published private var storedVoiceIsolation: Bool
    @Published private var storedAICompact: Bool
    @Published private var storedHistoryLimit: DictationHistoryLimit
    @Published private var storedClearHistoryOnQuit: Bool
    @Published var holdShortcut: KeyboardShortcut {
        didSet { defaults.holdShortcut = holdShortcut; hotkey.holdShortcut = holdShortcut }
    }
    @Published var handsFreeShortcut: KeyboardShortcut {
        didSet { defaults.handsFreeShortcut = handsFreeShortcut; hotkey.handsFreeShortcut = handsFreeShortcut }
    }
    @Published var teachWordShortcut: KeyboardShortcut {
        didSet { defaults.teachWordShortcut = teachWordShortcut; hotkey.teachWordShortcut = teachWordShortcut }
    }
    @Published var aiCompactShortcut: KeyboardShortcut {
        didSet { defaults.aiCompactShortcut = aiCompactShortcut; hotkey.aiCompactShortcut = aiCompactShortcut }
    }
    @Published var shortcutCaptureTarget: ShortcutTarget?
    @Published var shortcutError: String?
    @Published var accessibilityGranted = Permissions.accessibilityGranted()
    @Published var microphoneGranted = Permissions.microphoneGranted

    var mode: DictationMode {
        get { storedMode }
        set {
            guard canEditSettings, storedMode != newValue else { return }
            storedMode = newValue
            defaults.dictationMode = newValue
            if newValue == .live { BunuviTips.recordLiveModeUsed() }
            prepareCurrentEngine()
        }
    }
    var language: DictationLanguage {
        get { storedLanguage }
        set {
            guard canEditSettings, storedLanguage != newValue else { return }
            storedLanguage = newValue
            defaults.dictationLanguage = newValue
            if storedMode == .live {
                prepareCurrentEngine()
            }
        }
    }
    var silenceTimeoutOption: SilenceTimeoutOption {
        get { storedSilenceTimeout }
        set {
            guard canEditSettings, storedSilenceTimeout != newValue else { return }
            storedSilenceTimeout = newValue
            defaults.silenceTimeout = newValue
        }
    }
    var voiceIsolationEnabled: Bool {
        get { storedVoiceIsolation }
        set {
            guard canEditSettings, storedVoiceIsolation != newValue else { return }
            storedVoiceIsolation = newValue
            defaults.voiceIsolationEnabled = newValue
        }
    }
    var aiCompactEnabled: Bool {
        get { storedAICompact }
        set {
            guard canEditSettings, storedAICompact != newValue else { return }
            storedAICompact = newValue
            defaults.aiCompactEnabled = newValue
        }
    }
    var historyLimit: DictationHistoryLimit {
        get { storedHistoryLimit }
        set {
            guard storedHistoryLimit != newValue else { return }
            storedHistoryLimit = newValue
            defaults.dictationHistoryLimit = newValue
            dictationHistory = DictationHistoryStore.enforcingLimit(newValue, on: dictationHistory, defaults: defaults)
            if newValue == .off {
                lastTranscription = ""
                lastTranscriptionMeta = nil
            }
        }
    }
    var clearHistoryOnQuit: Bool {
        get { storedClearHistoryOnQuit }
        set {
            guard storedClearHistoryOnQuit != newValue else { return }
            storedClearHistoryOnQuit = newValue
            defaults.clearHistoryOnQuit = newValue
        }
    }
    var canEditSettings: Bool { phase == .idle && shortcutCaptureTarget == nil }
    var canCaptureShortcut: Bool { canEditSettings && accessibilityGranted }

    let dictionary: CorrectionDictionary
    private let correctionMonitor: CorrectionMonitor
    private let defaults: UserDefaults
    private let hotkey = HotkeyMonitor()
    private let recorder: any DictationAudioRecording
    private let overlay = RecordingOverlay()
    private let sharedCohereNano: any Transcriber
    private let autoTranscriber: AutoTranscriber
    private let system: SystemBridge
    private let captureLiveInsertion: @MainActor () -> (any LiveInsertionSession)?
    private let stopTailDuration: Duration
    private let silenceTimeoutOverride: Duration?

    private var effectiveSilenceTimeout: Duration? {
        silenceTimeoutOverride ?? storedSilenceTimeout.duration
    }

    private var activeLiveModelName = Engine.cohereTranscribe2Nano.shortDisplayName
    private var cancellables = Set<AnyCancellable>()
    private var permissionMonitorTask: Task<Void, Never>?
    private var modelPreparationTask: Task<Void, Never>?
    private var liveTranscriber: LiveStreamingTranscriber?
    private var liveTask: Task<String, Error>?
    private var liveInput: AsyncThrowingStream<[Float], Error>.Continuation?
    private var liveSessionID: UUID?
    private var liveInsertion: (any LiveInsertionSession)?
    private var liveSegments = LiveTranscriptSegments()
    private var liveInsertionGeneration = 0
    private var liveRebindTask: Task<Void, Never>?
    private var recordingLimitTask: Task<Void, Never>?
    private var silenceMonitorTask: Task<Void, Never>?
    private var lastSpeechActivity: ContinuousClock.Instant?
    private var stopTailTask: Task<Void, Never>?
    private var recordingMode: RecordingMode?
    private var compactThisRecording = false
    private var hasStarted = false
    private var hotkeyIsRunning = false

    nonisolated static let defaultStopTailDuration: Duration = .milliseconds(350)
    nonisolated static let defaultSilenceTimeout: Duration = .seconds(60)
    nonisolated static let silenceLevelThreshold: Float = 0.04
    private static let minimumSamples = Int(AudioRecorder.sampleRate * 0.3)
    private static let hotkeyUnavailableMessage = "Shortcuts unavailable. Re-enable Bunuvi in Accessibility settings."

    init(defaults: UserDefaults = .standard,
         recorder: any DictationAudioRecording = AudioRecorder(),
         sharedCohereNano: (any Transcriber)? = nil,
         autoTranscriber: AutoTranscriber? = nil,
         stopTailDuration: Duration = defaultStopTailDuration,
         silenceTimeout: Duration? = nil,
         system: SystemBridge = SystemBridge(),
         captureLiveInsertion: @escaping @MainActor () -> (any LiveInsertionSession)? = { LiveTextInsertion() }) {
        self.defaults = defaults
        self.recorder = recorder
        self.stopTailDuration = stopTailDuration
        self.silenceTimeoutOverride = silenceTimeout
        self.system = system
        let nano = sharedCohereNano ?? CohereTranscriber(variant: .nano)
        self.sharedCohereNano = nano
        self.autoTranscriber = autoTranscriber ?? AutoTranscriber(nano: nano, ultra: UltraTranscriber())
        self.captureLiveInsertion = captureLiveInsertion
        let dictionary = CorrectionDictionary(defaults: defaults)
        self.dictionary = dictionary
        self.correctionMonitor = CorrectionMonitor(dictionary: dictionary)
        storedMode = defaults.dictationMode
        storedLanguage = defaults.dictationLanguage
        storedSilenceTimeout = defaults.silenceTimeout
        storedVoiceIsolation = defaults.voiceIsolationEnabled
        storedAICompact = defaults.aiCompactEnabled
        let loadedHistoryLimit = defaults.dictationHistoryLimit
        storedHistoryLimit = loadedHistoryLimit
        storedClearHistoryOnQuit = defaults.clearHistoryOnQuit
        dictationHistory = DictationHistoryStore.load(from: defaults, limit: loadedHistoryLimit)
        holdShortcut = defaults.holdShortcut
        handsFreeShortcut = defaults.handsFreeShortcut
        aiCompactShortcut = defaults.aiCompactShortcut
        teachWordShortcut = defaults.teachWordShortcut
        accessibilityGranted = system.accessibilityGranted()
        microphoneGranted = system.microphoneGranted()
        recorder.levelPublisher
            .sink { [weak self] in self?.handleAudioLevel($0) }
            .store(in: &cancellables)
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        dictionary.$vocabulary.combineLatest(dictionary.$rules)
            .sink { [weak self] _, _ in self?.syncVocabularyToEngines() }
            .store(in: &cancellables)

        hotkey.holdShortcut = holdShortcut
        hotkey.handsFreeShortcut = handsFreeShortcut
        hotkey.aiCompactShortcut = aiCompactShortcut
        hotkey.teachWordShortcut = teachWordShortcut
        hotkey.onHoldPress = { [weak self] in self?.holdShortcutPressed() }
        hotkey.onHoldRelease = { [weak self] in self?.holdShortcutReleased() }
        hotkey.onHandsFreeToggle = { [weak self] in self?.toggleHandsFree() }
        hotkey.onAICompactToggle = { [weak self] in self?.toggleAICompactDictation() }
        hotkey.onTeachWord = { [weak self] in self?.teachSelectedWord() }
        hotkey.onShortcutCaptured = { [weak self] in self?.finishShortcutCapture($0) }
        hotkey.onPaste = { TextInserter.restorePendingClipboardAfterPaste() }
        hotkey.onUserInteraction = { [weak self] in self?.beginLiveInsertionSegment() }
        correctionMonitor.onLearned = { [weak self] in self?.overlay.flash("Saved \"\($0)\"") }

        refreshPermissions()
        permissionMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.refreshPermissions()
            }
        }
        Log.app.info("launch: mic=\(self.microphoneGranted, privacy: .public) accessibility=\(self.accessibilityGranted, privacy: .public) mode=\(self.mode.rawValue, privacy: .public) lang=\(self.language.rawValue, privacy: .public) routing=auto")
        prepareCurrentEngine()
    }

    func refreshPermissions() {
        let accessibility = system.accessibilityGranted()
        let microphone = system.microphoneGranted()
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        if microphoneGranted != microphone { microphoneGranted = microphone }
        guard hasStarted else { return }

        if !accessibility {
            if shortcutCaptureTarget != nil { cancelShortcutCapture() }
            if hotkeyIsRunning { hotkey.stop(); hotkeyIsRunning = false }
        } else if !hotkeyIsRunning {
            hotkeyIsRunning = hotkey.start()
            if hotkeyIsRunning {
                if shortcutError == Self.hotkeyUnavailableMessage { shortcutError = nil }
                Log.app.info("keyboard shortcut monitoring enabled")
            } else if shortcutError == nil {
                shortcutError = Self.hotkeyUnavailableMessage
            }
        }
        if phase == .recording, !accessibility || !microphone { endRecording(immediate: true) }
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
        aiCompactShortcut = .controlOptionCommandSpace
        teachWordShortcut = .controlOptionW
    }

    func finishShortcutCapture(_ shortcut: KeyboardShortcut?) {
        guard let target = shortcutCaptureTarget else { return }
        shortcutCaptureTarget = nil
        guard let shortcut else { return }
        guard shortcut.isValid else { shortcutError = "Shortcuts must include a modifier key."; return }
        guard target == .hold || shortcut.keyCode != nil else {
            shortcutError = "\(target.displayName) needs a modifier and another key."
            return
        }
        let others: [KeyboardShortcut] = switch target {
        case .hold: [handsFreeShortcut, aiCompactShortcut, teachWordShortcut]
        case .handsFree: [holdShortcut, aiCompactShortcut, teachWordShortcut]
        case .aiCompact: [holdShortcut, handsFreeShortcut, teachWordShortcut]
        case .teachWord: [holdShortcut, handsFreeShortcut, aiCompactShortcut]
        }
        guard !others.contains(shortcut) else { shortcutError = "Shortcuts must be different."; return }
        switch target {
        case .hold: holdShortcut = shortcut
        case .handsFree: handsFreeShortcut = shortcut
        case .aiCompact: aiCompactShortcut = shortcut
        case .teachWord: teachWordShortcut = shortcut
        }
        shortcutError = nil
        BunuviTips.recordShortcutCustomized()
    }

    func teachSelectedWord() {
        guard phase == .idle, shortcutCaptureTarget == nil else { return }
        Task { @MainActor in
            guard let raw = await system.readSelectedText() else { overlay.flash("Highlight a word first"); return }
            let cleaned = CorrectionDictionary.cleanWord(raw)
            let wordCount = cleaned.split(whereSeparator: \.isWhitespace).count
            guard cleaned.count >= 2 else { overlay.flash("Highlight a word first"); return }
            guard cleaned.count <= 60, wordCount <= 4 else { overlay.flash("Highlight a word or short phrase"); return }
            if let saved = dictionary.addVocabulary(cleaned) { overlay.flash("Saved \"\(saved)\"") }
        }
    }

    func clearDictationHistory() {
        dictationHistory = []
        lastTranscription = ""
        lastTranscriptionMeta = nil
        DictationHistoryStore.clear(in: defaults)
    }

    func clearHistoryIfConfiguredOnQuit() {
        guard storedClearHistoryOnQuit else { return }
        clearDictationHistory()
    }

    func copyHistoryEntry(_ entry: DictationHistoryEntry) {
        system.copyToClipboard(entry.text)
    }

    @discardableResult
    func reinsertHistoryEntry(_ entry: DictationHistoryEntry) -> Bool {
        reinsertTextFromHistory(entry.text)
    }

    @discardableResult
    func reinsertTextFromHistory(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if system.accessibilityGranted() {
            if system.insertText(trimmed) {
                overlay.flashCompleted("Re-inserted")
                return true
            }
            system.copyToClipboard(trimmed)
            overlay.flash("Copied — no text field focused")
            return false
        }
        system.copyToClipboard(trimmed)
        accessibilityGranted = false
        overlay.flash("Copied — enable Accessibility to insert text")
        return false
    }

    func retryModelPreparation() {
        guard canEditSettings, !modelReady else { return }
        prepareCurrentEngine()
    }

    func resetToStandardMode() {
        guard storedMode != .standard else { return }
        modelPreparationTask?.cancel()
        modelPreparationTask = nil
        storedMode = .standard
        defaults.dictationMode = .standard
        if phase == .idle || phase == .loadingModel {
            prepareCurrentEngine()
        }
    }

    func holdShortcutPressed() {
        if mode == .live { toggleHandsFree() } else { beginRecording(mode: .hold) }
    }

    func holdShortcutReleased() {
        guard mode == .standard, recordingMode == .hold else { return }
        endRecording()
    }

    func toggleHandsFree() {
        if phase == .recording, recordingMode == .handsFree || mode == .live { endRecording() }
        else if phase == .idle { beginRecording(mode: .handsFree, forceAICompact: false) }
    }

    func toggleAICompactDictation() {
        if phase == .recording, recordingMode == .handsFree || mode == .live { endRecording() }
        else if phase == .idle { beginRecording(mode: .handsFree, forceAICompact: true) }
    }

    func prepareCurrentEngine() {
        guard modelPreparationTask == nil, phase == .idle || phase == .loadingModel else { return }
        let selectedMode = mode
        let selectedLanguage = language
        let previousLive = liveTranscriber
        liveTranscriber = nil; modelReady = false; lastError = nil; phase = .loadingModel
        let sharedNano = sharedCohereNano, router = autoTranscriber
        let makePrimary = system.makePrimaryLiveEngine, makeFallback = system.makeFallbackLiveEngine

        modelPreparationTask = Task { [weak self] in
            await previousLive?.cleanup()
            guard let self else { return }
            let failure: String?
            var europeanOnlyFallback = false
            do {
                if selectedMode == .live {
                    let cohere = LiveStreamingTranscriber(engine: makePrimary(sharedNano, selectedLanguage))
                    do {
                        try await cohere.prepare()
                        self.liveTranscriber = cohere
                        self.activeLiveModelName = Engine.cohereTranscribe2Nano.shortDisplayName
                    } catch {
                        Log.asr.error("Cohere Nano live streaming unavailable, falling back to Nemotron: \(error.localizedDescription, privacy: .public)")
                        let fallback = LiveStreamingTranscriber(engine: makeFallback(selectedLanguage))
                        try await fallback.prepare()
                        self.liveTranscriber = fallback
                        self.activeLiveModelName = "Nemotron 3.5"
                    }
                } else {
                    try await router.prepare()
                    europeanOnlyFallback = await router.activeEngine == .parakeetUltra
                }
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            guard self.mode == selectedMode, self.language == selectedLanguage else { return }
            self.modelPreparationTask = nil
            self.modelReady = failure == nil
            self.usingEuropeanOnlyFallback = failure == nil && europeanOnlyFallback
            self.lastError = failure
            self.phase = .idle
            if failure == nil { self.syncVocabularyToEngines() }
        }
    }

    private func syncVocabularyToEngines() {
        let terms = dictionary.effectiveVocabulary, router = autoTranscriber
        Task { await router.updateVocabulary(terms) }
    }

    private func beginRecording(mode: RecordingMode, forceAICompact: Bool = false) {
        guard phase == .idle, shortcutCaptureTarget == nil else {
            if phase == .loadingModel { overlay.flash("Still preparing dictation…") }
            return
        }
        guard modelReady else { overlay.flash("Open Bunuvi to retry setup"); return }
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
                resetLiveInsertion()
                liveSegments = LiveTranscriptSegments()
                liveInsertion = captureLiveInsertion()
                guard let liveTranscriber else { throw TranscriberError.modelLoadFailed("Live streaming is not prepared") }
                let id = UUID()
                liveSessionID = id
                let (audio, input) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
                liveInput = input
                liveTask = Task { [weak self] in
                    do {
                        return try await liveTranscriber.transcribe(audio, partial: { [weak self] text in
                            Task { @MainActor [weak self] in
                                guard let self, self.liveSessionID == id, self.phase == .recording else { return }
                                await self.receiveLiveTranscription(text, commit: false)
                            }
                        }, commit: { [weak self] text in
                            Task { @MainActor [weak self] in
                                guard let self, self.liveSessionID == id, self.phase == .recording else { return }
                                await self.receiveLiveTranscription(text, commit: true)
                            }
                        })
                    } catch {
                        self?.streamingFailed(error, sessionID: id)
                        throw error
                    }
                }
                let liveOptions = AudioCaptureOptions(
                    persistToDisk: false,
                    maxDurationSeconds: nil,
                    voiceIsolation: storedVoiceIsolation
                )
                try recorder.start(options: liveOptions) { samples in
                    if case .dropped = input.yield(samples) {
                        input.finish(throwing: TranscriberError.inferenceFailed("Streaming could not keep up with microphone audio; stopped rather than dropping samples."))
                    }
                }
            } else {
                let batchOptions = AudioCaptureOptions(
                    persistToDisk: true,
                    maxDurationSeconds: AudioRecorder.maxRecordingDurationSeconds,
                    voiceIsolation: storedVoiceIsolation
                )
                try recorder.start(options: batchOptions, onSamples: nil)
            }
            lastError = nil
            recordingMode = mode
            compactThisRecording = forceAICompact || storedAICompact
            phase = .recording
            overlay.show(phase: .recording, live: self.mode == .live)
            if self.mode == .standard {
                recordingLimitTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(AudioRecorder.maxRecordingDurationSeconds)) } catch { return }
                    self?.endRecording(immediate: true)
                }
            }
            if mode == .handsFree || self.mode == .live {
                startSilenceMonitor()
            }
        } catch {
            Log.app.error("recorder start failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            discardLiveRecording(message: "Cannot start: \(error.localizedDescription)")
        }
    }

    func beginLiveInsertionSegment() {
        guard mode == .live, phase == .recording || phase == .transcribing else { return }
        let previous = liveInsertion
        resetLiveInsertion()
        let generation = liveInsertionGeneration
        liveSegments.beginSegment()
        let rebindDelay = system.liveRebindDelay
        liveRebindTask = Task { [weak self] in
            await previous?.waitForPendingUpdate()
            if rebindDelay > .zero {
                do { try await Task.sleep(for: rebindDelay) } catch { return }
            }
            guard let self, !Task.isCancelled, self.liveInsertionGeneration == generation,
                  self.phase == .recording || self.phase == .transcribing else { return }
            self.liveInsertion = self.captureLiveInsertion()
            self.liveRebindTask = nil
        }
    }

    func receiveLiveTranscription(_ text: String, commit: Bool = false) async {
        guard phase == .recording, mode == .live, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if text != liveTranscription {
            lastSpeechActivity = .now
            liveTranscription = text
        }
        _ = await deliverLiveTranscription(text, commit: commit)
    }

    private func deliverLiveTranscription(_ text: String, commit: Bool = false) async -> Bool {
        if let insertion = liveInsertion, !insertion.hasSameFocus { beginLiveInsertionSegment() }
        let segmentText = liveSegments.receive(text)
        if liveRebindTask != nil { liveSegments.beginSegment(); return segmentText.isEmpty }
        if liveInsertion == nil { liveInsertion = captureLiveInsertion() }
        guard let insertion = liveInsertion else {
            liveSegments.beginSegment()
            lastError = "Waiting for a text field. Still listening."
            return false
        }
        guard !segmentText.isEmpty else {
            if commit { liveSegments.commitCurrentSegment() }
            return true
        }
        let generation = liveInsertionGeneration
        let delivered = commit ? await insertion.commit(segmentText) : await insertion.update(segmentText)
        guard liveInsertionGeneration == generation else { return false }
        if delivered {
            lastError = nil
            if commit { liveSegments.commitCurrentSegment() }
        } else {
            beginLiveInsertionSegment()
            lastError = "Waiting for the cursor. Still listening."
        }
        return delivered
    }

    private func endRecording(immediate: Bool = false) {
        guard phase == .recording else { return }
        recordingLimitTask?.cancel(); recordingLimitTask = nil
        stopSilenceMonitor()
        recordingMode = nil
        phase = .transcribing
        overlay.show(phase: .transcribing)

        if immediate || stopTailDuration <= .zero { finalizeStoppedRecording(); return }
        let tail = stopTailDuration
        stopTailTask?.cancel()
        stopTailTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: tail)
            guard let self else { return }
            self.stopTailTask = nil
            self.finalizeStoppedRecording()
        }
    }

    private func handleAudioLevel(_ level: Float) {
        overlay.update(level: level)
        if phase == .recording, mode == .standard, level >= Self.silenceLevelThreshold {
            lastSpeechActivity = .now
        }
    }

    func startSilenceMonitor() {
        stopSilenceMonitor()
        guard let timeout = effectiveSilenceTimeout, timeout > .zero else { return }
        lastSpeechActivity = .now
        let pollInterval = max(.milliseconds(20), min(.seconds(1), timeout / 4))
        silenceMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: pollInterval) } catch { return }
                guard let self, self.phase == .recording else { return }
                if let lastActivity = self.lastSpeechActivity,
                   ContinuousClock.now - lastActivity >= timeout {
                    Log.app.info("auto-stopping recording after silence timeout")
                    self.endRecording(immediate: true)
                    return
                }
            }
        }
    }

    private func stopSilenceMonitor() {
        silenceMonitorTask?.cancel()
        silenceMonitorTask = nil
        lastSpeechActivity = nil
    }

    private func finalizeStoppedRecording() {
        let recording = recorder.stopRecording()
        guard recording.sampleCount >= Self.minimumSamples else {
            Log.app.info("discarding: only \(recording.sampleCount, privacy: .public) samples")
            discardLiveRecording()
            return
        }
        guard recorder.peak > 0.002 else {
            Log.app.error("captured silence (peak \(self.recorder.peak, privacy: .public)) — mic delivering no signal")
            discardLiveRecording(message: "Heard nothing — check mic input device")
            return
        }
        liveInput?.finish(); liveInput = nil
        let streamingTask = liveTask; liveTask = nil
        let shouldCompact = compactThisRecording
        compactThisRecording = false
        let router = autoTranscriber, liveModelName = activeLiveModelName
        let selectedLanguage = language

        Task {
            do {
                let start = ContinuousClock.now
                let rawText: String, usedModelName: String, detectedLanguage: DetectedLanguage
                if let streamingTask {
                    rawText = try await streamingTask.value
                    usedModelName = liveModelName
                    let detected = LanguageDetector.detect(in: rawText)
                    detectedLanguage = (detected == .unknown && selectedLanguage != .auto && !rawText.isEmpty)
                        ? .single(selectedLanguage)
                        : detected
                } else {
                    let outcome = try await router.transcribeAuto(recording, language: selectedLanguage)
                    rawText = outcome.text
                    usedModelName = outcome.engine.shortDisplayName
                    detectedLanguage = outcome.detectedLanguage
                    usingEuropeanOnlyFallback = outcome.engine == .parakeetUltra
                }
                liveSessionID = nil
                let corrected = dictionary.apply(to: rawText)
                Log.asr.info("transcribed \(corrected.count, privacy: .public) chars via \(usedModelName, privacy: .public) (\(detectedLanguage.shortLabel, privacy: .public)) in \(String(describing: ContinuousClock.now - start), privacy: .public)")
                guard !corrected.isEmpty else {
                    phase = .idle; resetLiveInsertion(); overlay.flash("No speech recognized"); return
                }
                let text: String
                var compactSavedPct: Int?
                if streamingTask == nil, shouldCompact {
                    let compacted = await system.compressForAI(corrected)
                    text = compacted.isEmpty ? corrected : compacted
                    if corrected.count > 0 && text.count < corrected.count {
                        compactSavedPct = Int(((1.0 - Double(text.count) / Double(corrected.count)) * 100.0).rounded())
                    }
                    Log.app.info("aiCompact: \(corrected.count, privacy: .public) -> \(text.count, privacy: .public) chars")
                } else {
                    text = corrected
                }
                let meta = TranscriptionMetadata(detectedLanguage: detectedLanguage)
                recordTranscriptionResult(text, meta: meta)
                lastError = nil
                BunuviTips.recordDictationCompleted(mode: streamingTask != nil ? .live : .standard)

                if streamingTask != nil {
                    await liveRebindTask?.value
                    let delivered = await deliverLiveTranscription(text)
                    let destination = liveInsertion?.destination, segmentText = liveSegments.currentText
                    liveRebindTask?.cancel(); liveRebindTask = nil; liveInsertion = nil
                    if delivered {
                        overlay.flashCompleted("Inserted")
                        if !segmentText.isEmpty { correctionMonitor.watch(segmentText, destination: destination) }
                    } else {
                        lastError = "Some live text could not be inserted. Copy the final text from Bunuvi."
                        overlay.flash("Final text is in Bunuvi")
                    }
                    phase = .idle
                    return
                }
                phase = .idle
                deliverBatchText(text, compactSavedPct: compactSavedPct)
            } catch {
                liveSessionID = nil; resetLiveInsertion()
                Log.asr.error("transcription failed: \(error.localizedDescription, privacy: .public)")
                lastError = error.localizedDescription; phase = .idle
                overlay.flash("Error: \(error.localizedDescription)")
            }
        }
    }

    private func deliverBatchText(_ text: String, compactSavedPct: Int? = nil) {
        let correctionDestination = system.captureCorrectionDestination()
        if system.accessibilityGranted() {
            if system.insertText(text) {
                Log.app.info("inserting via synthetic paste")
                if let saved = compactSavedPct, saved > 0 {
                    overlay.flashCompleted("Compact (-\(saved)%)")
                } else {
                    overlay.flashCompleted("Inserted")
                }
            } else {
                Log.app.info("no editable element focused — copied to clipboard instead")
                overlay.flash("Copied — no text field focused")
            }
        } else {
            Log.app.error("accessibility not granted — copied to clipboard instead")
            system.copyToClipboard(text)
            accessibilityGranted = false
            overlay.flash("Copied — enable Accessibility to insert text")
        }
        correctionMonitor.watch(text, destination: correctionDestination)
    }

    private func resetLiveInsertion() {
        liveRebindTask?.cancel(); liveRebindTask = nil
        liveInsertionGeneration += 1
        liveInsertion?.cancel(); liveInsertion = nil
    }

    private func discardLiveRecording(message: String? = nil) {
        let task = liveTask
        liveSessionID = nil; liveTask = nil
        stopSilenceMonitor()
        resetLiveInsertion()
        liveInput?.finish(throwing: CancellationError()); liveInput = nil
        task?.cancel()
        phase = task == nil ? .idle : .transcribing
        if let message { overlay.flash(message) } else { overlay.hide() }
        if let task {
            Task { _ = try? await task.value; phase = .idle }
        }
    }

    private func streamingFailed(_ error: Error, sessionID: UUID) {
        guard liveSessionID == sessionID, phase == .recording else { return }
        _ = recorder.stopRecording()
        recordingLimitTask?.cancel(); recordingLimitTask = nil; recordingMode = nil
        stopSilenceMonitor()
        liveInput?.finish(throwing: error); liveInput = nil; liveTask = nil; liveSessionID = nil
        resetLiveInsertion()
        if !liveTranscription.isEmpty {
            let meta = TranscriptionMetadata(
                detectedLanguage: LanguageDetector.detect(in: liveTranscription)
            )
            recordTranscriptionResult(liveTranscription, meta: meta)
        }
        phase = .idle
        lastError = error.localizedDescription
        overlay.flash("Streaming error: \(error.localizedDescription)")
    }

    private func recordTranscriptionResult(_ text: String, meta: TranscriptionMetadata) {
        lastTranscription = text
        lastTranscriptionMeta = meta
        dictationHistory = DictationHistoryStore.record(
            text: text,
            languageLabel: meta.displaySummary,
            into: dictationHistory,
            limit: storedHistoryLimit,
            defaults: defaults
        )
    }
}
