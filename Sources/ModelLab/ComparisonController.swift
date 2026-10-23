import SpeechCore
import AppKit
import AVFoundation
import CryptoKit
import Darwin
import FluidAudio
import Observation

@MainActor @Observable
final class ComparisonController {
    var first: ComparisonModel = .parakeetUltra
    var second: ComparisonModel = .qwen
    var language: DictationLanguage = .auto
    var mode = "Both"
    var repetitions = 3
    var passage: ComparisonPassages = .mixed
    var reference = ComparisonPassages.mixed.text
    var title = "Reading comparison"
    var runs: [ComparisonRun] = []
    var selectedID: UUID?
    var status = "Record a passage or import audio to begin."
    var error: String?
    var recording = false
    var busy = false
    var recordingStarted: Date?
    var audioURL: URL?
    var audioSeconds = 0.0
    var livePartials: [String: String] = [:]
    private var workerOutputs: [String: URL] = [:]
    private let recorder = AudioRecorder()
    private let store: ComparisonStore
    private let workerExecutable: URL?
    private var processes: [Process] = []
    private var stopRequested = false
    private var recordingLimit: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var temporaryAudio: URL?

    var selectedRun: ComparisonRun? { runs.first { $0.id == selectedID } }
    var canRun: Bool {
        !busy && !recording && first != second && first.available && second.available && audioURL != nil &&
        !TranscriptScore.words(reference).isEmpty && reference.count <= 12_000
    }

    init(store: ComparisonStore = ComparisonStore(), workerExecutable: URL? = nil) {
        self.store = store
        self.workerExecutable = workerExecutable
        do { runs = try store.load() }
        catch { self.error = "Could not load history: \(error.localizedDescription)" }
    }

    func startRecording() {
        guard !busy, !recording else { return }
        busy = true; stopRequested = false
        Task {
            defer { busy = false }
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard allowed else { error = "Enable Model Lab’s microphone access in System Settings."; return }
            guard !stopRequested else { return }
            do {
                player?.stop()
                try recorder.start()
                error = nil; audioURL = nil; audioSeconds = 0
                recording = true; recordingStarted = Date()
                status = "Read the passage naturally. Stop when finished (maximum two minutes)."
                recordingLimit = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(120))
                    guard !Task.isCancelled else { return }
                    self?.finishRecording()
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    func finishRecording() {
        guard recording else { return }
        recordingLimit?.cancel(); recordingLimit = nil
        let samples = recorder.stop()
        recording = false; recordingStarted = nil
        guard recorder.peak > 0.0001, !samples.isEmpty else {
            error = "No speech-level audio was captured. Check the microphone and try again."; return
        }
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("bunuvi-comparison-\(UUID().uuidString).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            try file.write(from: buffer)
            if let previous = temporaryAudio { try? FileManager.default.removeItem(at: previous) }
            temporaryAudio = url
            audioURL = url; audioSeconds = Double(samples.count) / 16000
            status = "Recording ready. Listen back and correct the reference if you misread a word, then run the test."
        } catch { self.error = "Could not save recording: \(error.localizedDescription)" }
    }

    func importAudio() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try AVAudioFile(forReading: url)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            guard duration > 0, duration <= 120 else { throw ComparisonError.message("Choose audio between zero and 120 seconds.") }
            audioURL = url; audioSeconds = duration; selectedID = nil; error = nil
            status = "Audio imported. Enter its reference transcript before running."
        } catch { self.error = error.localizedDescription }
    }

    func play(_ url: URL? = nil) {
        do {
            guard let source = url ?? audioURL else { return }
            player?.stop(); player = try AVAudioPlayer(contentsOf: source); player?.play()
        } catch { self.error = error.localizedDescription }
    }

    func useRun(_ run: ComparisonRun) {
        let directory = store.directory(for: run.id)
        let url = directory.appendingPathComponent("audio.wav")
        guard FileManager.default.fileExists(atPath: url.path) else { error = "This imported report has no reusable audio."; return }
        audioURL = url; audioSeconds = run.audioSeconds; reference = run.reference
        title = run.title; language = DictationLanguage(rawValue: run.language) ?? .auto
        selectedID = nil; status = "Saved audio and reference ready for another comparison."
    }

    func reveal(_ run: ComparisonRun) { NSWorkspace.shared.open(store.directory(for: run.id)) }
    func playRun(_ run: ComparisonRun) { play(store.directory(for: run.id).appendingPathComponent("audio.wav")) }

    func run() {
        guard canRun, let source = audioURL else { return }
        busy = true; stopRequested = false; error = nil; livePartials = [:]; workerOutputs = [:]; player?.stop()
        let engines = [first, second], selectedMode = mode, count = repetitions
        Task {
            defer { busy = false; processes = [] }
            do {
                let executable = workerExecutable ?? Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                var run = ComparisonRun(title: title, reference: reference, language: language.rawValue,
                    models: engines.map(\.rawValue), mode: selectedMode, repetitions: count,
                    audioSeconds: audioSeconds, audioSHA256: "", executableSHA256: try Self.hash(executable),
                    system: ProcessInfo.processInfo.operatingSystemVersionString,
                    physicalMemory: ProcessInfo.processInfo.physicalMemory,
                    processorCount: ProcessInfo.processInfo.processorCount)
                run.hardwareModel = Self.systemValue("hw.model")
                run.chip = Self.systemValue("machdep.cpu.brand_string")
                run.thermalState = ProcessInfo.processInfo.thermalState.rawValue
                run.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                let directory = store.directory(for: run.id)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                // Canonicalize once: both workers consume this exact same WAV.
                let samples = try await Task.detached {
                    try AudioConverter().resampleAudioFile(source)
                }.value
                guard !samples.isEmpty, samples.count <= 1_920_000 else {
                    throw ComparisonError.message("Audio must contain between zero and 120 seconds of samples.")
                }
                try Self.writeAudio(samples, to: directory.appendingPathComponent("audio.wav"))
                run.audioSeconds = Double(samples.count) / 16000
                run.audioSHA256 = try Self.hash(directory.appendingPathComponent("audio.wav"))
                try checkpoint(run)
                let phases = selectedMode == "Both" ? ["Individual", "Simultaneous"] : [selectedMode]
                for phase in phases {
                    if stopRequested { break }
                    status = "\(phase): preparing models and running \(count) repetitions…"
                    if phase == "Individual" {
                        for engine in engines {
                            if stopRequested { break }
                            let worker = try launch(engine, phase: phase, run: run, executable: executable, signal: nil)
                            await waitForWorkers([worker.process])
                            collect(worker, run: &run)
                            try checkpoint(run)
                        }
                    } else {
                        let signal = directory.appendingPathComponent("start-simultaneous")
                        var workers: [Worker] = []
                        do {
                            for engine in engines { workers.append(try launch(engine, phase: phase, run: run, executable: executable, signal: signal)) }
                        } catch {
                            workers.forEach { $0.process.terminate() }
                            throw error
                        }
                        let deadline = Date().addingTimeInterval(900)
                        while !stopRequested && Date() < deadline && workers.contains(where: { $0.process.isRunning && !isPrepared($0.output) }) {
                            refreshLivePartials()
                            try? await Task.sleep(for: .milliseconds(200))
                        }
                        // Both loaded models wait for this barrier before inference begins.
                        try Data().write(to: signal, options: .atomic)
                        if Date() >= deadline {
                            run.errors.append("Simultaneous preparation timed out after 15 minutes.")
                            workers.filter { $0.process.isRunning }.forEach { $0.process.terminate() }
                        }
                        for iteration in 0..<run.repetitions {
                            if stopRequested { break }
                            let passDeadline = Date().addingTimeInterval(900)
                            while !stopRequested && Date() < passDeadline && workers.contains(where: {
                                $0.process.isRunning && !isReady($0.output, iteration: iteration)
                            }) {
                                refreshLivePartials()
                                try? await Task.sleep(for: .milliseconds(50))
                            }
                            if stopRequested { break }
                            if Date() >= passDeadline {
                                run.errors.append("Simultaneous repetition \(iteration + 1) timed out.")
                                workers.filter { $0.process.isRunning }.forEach { $0.process.terminate() }
                                break
                            }
                            status = "Simultaneous: repetition \(iteration + 1) of \(run.repetitions)…"
                            try Data().write(to: URL(fileURLWithPath: "\(signal.path)-\(iteration)"), options: .atomic)
                        }
                        await waitForWorkers(workers.map(\.process))
                        for worker in workers { collect(worker, run: &run) }
                        try checkpoint(run)
                    }
                }
                run.status = stopRequested ? "Cancelled" : (run.errors.isEmpty ? "Complete" : "Incomplete")
                try checkpoint(run)
                status = "\(run.status). Audio, reference, results, and runtime logs saved locally."
            } catch {
                for process in processes where process.isRunning { process.terminate() }
                let wasCancelled = stopRequested
                stopRequested = true
                await waitForWorkers(processes)
                stopRequested = wasCancelled
                self.error = "Comparison failed: \(error.localizedDescription)"
                if let selected = selectedRun, selected.status == "Running" {
                    var failed = selected; failed.status = stopRequested ? "Cancelled" : "Failed"
                    failed.errors.append(error.localizedDescription)
                    do { try checkpoint(failed) } catch { self.error = "Could not save failure: \(error.localizedDescription)" }
                }
            }
        }
    }

    private struct Worker {
        let process: Process
        let output: URL
        let model: String
        let phase: String
    }

    private func launch(_ engine: ComparisonModel, phase: String, run: ComparisonRun, executable: URL, signal: URL?) throws -> Worker {
        let directory = store.directory(for: run.id)
        let prefix = "\(phase.lowercased())-\(engine.rawValue)"
        let output = directory.appendingPathComponent(prefix + ".jsonl")
        let job = directory.appendingPathComponent(prefix + "-job.json")
        var payload: [String: Any] = ["model": ["id": engine.rawValue, "engine": engine.rawValue],
            "cases": [["id": "reading", "audio": directory.appendingPathComponent("audio.wav").path,
                       "language": run.language, "copies": 1]], "repetitions": run.repetitions]
        if let signal { payload["startSignal"] = signal.path }
        try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys).write(to: job)
        let log = directory.appendingPathComponent(prefix + ".log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process(); process.executableURL = executable
        process.arguments = ["--benchmark-job", job.path, "--benchmark-output", output.path]
        process.standardOutput = handle; process.standardError = handle
        try process.run(); processes.append(process)
        if engine.isStreaming { workerOutputs[engine.rawValue] = output; livePartials[engine.rawValue] = "Preparing stream…" }
        return Worker(process: process, output: output, model: engine.rawValue, phase: phase)
    }

    private func waitForWorkers(_ workers: [Process]) async {
        let deadline = Date().addingTimeInterval(900)
        while workers.contains(where: \.isRunning), !stopRequested, Date() < deadline {
            refreshLivePartials()
            try? await Task.sleep(for: .milliseconds(200))
        }
        let running = workers.filter(\.isRunning)
        for process in running { process.terminate() }
        if !running.isEmpty {
            try? await Task.sleep(for: .seconds(1))
            // These PIDs belong only to processes launched by this controller.
            for process in running where process.isRunning { kill(process.processIdentifier, SIGKILL) }
            while running.contains(where: \.isRunning) { try? await Task.sleep(for: .milliseconds(100)) }
        }
    }

    func cancel() {
        stopRequested = true
        for process in processes where process.isRunning { process.terminate() }
        status = "Stopping owned workers and saving completed results…"
    }

    private func records(_ url: URL) -> [[String: Any]] {
        guard let data = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return data.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }
    private func refreshLivePartials() {
        for (model, output) in workerOutputs {
            let records = records(output)
            guard let latest = records.last(where: { ["partial", "result", "iteration_ready"].contains($0["type"] as? String ?? "") }) else { continue }
            let pass = (latest["iteration"] as? Int ?? 0) + 1
            let text = latest["text"] as? String ?? "Waiting for first text…"
            let display = "Pass \(pass): \(text)"
            if livePartials[model] != display { livePartials[model] = display }
        }
    }

    private func isReady(_ url: URL, iteration: Int) -> Bool {
        records(url).contains { $0["type"] as? String == "iteration_ready" && $0["iteration"] as? Int == iteration }
    }
    private func isPrepared(_ url: URL) -> Bool { records(url).contains { $0["type"] as? String == "prepared" } }

    private func collect(_ worker: Worker, run: inout ComparisonRun) {
        let raw = records(worker.output)
        let prepared = raw.first { $0["type"] as? String == "prepared" }
        let results = raw.filter { $0["type"] as? String == "result" }
        for record in results {
            guard let text = record["text"] as? String, let seconds = record["transcribe_seconds"] as? Double else { continue }
            run.results.append(ComparisonResult(id: UUID(), model: worker.model, mode: worker.phase,
                iteration: record["iteration"] as? Int ?? 0, text: text, seconds: seconds,
                loadSeconds: prepared?["prepare_seconds"] as? Double ?? 0,
                peakRSS: (record["peak_rss_bytes"] as? NSNumber)?.int64Value ?? 0,
                score: TranscriptScore.compare(reference: run.reference, transcript: text),
                streaming: (record["streaming"]).flatMap { value in
                    (try? JSONSerialization.data(withJSONObject: value)).flatMap {
                        try? JSONDecoder().decode(StreamingMetrics.self, from: $0)
                    }
                }))
        }
        if worker.process.terminationStatus != 0 || results.count != run.repetitions {
            let detail = raw.compactMap { $0["error"] as? String }.joined(separator: "; ")
            run.errors.append("\(worker.model) / \(worker.phase): \(results.count)/\(run.repetitions) results, exit \(worker.process.terminationStatus). \(detail) See saved runtime log.")
        }
    }

    private func checkpoint(_ run: ComparisonRun) throws {
        try store.save(run)
        if let index = runs.firstIndex(where: { $0.id == run.id }) { runs[index] = run }
        else { runs.insert(run, at: 0) }
        selectedID = run.id
    }

    func importBenchmark() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let source = panel.url else { return }
        do {
            let report = try String(contentsOf: source.appendingPathComponent("report.md"), encoding: .utf8)
            var run = ComparisonRun(title: "Imported benchmark: \(source.lastPathComponent)", reference: "", language: "auto",
                models: [], mode: "Legacy benchmark", repetitions: 0, audioSeconds: 0, audioSHA256: "",
                executableSHA256: "", system: "See imported manifest", physicalMemory: 0, processorCount: 0)
            run.status = "Imported"; run.importedReport = report
            let destination = store.directory(for: run.id)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            for name in ["report.md", "results.json", "manifest.json"] {
                let file = source.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.copyItem(at: file, to: destination.appendingPathComponent(name))
                }
            }
            try checkpoint(run)
        } catch { self.error = "Could not import benchmark report: \(error.localizedDescription)" }
    }

    nonisolated private static func systemValue(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(cString: bytes)
    }

    nonisolated private static func hash(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func writeAudio(_ samples: [Float], to url: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }
}

private enum ComparisonError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}
