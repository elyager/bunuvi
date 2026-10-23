@testable import SpeechCore
import XCTest
@testable import Bunuvi

final class QwenTranscriberTests: XCTestCase {
    func testUnpreparedModelFailsWithoutStartingDownload() async {
        let transcriber = QwenTranscriber()
        do {
            _ = try await transcriber.transcribe([0], language: .auto)
            XCTFail("Expected a model-not-prepared error")
        } catch let error as TranscriberError {
            guard case .modelLoadFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSavedQwenSelectionAndExistingDefault() throws {
        let name = "QwenSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(defaults.engine, .parakeetUltra)
        defaults.engine = .qwen
        XCTAssertEqual(defaults.engine, .qwen)
        XCTAssertTrue(makeTranscriber(for: defaults.engine) is QwenTranscriber)
    }
}
