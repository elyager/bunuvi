import Foundation
import SpeechCore
import Darwin

/// Isolated Python mlx-audio worker for evaluating Cohere Transcribe 2.0 (8-bit and Nano).
enum MLXAudioBenchmarkWorker {
    static let engines: Set<String> = [
        "cohereTranscribe2",
        "cohereTranscribe2Nano",
    ]

    static var pythonURL: URL {
        if let path = ProcessInfo.processInfo.environment["BUNUVI_MLX_AUDIO_PYTHON"] {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/mlx-audio-venv/bin/python3")
    }

    static func replaceProcess(job: BenchmarkWorker.Job, output: String) throws -> Never {
        let python = pythonURL
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw TranscriberError.modelLoadFailed(
                "mlx-audio runtime missing. Run make setup-mlx-audio in the Bunuvi project, or set BUNUVI_MLX_AUDIO_PYTHON to its Python executable.")
        }
        guard let script = Bundle.module.url(forResource: "mlx_audio_worker", withExtension: "py") else {
            throw TranscriberError.modelLoadFailed("mlx-audio worker resource missing. Rebuild with make model-lab.")
        }
        let directory = URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("mlx-audio-input")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var payload: [String: Any] = ["model": ["id": job.model.id, "engine": job.model.engine],
                                      "repetitions": job.repetitions]
        if let signal = job.startSignal { payload["startSignal"] = signal }
        if let vocabulary = job.vocabulary, !vocabulary.isEmpty { payload["vocabulary"] = vocabulary }
        payload["cases"] = job.cases.enumerated().map { index, test -> [String: Any] in
            var record: [String: Any] = ["id": test.id, "language": test.language]
            do {
                let start = ContinuousClock.now
                let samples = try BenchmarkWorker.loadSamples(test)
                let elapsed = (ContinuousClock.now - start).components
                record["conversion_seconds"] = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let file = directory.appendingPathComponent("\(index).f32")
                try samples.withUnsafeBytes { try Data($0).write(to: file) }
                record["samples"] = file.path
            } catch {
                record["error"] = error.localizedDescription
            }
            return record
        }
        let convertedJob = directory.appendingPathComponent("job.json")
        try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]).write(to: convertedJob)
        let arguments = [python.path, script.path, "--benchmark-job", convertedJob.path,
                         "--benchmark-output", output]
        let strings = arguments.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var argv = strings + [nil]
        argv.withUnsafeMutableBufferPointer { buffer in
            _ = execv(python.path, buffer.baseAddress!)
        }
        throw TranscriberError.modelLoadFailed("Could not start mlx-audio worker: \(String(cString: strerror(errno)))")
    }
}
