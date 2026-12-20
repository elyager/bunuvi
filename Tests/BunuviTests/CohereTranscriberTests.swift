@testable import SpeechCore
import XCTest

final class CohereTranscriberTests: XCTestCase {
    private let pythonURL = URL(fileURLWithPath: "/usr/bin/python3")

    private func writeFakeWorker(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("fake_cohere_server.py")
        try body.write(to: script, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return script
    }

    func testPrepareTranscribeVocabularySyncAndDirectRecordedAudioFile() async throws {
        let script = try writeFakeWorker("""
        import json, os, sys
        # Emit non-JSON noise before ready to verify stdout framing skips junk lines.
        print("loading weights...", flush=True)
        print(json.dumps({"type": "ready", "model_id": "fake"}), flush=True)
        vocab = []
        vocab_updates = 0
        for line in sys.stdin:
            req = json.loads(line)
            if req.get("type") == "set_vocabulary":
                vocab = req.get("terms", [])
                vocab_updates += 1
                print("noise before ack", flush=True)
                print(json.dumps({"type": "vocabulary_updated", "count": len(vocab)}), flush=True)
                continue
            path = req["samples"]
            size = os.path.getsize(path)
            lang = req["language"]
            print(json.dumps({"text": f"  {lang}:{size}:{','.join(vocab)}:u{vocab_updates}:{os.path.basename(path)}  "}), flush=True)
        """)

        let transcriber = CohereTranscriber(variant: .nano, pythonURL: pythonURL, scriptURL: script)
        try await transcriber.prepare()
        // Calling prepare() again while running is a no-op.
        try await transcriber.prepare()

        // Empty samples short-circuit without IPC.
        let empty = try await transcriber.transcribe([], language: .auto)
        XCTAssertEqual(empty, "")

        // Vocabulary sync deduplicates identical term lists.
        await transcriber.updateVocabulary(["Bunuvi", "SwiftUI"])
        await transcriber.updateVocabulary(["Bunuvi", "SwiftUI"])

        // Sample array writes a temp .f32 file (4 bytes per Float) and trims whitespace.
        let out1 = try await transcriber.transcribe([0.1, 0.2, 0.3], language: .es)
        XCTAssertTrue(out1.hasPrefix("es:12:Bunuvi,SwiftUI:u2:bunuvi-cohere-"), "Unexpected: \(out1)")

        // Disk-backed RecordedAudio passes its fileURL directly without creating a second temp file.
        let directURL = script.deletingLastPathComponent().appendingPathComponent("direct-audio.f32")
        let samples: [Float] = [0.25, -0.25, 0.5, -0.5]
        try samples.withUnsafeBytes { try Data($0).write(to: directURL) }
        let recording = RecordedAudio(fileURL: directURL, sampleCount: samples.count, ownsFile: false)
        let out2 = try await transcriber.transcribe(recording, language: .en)
        XCTAssertEqual(out2, "en:16:Bunuvi,SwiftUI:u2:direct-audio.f32")
    }

    func testStartupErrorAndUnexpectedResponseFailPrepare() async throws {
        let errorScript = try writeFakeWorker("""
        import json
        print(json.dumps({"error": "missing mlx weights"}), flush=True)
        """)
        let t1 = CohereTranscriber(variant: .standard, pythonURL: pythonURL, scriptURL: errorScript)
        do {
            try await t1.prepare()
            XCTFail("Expected startup error")
        } catch let error as TranscriberError {
            guard case .modelLoadFailed(let msg) = error else { return XCTFail("Wrong error: \(error)") }
            XCTAssertTrue(msg.contains("missing mlx weights"))
        }

        let weirdScript = try writeFakeWorker("""
        import json
        print(json.dumps({"type": "not_ready"}), flush=True)
        """)
        let t2 = CohereTranscriber(variant: .nano, pythonURL: pythonURL, scriptURL: weirdScript)
        do {
            try await t2.prepare()
            XCTFail("Expected unexpected startup response error")
        } catch let error as TranscriberError {
            guard case .modelLoadFailed = error else { return XCTFail("Wrong error: \(error)") }
        }
    }

    func testInferenceErrorAndWorkerCrashCleanUpAndAllowRecovery() async throws {
        let script = try writeFakeWorker("""
        import json, sys
        print(json.dumps({"type": "ready"}), flush=True)
        for line in sys.stdin:
            req = json.loads(line)
            if req.get("type") == "set_vocabulary":
                print(json.dumps({"type": "vocabulary_updated", "count": 0}), flush=True)
                continue
            if req["language"] == "es":
                print(json.dumps({"error": "decode OOM"}), flush=True)
                continue
            if req["language"] == "en":
                sys.exit(1)
            print(json.dumps({"text": "recovered"}), flush=True)
        """)

        let transcriber = CohereTranscriber(variant: .nano, pythonURL: pythonURL, scriptURL: script)
        try await transcriber.prepare()

        // Inference error keeps worker alive.
        do {
            _ = try await transcriber.transcribe([0.1], language: .es)
            XCTFail("Expected inference error")
        } catch let error as TranscriberError {
            guard case .inferenceFailed(let msg) = error else { return XCTFail("Wrong error: \(error)") }
            XCTAssertTrue(msg.contains("decode OOM"))
        }

        // Worker crash throws inferenceFailed and resets process state so a fresh prepare() recovers.
        do {
            _ = try await transcriber.transcribe([0.1], language: .en)
            XCTFail("Expected crash error")
        } catch let error as TranscriberError {
            guard case .inferenceFailed = error else { return XCTFail("Wrong error: \(error)") }
        }

        try await transcriber.prepare()
        let text = try await transcriber.transcribe([0.1], language: .auto)
        XCTAssertEqual(text, "recovered")
    }

    func testResolvePythonURLRejectsEnvOverrideWhenDisabledAndUntrustedExecutables() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        // Non-python executable is rejected even if executable and owned by current user.
        let fakeTool = dir.appendingPathComponent("evil_tool")
        try "#!/bin/sh\nexit 0\n".write(to: fakeTool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeTool.path)
        XCTAssertFalse(CohereTranscriber.isTrustedPythonExecutable(at: fakeTool))

        // World-writable python binary is rejected.
        let writablePython = dir.appendingPathComponent("python3")
        try "#!/bin/sh\nexit 0\n".write(to: writablePython, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: writablePython.path)
        XCTAssertFalse(CohereTranscriber.isTrustedPythonExecutable(at: writablePython))

        // Safe python binary is accepted when override is allowed, and ignored when disabled.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: writablePython.path)
        XCTAssertTrue(CohereTranscriber.isTrustedPythonExecutable(at: writablePython))

        let allowed = CohereTranscriber.resolvePythonURL(
            environment: ["BUNUVI_MLX_AUDIO_PYTHON": writablePython.path],
            allowEnvironmentOverride: true
        )
        XCTAssertEqual(allowed?.path, writablePython.path)

        let ignored = CohereTranscriber.resolvePythonURL(
            environment: ["BUNUVI_MLX_AUDIO_PYTHON": writablePython.path],
            allowEnvironmentOverride: false
        )
        XCTAssertNotEqual(ignored?.path, writablePython.path)
    }

    func testHeavyStderrOutputDoesNotDeadlockWorker() async throws {
        let script = try writeFakeWorker("""
        import json, sys
        # Exceed macOS 64 KB pipe buffer on stderr before signaling ready.
        sys.stderr.write("x" * 200_000 + "\\n")
        sys.stderr.flush()
        print(json.dumps({"type": "ready"}), flush=True)
        for line in sys.stdin:
            req = json.loads(line)
            if req.get("type") == "set_vocabulary":
                print(json.dumps({"type": "vocabulary_updated", "count": 0}), flush=True)
                continue
            sys.stderr.write("y" * 200_000 + "\\n")
            sys.stderr.flush()
            print(json.dumps({"text": "ok-after-stderr"}), flush=True)
        """)

        let transcriber = CohereTranscriber(variant: .nano, pythonURL: pythonURL, scriptURL: script)
        try await transcriber.prepare()
        let out = try await transcriber.transcribe([0.1, 0.2], language: .en)
        XCTAssertEqual(out, "ok-after-stderr")
    }
}
