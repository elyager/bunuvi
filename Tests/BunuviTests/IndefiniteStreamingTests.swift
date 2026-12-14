@testable import Bunuvi
@testable import SpeechCore
import XCTest

final class IndefiniteStreamingTests: XCTestCase {
    func testLiveStreamOptionsDisableCapAndDiskFile() {
        XCTAssertFalse(AudioCaptureOptions.liveStream.persistToDisk)
        XCTAssertNil(AudioCaptureOptions.liveStream.maxDurationSeconds)
        XCTAssertTrue(AudioCaptureOptions.batch.persistToDisk)
        XCTAssertEqual(AudioCaptureOptions.batch.maxDurationSeconds, AudioRecorder.maxRecordingDurationSeconds)
    }

    func testNemotronStreamingDropsIdleSilenceAndRotatesOnPause() async throws {
        let provider = FakeNemotronProvider(outputs: ["first phrase", "second phrase"])
        let streaming = NemotronStreamingTranscriber(
            language: .en,
            pauseCommitSeconds: 0.2,
            maxWindowSeconds: 2.0,
            silenceRMSThreshold: 0.003,
            makeProvider: { provider }
        )

        var partials: [String] = []
        var utterances: [String] = []
        try await streaming.prepare(
            partial: { partials.append($0) },
            utterance: { utterances.append($0) }
        )

        // Feed 1.0s of pure idle silence before speech — session should receive at most pre-roll (0) until speech arrives.
        try await streaming.append([Float](repeating: 0.0, count: 16000))
        XCTAssertEqual(provider.sessions.count, 1)
        XCTAssertEqual(provider.sessions[0].steppedSamples, 0)

        // Utterance 1: 0.2s speech (flushes 0.5s pre-roll + speech) then 0.2s silence -> commits & rotates session.
        try await streaming.append([Float](repeating: 0.2, count: 3200))
        XCTAssertGreaterThan(provider.sessions[0].steppedSamples, 0)
        try await streaming.append([Float](repeating: 0.0, count: 3200))

        XCTAssertTrue(provider.sessions[0].isFinished)
        XCTAssertEqual(provider.sessions.count, 2, "Should rotate to a fresh Nemotron session after pause commit")
        XCTAssertEqual(utterances, ["first phrase"])

        // Utterance 2: fresh session accumulates independently.
        try await streaming.append([Float](repeating: 0.2, count: 3200))
        let finalText = try await streaming.finish()
        XCTAssertEqual(finalText, "first phrase second phrase")
        XCTAssertEqual(utterances, ["first phrase", "first phrase second phrase"])
        XCTAssertFalse(partials.isEmpty)
    }

    func testNemotronStreamingRotatesAtMaxWindowDuringContinuousSpeech() async throws {
        let provider = FakeNemotronProvider(outputs: ["chunk one", "chunk two", "tail"])
        let streaming = NemotronStreamingTranscriber(
            language: .en,
            pauseCommitSeconds: 0.2,
            maxWindowSeconds: 0.4,
            silenceRMSThreshold: 0.003,
            makeProvider: { provider }
        )

        var utterances: [String] = []
        try await streaming.prepare(partial: { _ in }, utterance: { utterances.append($0) })

        // Feed 1.0s of continuous speech (0.4s max window = 6400 samples).
        for _ in 0..<5 {
            try await streaming.append([Float](repeating: 0.25, count: 3200))
        }

        XCTAssertGreaterThanOrEqual(provider.sessions.count, 2)
        let firstMax = provider.sessions.dropLast().map(\.steppedSamples).max() ?? 0
        XCTAssertLessThanOrEqual(firstMax, 9600, "Each Nemotron session window must stay bounded")
        let finalText = try await streaming.finish()
        XCTAssertTrue(finalText.hasPrefix("chunk one chunk two"))
        XCTAssertEqual(utterances.last, finalText)
    }

    func testLiveTranscriptSegmentsScalesAcrossLongCumulativeTranscripts() {
        var segments = LiveTranscriptSegments()
        let words = (0..<1200).map { "word\($0)" }
        let prefixText = words.joined(separator: " ")

        XCTAssertEqual(segments.receive(prefixText), prefixText)
        segments.commitCurrentSegment()

        // Slight revision across an early word in a long session must still stay bounded & align tail accurately.
        var revised = words
        revised[10] = "changed"
        revised.append("brandnew")
        let after = segments.receive(revised.joined(separator: " "))
        XCTAssertEqual(after, " brandnew")
    }

    private final class FakeNemotronSession: NemotronStreamSession {
        let fixedText: String
        private(set) var text = ""
        private(set) var isFinished = false
        private(set) var steppedSamples = 0

        init(fixedText: String) {
            self.fixedText = fixedText
        }

        func step(_ samples: [Float]) {
            steppedSamples += samples.count
            text = fixedText
        }

        func finish() {
            isFinished = true
        }
    }

    private final class FakeNemotronProvider: NemotronModelProviding {
        private let outputs: [String]
        private(set) var sessions: [FakeNemotronSession] = []

        init(outputs: [String]) {
            self.outputs = outputs
        }

        func load() async throws {}

        func makeSession(language: DictationLanguage) -> (any NemotronStreamSession)? {
            let idx = sessions.count
            let label = idx < outputs.count ? outputs[idx] : "utterance \(idx + 1)"
            let session = FakeNemotronSession(fixedText: label)
            sessions.append(session)
            return session
        }
    }
}
