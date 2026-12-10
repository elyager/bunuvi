@testable import SpeechCore
import XCTest
@testable import ModelLab

final class StreamingComparisonTests: XCTestCase {
    func testStreamingCatalogKeepsProductionChoicesSeparate() {
        XCTAssertEqual(ComparisonModel.allCases.filter { !$0.isStreaming }.map(\.rawValue),
                       Engine.allCases.map(\.rawValue) + ["phonon25"])
        XCTAssertEqual(ComparisonModel.allCases.filter(\.isStreaming).count, 4)
        XCTAssertEqual(ComparisonModel.allCases, [
            .cohereTranscribe2, .cohereTranscribe2Nano,
            .parakeetUltra, .qwen, .phonon25,
            .streamCohereNano, .streamAppleEnglish, .streamAppleSpanish, .streamNemotron,
        ])
        XCTAssertFalse(ComparisonModel.cohereTranscribe2.isLegacy)
        XCTAssertFalse(ComparisonModel.cohereTranscribe2Nano.isLegacy)
        XCTAssertTrue(ComparisonModel.parakeetUltra.isLegacy)
        XCTAssertTrue(ComparisonModel.qwen.isLegacy)
        XCTAssertTrue(ComparisonModel.phonon25.isLegacy)
        XCTAssertTrue(ComparisonModel.streamCohereNano.detail.contains("mlx-audio"))
        XCTAssertNoThrow(try ComparisonModel.streamCohereNano.makeStreamingEngine(language: .es))
        XCTAssertTrue(ComparisonModel.streamAppleSpanish.detail.contains("Spanish"))
        XCTAssertTrue(ComparisonModel.streamNemotron.detail.contains("mixed"))
        XCTAssertThrowsError(try ComparisonModel.parakeetUltra.makeStreamingEngine())
        XCTAssertThrowsError(try ComparisonModel.phonon25.makeStreamingEngine())
        XCTAssertThrowsError(try ComparisonModel.cohereTranscribe2.makeStreamingEngine())
        XCTAssertTrue(ComparisonModel.phonon25.detail.contains("ignores"))
    }

    func testTimelineDropsEmptyDuplicateAndOutOfSessionCallbacks() {
        let timeline = StreamingComparisonWorker.Timeline()
        timeline.record("ignored")
        XCTAssertTrue(timeline.snapshot().isEmpty)
        timeline.begin(at: .now)
        timeline.record(" "); timeline.record("Hello"); timeline.record("Hello "); timeline.record("Hello world")
        XCTAssertEqual(timeline.end().map(\.text), ["Hello", "Hello world"])
        timeline.record("too late")
        XCTAssertEqual(timeline.snapshot().count, 2)
        timeline.begin(at: .now)
        XCTAssertTrue(timeline.end().isEmpty)
    }

    @MainActor
    func testPacedStreamingPreservesSamplesAndCapturesPartialMetrics() async throws {
        let engine = FixtureStream()
        let timeline = StreamingComparisonWorker.Timeline()
        try await engine.prepare(partial: { timeline.record($0) }, utterance: { _ in })
        var events: [StreamingPartial] = []
        let measured = try await StreamingComparisonWorker.measure(
            samples: [Float](repeating: 0.25, count: 4800), engine: engine, timeline: timeline,
            sessionPrepareSeconds: 0.5, onPartial: { events.append($0) })
        let received = await engine.received
        XCTAssertEqual(received, 4800)
        XCTAssertGreaterThanOrEqual(measured.seconds, 0.3)
        XCTAssertEqual(measured.text, "Final 4800")
        XCTAssertEqual(events, measured.metrics.partials)
        XCTAssertEqual(events.map(\.text), ["Samples 1600", "Samples 3200", "Samples 4800"])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(measured.metrics.firstPartialSeconds), 0.08)
        XCTAssertEqual(measured.metrics.updatesDuringAudio, 2)
        XCTAssertEqual(measured.metrics.sessionPrepareSeconds, 0.5)
        XCTAssertGreaterThanOrEqual(measured.metrics.finalDelaySeconds, 0)
        let data = try JSONEncoder().encode(measured.metrics)
        XCTAssertEqual(try JSONDecoder().decode(StreamingMetrics.self, from: data), measured.metrics)
    }

    @MainActor
    func testSlowStreamingReportsBacklogWithoutDroppingAudio() async throws {
        let engine = FixtureStream(delay: .milliseconds(150))
        let timeline = StreamingComparisonWorker.Timeline()
        try await engine.prepare(partial: { timeline.record($0) }, utterance: { _ in })
        let measured = try await StreamingComparisonWorker.measure(
            samples: [Float](repeating: 0, count: 3200), engine: engine, timeline: timeline,
            sessionPrepareSeconds: 0, onPartial: { _ in })
        let received = await engine.received
        XCTAssertEqual(received, 3200)
        XCTAssertGreaterThan(measured.metrics.maxBacklogSeconds, 0.15)
        XCTAssertGreaterThan(measured.metrics.finalDelaySeconds, 0.15)
    }

    private actor FixtureStream: StreamingTranscriber {
        var received = 0
        let delay: Duration
        var callback: (@Sendable (String) -> Void)?
        init(delay: Duration = .zero) { self.delay = delay }
        func prepare(partial: @escaping @Sendable (String) -> Void,
                     utterance: @escaping @Sendable (String) -> Void) { callback = partial; received = 0 }
        func append(_ samples: [Float]) async throws {
            if delay != .zero { try await Task.sleep(for: delay) }
            received += samples.count
            callback?("Samples \(received)")
        }
        func finish() -> String { "Final \(received)" }
        func cleanup() { callback = nil }
    }
}
