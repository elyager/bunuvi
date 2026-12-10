import SpeechCore
import AVFoundation
import Foundation
import FluidAudio

/// Isolated streaming probes. Partial events contain the entire transcript so far.
/// This does not insert text into another app or change the selected dictation engine.
@MainActor
enum StreamingExperiment {
    enum Backend: String {
        case apple = "--stream-apple"
        case nemotron = "--stream-nemotron"
        case cohereNano = "--stream-cohere-nano"
        case ultra = "--stream-ultra"

        var model: String {
            switch self {
            case .apple: return "apple-speech-transcriber"
            case .nemotron: return NemotronStreamingTranscriber.modelID
            case .cohereNano: return CohereTranscriber.Variant.nano.modelID
            case .ultra: return "parakeet-ultra-" + UltraTranscriber.revision
            }
        }
    }

    struct Options {
        let file: URL?
        let seconds: Double
        let language: String
        let modelDirectory: URL?
        let chunkSeconds: Double
        let cumulative: Bool

        init(arguments: [String], backend: Backend = .apple) throws {
            var file: URL?
            var seconds = 20.0
            var modelDirectory: URL?
            var chunkSeconds = 2.0
            var cumulative = false
            var language = (backend == .nemotron || backend == .cohereNano) ? "auto" : "en"
            var seen = Set<String>()
            var index = 0
            while index < arguments.count {
                let flag = arguments[index]
                let extraFlags: [String]
                switch backend {
                case .ultra: extraFlags = ["--model-path", "--chunk-seconds", "--strategy"]
                case .cohereNano: extraFlags = ["--chunk-seconds"]
                case .apple, .nemotron: extraFlags = []
                }
                let allowed = ["--file", "--seconds", "--lang"] + extraFlags
                guard allowed.contains(flag), seen.insert(flag).inserted,
                      index + 1 < arguments.count else {
                    throw ProbeError.invalidArguments
                }
                let value = arguments[index + 1]
                if flag == "--file" {
                    guard !value.hasPrefix("--") else { throw ProbeError.invalidArguments }
                    file = URL(fileURLWithPath: value)
                } else if flag == "--model-path" {
                    guard !value.hasPrefix("--") else { throw ProbeError.invalidArguments }
                    modelDirectory = URL(fileURLWithPath: value)
                } else if flag == "--chunk-seconds" {
                    guard let duration = Double(value), duration.isFinite,
                          duration >= 0.1, duration <= 30 else { throw ProbeError.invalidArguments }
                    chunkSeconds = duration
                } else if flag == "--strategy" {
                    guard ["chunks", "prefix"].contains(value) else { throw ProbeError.invalidArguments }
                    cumulative = value == "prefix"
                } else if flag == "--lang" {
                    guard (backend == .nemotron && value == "auto")
                        || (backend == .apple && ["en", "es"].contains(value))
                        || ((backend == .ultra || backend == .cohereNano) && ["auto", "en", "es"].contains(value)) else { throw ProbeError.invalidArguments }
                    language = value
                } else {
                    guard let duration = Double(value), duration.isFinite,
                          duration > 0, duration <= 120 else { throw ProbeError.invalidArguments }
                    seconds = duration
                }
                index += 2
            }
            self.file = file
            self.seconds = seconds
            self.language = language
            guard backend != .ultra || modelDirectory != nil else { throw ProbeError.invalidArguments }
            self.modelDirectory = modelDirectory
            self.chunkSeconds = chunkSeconds
            self.cumulative = cumulative
        }
    }

    enum ProbeError: LocalizedError {
        case invalidArguments, microphoneDenied, audioBacklog, emptyAudio

        var errorDescription: String? {
            switch self {
            case .invalidArguments: return "Use --stream-apple|--stream-nemotron|--stream-cohere-nano|--stream-ultra [--file audio.wav] [--seconds 20] [--lang en|es|auto]. Ultra requires --model-path directory; accepts --chunk-seconds 0.1...30 and --strategy chunks|prefix. Cohere Nano accepts --chunk-seconds 0.1...30 and --lang auto|en|es. Apple: en/es; Nemotron: auto. Seconds must be > 0 and <= 120."
            case .microphoneDenied: return "Microphone access is required for the live probe. File mode needs no microphone permission."
            case .audioBacklog: return "Streaming could not keep up with microphone audio; stopped rather than dropping samples."
            case .emptyAudio: return "The audio file contains no samples."
            }
        }
    }

    static func runIfRequested() -> Bool {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let flag = arguments.first else { return false }
        guard let backend = Backend(rawValue: flag) else {
            if flag.hasPrefix("--stream-") {
                fputs("Unsupported streaming model. Use --stream-apple, --stream-nemotron, --stream-cohere-nano, or --stream-ultra.\n", stderr)
                exit(2)
            }
            return false
        }
        if arguments == [flag, "--help"] {
            print("""
            Streaming experiments: --stream-apple, --stream-nemotron, --stream-cohere-nano, --stream-ultra.
            \(flag) [--seconds 20]                  Listen to the microphone.
            \(flag) --file audio.wav [--seconds 20] Replay a file at speech speed.
            Apple: --lang en (default) or es; macOS 26+; fixed locale per session.
            Nemotron: automatic/mixed language, native 1120 ms streaming context.
            Cohere Nano: rolling-prefix live streaming, --lang auto|en|es, --chunk-seconds 2.
            Ultra: --model-path directory --chunk-seconds 2 --strategy chunks|prefix --lang es.
            Ultra simulates streaming with independent chunks or repeated growing prefixes.
            Seconds must be > 0 and <= 120; file playback is capped to that duration.
            First use downloads missing assets. Apple manages its speech assets.
            Prints newline-delimited JSON. Each partial replaces the previous partial.
            Does not paste text or modify normal dictation settings.
            """)
            exit(0)
        }
        Task {
            var engine: (any StreamingTranscriber)?
            do {
                let options = try Options(arguments: Array(arguments.dropFirst()), backend: backend)
                // Request permission before downloading a model for an unusable mic probe.
                if options.file == nil {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw ProbeError.microphoneDenied
                    }
                }
                let reporter = Reporter(model: backend.model, language: options.language)
                reporter.emit(["type": "loading", "model": backend.model, "language": options.language])
                let manager: any StreamingTranscriber
                switch backend {
                case .nemotron: manager = NemotronStreamingTranscriber()
                case .cohereNano:
                    manager = CohereStreamingTranscriber(
                        language: DictationLanguage(rawValue: options.language) ?? .auto,
                        chunkSeconds: options.chunkSeconds)
                case .ultra:
                    manager = UltraStreamingProbe(directory: options.modelDirectory!,
                        chunkSeconds: options.chunkSeconds, cumulative: options.cumulative,
                        language: options.language)
                case .apple:
                    guard #available(macOS 26, *) else {
                        throw TranscriberError.modelLoadFailed("Apple streaming requires macOS 26 or newer")
                    }
                    manager = AppleStreamingTranscriber(language: options.language)
                }
                engine = manager
                let prepareStart = ContinuousClock.now
                try await manager.prepare(partial: { reporter.partial($0) }, utterance: { reporter.utterance($0) })
                reporter.prepared(since: prepareStart)
                if let file = options.file {
                    let samples = try AudioConverter().resampleAudioFile(file)
                    let limit = min(samples.count, Int(options.seconds * AudioRecorder.sampleRate))
                    guard limit > 0 else { throw ProbeError.emptyAudio }
                    reporter.begin(source: "paced_file")
                    let start = ContinuousClock.now
                    // Feed 100 ms packets only when that much audio would have arrived.
                    // Deadlines are absolute, so inference time does not stretch playback.
                    for offset in stride(from: 0, to: limit, by: 1600) {
                        let end = min(offset + 1600, limit)
                        try await ContinuousClock().sleep(
                            until: start.advanced(by: .seconds(Double(end) / AudioRecorder.sampleRate)))
                        if end == limit { reporter.endAudio() }
                        try await feed(Array(samples[offset..<end]), to: manager, reporter: reporter)
                    }
                } else {
                    try await listen(seconds: options.seconds, manager: manager, reporter: reporter)
                }
                reporter.endAudio()
                let flushStart = ContinuousClock.now
                let text = try await manager.finish()
                reporter.finish(text: text, flushStart: flushStart)
                await manager.cleanup()
                exit(0)
            } catch {
                await engine?.cleanup()
                fputs("Streaming experiment failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        return true
    }

    private static func feed(_ samples: [Float], to manager: any StreamingTranscriber,
                             reporter: Reporter) async throws {
        reporter.supplied(samples: samples.count)
        try await manager.append(samples)
    }

    private static func listen(seconds: Double, manager: any StreamingTranscriber,
                               reporter: Reporter) async throws {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream(
            bufferingPolicy: .bufferingOldest(32))
        let recorder = AudioRecorder()
        var recording = false
        reporter.begin(source: "microphone")
        try recorder.start { samples in
            if case .dropped = continuation.yield(samples) {
                continuation.finish(throwing: ProbeError.audioBacklog)
            }
        }
        recording = true
        let timeout = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            _ = recorder.stop()
            recording = false
            reporter.endAudio()
            continuation.finish()
        }
        defer {
            timeout.cancel()
            if recording { _ = recorder.stop() }
            continuation.finish()
        }
        for try await samples in stream {
            try await feed(samples, to: manager, reporter: reporter)
        }
    }

    /// FluidAudio callbacks run on its actor; protect metrics and serialize immediate output.
    private final class Reporter: @unchecked Sendable {
        private let model: String
        private let language: String
        private let lock = NSLock()
        private var start = ContinuousClock.now
        private var firstPartial: Double?
        private var partialsDuringAudio = 0
        private var audioSamples = 0
        private var audioEnded = false
        private var lastText = ""
        private var preparationSeconds = 0.0

        func prepared(since start: ContinuousClock.Instant) {
            preparationSeconds = Self.seconds(since: start)
            emit(["type": "prepared", "prepare_seconds": preparationSeconds])
        }

        init(model: String, language: String) {
            self.model = model
            self.language = language
        }

        func emit(_ event: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
            FileHandle.standardOutput.write(data + Data([10]))
        }

        func begin(source: String) {
            lock.lock()
            defer { lock.unlock() }
            start = .now
            emit(["type": "ready", "source": source, "model": model, "language": language])
        }

        func supplied(samples: Int) {
            lock.lock()
            defer { lock.unlock() }
            audioSamples += samples
        }

        func partial(_ transcript: String) {
            lock.lock()
            defer { lock.unlock() }
            let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != lastText else { return }
            lastText = text
            let elapsed = Self.seconds(since: start)
            if !audioEnded {
                if firstPartial == nil { firstPartial = elapsed }
                partialsDuringAudio += 1
            }
            emit(["type": "partial", "elapsed_seconds": elapsed, "text": text,
                  "audio_supplied_seconds": Double(audioSamples) / AudioRecorder.sampleRate,
                  "during_audio": !audioEnded])
        }

        func utterance(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            // Utterance callbacks are cumulative markers, not append-only segments.
            emit(["type": "utterance", "elapsed_seconds": Self.seconds(since: start), "text": text])
        }

        func endAudio() {
            lock.lock()
            defer { lock.unlock() }
            guard !audioEnded else { return }
            audioEnded = true
            emit(["type": "audio_ended", "elapsed_seconds": Self.seconds(since: start)])
        }

        func finish(text: String, flushStart: ContinuousClock.Instant) {
            lock.lock()
            defer { lock.unlock() }
            emit(["type": "final", "text": text,
                  "elapsed_seconds": Self.seconds(since: start),
                  "audio_seconds": Double(audioSamples) / AudioRecorder.sampleRate,
                  "prepare_seconds": preparationSeconds,
                  "first_partial_seconds": firstPartial.map { $0 as Any } ?? NSNull(),
                  "partial_updates_during_audio": partialsDuringAudio,
                  "flush_seconds": Self.seconds(since: flushStart)])
        }

        private static func seconds(since start: ContinuousClock.Instant) -> Double {
            let duration = (ContinuousClock.now - start).components
            return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        }
    }
}
