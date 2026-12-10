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

    func testBatchCatalogIncludesCohereAndFlagsLegacyModels() {
        XCTAssertEqual(Engine.allCases, [.cohereTranscribe2, .cohereTranscribe2Nano, .parakeetUltra, .qwen])
        XCTAssertEqual(Engine.bunuviAvailable, [.cohereTranscribe2Nano, .parakeetUltra])
        XCTAssertFalse(Engine.cohereTranscribe2.isLegacy)
        XCTAssertFalse(Engine.cohereTranscribe2Nano.isLegacy)
        XCTAssertTrue(Engine.parakeetUltra.isLegacy)
        XCTAssertTrue(Engine.qwen.isLegacy)
        XCTAssertTrue(makeTranscriber(for: .cohereTranscribe2) is CohereTranscriber)
        XCTAssertTrue(makeTranscriber(for: .cohereTranscribe2Nano) is CohereTranscriber)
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
