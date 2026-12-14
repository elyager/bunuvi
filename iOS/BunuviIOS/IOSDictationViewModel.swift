import AVFoundation
import BunuviShared
import Combine
import Foundation
import SpeechCore

@MainActor
final class IOSDictationViewModel: ObservableObject {
    @Published var selectedLanguage: DictationLanguage {
        didSet {
            sharedDefaults.set(selectedLanguage.rawValue, forKey: "iosSelectedLanguage")
        }
    }
    @Published private(set) var isPreparing = false
    @Published private(set) var modelReady = false
    @Published private(set) var isRecording = false
    @Published private(set) var isTranscribing = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var lastTranscript = ""
    @Published private(set) var lastLanguageLabel: String?
    @Published private(set) var lastError: String?
    @Published private(set) var activeRequest: DictationHandoffRequest?
    @Published private(set) var savedWords: [String] = []
    @Published private(set) var handoffBannerMessage: String?

    private let recorder = AudioRecorder()
    private let transcriber = AutoTranscriber()
    private let sharedDefaults: UserDefaults
    private let handoffStore: DictationHandoffStore
    private let vocabularyStore: SharedVocabularyStore
    private var cancellables = Set<AnyCancellable>()
    private var prepareTask: Task<Void, Never>?

    init() {
        let suite = UserDefaults(suiteName: BunuviSharedConstants.appGroupIdentifier) ?? .standard
        self.sharedDefaults = suite
        self.handoffStore = DictationHandoffStore(defaults: suite)
        self.vocabularyStore = SharedVocabularyStore(defaults: suite)
        self.selectedLanguage = DictationLanguage(
            rawValue: suite.string(forKey: "iosSelectedLanguage") ?? ""
        ) ?? .auto
        self.savedWords = vocabularyStore.savedWords()

        recorder.levelPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] level in
                self?.audioLevel = level
            }
            .store(in: &cancellables)
    }

    func prepareIfNeeded() {
        guard !modelReady, prepareTask == nil else { return }
        isPreparing = true
        lastError = nil
        prepareTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.transcriber.prepare()
                await self.transcriber.updateVocabulary(self.vocabularyStore.savedWords())
                self.modelReady = true
            } catch {
                self.lastError = error.localizedDescription
            }
            self.isPreparing = false
            self.prepareTask = nil
        }
    }

    func handleIncomingURL(_ url: URL) {
        guard let parsed = BunuviSharedConstants.parseDictateURL(url) else { return }
        if let code = parsed.languageCode, let lang = DictationLanguage(rawValue: code) {
            selectedLanguage = lang
        }
        let snapshot = handoffStore.currentSnapshot()
        if let pending = snapshot.pendingRequest, pending.id == parsed.requestID {
            activeRequest = pending
        } else {
            activeRequest = DictationHandoffRequest(
                id: parsed.requestID,
                languageRawValue: selectedLanguage.rawValue,
                returnURLScheme: parsed.returnScheme
            )
        }
        handoffBannerMessage = "Recording for Bunuvi Keyboard…"
        Task {
            await startRecordingFromHandoff()
        }
    }

    func toggleRecording() {
        if isRecording {
            stopAndTranscribe()
        } else {
            Task {
                await startRecording()
            }
        }
    }

    func startRecordingFromHandoff() async {
        guard !isRecording, !isTranscribing else { return }
        await startRecording()
    }

    func startRecording() async {
        guard !isRecording, !isTranscribing else { return }
        lastError = nil
        prepareIfNeeded()

        let granted = await ensureMicrophonePermission()
        guard granted else {
            let message = "Microphone access is required for dictation."
            lastError = message
            if let request = activeRequest {
                handoffStore.writeResult(requestID: request.id, text: "", errorMessage: message)
                activeRequest = nil
            }
            return
        }

        do {
            try recorder.start(options: AudioCaptureOptions(persistToDisk: true, maxDurationSeconds: nil))
            isRecording = true
            if let request = activeRequest {
                handoffStore.markState(.recording, requestID: request.id)
            }
        } catch {
            lastError = error.localizedDescription
            if let request = activeRequest {
                handoffStore.writeResult(requestID: request.id, text: "", errorMessage: error.localizedDescription)
                activeRequest = nil
            }
        }
    }

    func stopAndTranscribe() {
        guard isRecording else { return }
        let recording = recorder.stopRecording()
        isRecording = false
        audioLevel = 0

        guard !recording.isEmpty, recorder.peak > 0.002 else {
            let msg = "No speech detected."
            lastError = msg
            if let request = activeRequest {
                handoffStore.writeResult(requestID: request.id, text: "", errorMessage: msg)
                activeRequest = nil
            }
            handoffBannerMessage = nil
            return
        }

        isTranscribing = true
        if let request = activeRequest {
            handoffStore.markState(.transcribing, requestID: request.id)
        }

        let language = selectedLanguage
        let pendingRequest = activeRequest

        Task { [weak self] in
            guard let self else { return }
            do {
                if let prepareTask = self.prepareTask {
                    _ = await prepareTask.value
                }
                if !self.modelReady {
                    try await self.transcriber.prepare()
                    self.modelReady = true
                }
                await self.transcriber.updateVocabulary(self.vocabularyStore.savedWords())
                let outcome = try await self.transcriber.transcribeAuto(recording, language: language)
                let finalText = self.vocabularyStore.apply(to: outcome.text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                self.lastTranscript = finalText
                self.lastLanguageLabel = outcome.detectedLanguage.shortLabel
                self.isTranscribing = false

                if let request = pendingRequest {
                    self.handoffStore.writeResult(
                        requestID: request.id,
                        text: finalText,
                        languageLabel: outcome.detectedLanguage.shortLabel
                    )
                    self.activeRequest = nil
                    self.handoffBannerMessage = finalText.isEmpty
                        ? nil
                        : "Ready for keyboard — switch back to insert."
                }
            } catch {
                self.isTranscribing = false
                self.lastError = error.localizedDescription
                if let request = pendingRequest {
                    self.handoffStore.writeResult(
                        requestID: request.id,
                        text: "",
                        errorMessage: error.localizedDescription
                    )
                    self.activeRequest = nil
                }
                self.handoffBannerMessage = nil
            }
        }
    }

    func addWord(_ raw: String) {
        guard vocabularyStore.addWord(raw) != nil else { return }
        savedWords = vocabularyStore.savedWords()
        let updated = savedWords
        Task { await transcriber.updateVocabulary(updated) }
    }

    func removeWord(_ word: String) {
        vocabularyStore.removeWord(word)
        savedWords = vocabularyStore.savedWords()
        let updated = savedWords
        Task { await transcriber.updateVocabulary(updated) }
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }
}
