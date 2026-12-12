import Foundation
import SpeechCore

/// Owns one prepared streaming session and starts a fresh one for each dictation.
actor LiveStreamingTranscriber {
    private let engine: any StreamingTranscriber
    private let relay = PartialRelay()
    private var prepared = false
    private var running = false

    init(engine: any StreamingTranscriber) { self.engine = engine }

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
            await reset()
            return text
        } catch {
            await reset()
            throw error
        }
    }

    func cleanup() async {
        relay.set(nil)
        await engine.cleanup()
        prepared = false
    }

    private func reset() async {
        await cleanup()
        running = false
    }

    private final class PartialRelay: @unchecked Sendable {
        private let lock = NSLock()
        private var callback: (@Sendable (String) -> Void)?
        func set(_ cb: (@Sendable (String) -> Void)?) { lock.withLock { callback = cb } }
        func send(_ text: String) { lock.withLock { callback?(text) } }
    }
}
