import SpeechCore
import Darwin
import FluidAudio
import Foundation

/// Paced input measures live model behavior on the identical audio used by batch workers.
enum StreamingComparisonWorker {
    @MainActor
    static func run(job: BenchmarkWorker.Job, model: ComparisonModel,
                    emit: ([String: Any]) throws -> Void) async throws {
        guard job.cases.count == 1, (1...7).contains(job.repetitions) else {
            throw TranscriberError.inferenceFailed("Streaming comparisons support one recording and one to seven repetitions")
        }
        let language = DictationLanguage(rawValue: job.cases[0].language) ?? .auto
        let engine = try model.makeStreamingEngine(language: language)
        let timeline = Timeline()
        do {
            var preparation = ContinuousClock.now
            try await engine.prepare(partial: { timeline.record($0) }, utterance: { _ in })
            let initialPrepare = seconds(since: preparation)
            try emit(["type": "prepared", "prepare_seconds": initialPrepare, "peak_rss_bytes": peakRSS()])
            if let signal = job.startSignal { try await wait(for: signal) }
            for test in job.cases {
                guard let audio = test.audio, test.copies == 1, test.silenceSeconds == nil else {
                    throw TranscriberError.inferenceFailed("Streaming comparisons require one saved audio recording")
                }
                let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: audio))
                guard !samples.isEmpty, samples.count <= 1_920_000 else {
                    throw TranscriberError.inferenceFailed("Streaming audio must be between zero and 120 seconds")
                }
                for iteration in 0..<max(1, job.repetitions) {
                    var sessionPrepare = initialPrepare
                    if iteration > 0 {
                        preparation = .now
                        try await engine.prepare(partial: { timeline.record($0) }, utterance: { _ in })
                        sessionPrepare = seconds(since: preparation)
                    }
                    try emit(["type": "iteration_ready", "iteration": iteration])
                    if let signal = job.startSignal { try await wait(for: "\(signal)-\(iteration)") }
                    let measurement = try await measure(samples: samples, engine: engine, timeline: timeline,
                        sessionPrepareSeconds: sessionPrepare) { partial in
                        try emit(["type": "partial", "iteration": iteration, "seconds": partial.seconds, "text": partial.text])
                    }
                    let data = try JSONEncoder().encode(measurement.metrics)
                    let metrics = try JSONSerialization.jsonObject(with: data)
                    try emit(["type": "result", "case": test.id, "iteration": iteration,
                              "text": measurement.text, "transcribe_seconds": measurement.seconds,
                              "audio_seconds": Double(samples.count) / 16000, "prepare_seconds": initialPrepare,
                              "peak_rss_bytes": peakRSS(), "streaming": metrics])
                    await engine.cleanup()
                }
            }
        } catch {
            try? emit(["type": "case_error", "error": error.localizedDescription])
            await engine.cleanup()
            throw error
        }
    }

    struct Measurement {
        let text: String
        let seconds: Double
        let metrics: StreamingMetrics
    }

    @MainActor
    static func measure(samples: [Float], engine: any StreamingTranscriber, timeline: Timeline,
                        sessionPrepareSeconds: Double,
                        onPartial: (StreamingPartial) throws -> Void) async throws -> Measurement {
        let audioSeconds = Double(samples.count) / 16000
        let start = ContinuousClock.now
        timeline.begin(at: start)
        var emitted = 0
        var maxBacklog = 0.0
        func flushPartials() throws {
            let partials = timeline.snapshot()
            for partial in partials.dropFirst(emitted) { try onPartial(partial) }
            emitted = partials.count
        }
        for offset in stride(from: 0, to: samples.count, by: 1600) {
            try Task.checkCancellation()
            let end = min(offset + 1600, samples.count)
            let target = Double(end) / 16000
            try await ContinuousClock().sleep(until: start.advanced(by: .seconds(target)))
            try await engine.append(Array(samples[offset..<end]))
            maxBacklog = max(maxBacklog, seconds(since: start) - target)
            try flushPartials()
        }
        let flushStart = ContinuousClock.now
        let text = try await engine.finish()
        let elapsed = seconds(since: start)
        let flush = seconds(since: flushStart)
        try flushPartials()
        let partials = timeline.end()
        return Measurement(text: text, seconds: elapsed, metrics: StreamingMetrics(
            firstPartialSeconds: partials.first?.seconds,
            updatesDuringAudio: partials.filter { $0.seconds < audioSeconds }.count,
            finalDelaySeconds: max(0, elapsed - audioSeconds), flushSeconds: flush,
            maxBacklogSeconds: max(0, maxBacklog), sessionPrepareSeconds: sessionPrepareSeconds, partials: partials))
    }

    private static func wait(for path: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(900))
        while !FileManager.default.fileExists(atPath: path) {
            guard ContinuousClock.now < deadline else {
                throw TranscriberError.inferenceFailed("Timed out waiting for streaming comparison start")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let duration = (ContinuousClock.now - start).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }
    private static func peakRSS() -> Int64 {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage); return Int64(usage.ru_maxrss)
    }

    final class Timeline: @unchecked Sendable {
        private let lock = NSLock()
        private var start: ContinuousClock.Instant?
        private var partials: [StreamingPartial] = []
        func begin(at start: ContinuousClock.Instant) {
            lock.lock(); defer { lock.unlock() }
            self.start = start; partials = []
        }
        func record(_ text: String) {
            lock.lock(); defer { lock.unlock() }
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let start, !text.isEmpty, text != partials.last?.text else { return }
            partials.append(StreamingPartial(seconds: StreamingComparisonWorker.seconds(since: start), text: text))
        }
        func snapshot() -> [StreamingPartial] {
            lock.lock(); defer { lock.unlock() }; return partials
        }
        func end() -> [StreamingPartial] {
            lock.lock(); defer { lock.unlock() }; start = nil; return partials
        }
    }
}
