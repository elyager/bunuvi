import SpeechCore
import Foundation

/// Owns one prepared session and starts a fresh one for each subsequent dictation.
actor LiveStreamingTranscriber {
    private let engine: any StreamingTranscriber
    private let relay = PartialRelay()
    private var prepared = false
    private var running = false

    init(engine: any StreamingTranscriber) { self.engine = engine }

    static func make(engine: LiveEngine = .native, language: DictationLanguage) throws -> LiveStreamingTranscriber {
        switch engine {
        case .cohereTranscribe2Nano:
            return LiveStreamingTranscriber(engine: CohereStreamingTranscriber(language: language))
        case .native:
            if language == .auto {
                return LiveStreamingTranscriber(engine: NemotronStreamingTranscriber())
            }
            guard #available(macOS 26, *) else {
                throw TranscriberError.modelLoadFailed("English and Spanish live streaming require macOS 26 or newer")
            }
            return LiveStreamingTranscriber(engine: AppleStreamingTranscriber(language: language.rawValue))
        }
    }

    func prepare() async throws {
        guard !prepared else { return }
        do {
            try await engine.prepare(partial: { [relay] in relay.send($0) }, utterance: { _ in })
            prepared = true
        } catch {
            await engine.cleanup()
            throw error
        }
    }

    func transcribe(_ audio: AsyncThrowingStream<[Float], Error>,
                    partial: @escaping @Sendable (String) -> Void) async throws -> String {
        guard !running else { throw TranscriberError.inferenceFailed("Live dictation is already running") }
        running = true
        relay.set(partial)
        do {
            try await prepare()
            for try await samples in audio {
                try Task.checkCancellation()
                try await engine.append(samples)
            }
            try Task.checkCancellation()
            let text = try await engine.finish()
            relay.set(nil)
            await engine.cleanup()
            prepared = false
            running = false
            return text
        } catch {
            relay.set(nil)
            await engine.cleanup()
            prepared = false
            running = false
            throw error
        }
    }

    func cleanup() async {
        relay.set(nil)
        await engine.cleanup()
        prepared = false
    }

    /// Model callbacks can arrive on another actor. Forward them in callback order.
    private final class PartialRelay: @unchecked Sendable {
        private let lock = NSLock()
        private var callback: (@Sendable (String) -> Void)?

        func set(_ callback: (@Sendable (String) -> Void)?) {
            lock.lock()
            defer { lock.unlock() }
            self.callback = callback
        }

        func send(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            callback?(text)
        }
    }
}
