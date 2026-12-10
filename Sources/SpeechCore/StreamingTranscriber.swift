import AVFoundation
import FluidAudio
import Foundation
import MLXAudioSTT
import Speech

/// Shared streaming speech interface for live dictation and model comparisons.
package protocol StreamingTranscriber: Actor {
    func prepare(partial: @escaping @Sendable (String) -> Void,
                 utterance: @escaping @Sendable (String) -> Void) async throws
    func append(_ samples: [Float]) async throws
    func finish() async throws -> String
    func cleanup() async
}

package enum StreamingAudio {
    package static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                     sampleRate: 16000, channels: 1, interleaved: false)!

    package static func buffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else {
            throw TranscriberError.inferenceFailed("Empty streaming audio packet")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}

package actor NemotronStreamingTranscriber: StreamingTranscriber {
    package init() {}
    package static let modelID = "mlx-community/nemotron-3.5-asr-streaming-0.6b"
    private var model: NemotronASRModel?
    private var session: NemotronASRStreamSession?
    private var partial: (@Sendable (String) -> Void)?

    package func prepare(partial: @escaping @Sendable (String) -> Void,
                 utterance: @escaping @Sendable (String) -> Void) async throws {
        if model == nil {
            model = try await NemotronASRModel.fromPretrained(Self.modelID)
        }
        session = model?.makeStreamSession(language: "auto")
        self.partial = partial
    }

    package func append(_ samples: [Float]) throws {
        guard let session, !session.isFinished else {
            throw TranscriberError.inferenceFailed("Nemotron streaming session is not active")
        }
        session.step(samples)
        partial?(session.text)
    }

    package func finish() throws -> String {
        guard let session else { throw TranscriberError.modelLoadFailed("Nemotron not prepared") }
        session.finish()
        return session.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package func cleanup() {
        session = nil
        partial = nil
        // Retain the loaded model; each dictation starts with fresh decoder state.
    }
}

/// Rolling-prefix live streaming over Cohere Transcribe 2.0 Nano (8-bit).
/// Retranscribes accumulated audio at each chunk boundary so context and boundary words stay accurate.
package actor CohereStreamingTranscriber: StreamingTranscriber {
    package static let defaultChunkSeconds = 2.0
    private let transcriber: any Transcriber
    private let language: DictationLanguage
    private let chunkSamples: Int
    private var audio: [Float] = []
    private var decodedSamples = 0
    private var text = ""
    private var partial: (@Sendable (String) -> Void)?
    private var utterance: (@Sendable (String) -> Void)?

    package init(language: DictationLanguage = .auto,
                 chunkSeconds: Double = defaultChunkSeconds,
                 transcriber: (any Transcriber)? = nil) {
        self.language = language
        self.chunkSamples = max(1600, Int(chunkSeconds * AudioRecorder.sampleRate))
        self.transcriber = transcriber ?? CohereTranscriber(variant: .nano)
    }

    package func prepare(partial: @escaping @Sendable (String) -> Void,
                         utterance: @escaping @Sendable (String) -> Void) async throws {
        try await transcriber.prepare()
        audio.removeAll(keepingCapacity: true)
        decodedSamples = 0
        text = ""
        self.partial = partial
        self.utterance = utterance
    }

    package func append(_ samples: [Float]) async throws {
        guard !samples.isEmpty else { return }
        audio.append(contentsOf: samples)
        if audio.count - decodedSamples >= chunkSamples {
            try await decodePrefix()
        }
    }

    package func finish() async throws -> String {
        guard !audio.isEmpty else { return "" }
        if decodedSamples < audio.count || text.isEmpty {
            try await decodePrefix()
        }
        let finalText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalText.isEmpty {
            utterance?(finalText)
        }
        return finalText
    }

    package func cleanup() {
        audio.removeAll()
        decodedSamples = 0
        text = ""
        partial = nil
        utterance = nil
        // Retain the warm Cohere worker process; each dictation starts with fresh audio.
    }

    private func decodePrefix() async throws {
        let count = audio.count
        let hypothesis = try await transcriber.transcribe(audio, language: language)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        decodedSamples = count
        if !hypothesis.isEmpty {
            text = hypothesis
            partial?(hypothesis)
        }
    }
}

@available(macOS 26, *)
package actor AppleStreamingTranscriber: StreamingTranscriber {
    private let language: String
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<String, Error>?
    private var converter: AVAudioConverter?
    private var format: AVAudioFormat?
    private var reservedLocale: Locale?

    package init(language: String) { self.language = language }

    package func prepare(partial: @escaping @Sendable (String) -> Void,
                 utterance: @escaping @Sendable (String) -> Void) async throws {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: language == "es" ? "es-MX" : "en-US")) else {
            throw TranscriberError.modelLoadFailed("Apple speech does not support this device or locale")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                           reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        let alreadyReserved = await AssetInventory.reservedLocales.contains(locale)
        if !alreadyReserved {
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
                let start = result.range.start.seconds
                let end = CMTimeRangeGetEnd(result.range).seconds
                // A volatile range replaces its previous hypothesis. Preserve earlier finals.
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

    package func append(_ samples: [Float]) throws {
        guard let continuation, let format else {
            throw TranscriberError.modelLoadFailed("Apple speech not prepared")
        }
        let input = try StreamingAudio.buffer(samples)
        let buffer: AVAudioPCMBuffer
        if let converter {
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * format.sampleRate / 16000)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw TranscriberError.inferenceFailed("Cannot allocate Apple speech audio")
            }
            var consumed = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            guard converted.frameLength > 0 else { return }
            buffer = converted
        } else { buffer = input }
        switch continuation.yield(AnalyzerInput(buffer: buffer)) {
        case .enqueued: break
        case .dropped:
            throw TranscriberError.inferenceFailed("Apple speech input queue overflowed")
        case .terminated:
            throw TranscriberError.inferenceFailed("Apple speech input closed early")
        @unknown default:
            throw TranscriberError.inferenceFailed("Unknown Apple speech input state")
        }
    }

    package func finish() async throws -> String {
        guard let analyzer, let results else { throw TranscriberError.modelLoadFailed("Apple speech not prepared") }
        continuation?.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await results.value
    }

    package func cleanup() async {
        continuation?.finish()
        await analyzer?.cancelAndFinishNow()
        results?.cancel()
        if let reservedLocale { _ = await AssetInventory.release(reservedLocale: reservedLocale) }
        reservedLocale = nil
        analyzer = nil
        results = nil
        continuation = nil
        converter = nil
        format = nil
    }
}
