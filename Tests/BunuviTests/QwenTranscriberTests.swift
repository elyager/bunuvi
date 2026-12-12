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

    func testFactoryCreatesQwenTranscriber() {
        XCTAssertTrue(makeTranscriber(for: .qwen) is QwenTranscriber)
    }
}
