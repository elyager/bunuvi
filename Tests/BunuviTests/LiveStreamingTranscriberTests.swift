@testable import SpeechCore
import XCTest
@testable import Bunuvi

final class LiveStreamingTranscriberTests: XCTestCase {
    func testAudioIsConsumedBeforeStopAndNextDictationStartsFresh() async throws {
        let engine = FakeStreamingEngine()
        let streaming = LiveStreamingTranscriber(engine: engine)
        try await streaming.prepare()
        for _ in 0..<2 {
            let received = expectation(description: "Partial arrived before recording ended")
            let (audio, input) = AsyncThrowingStream<[Float], Error>.makeStream()
            let task = Task {
                try await streaming.transcribe(audio) { text in
                    XCTAssertEqual(text, "live text")
                    received.fulfill()
                }
            }
            input.yield([0.25, 0.5])
            await fulfillment(of: [received], timeout: 2)
            let beforeStop = await engine.counts()
            XCTAssertEqual(beforeStop.finishes, beforeStop.prepares - 1)
            input.finish()
            let text = try await task.value
            XCTAssertEqual(text, "final text")
        }
        let counts = await engine.counts()
        XCTAssertEqual(counts.prepares, 2)
        XCTAssertEqual(counts.appends, 2)
        XCTAssertEqual(counts.finishes, 2)
        XCTAssertEqual(counts.cleanups, 2)
    }

    func testInputFailureCleansUpWithoutReturningPartialAsFinal() async throws {
        let engine = FakeStreamingEngine()
        let streaming = LiveStreamingTranscriber(engine: engine)
        let (audio, input) = AsyncThrowingStream<[Float], Error>.makeStream()
        input.finish(throwing: TestError.backlog)
        do {
            _ = try await streaming.transcribe(audio, partial: { _ in })
            XCTFail("Expected input failure")
        } catch TestError.backlog { } catch { XCTFail("Unexpected error: \(error)") }
        let counts = await engine.counts()
        XCTAssertEqual(counts.finishes, 0)
        XCTAssertEqual(counts.cleanups, 1)
    }

    func testCancellationCleansUpWithoutFinalizing() async throws {
        let engine = FakeStreamingEngine()
        let streaming = LiveStreamingTranscriber(engine: engine)
        try await streaming.prepare()
        let (audio, _) = AsyncThrowingStream<[Float], Error>.makeStream()
        let task = Task { try await streaming.transcribe(audio, partial: { _ in }) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { } catch { XCTFail("Unexpected error: \(error)") }
        let counts = await engine.counts()
        XCTAssertEqual(counts.finishes, 0)
        XCTAssertGreaterThanOrEqual(counts.cleanups, 1)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testCohereStreamingDecodesRollingPrefixAndFlushesRemainingAudio() async throws {
        let fake = FakeBatchTranscriber()
        let streaming = CohereStreamingTranscriber(language: .es, chunkSeconds: 0.2, transcriber: fake)
        let partialBox = TextBox()
        let utteranceBox = TextBox()
        try await streaming.prepare(
            partial: { partialBox.append($0) },
            utterance: { utteranceBox.append($0) }
        )

        // 1600 samples = 0.1s (< 0.2s chunk), should not decode yet.
        try await streaming.append([Float](repeating: 0.1, count: 1600))
        try await Task.sleep(for: .milliseconds(30))
        let countBeforeChunk = await fake.calls.count
        XCTAssertEqual(countBeforeChunk, 0)

        // Another 1600 samples reaches 0.2s (3200 samples) -> first prefix decode.
        try await streaming.append([Float](repeating: 0.1, count: 1600))
        try await waitUntil { await fake.calls.count == 1 && partialBox.values.count == 1 }
        let firstCalls = await fake.calls
        XCTAssertEqual(firstCalls.count, 1)
        XCTAssertEqual(firstCalls[0].sampleCount, 3200)
        XCTAssertEqual(firstCalls[0].language, .es)
        XCTAssertEqual(partialBox.values, ["es:3200"])

        // Trailing 800 samples (< 0.2s) -> decoded on finish() with full 4000-sample prefix.
        try await streaming.append([Float](repeating: 0.1, count: 800))
        let finalText = try await streaming.finish()
        XCTAssertEqual(finalText, "es:4000")
        XCTAssertEqual(partialBox.values, ["es:3200", "es:4000"])
        XCTAssertEqual(utteranceBox.values, ["es:4000"])

        // Cleanup resets session audio while keeping the prepared transcriber warm.
        await streaming.cleanup()
        try await streaming.prepare(partial: { _ in }, utterance: { _ in })
        let emptyFinal = try await streaming.finish()
        XCTAssertEqual(emptyFinal, "")
        let prepareCount = await fake.prepareCount
        XCTAssertEqual(prepareCount, 2)
    }

    func testCohereStreamingCommitsOnSpeechPauseAndDropsCommittedAudio() async throws {
        let fake = FakeBatchTranscriber(outputs: ["first phrase", "first phrase", "second phrase"])
        let streaming = CohereStreamingTranscriber(
            language: .en,
            chunkSeconds: 0.2,
            maxWindowSeconds: 1.0,
            pauseCommitSeconds: 0.2,
            transcriber: fake
        )
        let utteranceBox = TextBox()
        try await streaming.prepare(partial: { _ in }, utterance: { utteranceBox.append($0) })

        // Utterance 1: 0.2s speech then 0.2s silence -> commits and drops audio.
        try await streaming.append([Float](repeating: 0.2, count: 3200))
        try await waitUntil { await fake.calls.count >= 1 }
        try await streaming.append([Float](repeating: 0.0, count: 3200))
        try await waitUntil { utteranceBox.values == ["first phrase"] }

        let bufferedAfterPause = await streaming.bufferedSampleCount
        XCTAssertEqual(bufferedAfterPause, 0, "Committed audio should be dropped from RAM after pause commit")

        // Utterance 2: 0.2s speech -> decoded independently without re-sending utterance 1 audio.
        try await streaming.append([Float](repeating: 0.2, count: 3200))
        let finalText = try await streaming.finish()
        XCTAssertEqual(finalText, "first phrase second phrase")
        XCTAssertEqual(utteranceBox.values, ["first phrase", "first phrase second phrase"])
        let calls = await fake.calls
        XCTAssertEqual(calls.last?.sampleCount, 3200)
    }

    func testCohereStreamingSplitsNonstopSpeechAtMaxWindowWithoutUnboundedGrowth() async throws {
        let fake = FakeBatchTranscriber()
        let streaming = CohereStreamingTranscriber(
            language: .en,
            chunkSeconds: 0.1,
            maxWindowSeconds: 0.4,
            pauseCommitSeconds: 1.0,
            transcriber: fake
        )
        let utteranceBox = TextBox()
        try await streaming.prepare(partial: { _ in }, utterance: { utteranceBox.append($0) })

        // Feed 1.2s of nonstop speech (3x maxWindowSeconds) with brief quieter dips.
        for i in 0..<12 {
            let amp: Float = (i % 4 == 3) ? 0.02 : 0.25
            try await streaming.append([Float](repeating: amp, count: 1600))
            try await Task.sleep(for: .milliseconds(15))
        }
        try await waitUntil { !utteranceBox.values.isEmpty }
        let bufferedBeforeFinish = await streaming.bufferedSampleCount
        XCTAssertLessThanOrEqual(bufferedBeforeFinish, 6400, "Active audio buffer must stay bounded")

        let finalText = try await streaming.finish()
        XCTAssertFalse(finalText.isEmpty)
        let maxCallSamples = await fake.calls.map(\.sampleCount).max() ?? 0
        XCTAssertLessThanOrEqual(maxCallSamples, 6400, "No decode should exceed maxWindowSamples")
    }

    func testCohereStreamingAppendDoesNotBlockOnSlowDecode() async throws {
        let fake = FakeBatchTranscriber(delay: .milliseconds(120))
        let streaming = CohereStreamingTranscriber(
            language: .en,
            chunkSeconds: 0.1,
            maxWindowSeconds: 2.0,
            transcriber: fake
        )
        try await streaming.prepare(partial: { _ in }, utterance: { _ in })

        let start = ContinuousClock.now
        for _ in 0..<8 {
            try await streaming.append([Float](repeating: 0.2, count: 1600))
        }
        let appendElapsed = ContinuousClock.now - start
        XCTAssertLessThan(appendElapsed, .milliseconds(80), "append() must not block waiting on slow inference")

        let finalText = try await streaming.finish()
        XCTAssertEqual(finalText, "en:12800")
    }

    func testCohereStreamingTranscribesQuietMicrophoneSpeech() async throws {
        let fake = FakeBatchTranscriber(outputs: ["quiet mic works"])
        let streaming = CohereStreamingTranscriber(language: .en, chunkSeconds: 0.2, transcriber: fake)
        let partialBox = TextBox()
        try await streaming.prepare(partial: { partialBox.append($0) }, utterance: { _ in })

        // Quiet microphone RMS (~0.008, typical for peak ~0.03) must still trigger streaming decodes.
        try await streaming.append([Float](repeating: 0.008, count: 3200))
        try await waitUntil { partialBox.values == ["quiet mic works"] }
        let finalText = try await streaming.finish()
        XCTAssertEqual(finalText, "quiet mic works")
    }

    func testAdaptiveNoiseFloorAdaptsToUltraQuietRoomAndLoudAmbientNoise() {
        var floor = AdaptiveNoiseFloor()
        // Quiet room (0.0004 RMS) lowers the floor so ultra-quiet whispering (0.0018 RMS) is speech.
        for _ in 0..<25 {
            XCTAssertFalse(floor.evaluate(rms: 0.0004))
        }
        XCTAssertLessThan(floor.threshold, 0.0015)
        XCTAssertTrue(floor.evaluate(rms: 0.0018))

        // Confirmed non-speech loud ambient noise (0.02 RMS) raises the floor.
        for _ in 0..<40 {
            XCTAssertFalse(floor.evaluate(rms: 0.02, isConfirmedNonSpeech: true))
        }
        XCTAssertGreaterThan(floor.noiseFloor, 0.01)
        XCTAssertFalse(floor.evaluate(rms: 0.02))
    }

    func testSileroWhisperConditioningBoostsQuietSpeechWithoutAmplifyingDeadSilence() {
        let deadSilence = [Float](repeating: 0.0002, count: 64)
        XCTAssertEqual(SileroVoiceActivityDetector.conditionForWhisper(deadSilence), deadSilence)

        let quietWhisper = [Float](repeating: 0.006, count: 64)
        let boosted = SileroVoiceActivityDetector.conditionForWhisper(quietWhisper)
        XCTAssertGreaterThan(boosted[0], 0.1)
        XCTAssertLessThanOrEqual(boosted[0], 0.251)

        let loudSpeech = [Float](repeating: 0.4, count: 64)
        XCTAssertEqual(SileroVoiceActivityDetector.conditionForWhisper(loudSpeech), loudSpeech)
    }

    func testCohereStreamingUsesVADToRejectLoudNoiseAndAcceptUltraQuietWhisper() async throws {
        let fake = FakeBatchTranscriber(outputs: ["ultra quiet whisper"])
        let vad = FakeVAD()
        let streaming = CohereStreamingTranscriber(
            language: .en,
            chunkSeconds: 0.2,
            transcriber: fake,
            vad: vad
        )
        let partialBox = TextBox()
        try await streaming.prepare(partial: { partialBox.append($0) }, utterance: { _ in })

        // Loud non-speech background noise (0.25 RMS, VAD prob = 0.05) should not trigger decodes.
        await vad.setNextProbability(0.05)
        try await streaming.append([Float](repeating: 0.25, count: 3200))
        try await Task.sleep(for: .milliseconds(30))
        let noiseCalls = await fake.calls.count
        XCTAssertEqual(noiseCalls, 0, "VAD-rejected loud noise must not trigger transcription")

        // Ultra-quiet whisper (0.0015 RMS, VAD prob = 0.7) should trigger transcription cleanly.
        await vad.setNextProbability(0.7)
        try await streaming.append([Float](repeating: 0.0015, count: 3200))
        try await waitUntil { partialBox.values == ["ultra quiet whisper"] }
        let finalText = try await streaming.finish()
        XCTAssertEqual(finalText, "ultra quiet whisper")
    }

    enum TestError: Error { case backlog }

    final class TextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ value: String) {
            lock.lock(); defer { lock.unlock() }
            storage.append(value)
        }
        var values: [String] {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
    }

    actor FakeBatchTranscriber: Transcriber {
        struct Call: Equatable {
            let sampleCount: Int
            let language: DictationLanguage
        }
        private let outputs: [String]
        private let delay: Duration
        var prepareCount = 0
        var calls: [Call] = []

        init(outputs: [String] = [], delay: Duration = .zero) {
            self.outputs = outputs
            self.delay = delay
        }

        func prepare() async throws {
            prepareCount += 1
        }

        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            let index = calls.count
            calls.append(Call(sampleCount: samples.count, language: language))
            if delay > .zero {
                try await Task.sleep(for: delay)
            }
            if index < outputs.count {
                return outputs[index]
            }
            return "\(language.rawValue):\(samples.count)"
        }
    }

    actor FakeVAD: VoiceActivityDetector {
        private var nextProb: Float?
        func setNextProbability(_ value: Float?) { nextProb = value }
        func prepare() async throws {}
        func reset() async {}
        func speechProbability(for samples: [Float]) async -> Float? { nextProb }
    }

    actor FakeStreamingEngine: StreamingTranscriber {
        private var partial: (@Sendable (String) -> Void)?
        private var prepares = 0
        private var appends = 0
        private var finishes = 0
        private var cleanups = 0

        func prepare(partial: @escaping @Sendable (String) -> Void,
                     utterance: @escaping @Sendable (String) -> Void) {
            prepares += 1
            self.partial = partial
        }
        func append(_ samples: [Float]) {
            appends += 1
            partial?("live text")
        }
        func finish() -> String { finishes += 1; return "final text" }
        func cleanup() { cleanups += 1; partial = nil }
        func counts() -> (prepares: Int, appends: Int, finishes: Int, cleanups: Int) {
            (prepares, appends, finishes, cleanups)
        }
    }
}
