@testable import SpeechCore
import XCTest
@testable import ModelLab

final class StreamingExperimentTests: XCTestCase {
    @MainActor
    func testDefaultProbeIsBoundedMicrophoneCapture() throws {
        let options = try StreamingExperiment.Options(arguments: [])
        XCTAssertNil(options.file)
        XCTAssertEqual(options.seconds, 20)
    }

    @MainActor
    func testFileModeAcceptsDurationAndPathsWithSpaces() throws {
        let options = try StreamingExperiment.Options(arguments: ["--seconds", "3.5", "--file", "/tmp/English sample.wav"])
        XCTAssertEqual(options.file?.path, "/tmp/English sample.wav")
        XCTAssertEqual(options.seconds, 3.5)
    }

    @MainActor
    func testInvalidOptionsFailBeforeModelDownloadOrRecording() {
        for arguments in [
            ["--seconds", "0"], ["--seconds", "-1"], ["--seconds", "121"],
            ["--seconds", "nan"], ["--seconds", "inf"], ["--seconds", "abc"],
            ["--file"], ["--file", "--seconds"], ["--lang", "auto"],
            ["--seconds", "1", "--seconds", "2"],
        ] {
            XCTAssertThrowsError(try StreamingExperiment.Options(arguments: arguments), "\(arguments)")
        }
    }

    @MainActor
    func testBackendLanguageRulesAreExplicit() throws {
        XCTAssertEqual(try StreamingExperiment.Options(arguments: ["--lang", "es"], backend: .apple).language, "es")
        XCTAssertThrowsError(try StreamingExperiment.Options(arguments: ["--lang", "auto"], backend: .apple))
        XCTAssertEqual(try StreamingExperiment.Options(arguments: [], backend: .nemotron).language, "auto")
        XCTAssertThrowsError(try StreamingExperiment.Options(arguments: ["--lang", "es"], backend: .nemotron))
        XCTAssertEqual(try StreamingExperiment.Options(arguments: [], backend: .cohereNano).language, "auto")
        let cohereOptions = try StreamingExperiment.Options(
            arguments: ["--lang", "es", "--chunk-seconds", "1.5"], backend: .cohereNano)
        XCTAssertEqual(cohereOptions.language, "es")
        XCTAssertEqual(cohereOptions.chunkSeconds, 1.5)
        XCTAssertThrowsError(try StreamingExperiment.Options(arguments: ["--strategy", "prefix"], backend: .cohereNano))
        XCTAssertThrowsError(try StreamingExperiment.Options(arguments: ["--chunk-seconds", "0"], backend: .cohereNano))
    }

    @MainActor
    func testUltraRequiresLocalModelAndBoundsChunkConfiguration() throws {
        let base = ["--model-path", "/tmp/ultra", "--lang", "es"]
        let options = try StreamingExperiment.Options(
            arguments: base + ["--chunk-seconds", "4", "--strategy", "prefix"], backend: .ultra)
        XCTAssertEqual(options.modelDirectory?.path, "/tmp/ultra")
        XCTAssertEqual(options.chunkSeconds, 4)
        XCTAssertTrue(options.cumulative)
        XCTAssertEqual(options.language, "es")
        XCTAssertThrowsError(try StreamingExperiment.Options(arguments: [], backend: .ultra))
        for extra in [["--chunk-seconds", "0"], ["--chunk-seconds", "nan"],
                      ["--chunk-seconds", "31"], ["--strategy", "unknown"]] {
            XCTAssertThrowsError(try StreamingExperiment.Options(arguments: base + extra, backend: .ultra))
        }
        XCTAssertThrowsError(try StreamingExperiment.Options(arguments: base, backend: .apple))
    }
}
