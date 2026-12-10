import Foundation

/// Persistent local Python mlx-audio actor for Cohere Transcribe 2.0 (8-bit and Nano).
package actor CohereTranscriber: Transcriber {
    package enum Variant: String, Sendable {
        case standard = "cohereTranscribe2"
        case nano = "cohereTranscribe2Nano"

        package var modelID: String {
            switch self {
            case .standard: return "mlx-community/cohere-transcribe-2.0-8bit"
            case .nano: return "mlx-community/cohere-transcribe-2.0-nano-8bit"
            }
        }
    }

    package let variant: Variant
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var vocabulary: [String] = []
    private var syncedVocabulary: [String]?

    package init(variant: Variant) {
        self.variant = variant
    }

    deinit {
        if let process, process.isRunning {
            process.terminate()
        }
    }

    package static func resolvePythonURL() -> URL? {
        if let envPath = ProcessInfo.processInfo.environment["BUNUVI_MLX_AUDIO_PYTHON"],
           FileManager.default.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        let candidates = [
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".build/mlx-audio-venv/bin/python3"),
            ModelStorage.directory.deletingLastPathComponent()
                .appendingPathComponent("mlx-audio-venv/bin/python3"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    package func prepare() async throws {
        if let process, process.isRunning { return }
        guard let python = Self.resolvePythonURL() else {
            throw TranscriberError.modelLoadFailed(
                "mlx-audio runtime missing. Run `make setup-mlx-audio` or set BUNUVI_MLX_AUDIO_PYTHON.")
        }
        guard let script = Bundle.module.url(forResource: "cohere_server", withExtension: "py") else {
            throw TranscriberError.modelLoadFailed("Cohere server resource missing. Rebuild Bunuvi.")
        }

        let proc = Process()
        proc.executableURL = python
        proc.arguments = [script.path, "--engine", variant.rawValue]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_DISABLE_XET"] = env["HF_HUB_DISABLE_XET"] ?? "1"
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        do {
            try proc.run()
        } catch {
            throw TranscriberError.modelLoadFailed("Could not launch Cohere worker: \(error.localizedDescription)")
        }

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stdoutBuffer = Data()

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

    private func syncVocabularyIfNeeded() {
        guard let process, process.isRunning, let stdinHandle, syncedVocabulary != vocabulary else { return }
        let request: [String: Any] = ["type": "set_vocabulary", "terms": vocabulary]
        guard var payload = try? JSONSerialization.data(withJSONObject: request) else { return }
        payload.append(10)
        do {
            try stdinHandle.write(contentsOf: payload)
            _ = try readResponseLine()
            syncedVocabulary = vocabulary
        } catch {
            Log.asr.error("Cohere vocabulary sync failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let process, process.isRunning, let stdinHandle else {
            throw TranscriberError.modelLoadFailed("Cohere model not prepared")
        }
        guard !samples.isEmpty else { return "" }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bunuvi-cohere-\(UUID().uuidString).f32")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try samples.withUnsafeBytes { try Data($0).write(to: tempURL) }

        let request: [String: Any] = ["samples": tempURL.path, "language": language.rawValue]
        var payload = try JSONSerialization.data(withJSONObject: request)
        payload.append(10)
        try stdinHandle.write(contentsOf: payload)

        let response = try readResponseLine()
        if let error = response["error"] as? String {
            throw TranscriberError.inferenceFailed(error)
        }
        guard let text = response["text"] as? String else {
            throw TranscriberError.inferenceFailed("Missing transcript in Cohere worker response")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readResponseLine() throws -> [String: Any] {
        guard let stdoutHandle else {
            throw TranscriberError.inferenceFailed("Cohere worker pipe closed")
        }
        while true {
            if let newline = stdoutBuffer.firstIndex(of: 10) {
                let lineData = stdoutBuffer.prefix(upTo: newline)
                stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newline)
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    continue
                }
                return obj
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
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
        stdoutBuffer = Data()
        syncedVocabulary = nil
    }
}
