import Darwin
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

    private static let ignoreSIGPIPE: Void = {
        _ = signal(SIGPIPE, SIG_IGN)
    }()

    package static let defaultAllowEnvironmentPythonOverride: Bool = {
        #if DEBUG
        true
        #else
        false
        #endif
    }()

    package let variant: Variant
    private let pythonURLOverride: URL?
    private let scriptURLOverride: URL?
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var vocabulary: [String] = []
    private var syncedVocabulary: [String]?

    package init(variant: Variant, pythonURL: URL? = nil, scriptURL: URL? = nil) {
        self.variant = variant
        self.pythonURLOverride = pythonURL
        self.scriptURLOverride = scriptURL
    }
    deinit {
        stderrHandle?.readabilityHandler = nil
        if let process, process.isRunning { process.terminate() }
    }

    package static func resolvePythonURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowEnvironmentOverride: Bool = defaultAllowEnvironmentPythonOverride
    ) -> URL? {
        if allowEnvironmentOverride,
           let envPath = environment["BUNUVI_MLX_AUDIO_PYTHON"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            return isTrustedPythonExecutable(at: url) ? url : nil
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent(".build/mlx-audio-venv/bin/python3"),
            ModelStorage.directory.deletingLastPathComponent().appendingPathComponent("mlx-audio-venv/bin/python3"),
        ]
        return candidates.first { isTrustedPythonExecutable(at: $0) }
    }

    package static func isTrustedPythonExecutable(at url: URL) -> Bool {
        let path = url.path
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }

        let currentUID = geteuid()
        func isTrustedOwner(_ uid: uid_t) -> Bool { uid == 0 || uid == currentUID }
        func isNotGroupOrWorldWritable(_ mode: mode_t) -> Bool { (mode & (S_IWGRP | S_IWOTH)) == 0 }

        var linkStat = stat()
        guard lstat(path, &linkStat) == 0, isTrustedOwner(linkStat.st_uid) else { return false }
        if (linkStat.st_mode & S_IFMT) != S_IFLNK, !isNotGroupOrWorldWritable(linkStat.st_mode) {
            return false
        }

        let parentPath = url.deletingLastPathComponent().path
        var parentStat = stat()
        guard stat(parentPath, &parentStat) == 0,
              isTrustedOwner(parentStat.st_uid),
              isNotGroupOrWorldWritable(parentStat.st_mode) else { return false }

        let resolved = url.resolvingSymlinksInPath()
        guard resolved.lastPathComponent.lowercased().hasPrefix("python") else { return false }

        var targetStat = stat()
        guard stat(resolved.path, &targetStat) == 0,
              (targetStat.st_mode & S_IFMT) == S_IFREG,
              isTrustedOwner(targetStat.st_uid),
              isNotGroupOrWorldWritable(targetStat.st_mode) else { return false }

        let resolvedParentPath = resolved.deletingLastPathComponent().path
        var resolvedParentStat = stat()
        guard stat(resolvedParentPath, &resolvedParentStat) == 0,
              isTrustedOwner(resolvedParentStat.st_uid),
              isNotGroupOrWorldWritable(resolvedParentStat.st_mode) else { return false }

        return true
    }

    package func prepare() async throws {
        _ = Self.ignoreSIGPIPE
        if let process, process.isRunning { return }
        guard let python = pythonURLOverride ?? Self.resolvePythonURL() else {
            throw TranscriberError.modelLoadFailed(
                "Speech recognition runtime is missing. Reinstall Bunuvi or run setup.")
        }
        guard let script = scriptURLOverride ?? Bundle.module.url(forResource: "cohere_server", withExtension: "py") else {
            throw TranscriberError.modelLoadFailed("Speech worker resource missing. Rebuild Bunuvi.")
        }

        let proc = Process()
        proc.executableURL = python
        proc.arguments = ["-E", script.path, "--engine", variant.rawValue]
        var env = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("PYTHON") && !key.hasPrefix("DYLD_")
        }
        env["HF_HUB_DISABLE_XET"] = env["HF_HUB_DISABLE_XET"] ?? "1"
        proc.environment = env

        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        let stderrReadHandle = stderrPipe.fileHandleForReading
        stderrReadHandle.readabilityHandler = { handle in
            if handle.availableData.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        do { try proc.run() }
        catch {
            stderrReadHandle.readabilityHandler = nil
            throw TranscriberError.modelLoadFailed("Could not launch speech worker: \(error.localizedDescription)")
        }

        process = proc
        stdinHandle = stdinPipe.fileHandleForWriting
        stdoutHandle = stdoutPipe.fileHandleForReading
        stderrHandle = stderrReadHandle
        stdoutBuffer = Data()

        let response = try readResponseLine()
        if let error = response["error"] as? String {
            stopProcess()
            throw TranscriberError.modelLoadFailed(error)
        }
        guard (response["type"] as? String) == "ready" else {
            stopProcess()
            throw TranscriberError.modelLoadFailed("Unexpected startup response from speech worker")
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
            throw TranscriberError.modelLoadFailed("Speech recognition is not ready")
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
            throw TranscriberError.modelLoadFailed("Speech recognition is not ready")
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
            throw TranscriberError.inferenceFailed("Missing transcript in speech worker response")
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
        guard let stdinHandle else { throw TranscriberError.inferenceFailed("Speech worker pipe closed") }
        var payload = try JSONSerialization.data(withJSONObject: request)
        payload.append(10)
        try stdinHandle.write(contentsOf: payload)
        return try readResponseLine()
    }

    private func readResponseLine() throws -> [String: Any] {
        guard let stdoutHandle else { throw TranscriberError.inferenceFailed("Speech worker pipe closed") }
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
                throw TranscriberError.inferenceFailed("Speech worker exited unexpectedly")
            }
            stdoutBuffer.append(chunk)
        }
    }

    private func stopProcess() {
        stderrHandle?.readabilityHandler = nil
        if let process, process.isRunning { process.terminate() }
        process = nil; stdinHandle = nil; stdoutHandle = nil; stderrHandle = nil
        stdoutBuffer = Data(); syncedVocabulary = nil
    }
}
