import Foundation

/// Transcribes completed pause-bounded (or max-window) chunks in the background during
/// standard batch dictation so that releasing the hotkey only needs to decode the final
/// trailing chunk (or returns immediately if the final pause was already committed).
package actor IncrementalBatchTranscriber {
    package static let defaultPauseCommitSeconds = 0.85
    package static let defaultMinChunkSeconds = 6.0
    package static let defaultMaxWindowSeconds = 16.0
    package static let defaultSplitSearchSeconds = 4.0
    package static let defaultSilenceRMSThreshold: Float = 0.004
    private static let silentTailRMSThreshold: Float = 0.003

    private let router: AutoTranscriber
    private let language: DictationLanguage
    private let pauseCommitSamples: Int
    private let minChunkSamples: Int
    private let maxWindowSamples: Int
    private let splitSearchSamples: Int
    private let silenceRMSThreshold: Float

    private var activeAudio: [Float] = []
    private var hasSpeechInBuffer = false
    private var trailingSilenceSamples = 0
    private var committedChunks: [String] = []
    private var lastEngine: Engine = .cohereTranscribe2Nano
    private var backgroundTask: Task<Void, Never>?
    private var backgroundError: Error?
    private var isCancelled = false

    /// Number of background chunks committed before `finish()` was called (useful for benchmarks/tests).
    package private(set) var backgroundChunkCount = 0

    package init(
        router: AutoTranscriber,
        language: DictationLanguage = .auto,
        pauseCommitSeconds: Double = defaultPauseCommitSeconds,
        minChunkSeconds: Double = defaultMinChunkSeconds,
        maxWindowSeconds: Double = defaultMaxWindowSeconds,
        splitSearchSeconds: Double = defaultSplitSearchSeconds,
        silenceRMSThreshold: Float = defaultSilenceRMSThreshold
    ) {
        self.router = router
        self.language = language
        let rate = AudioRecorder.sampleRate
        self.pauseCommitSamples = max(1600, Int(pauseCommitSeconds * rate))
        self.minChunkSamples = max(1600, Int(minChunkSeconds * rate))
        self.maxWindowSamples = max(self.minChunkSamples * 2, Int(maxWindowSeconds * rate))
        self.splitSearchSamples = min(Int(splitSearchSeconds * rate), self.maxWindowSamples / 2)
        self.silenceRMSThreshold = silenceRMSThreshold
    }

    package func append(_ samples: [Float]) {
        guard !isCancelled, !samples.isEmpty else { return }

        let energy = StreamingAudio.rms(samples)
        let isSpeech = energy >= silenceRMSThreshold
        activeAudio.append(contentsOf: samples)

        if isSpeech {
            hasSpeechInBuffer = true
            trailingSilenceSamples = 0
        } else if hasSpeechInBuffer {
            trailingSilenceSamples += samples.count
        }

        if backgroundTask == nil, backgroundError == nil, shouldCommitBackgroundChunk() {
            backgroundTask = Task { await self.drainReadyChunks() }
        }
    }

    package func cancel() {
        isCancelled = true
        backgroundTask?.cancel()
        backgroundTask = nil
        activeAudio.removeAll(keepingCapacity: false)
        committedChunks.removeAll(keepingCapacity: false)
        hasSpeechInBuffer = false
        trailingSilenceSamples = 0
    }

    /// Waits for any in-flight background chunk, decodes only the remaining trailing speech,
    /// and returns the combined `TranscriptionOutcome`. Falls back to `fallbackAudio` if a
    /// background chunk failed.
    package func finish(fallbackAudio: RecordedAudio? = nil) async throws -> TranscriptionOutcome {
        if let task = backgroundTask {
            await task.value
            backgroundTask = nil
        }

        if let error = backgroundError {
            backgroundError = nil
            if let fallbackAudio, !fallbackAudio.isEmpty {
                Log.asr.error("IncrementalBatchTranscriber background chunk failed (\(error.localizedDescription, privacy: .public)); falling back to full-audio batch")
                return try await router.transcribeAuto(fallbackAudio, language: language)
            }
            throw error
        }

        // If no background chunks ran and a disk-backed recording is available, transcribe it directly.
        if committedChunks.isEmpty, activeAudio.isEmpty, let fallbackAudio, !fallbackAudio.isEmpty {
            return try await router.transcribeAuto(fallbackAudio, language: language)
        }

        if hasSpeechInBuffer, !activeAudio.isEmpty, StreamingAudio.rms(activeAudio) >= Self.silentTailRMSThreshold {
            let tail = activeAudio
            activeAudio.removeAll(keepingCapacity: false)
            hasSpeechInBuffer = false
            trailingSilenceSamples = 0
            let outcome = try await router.transcribeAuto(tail, language: language)
            lastEngine = outcome.engine
            let trimmed = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                committedChunks.append(trimmed)
            }
        } else {
            activeAudio.removeAll(keepingCapacity: false)
            hasSpeechInBuffer = false
            trailingSilenceSamples = 0
        }

        let separator = (language == .ja || language == .zh) ? "" : " "
        let combined = committedChunks.joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines)
        let detected = LanguageDetector.detect(in: combined)
        let resolved: DetectedLanguage = (detected == .unknown && language != .auto && !combined.isEmpty)
            ? .single(language)
            : detected
        return TranscriptionOutcome(text: combined, engine: lastEngine, detectedLanguage: resolved)
    }

    private func shouldCommitBackgroundChunk() -> Bool {
        guard hasSpeechInBuffer else { return false }
        if activeAudio.count >= maxWindowSamples { return true }
        if activeAudio.count >= minChunkSamples && trailingSilenceSamples >= pauseCommitSamples { return true }
        return false
    }

    private func drainReadyChunks() async {
        defer { backgroundTask = nil }
        while !isCancelled, !Task.isCancelled, backgroundError == nil, shouldCommitBackgroundChunk() {
            let splitIndex: Int
            if activeAudio.count >= maxWindowSamples {
                splitIndex = Self.findQuietSplitIndex(
                    in: activeAudio,
                    maxLength: maxWindowSamples,
                    searchSamples: splitSearchSamples
                )
            } else {
                // Keep 150ms of trailing silence in the next chunk as pre-roll so the
                // split always lands cleanly inside the pause, never clipping a word onset.
                let keepTail = min(2400, trailingSilenceSamples / 2)
                splitIndex = max(0, activeAudio.count - keepTail)
            }
            guard splitIndex > 0 else { break }

            let chunk = Array(activeAudio.prefix(splitIndex))
            activeAudio.removeFirst(splitIndex)
            if activeAudio.isEmpty {
                hasSpeechInBuffer = false
                trailingSilenceSamples = 0
            } else {
                hasSpeechInBuffer = StreamingAudio.rms(activeAudio) >= silenceRMSThreshold
                trailingSilenceSamples = hasSpeechInBuffer ? 0 : activeAudio.count
            }

            do {
                let outcome = try await router.transcribeAuto(chunk, language: language)
                guard !isCancelled, !Task.isCancelled else { return }
                lastEngine = outcome.engine
                backgroundChunkCount += 1
                let trimmed = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    committedChunks.append(trimmed)
                }
            } catch is CancellationError {
                return
            } catch {
                if !isCancelled {
                    backgroundError = error
                }
                return
            }
        }
    }

    package static func findQuietSplitIndex(
        in samples: [Float],
        maxLength: Int,
        searchSamples: Int
    ) -> Int {
        let upper = min(samples.count, maxLength)
        let window = 1600 // 100 ms at 16 kHz
        guard upper > window * 2 else { return upper }
        let searchStart = max(window, upper - max(window * 2, searchSamples))
        var bestIndex = upper
        var bestEnergy = Float.greatestFiniteMagnitude
        var start = searchStart
        while start + window <= upper {
            let energy = StreamingAudio.rms(samples[start..<(start + window)])
            if energy < bestEnergy {
                bestEnergy = energy
                bestIndex = start + window / 2
            }
            start += window / 2
        }
        return bestIndex
    }
}
