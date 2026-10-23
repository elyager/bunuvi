@testable import SpeechCore
import XCTest
@testable import Bunuvi

final class UltraTranscriberTests: XCTestCase {
    func testSavedUltraSelectionIsDefault() throws {
        let name = "UltraSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(defaults.engine, .parakeetUltra)
        defaults.engine = .parakeetUltra
        XCTAssertEqual(defaults.engine, .parakeetUltra)
        XCTAssertTrue(makeTranscriber(for: defaults.engine) is UltraTranscriber)
    }

    func testBatchCatalogContainsOnlyUltraAndQwen() {
        XCTAssertEqual(Engine.allCases, [.parakeetUltra, .qwen])
    }

    func testUnpreparedModelFailsWithoutDownload() async {
        do {
            _ = try await UltraTranscriber().transcribe([0], language: .auto)
            XCTFail("Expected a model-not-prepared error")
        } catch let error as TranscriberError {
            guard case .modelLoadFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
