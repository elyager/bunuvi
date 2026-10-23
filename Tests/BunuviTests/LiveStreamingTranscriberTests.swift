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

    enum TestError: Error { case backlog }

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
