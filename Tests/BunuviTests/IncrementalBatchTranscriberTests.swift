@testable import SpeechCore
import XCTest

final class IncrementalBatchTranscriberTests: XCTestCase {
    private actor CountingStubTranscriber: Transcriber {
        var calls: [Int] = []
        var responses: [String]
        var failOnCallIndex: Int?

        init(responses: [String], failOnCallIndex: Int? = nil) {
            self.responses = responses
            self.failOnCallIndex = failOnCallIndex
        }

        func prepare() async throws {}

        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            let idx = calls.count
            calls.append(samples.count)
            if failOnCallIndex == idx {
                throw TranscriberError.inferenceFailed("simulated chunk failure")
            }
            return idx < responses.count ? responses[idx] : "chunk-\(idx)"
        }

        func transcribe(_ audio: RecordedAudio, language: DictationLanguage) async throws -> String {
            try await transcribe(try audio.loadSamples(), language: language)
        }
    }

    private static func speech(seconds: Double) -> [Float] {
        let count = Int(seconds * AudioRecorder.sampleRate)
        return (0..<count).map { i in Float(sin(Double(i) * 0.08)) * 0.25 }
    }

    private static func silence(seconds: Double) -> [Float] {
        Array(repeating: Float(0), count: Int(seconds * AudioRecorder.sampleRate))
    }

    func testCommitsPauseBoundedChunkInBackgroundAndOnlyDecodesTailOnFinish() async throws {
        let stub = CountingStubTranscriber(responses: ["First sentence.", "Second sentence."])
        let router = AutoTranscriber(nano: stub, ultra: stub)
        try await router.prepare()

        let session = IncrementalBatchTranscriber(
            router: router,
            language: .en,
            pauseCommitSeconds: 0.5,
            minChunkSeconds: 2.0,
            maxWindowSeconds: 12.0
        )

        // Feed 2.5s of speech followed by 0.6s pause -> triggers background commit #1.
        await session.append(Self.speech(seconds: 2.5))
        await session.append(Self.silence(seconds: 0.6))
        try await Task.sleep(for: .milliseconds(50))

        let bgChunks = await session.backgroundChunkCount
        XCTAssertEqual(bgChunks, 1)

        // Feed trailing 1.5s of speech, then finish -> only tail is decoded at stop time.
        await session.append(Self.speech(seconds: 1.5))
        let outcome = try await session.finish()

        XCTAssertEqual(outcome.text, "First sentence. Second sentence.")
        let callSizes = await stub.calls
        XCTAssertEqual(callSizes.count, 2)
        XCTAssertLessThan(callSizes[1], Int(2.0 * AudioRecorder.sampleRate))
    }

    func testFallsBackToFullAudioIfBackgroundChunkFails() async throws {
        let stub = CountingStubTranscriber(responses: ["unused", "Full fallback transcript."], failOnCallIndex: 0)
        let router = AutoTranscriber(nano: stub, ultra: stub)
        try await router.prepare()

        let session = IncrementalBatchTranscriber(
            router: router,
            language: .en,
            pauseCommitSeconds: 0.5,
            minChunkSeconds: 2.0,
            maxWindowSeconds: 12.0
        )

        let fullAudio = Self.speech(seconds: 2.5) + Self.silence(seconds: 0.6) + Self.speech(seconds: 1.0)
        await session.append(Self.speech(seconds: 2.5))
        await session.append(Self.silence(seconds: 0.6))
        try await Task.sleep(for: .milliseconds(50))

        let outcome = try await session.finish(fallbackAudio: RecordedAudio(samples: fullAudio))
        XCTAssertEqual(outcome.text, "Full fallback transcript.")
    }
}
