import SpeechCore
import Foundation
import FluidAudio
import Darwin

/// File-based protocol keeps native runtime logs separate from machine-readable results.
/// This entry point never creates the menu bar app or changes the clipboard/settings.
enum BenchmarkWorker {
    struct Model: Decodable {
        let id: String
        let engine: String
    }
    struct Case: Decodable {
        let id: String
        let audio: String?
        let language: String
        let copies: Int
        let silenceSeconds: Double?
    }
    struct Job: Decodable {
        let model: Model
        let cases: [Case]
        let repetitions: Int
        let startSignal: String?
        let vocabulary: [String]?
    }

    @MainActor
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--benchmark-job") else { return false }
        guard args.count > index + 1,
              let outputIndex = args.firstIndex(of: "--benchmark-output"), args.count > outputIndex + 1 else {
            fputs("Expected --benchmark-job input.json --benchmark-output results.jsonl\n", stderr)
            exit(2)
        }
        let input = args[index + 1]
        let output = args[outputIndex + 1]
        Task {
            do {
                let job = try JSONDecoder().decode(Job.self, from: Data(contentsOf: URL(fileURLWithPath: input)))
                if job.model.engine == "phonon25" {
                    try PhononBenchmarkWorker.replaceProcess(job: job, output: output)
                }
                if job.model.engine == "tinyASR" {
                    try TinyASRBenchmarkWorker.replaceProcess(job: job, output: output)
                }
                if MLXAudioBenchmarkWorker.engines.contains(job.model.engine) {
                    try MLXAudioBenchmarkWorker.replaceProcess(job: job, output: output)
                }
                FileManager.default.createFile(atPath: output, contents: nil)
                let file = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
                defer { try? file.close() }
                func emit(_ record: [String: Any]) throws {
                    var record = record
                    record["model"] = job.model.id
                    var data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                    data.append(10)
                    try file.write(contentsOf: data)
                    try file.synchronize()
                }
                if let model = ComparisonModel(rawValue: job.model.engine), model.isStreaming {
                    try await StreamingComparisonWorker.run(job: job, model: model, emit: emit)
                    exit(0)
                }
                var transcriber: Transcriber?
                switch job.model.engine {
                case "parakeetUltra": transcriber = makeTranscriber(for: .parakeetUltra)
                case "qwen": transcriber = QwenTranscriber()
                default: throw TranscriberError.modelLoadFailed("Unknown benchmark engine: \(job.model.engine)")
                }
                let preparation = ContinuousClock.now
                try await transcriber!.prepare()
                if let vocabulary = job.vocabulary, !vocabulary.isEmpty {
                    await transcriber!.updateVocabulary(vocabulary)
                }
                let prepareSeconds = seconds(since: preparation)
                try emit(["type": "prepared", "prepare_seconds": prepareSeconds,
                          "peak_rss_bytes": peakRSS()])
                if let signal = job.startSignal {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(900))
                    while !FileManager.default.fileExists(atPath: signal) {
                        guard ContinuousClock.now < deadline else {
                            throw TranscriberError.inferenceFailed("Timed out waiting for comparison start")
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                for test in job.cases {
                    do {
                        let conversion = ContinuousClock.now
                        let samples = try loadSamples(test)
                        let conversionSeconds = seconds(since: conversion)
                        guard let language = DictationLanguage(rawValue: test.language) else {
                            throw TranscriberError.inferenceFailed("Invalid language")
                        }
                        for iteration in 0..<max(1, job.repetitions) {
                            if let signal = job.startSignal {
                                try emit(["type": "iteration_ready", "iteration": iteration])
                                let deadline = ContinuousClock.now.advanced(by: .seconds(900))
                                while !FileManager.default.fileExists(atPath: "\(signal)-\(iteration)") {
                                    guard ContinuousClock.now < deadline else {
                                        throw TranscriberError.inferenceFailed("Timed out waiting for comparison repetition")
                                    }
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            }
                            let start = ContinuousClock.now
                            let text = try await transcriber!.transcribe(samples, language: language)
                            let elapsed = seconds(since: start)
                            try emit(["type": "result", "case": test.id, "iteration": iteration,
                                      "audio_seconds": Double(samples.count) / 16000,
                                      "conversion_seconds": conversionSeconds,
                                      "transcribe_seconds": elapsed, "prepare_seconds": prepareSeconds,
                                      "peak_rss_bytes": peakRSS(), "text": text])
                        }
                    } catch {
                        try emit(["type": "case_error", "case": test.id, "error": String(describing: error)])
                    }
                }
                // Release native contexts before exit runs process-global Metal destructors.
                transcriber = nil
                exit(0)
            } catch {
                fputs("Benchmark failed: \(error)\n", stderr)
                exit(1)
            }
        }
        return true
    }

    /// Shared conversion keeps Phonon and the native models on identical 16 kHz input.
    static func loadSamples(_ test: Case) throws -> [Float] {
        if let silence = test.silenceSeconds {
            guard silence > 0, silence <= 3600 else {
                throw TranscriberError.inferenceFailed("Invalid silence duration")
            }
            return [Float](repeating: 0, count: Int(silence * 16000))
        }
        guard let audio = test.audio, (1...100).contains(test.copies) else {
            throw TranscriberError.inferenceFailed("Invalid benchmark audio/copies")
        }
        let original = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: audio))
        guard !original.isEmpty else { throw TranscriberError.inferenceFailed("Empty audio") }
        return Array(repeating: original, count: test.copies).flatMap { $0 }
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let components = (ContinuousClock.now - start).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    /// macOS reports ru_maxrss in bytes; this is the process lifetime high-water mark.
    private static func peakRSS() -> Int64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int64(usage.ru_maxrss)
    }
}
