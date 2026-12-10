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
        let countBeforeChunk = await fake.calls.count
        XCTAssertEqual(countBeforeChunk, 0)

        // Another 1600 samples reaches 0.2s (3200 samples) -> first prefix decode.
        try await streaming.append([Float](repeating: 0.1, count: 1600))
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

    func testLiveStreamingFactorySupportsCohereNanoAcrossLanguages() throws {
        for language in DictationLanguage.allCases {
            _ = try LiveStreamingTranscriber.make(engine: .cohereTranscribe2Nano, language: language)
        }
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
        var prepareCount = 0
        var calls: [Call] = []

        func prepare() async throws {
            prepareCount += 1
        }

        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            calls.append(Call(sampleCount: samples.count, language: language))
            return "\(language.rawValue):\(samples.count)"
        }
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
