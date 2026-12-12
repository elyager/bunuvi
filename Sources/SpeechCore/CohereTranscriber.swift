import Foundation

/// Persistent local Python mlx-audio actor for Cohere Transcribe 2.0 (8-bit and Nano).
package actor CohereTranscriber: Transcriber {
    package enum Variant: String, Sendable {
        case standard = "cohereTranscribe2"
        case nano = "cohereTranscribe2Nano"

        package var modelID: String {
            self == .standard ? "mlx-community/cohere-transcribe-2.0-8bit" : "mlx-community/cohere-transcribe-2.0-nano-8bit"
        }
    }

    package let variant: Variant
    private let pythonURLOverride: URL?
    private let scriptURLOverride: URL?
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var vocabulary: [String] = []
    private var syncedVocabulary: [String]?

    package init(variant: Variant, pythonURL: URL? = nil, scriptURL: URL? = nil) {
        self.variant = variant
        self.pythonURLOverride = pythonURL
        self.scriptURLOverride = scriptURL
    }
    deinit { if let process, process.isRunning { process.terminate() } }

    package static func resolvePythonURL() -> URL? {
        if let envPath = ProcessInfo.processInfo.environment["BUNUVI_MLX_AUDIO_PYTHON"],
           FileManager.default.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent(".build/mlx-audio-venv/bin/python3"),
            ModelStorage.directory.deletingLastPathComponent().appendingPathComponent("mlx-audio-venv/bin/python3"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    package func prepare() async throws {
        if let process, process.isRunning { return }
        guard let python = pythonURLOverride ?? Self.resolvePythonURL() else {
            throw TranscriberError.modelLoadFailed(
                "mlx-audio runtime missing. Run `make setup-mlx-audio` or set BUNUVI_MLX_AUDIO_PYTHON.")
        }
        guard let script = scriptURLOverride ?? Bundle.module.url(forResource: "cohere_server", withExtension: "py") else {
            throw TranscriberError.modelLoadFailed("Cohere server resource missing. Rebuild Bunuvi.")
        }

        let proc = Process()
        proc.executableURL = python
        proc.arguments = [script.path, "--engine", variant.rawValue]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_DISABLE_XET"] = env["HF_HUB_DISABLE_XET"] ?? "1"
        proc.environment = env

        let stdinPipe = Pipe(), stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = Pipe()

        do { try proc.run() }
        catch { throw TranscriberError.modelLoadFailed("Could not launch Cohere worker: \(error.localizedDescription)") }

        process = proc
        stdinHandle = stdinPipe.fileHandleForWriting
        stdoutHandle = stdoutPipe.fileHandleForReading
        stdoutBuffer = Data()

        let response = try readResponseLine()
        if let error = response["error"] as? String {
            stopProcess()
            throw TranscriberError.modelLoadFailed(error)
        }
        guard (response["type"] as? String) == "ready" else {
            stopProcess()
            throw TranscriberError.modelLoadFailed("Unexpected startup response from Cohere worker")
        }
        syncedVocabulary = nil
        syncVocabularyIfNeeded()
    }

    package func updateVocabulary(_ terms: [String]) async {
        guard terms != vocabulary else { return }
        vocabulary = terms
        syncVocabularyIfNeeded()
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let process, process.isRunning else {
            throw TranscriberError.modelLoadFailed("Cohere model not prepared")
        }
        guard !samples.isEmpty else { return "" }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bunuvi-cohere-\(UUID().uuidString).f32")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try samples.withUnsafeBytes { try Data($0).write(to: tempURL) }

        return try transcribeFile(tempURL, language: language)
    }

    package func transcribe(_ audio: RecordedAudio, language: DictationLanguage) async throws -> String {
        guard let process, process.isRunning else {
            throw TranscriberError.modelLoadFailed("Cohere model not prepared")
        }
        guard !audio.isEmpty else { return "" }
        if let fileURL = audio.fileURL {
            return try transcribeFile(fileURL, language: language)
        }
        return try await transcribe(try audio.loadSamples(), language: language)
    }

    private func transcribeFile(_ fileURL: URL, language: DictationLanguage) throws -> String {
        let response = try send(["samples": fileURL.path, "language": language.rawValue])
        if let error = response["error"] as? String { throw TranscriberError.inferenceFailed(error) }
        guard let text = response["text"] as? String else {
            throw TranscriberError.inferenceFailed("Missing transcript in Cohere worker response")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func syncVocabularyIfNeeded() {
        guard let process, process.isRunning, syncedVocabulary != vocabulary else { return }
        do {
            _ = try send(["type": "set_vocabulary", "terms": vocabulary])
            syncedVocabulary = vocabulary
        } catch {
            Log.asr.error("Cohere vocabulary sync failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func send(_ request: [String: Any]) throws -> [String: Any] {
        guard let stdinHandle else { throw TranscriberError.inferenceFailed("Cohere worker pipe closed") }
        var payload = try JSONSerialization.data(withJSONObject: request)
        payload.append(10)
        try stdinHandle.write(contentsOf: payload)
        return try readResponseLine()
    }

    private func readResponseLine() throws -> [String: Any] {
        guard let stdoutHandle else { throw TranscriberError.inferenceFailed("Cohere worker pipe closed") }
        while true {
            if let newline = stdoutBuffer.firstIndex(of: 10) {
                let lineData = stdoutBuffer.prefix(upTo: newline)
                stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newline)
                if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    return obj
                }
                continue
            }
            let chunk = stdoutHandle.availableData
            if chunk.isEmpty {
                stopProcess()
                throw TranscriberError.inferenceFailed("Cohere worker exited unexpectedly")
            }
            stdoutBuffer.append(chunk)
        }
    }

    private func stopProcess() {
        if let process, process.isRunning { process.terminate() }
        process = nil; stdinHandle = nil; stdoutHandle = nil
        stdoutBuffer = Data(); syncedVocabulary = nil
    }
}
