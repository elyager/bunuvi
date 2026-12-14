import AVFoundation
import Foundation
#if os(macOS)
import MLXAudioSTT
#endif
import Speech

/// Shared streaming speech interface for live dictation and model comparisons.
public protocol StreamingTranscriber: Actor {
    func prepare(partial: @escaping @Sendable (String) -> Void,
                 utterance: @escaping @Sendable (String) -> Void) async throws
    func append(_ samples: [Float]) async throws
    func finish() async throws -> String
    func cleanup() async
}

public enum StreamingAudio {
    public static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false
    )!

    public static func buffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else {
            throw TranscriberError.inferenceFailed("Empty streaming audio packet")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }

    public static func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return sqrt(sum / Float(samples.count))
    }
}

#if os(macOS)
package protocol NemotronStreamSession: AnyObject {
    var text: String { get }
    var isFinished: Bool { get }
    func step(_ samples: [Float])
    func finish()
}

private final class LiveNemotronStreamSession: NemotronStreamSession {
    private let wrapped: NemotronASRStreamSession
    init(_ wrapped: NemotronASRStreamSession) { self.wrapped = wrapped }
    var text: String { wrapped.text }
    var isFinished: Bool { wrapped.isFinished }
    func step(_ samples: [Float]) { _ = wrapped.step(samples) }
    func finish() { _ = wrapped.finish() }
}

package protocol NemotronModelProviding: AnyObject {
    func load() async throws
    func makeSession(language: DictationLanguage) -> (any NemotronStreamSession)?
}

private final class DefaultNemotronModelProvider: NemotronModelProviding {
    private var model: NemotronASRModel?

    func load() async throws {
        if model == nil {
            model = try await NemotronASRModel.fromPretrained(NemotronStreamingTranscriber.modelID)
        }
    }

    func makeSession(language: DictationLanguage) -> (any NemotronStreamSession)? {
        model.map { LiveNemotronStreamSession($0.makeStreamSession(language: language.nemotronPromptCode)) }
    }
}

/// Rolling-session live streaming over Nemotron 3.5 0.6B.
/// Rotates stream sessions on speech pauses or max-window boundaries so encoder state
/// and emitted hypotheses stay bounded during indefinite dictation.
package actor NemotronStreamingTranscriber: StreamingTranscriber {
    package static let modelID = "mlx-community/nemotron-3.5-asr-streaming-0.6b"
    package static let defaultPauseCommitSeconds = 1.2
    package static let defaultMaxWindowSeconds = 45.0
    package static let defaultPreRollSeconds = 0.5
    package static let defaultSilenceRMSThreshold: Float = 0.003

    private let language: DictationLanguage
    private let maxWindowSamples: Int
    private let pauseCommitSamples: Int
    private let preRollSamples: Int
    private let initialNoiseFloor: Float
    private let makeProvider: @Sendable () -> any NemotronModelProviding
    private var provider: (any NemotronModelProviding)?
    private var session: (any NemotronStreamSession)?
    private var preRollBuffer: [Float] = []
    private var activeSamples = 0
    private var hasSpeechInActiveWindow = false
    private var trailingSilenceSamples = 0
    private var noiseFloor: AdaptiveNoiseFloor
    private var committedText = ""
    private var partial: (@Sendable (String) -> Void)?
    private var utterance: (@Sendable (String) -> Void)?

    package init(
        language: DictationLanguage = .auto,
        pauseCommitSeconds: Double = defaultPauseCommitSeconds,
        maxWindowSeconds: Double = defaultMaxWindowSeconds,
        silenceRMSThreshold: Float = defaultSilenceRMSThreshold,
        makeProvider: (@Sendable () -> any NemotronModelProviding)? = nil
    ) {
        self.language = language
        let rate = AudioRecorder.sampleRate
        let resolvedPause = max(1600, Int(pauseCommitSeconds * rate))
        self.pauseCommitSamples = resolvedPause
        self.maxWindowSamples = max(resolvedPause * 2, Int(maxWindowSeconds * rate))
        self.preRollSamples = max(0, Int(Self.defaultPreRollSeconds * rate))
        let minRMS = min(silenceRMSThreshold, AdaptiveNoiseFloor.defaultMinSpeechRMS)
        let initFloor = min(silenceRMSThreshold / AdaptiveNoiseFloor.defaultSNRMultiplier, AdaptiveNoiseFloor.defaultInitialFloor)
        self.initialNoiseFloor = initFloor
        self.noiseFloor = AdaptiveNoiseFloor(minSpeechRMS: minRMS, initialFloor: initFloor)
        self.makeProvider = makeProvider ?? { DefaultNemotronModelProvider() }
    }

    package func prepare(partial: @escaping @Sendable (String) -> Void,
                         utterance: @escaping @Sendable (String) -> Void) async throws {
        let activeProvider = provider ?? makeProvider()
        provider = activeProvider
        try await activeProvider.load()
        guard let freshSession = activeProvider.makeSession(language: language) else {
            throw TranscriberError.modelLoadFailed("Live streaming session could not be created")
        }
        session = freshSession
        preRollBuffer.removeAll(keepingCapacity: true)
        activeSamples = 0
        hasSpeechInActiveWindow = false
        trailingSilenceSamples = 0
        noiseFloor.reset(initialFloor: initialNoiseFloor)
        committedText = ""
        self.partial = partial
        self.utterance = utterance
    }

    package func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        guard let activeSession = session, !activeSession.isFinished else {
            throw TranscriberError.inferenceFailed("Live streaming session is not active")
        }

        let isSpeech = noiseFloor.evaluate(rms: StreamingAudio.rms(samples))
        if !hasSpeechInActiveWindow {
            if isSpeech {
                if !preRollBuffer.isEmpty {
                    activeSession.step(preRollBuffer)
                    activeSamples += preRollBuffer.count
                    preRollBuffer.removeAll(keepingCapacity: true)
                }
                activeSession.step(samples)
                activeSamples += samples.count
                hasSpeechInActiveWindow = true
                trailingSilenceSamples = 0
            } else {
                if preRollSamples > 0 {
                    preRollBuffer.append(contentsOf: samples)
                    if preRollBuffer.count > preRollSamples {
                        preRollBuffer.removeFirst(preRollBuffer.count - preRollSamples)
                    }
                }
                return
            }
        } else {
            activeSession.step(samples)
            activeSamples += samples.count
            trailingSilenceSamples = isSpeech ? 0 : (trailingSilenceSamples + samples.count)
        }

        let currentCombined = combinedText(active: activeSession.text)
        if !currentCombined.isEmpty {
            partial?(currentCombined)
        }

        if hasSpeechInActiveWindow && (trailingSilenceSamples >= pauseCommitSamples || activeSamples >= maxWindowSamples) {
            try rotateSession()
        }
    }

    package func finish() throws -> String {
        guard let activeSession = session else {
            throw TranscriberError.modelLoadFailed("Live streaming is not ready")
        }
        if !activeSession.isFinished {
            activeSession.finish()
        }
        let finalWindow = activeSession.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalWindow.isEmpty {
            committedText = committedText.isEmpty ? finalWindow : "\(committedText) \(finalWindow)"
            partial?(committedText)
            utterance?(committedText)
        }
        resetWindowState()
        return committedText
    }

    package func cleanup() {
        session = nil
        resetWindowState()
        committedText = ""
        partial = nil
        utterance = nil
    }

    private func rotateSession() throws {
        guard let activeSession = session else { return }
        if !activeSession.isFinished {
            activeSession.finish()
        }
        let completedWindow = activeSession.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !completedWindow.isEmpty {
            committedText = committedText.isEmpty ? completedWindow : "\(committedText) \(completedWindow)"
            partial?(committedText)
            utterance?(committedText)
        }
        guard let provider, let freshSession = provider.makeSession(language: language) else {
            throw TranscriberError.inferenceFailed("Live streaming session could not rotate")
        }
        session = freshSession
        resetWindowState()
    }

    private func resetWindowState() {
        preRollBuffer.removeAll(keepingCapacity: true)
        activeSamples = 0
        hasSpeechInActiveWindow = false
        trailingSilenceSamples = 0
    }

    private func combinedText(active raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (committedText.isEmpty, trimmed.isEmpty) {
        case (true, true): return ""
        case (false, true): return committedText
        case (true, false): return trimmed
        case (false, false): return "\(committedText) \(trimmed)"
        }
    }
}

/// Windowed live streaming over Cohere Transcribe 2.0 Nano (8-bit).
/// Commits finalized utterances on speech pauses or max-window boundaries and drops
/// committed audio so memory and decode latency stay bounded indefinitely.
#endif

public actor CohereStreamingTranscriber: StreamingTranscriber {
    public static let defaultChunkSeconds = 2.0
    public static let defaultMaxWindowSeconds = 18.0
    public static let defaultPauseCommitSeconds = 1.0
    public static let defaultSilenceRMSThreshold: Float = 0.003
    private static let defaultSplitSearchSeconds = 4.0
    private static let defaultPreRollSeconds = 0.5
    private static let vadSpeechThreshold: Float = 0.35
    private static let vadRejectThreshold: Float = 0.20

    private let transcriber: any Transcriber
    private let vad: (any VoiceActivityDetector)?
    private let language: DictationLanguage
    private let chunkSamples: Int
    private let maxWindowSamples: Int
    private let pauseCommitSamples: Int
    private let splitSearchSamples: Int
    private let preRollSamples: Int
    private let initialNoiseFloor: Float
    private var noiseFloor: AdaptiveNoiseFloor
    private var lastVadProbability: Float?

    private var activeAudio: [Float] = []
    private var decodedActiveSamples = 0
    private var hasSpeechInActiveWindow = false
    private var trailingSilenceSamples = 0
    private var committedText = ""
    private var activeHypothesis = ""
    private var decodeTask: Task<Void, Never>?
    private var decodeError: Error?
    private var sessionGeneration = 0
    private var partial: (@Sendable (String) -> Void)?
    private var utterance: (@Sendable (String) -> Void)?

    /// Current number of unfinalized audio samples retained in memory (bounded by maxWindowSeconds).
    package var bufferedSampleCount: Int { activeAudio.count }

    public convenience init(language: DictationLanguage = .auto) {
        self.init(
            language: language,
            chunkSeconds: Self.defaultChunkSeconds,
            maxWindowSeconds: Self.defaultMaxWindowSeconds,
            pauseCommitSeconds: Self.defaultPauseCommitSeconds,
            silenceRMSThreshold: Self.defaultSilenceRMSThreshold,
            transcriber: nil,
            vad: nil
        )
    }

    package init(language: DictationLanguage = .auto,
                 chunkSeconds: Double = defaultChunkSeconds,
                 maxWindowSeconds: Double = defaultMaxWindowSeconds,
                 pauseCommitSeconds: Double = defaultPauseCommitSeconds,
                 silenceRMSThreshold: Float = defaultSilenceRMSThreshold,
                 transcriber: (any Transcriber)? = nil,
                 vad: (any VoiceActivityDetector)? = nil) {
        self.language = language
        let rate = AudioRecorder.sampleRate
        let resolvedChunk = max(1600, Int(chunkSeconds * rate))
        self.chunkSamples = resolvedChunk
        self.maxWindowSamples = max(resolvedChunk * 2, Int(maxWindowSeconds * rate))
        self.pauseCommitSamples = max(1600, Int(pauseCommitSeconds * rate))
        self.splitSearchSamples = min(Int(Self.defaultSplitSearchSeconds * rate), self.maxWindowSamples / 2)
        self.preRollSamples = min(Int(Self.defaultPreRollSeconds * rate), resolvedChunk / 2)
        let minRMS = min(silenceRMSThreshold, AdaptiveNoiseFloor.defaultMinSpeechRMS)
        let initFloor = min(silenceRMSThreshold / AdaptiveNoiseFloor.defaultSNRMultiplier, AdaptiveNoiseFloor.defaultInitialFloor)
        self.initialNoiseFloor = initFloor
        self.noiseFloor = AdaptiveNoiseFloor(minSpeechRMS: minRMS, initialFloor: initFloor)
        self.transcriber = transcriber ?? CohereTranscriber(variant: .nano)
        self.vad = vad
    }

    public func prepare(partial: @escaping @Sendable (String) -> Void,
                        utterance: @escaping @Sendable (String) -> Void) async throws {
        try await transcriber.prepare()
        if let vad {
            try? await vad.prepare()
            await vad.reset()
        }
        sessionGeneration += 1
        decodeTask?.cancel()
        decodeTask = nil
        activeAudio.removeAll(keepingCapacity: true)
        decodedActiveSamples = 0
        hasSpeechInActiveWindow = false
        trailingSilenceSamples = 0
        noiseFloor.reset(initialFloor: initialNoiseFloor)
        lastVadProbability = nil
        committedText = ""
        activeHypothesis = ""
        decodeError = nil
        self.partial = partial
        self.utterance = utterance
    }

    public func append(_ samples: [Float]) async throws {
        if let error = decodeError {
            decodeError = nil
            throw error
        }
        guard !samples.isEmpty else { return }

        let energy = StreamingAudio.rms(samples)
        if let vad, let probability = await vad.speechProbability(for: samples) {
            lastVadProbability = probability
        }
        let isSpeech = classifySpeech(rms: energy, vadProbability: lastVadProbability)

        activeAudio.append(contentsOf: samples)
        if isSpeech {
            hasSpeechInActiveWindow = true
            trailingSilenceSamples = 0
        } else if hasSpeechInActiveWindow {
            trailingSilenceSamples += samples.count
        } else if activeAudio.count > preRollSamples {
            activeAudio.removeFirst(activeAudio.count - preRollSamples)
        }

        if decodeTask == nil, needsDecodeStep() {
            let generation = sessionGeneration
            decodeTask = Task { await self.runDecodeLoop(generation: generation) }
        }
    }

    private func classifySpeech(rms: Float, vadProbability: Float?) -> Bool {
        if let probability = vadProbability {
            if probability >= Self.vadSpeechThreshold {
                _ = noiseFloor.evaluate(rms: rms, isConfirmedNonSpeech: false)
                return true
            } else if probability < Self.vadRejectThreshold {
                _ = noiseFloor.evaluate(rms: rms, isConfirmedNonSpeech: true)
                return false
            }
        }
        return noiseFloor.evaluate(rms: rms, isConfirmedNonSpeech: false)
    }

    public func finish() async throws -> String {
        if let task = decodeTask {
            await task.value
            decodeTask = nil
        }
        if let error = decodeError {
            decodeError = nil
            throw error
        }

        if !activeAudio.isEmpty && hasSpeechInActiveWindow {
            if decodedActiveSamples < activeAudio.count || activeHypothesis.isEmpty {
                let hypothesis = try await transcriber.transcribe(activeAudio, language: language)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                decodedActiveSamples = activeAudio.count
                if !hypothesis.isEmpty { activeHypothesis = hypothesis }
            }
            if !activeHypothesis.isEmpty {
                commitWindowText(activeHypothesis)
            }
        }
        resetActiveWindow(keepingTail: 0)
        return committedText
    }

    public func cleanup() {
        sessionGeneration += 1
        decodeTask?.cancel()
        decodeTask = nil
        activeAudio.removeAll()
        decodedActiveSamples = 0
        hasSpeechInActiveWindow = false
        trailingSilenceSamples = 0
        committedText = ""
        activeHypothesis = ""
        decodeError = nil
        partial = nil
        utterance = nil
    }

    private func needsDecodeStep() -> Bool {
        if activeAudio.count >= maxWindowSamples { return true }
        if hasSpeechInActiveWindow && trailingSilenceSamples >= pauseCommitSamples { return true }
        if hasSpeechInActiveWindow && activeAudio.count - decodedActiveSamples >= chunkSamples { return true }
        return false
    }

    private func runDecodeLoop(generation: Int) async {
        defer {
            if sessionGeneration == generation { decodeTask = nil }
        }
        while sessionGeneration == generation, !Task.isCancelled, decodeError == nil {
            do {
                if activeAudio.count >= maxWindowSamples {
                    try await commitMaxWindowSplit(generation: generation)
                } else if hasSpeechInActiveWindow && trailingSilenceSamples >= pauseCommitSamples {
                    try await commitOnPause(generation: generation)
                } else if hasSpeechInActiveWindow && activeAudio.count - decodedActiveSamples >= chunkSamples {
                    try await decodeActiveTail(generation: generation)
                } else {
                    break
                }
            } catch is CancellationError {
                break
            } catch {
                if sessionGeneration == generation { decodeError = error }
                break
            }
        }
    }

    private func decodeActiveTail(generation: Int) async throws {
        let snapshotCount = activeAudio.count
        let snapshot = activeAudio
        let hypothesis = try await transcriber.transcribe(snapshot, language: language)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard sessionGeneration == generation, !Task.isCancelled else { return }
        decodedActiveSamples = min(snapshotCount, activeAudio.count)
        if !hypothesis.isEmpty {
            activeHypothesis = hypothesis
            partial?(combinedText())
        }
    }

    private func commitOnPause(generation: Int) async throws {
        let snapshotCount = activeAudio.count
        let snapshot = activeAudio
        let finalWindow: String
        if decodedActiveSamples < snapshotCount || activeHypothesis.isEmpty {
            finalWindow = try await transcriber.transcribe(snapshot, language: language)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            finalWindow = activeHypothesis
        }
        guard sessionGeneration == generation, !Task.isCancelled else { return }
        if !finalWindow.isEmpty {
            commitWindowText(finalWindow)
        }
        let dropCount = min(snapshotCount, activeAudio.count)
        resetActiveWindow(droppingFirst: dropCount)
    }

    private func commitMaxWindowSplit(generation: Int) async throws {
        let splitIndex = Self.findQuietSplitIndex(
            in: activeAudio,
            maxLength: maxWindowSamples,
            searchSamples: splitSearchSamples
        )
        let prefixAudio = Array(activeAudio.prefix(splitIndex))
        let prefixText = try await transcriber.transcribe(prefixAudio, language: language)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard sessionGeneration == generation, !Task.isCancelled else { return }
        if !prefixText.isEmpty {
            commitWindowText(prefixText)
        }
        let dropCount = min(splitIndex, activeAudio.count)
        resetActiveWindow(droppingFirst: dropCount)
    }

    private func commitWindowText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        committedText = committedText.isEmpty ? trimmed : "\(committedText) \(trimmed)"
        activeHypothesis = ""
        partial?(committedText)
        utterance?(committedText)
    }

    private func combinedText() -> String {
        switch (committedText.isEmpty, activeHypothesis.isEmpty) {
        case (true, true): ""
        case (false, true): committedText
        case (true, false): activeHypothesis
        case (false, false): "\(committedText) \(activeHypothesis)"
        }
    }

    private func resetActiveWindow(droppingFirst count: Int) {
        if count >= activeAudio.count {
            activeAudio.removeAll(keepingCapacity: true)
        } else if count > 0 {
            activeAudio.removeFirst(count)
        }
        recomputeActiveWindowEnergy()
    }

    private func resetActiveWindow(keepingTail count: Int) {
        if count <= 0 {
            activeAudio.removeAll(keepingCapacity: true)
        } else if activeAudio.count > count {
            activeAudio.removeFirst(activeAudio.count - count)
        }
        recomputeActiveWindowEnergy()
    }

    private func recomputeActiveWindowEnergy() {
        decodedActiveSamples = 0
        activeHypothesis = ""
        hasSpeechInActiveWindow = false
        trailingSilenceSamples = 0
        guard !activeAudio.isEmpty else { return }
        let frameSize = 1600
        let threshold = noiseFloor.threshold
        var offset = 0
        while offset < activeAudio.count {
            let end = min(offset + frameSize, activeAudio.count)
            let frame = activeAudio[offset..<end]
            if StreamingAudio.rms(frame) >= threshold {
                hasSpeechInActiveWindow = true
                trailingSilenceSamples = 0
            } else if hasSpeechInActiveWindow {
                trailingSilenceSamples += end - offset
            }
            offset = end
        }
        if !hasSpeechInActiveWindow && activeAudio.count > preRollSamples {
            activeAudio.removeFirst(activeAudio.count - preRollSamples)
        }
    }

    private static func findQuietSplitIndex(in audio: [Float], maxLength: Int, searchSamples: Int) -> Int {
        let limit = min(audio.count, maxLength)
        guard searchSamples > 0, limit > searchSamples else { return limit }
        let step = min(1600, max(160, searchSamples / 4))
        let start = max(step, limit - searchSamples)
        guard start + step <= limit else { return limit }
        var bestIndex = limit
        var bestEnergy = Float.greatestFiniteMagnitude
        var i = start
        while i + step <= limit {
            var sum: Float = 0
            for j in i..<(i + step) {
                let s = audio[j]
                sum += s * s
            }
            if sum < bestEnergy {
                bestEnergy = sum
                bestIndex = i + step / 2
            }
            i += step
        }
        return bestIndex
    }
}

@available(macOS 26, iOS 26, *)
public actor AppleStreamingTranscriber: StreamingTranscriber {
    private let language: String
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<String, Error>?
    private var converter: AVAudioConverter?
    private var format: AVAudioFormat?
    private var reservedLocale: Locale?

    public init(language: String) { self.language = language }

    public func prepare(partial: @escaping @Sendable (String) -> Void,
                        utterance: @escaping @Sendable (String) -> Void) async throws {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: language == "es" ? "es-MX" : "en-US")) else {
            throw TranscriberError.modelLoadFailed("Apple speech does not support this device or locale")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if !(await AssetInventory.reservedLocales.contains(locale)) {
            try await AssetInventory.reserve(locale: locale)
            reservedLocale = locale
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: StreamingAudio.format) else {
            throw TranscriberError.modelLoadFailed("Apple speech has no compatible audio format")
        }
        self.format = format
        if format != StreamingAudio.format {
            guard let converter = AVAudioConverter(from: StreamingAudio.format, to: format) else {
                throw TranscriberError.modelLoadFailed("Cannot convert audio for Apple speech")
            }
            self.converter = converter
        }
        let (input, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(32))
        self.continuation = continuation
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        results = Task {
            var segments: [(start: Double, end: Double, text: String)] = []
            for try await result in transcriber.results {
                let start = result.range.start.seconds, end = CMTimeRangeGetEnd(result.range).seconds
                segments.removeAll { $0.start == start || ($0.start < end && $0.end > start) }
                segments.append((start, end, String(result.text.characters)))
                segments.sort { $0.start < $1.start }
                let text = segments.map(\.text).joined()
                partial(text)
                if result.isFinal { utterance(text) }
            }
            return segments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: input)
    }

    public func append(_ samples: [Float]) throws {
        guard let continuation, let format else { throw TranscriberError.modelLoadFailed("Apple speech not prepared") }
        let input = try StreamingAudio.buffer(samples)
        let buffer: AVAudioPCMBuffer
        if let converter {
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * format.sampleRate / 16000)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw TranscriberError.inferenceFailed("Cannot allocate Apple speech audio")
            }
            var consumed = false, error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true; status.pointee = .haveData; return input
            }
            if let error { throw error }
            guard converted.frameLength > 0 else { return }
            buffer = converted
        } else { buffer = input }
        switch continuation.yield(AnalyzerInput(buffer: buffer)) {
        case .enqueued: break
        case .dropped: throw TranscriberError.inferenceFailed("Apple speech input queue overflowed")
        case .terminated: throw TranscriberError.inferenceFailed("Apple speech input closed early")
        @unknown default: throw TranscriberError.inferenceFailed("Unknown Apple speech input state")
        }
    }

    public func finish() async throws -> String {
        guard let analyzer, let results else { throw TranscriberError.modelLoadFailed("Apple speech not prepared") }
        continuation?.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await results.value
    }

    public func cleanup() async {
        continuation?.finish()
        await analyzer?.cancelAndFinishNow()
        results?.cancel()
        if let reservedLocale { _ = await AssetInventory.release(reservedLocale: reservedLocale) }
        reservedLocale = nil; analyzer = nil; results = nil; continuation = nil; converter = nil; format = nil
    }
}
