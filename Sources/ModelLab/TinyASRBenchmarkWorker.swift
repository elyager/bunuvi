import Foundation
import SpeechCore
import Darwin

/// Isolated TinyASR C-API worker (Rust libtinyasr.dylib + quantized INT4 Zipformer models).
enum TinyASRBenchmarkWorker {
    static var rootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/tinyasr")
    }

    static var libraryURL: URL {
        if let path = ProcessInfo.processInfo.environment["BUNUVI_TINYASR_LIB"] {
            return URL(fileURLWithPath: path)
        }
        return rootURL.appendingPathComponent("libtinyasr.dylib")
    }

    static var modelsDirectoryURL: URL {
        if let path = ProcessInfo.processInfo.environment["BUNUVI_TINYASR_MODELS"] {
            return URL(fileURLWithPath: path)
        }
        return rootURL.appendingPathComponent("models")
    }

    static func replaceProcess(job: BenchmarkWorker.Job, output: String) throws -> Never {
        let lib = libraryURL
        let modelsDir = modelsDirectoryURL
        guard FileManager.default.fileExists(atPath: lib.path) else {
            throw TranscriberError.modelLoadFailed(
                "TinyASR library missing at \(lib.path). Run make setup-tinyasr in the Bunuvi project, or set BUNUVI_TINYASR_LIB.")
        }
        guard FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("en-es-it-pt.tzf").path) else {
            throw TranscriberError.modelLoadFailed(
                "TinyASR models missing in \(modelsDir.path). Run make setup-tinyasr in the Bunuvi project, or set BUNUVI_TINYASR_MODELS.")
        }
        guard let script = Bundle.module.url(forResource: "tinyasr_worker", withExtension: "py") else {
            throw TranscriberError.modelLoadFailed("TinyASR worker resource missing. Rebuild with make model-lab.")
        }
        let python = "/usr/bin/python3"
        let directory = URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("tinyasr-input")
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
        let arguments = [python, script.path, "--benchmark-job", convertedJob.path,
                         "--benchmark-output", output, "--lib", lib.path, "--models-dir", modelsDir.path]
        let strings = arguments.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var argv = strings + [nil]
        argv.withUnsafeMutableBufferPointer { buffer in
            _ = execv(python, buffer.baseAddress!)
        }
        throw TranscriberError.modelLoadFailed("Could not start TinyASR worker: \(String(cString: strerror(errno)))")
    }
}
