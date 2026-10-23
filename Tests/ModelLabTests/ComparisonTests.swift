@testable import SpeechCore
import XCTest
import AVFoundation
@testable import ModelLab

final class ComparisonTests: XCTestCase {
    func testStandaloneHistoryCopiesLegacyArtifactsOnceWithoutChangingOriginals() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let legacy = temporary.appendingPathComponent("Bunuvi/Comparisons")
        let standalone = temporary.appendingPathComponent("Model Lab/Comparisons")
        let original = ComparisonStore(root: legacy)
        let run = ComparisonRun(title: "Existing comparison", reference: "Hola", language: "es",
            models: ["parakeetUltra", "qwen"], mode: "Individual", repetitions: 1, audioSeconds: 1,
            audioSHA256: "audio", executableSHA256: "binary", system: "macOS", physicalMemory: 16, processorCount: 8)
        try original.save(run)
        let audio = Data([1, 2, 3])
        try audio.write(to: original.directory(for: run.id).appendingPathComponent("audio.wav"))

        let store = ComparisonStore(root: standalone, legacyRoot: legacy)
        XCTAssertEqual(try store.load().map(\.id), [run.id])
        XCTAssertEqual(try Data(contentsOf: store.directory(for: run.id).appendingPathComponent("audio.wav")), audio)
        XCTAssertEqual(try original.load().map(\.id), [run.id])

        var updated = run
        updated.title = "Independent history"
        try store.save(updated)
        XCTAssertEqual(try store.load().first?.title, "Independent history")
        XCTAssertEqual(try original.load().first?.title, "Existing comparison")
    }

    func testHighlightsExplainEachEditAndPreserveOriginalTranscript() {
        let pieces = TranscriptDiff.pieces(reference: "One two three four.", transcript: "One changed three.")
        XCTAssertEqual(pieces.filter { $0.kind == .substitution }, [
            .init(kind: .substitution, text: "changed", expected: "two")
        ])
        XCTAssertEqual(pieces.filter { $0.kind == .missing }, [
            .init(kind: .missing, text: "", expected: "four")
        ])
        XCTAssertEqual(pieces.map(\.text).joined(), "One changed three.")
        let extra = TranscriptDiff.pieces(reference: "Hello world!", transcript: "Hello beautiful world!")
        XCTAssertEqual(extra.filter { $0.kind == .added }.map(\.text), ["beautiful"])
        XCTAssertEqual(extra.map(\.text).joined(), "Hello beautiful world!")
    }

    func testHighlightNormalizationMatchesScoresIncludingEmptyOutput() {
        XCTAssertTrue(TranscriptDiff.pieces(reference: "¡Mañana, CHECK!", transcript: "mañana check")
            .allSatisfy { $0.kind == .unchanged })
        let missing = TranscriptDiff.pieces(reference: "Hola hello", transcript: "")
        XCTAssertEqual(missing.filter { $0.kind == .missing }.compactMap(\.expected), ["Hola", "hello"])
        let accented = TranscriptDiff.pieces(reference: "sí", transcript: "si")
        XCTAssertEqual(accented.first { $0.kind == .substitution }?.expected, "sí")
        XCTAssertEqual(TranscriptDiff.pieces(reference: "", transcript: "..."), [.init(kind: .unchanged, text: "...")])
    }

    func testHighlightEditCountsAgreeWithWERWhenAlignmentIsAmbiguous() {
        let samples = ["", "one", "one two", "two one", "one one two", "three two one", "one two three four"]
        for reference in samples {
            for transcript in samples {
                let score = TranscriptScore.compare(reference: reference, transcript: transcript)
                let pieces = TranscriptDiff.pieces(reference: reference, transcript: transcript)
                XCTAssertEqual(pieces.filter { $0.kind == .substitution }.count, score.substitutions)
                XCTAssertEqual(pieces.filter { $0.kind == .missing }.count, score.deletions)
                XCTAssertEqual(pieces.filter { $0.kind == .added }.count, score.insertions)
                XCTAssertEqual(pieces.map(\.text).joined(), transcript)
            }
        }
    }

    func testScoringCountsMissingAddedAndChangedWords() {
        let score = TranscriptScore.compare(reference: "one two three four", transcript: "one changed three")
        XCTAssertEqual(score.substitutions, 1)
        XCTAssertEqual(score.deletions, 1)
        XCTAssertEqual(score.insertions, 0)
        XCTAssertEqual(score.wer, 0.5)
        let additions = TranscriptScore.compare(reference: "hello", transcript: "hello one two")
        XCTAssertEqual(additions.insertions, 2)
        XCTAssertEqual(additions.wer, 2)
    }

    func testNormalizationPreservesAccentsAndHandlesMixedLanguages() {
        let exact = TranscriptScore.compare(reference: "¡Mañana, CHECK el micrófono!", transcript: "mañana check el micrófono")
        XCTAssertEqual(exact.wer, 0)
        XCTAssertEqual(exact.cer, 0)
        XCTAssertFalse(exact.exactMatch)
        XCTAssertEqual(TranscriptScore.compare(reference: "sí", transcript: "si").wer, 1)
        XCTAssertEqual(TranscriptScore.compare(reference: "one two", transcript: "").deletions, 2)
    }

    func testHistoryRoundTripsResultsAndMarksInterruptedRun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ComparisonStore(root: root)
        var run = ComparisonRun(title: "Mixed reading", reference: "Hola hello", language: "auto",
            models: ["parakeetUltra", "qwen"], mode: "Both", repetitions: 3, audioSeconds: 12,
            audioSHA256: "audio", executableSHA256: "binary", system: "macOS", physicalMemory: 16, processorCount: 8)
        run.results = [ComparisonResult(id: UUID(), model: "parakeetUltra", mode: "Individual", iteration: 0,
            text: "Hola hello", seconds: 1, loadSeconds: 2, peakRSS: 100,
            score: .compare(reference: run.reference, transcript: "Hola hello"))]
        try store.save(run)
        var loaded = try XCTUnwrap(store.load().first)
        XCTAssertEqual(loaded.status, "Interrupted")
        XCTAssertEqual(loaded.results.first?.score.wer, 0)
        XCTAssertEqual(loaded.audioSHA256, "audio")
        XCTAssertEqual(loaded.reference, run.reference)
        loaded.status = "Complete"
        try store.save(loaded)
        XCTAssertEqual(try store.load().count, 1)
        XCTAssertEqual(try store.load().first?.status, "Complete")
    }

    func testWorkerJobRemainsCompatibleAndSupportsStartBarrier() throws {
        let legacy = Data(#"{"model":{"id":"test","engine":"parakeetUltra"},"cases":[],"repetitions":3}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(BenchmarkWorker.Job.self, from: legacy).startSignal)
        let barrier = Data(#"{"model":{"id":"test","engine":"parakeetUltra"},"cases":[],"repetitions":3,"startSignal":"/tmp/go"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(BenchmarkWorker.Job.self, from: barrier).startSignal, "/tmp/go")
    }
    @MainActor
    func testRunnerPersistsIndividualAndSimultaneousResultsFromSameAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let worker = root.appendingPathComponent("worker")
        let script = """
        #!/bin/zsh
        job="$2"
        output="$4"
        echo '{"type":"prepared","prepare_seconds":0.2}' > "$output"
        signal=$(/usr/bin/plutil -extract startSignal raw -o - "$job" 2>/dev/null)
        if [[ "$signal" == /* ]]; then
          while [[ ! -f "$signal" ]]; do /bin/sleep 0.05; done
        fi
        for iteration in 0 1 2; do
          if [[ "$signal" == /* ]]; then
            echo '{"type":"iteration_ready","iteration":'"$iteration"'}' >> "$output"
            while [[ ! -f "$signal-$iteration" ]]; do /bin/sleep 0.01; done
          fi
          echo '{"type":"result","iteration":'"$iteration"',"text":"Hola hello","transcribe_seconds":0.1,"peak_rss_bytes":1024}' >> "$output"
        done
        """
        try script.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: worker.path)
        let audio = root.appendingPathComponent("input.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
            buffer.frameLength = 1600
            buffer.floatChannelData![0].initialize(repeating: 0, count: 1600)
            try file.write(from: buffer)
        }
        let store = ComparisonStore(root: root.appendingPathComponent("history"))
        let controller = ComparisonController(store: store, workerExecutable: worker)
        controller.audioURL = audio; controller.audioSeconds = 0.1; controller.reference = "Hola hello"
        controller.run()
        let deadline = Date().addingTimeInterval(20)
        while controller.busy, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(controller.busy)
        XCTAssertNil(controller.error)
        let run = try XCTUnwrap(store.load().first)
        XCTAssertEqual(run.status, "Complete")
        XCTAssertEqual(run.results.count, 12)
        XCTAssertEqual(Set(run.results.map(\.mode)), ["Individual", "Simultaneous"])
        XCTAssertTrue(run.results.allSatisfy { $0.score.wer == 0 })
        XCTAssertFalse(run.audioSHA256.isEmpty)
        let folder = store.directory(for: run.id)
        for iteration in 0..<3 {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("start-simultaneous-\(iteration)").path))
        }
        for phase in ["individual", "simultaneous"] {
            for model in run.models {
                let data = try Data(contentsOf: folder.appendingPathComponent("\(phase)-\(model)-job.json"))
                let job = try JSONDecoder().decode(BenchmarkWorker.Job.self, from: data)
                XCTAssertEqual(job.cases.first?.audio, folder.appendingPathComponent("audio.wav").path)
                XCTAssertEqual(job.startSignal != nil, phase == "simultaneous")
            }
        }
        // Failures retain the recording and remain visible in history.
        try "#!/bin/zsh\nexit 1\n".write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: worker.path)
        controller.mode = "Individual"
        controller.run()
        let failedDeadline = Date().addingTimeInterval(10)
        while controller.busy, Date() < failedDeadline { try await Task.sleep(for: .milliseconds(100)) }
        let failed = try XCTUnwrap(controller.selectedRun)
        XCTAssertEqual(failed.status, "Incomplete")
        XCTAssertEqual(failed.errors.count, 2)
        XCTAssertEqual(try store.load().count, 2)

        try "#!/bin/zsh\nwhile true; do /bin/sleep 0.1; done\n".write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: worker.path)
        let oldID = controller.selectedID
        controller.run()
        let startDeadline = Date().addingTimeInterval(10)
        while controller.selectedID == oldID, controller.busy, Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNotEqual(controller.selectedID, oldID)
        controller.cancel()
        let cancelDeadline = Date().addingTimeInterval(10)
        while controller.busy, Date() < cancelDeadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(controller.busy)
        XCTAssertEqual(controller.selectedRun?.status, "Cancelled")
        XCTAssertEqual(try store.load().count, 3)
    }

}
