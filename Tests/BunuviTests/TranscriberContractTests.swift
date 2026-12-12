@testable import SpeechCore
import XCTest
@testable import Bunuvi

final class TranscriberContractTests: XCTestCase {
    func testUnpreparedTranscribersFailWithModelLoadError() async {
        let transcribers: [any Transcriber] = [
            QwenTranscriber(),
            UltraTranscriber(),
            CohereTranscriber(variant: .nano),
            CohereTranscriber(variant: .standard),
        ]

        for transcriber in transcribers {
            do {
                _ = try await transcriber.transcribe([0.1, 0.2], language: .auto)
                XCTFail("Expected unprepared \(type(of: transcriber)) to throw")
            } catch let error as TranscriberError {
                guard case .modelLoadFailed = error else {
                    XCTFail("Unexpected TranscriberError for \(type(of: transcriber)): \(error)")
                    continue
                }
            } catch {
                XCTFail("Unexpected error for \(type(of: transcriber)): \(error)")
            }
        }
    }

    func testFactoryMapsEveryEngineToExpectedConcreteTranscriber() {
        XCTAssertTrue(makeTranscriber(for: .cohereTranscribe2) is CohereTranscriber)
        XCTAssertTrue(makeTranscriber(for: .cohereTranscribe2Nano) is CohereTranscriber)
        XCTAssertTrue(makeTranscriber(for: .parakeetUltra) is UltraTranscriber)
        XCTAssertTrue(makeTranscriber(for: .qwen) is QwenTranscriber)
    }

    func testRecordedAudioInMemoryAndDiskLifecycle() throws {
        let inMemory = RecordedAudio(samples: [0.25, -0.5, 0.75])
        XCTAssertFalse(inMemory.isEmpty)
        XCTAssertNil(inMemory.fileURL)
        XCTAssertEqual(inMemory.sampleCount, 3)
        XCTAssertEqual(try inMemory.loadSamples(), [0.25, -0.5, 0.75])
        XCTAssertEqual(inMemory.durationSeconds, 3.0 / AudioRecorder.sampleRate, accuracy: 1e-9)

        let empty = RecordedAudio(samples: [])
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(try empty.loadSamples(), [])

        // Owned disk file is deleted on deinit.
        let ownedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bunuvi-owned-\(UUID().uuidString).f32")
        let samples: [Float] = [0.0, 0.25, -0.5, 0.75, -1.0]
        try samples.withUnsafeBytes { try Data($0).write(to: ownedURL) }
        do {
            let recording = RecordedAudio(fileURL: ownedURL, sampleCount: samples.count, ownsFile: true)
            XCTAssertEqual(recording.fileURL, ownedURL)
            XCTAssertEqual(try recording.loadSamples(), samples)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedURL.path), "Owned temp file must be removed on deinit")

        // Unowned disk file is preserved on deinit.
        let unownedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bunuvi-unowned-\(UUID().uuidString).f32")
        defer { try? FileManager.default.removeItem(at: unownedURL) }
        try samples.withUnsafeBytes { try Data($0).write(to: unownedURL) }
        do {
            let recording = RecordedAudio(fileURL: unownedURL, sampleCount: samples.count, ownsFile: false)
            XCTAssertEqual(try recording.loadSamples(), samples)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unownedURL.path), "Unowned file must not be deleted on deinit")
    }

    func testDefaultRecordedAudioTranscriberForwardsNonEmptyAndShortCircuitsEmpty() async throws {
        let spy = SpySampleTranscriber()
        let emptyResult = try await spy.transcribe(RecordedAudio(samples: []), language: .en)
        XCTAssertEqual(emptyResult, "")
        let callsAfterEmpty = await spy.calls
        XCTAssertEqual(callsAfterEmpty.count, 0)

        let result = try await spy.transcribe(RecordedAudio(samples: [0.1, 0.2, 0.3]), language: .es)
        XCTAssertEqual(result, "es:3")
        let callsAfterNonEmpty = await spy.calls
        XCTAssertEqual(callsAfterNonEmpty.count, 1)
        XCTAssertEqual(callsAfterNonEmpty[0].count, 3)
        XCTAssertEqual(callsAfterNonEmpty[0].language, .es)
    }

    private actor SpySampleTranscriber: Transcriber {
        struct Call { let count: Int; let language: DictationLanguage }
        private(set) var calls: [Call] = []
        func prepare() async throws {}
        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            calls.append(Call(count: samples.count, language: language))
            return "\(language.rawValue):\(samples.count)"
        }
    }
}
