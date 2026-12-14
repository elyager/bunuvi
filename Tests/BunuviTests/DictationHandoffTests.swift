@testable import BunuviShared
import XCTest

final class DictationHandoffTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        suiteName = "com.bunuvi.handoff-tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testDictateURLRoundTripAndValidation() {
        let requestID = UUID()
        let url = BunuviSharedConstants.dictateURL(requestID: requestID, languageCode: "es", returnScheme: "notes")
        let parsed = BunuviSharedConstants.parseDictateURL(url)
        XCTAssertEqual(parsed?.requestID, requestID)
        XCTAssertEqual(parsed?.languageCode, "es")
        XCTAssertEqual(parsed?.returnScheme, "notes")

        XCTAssertNil(BunuviSharedConstants.parseDictateURL(URL(string: "https://example.com/dictate")!))
        XCTAssertNil(BunuviSharedConstants.parseDictateURL(URL(string: "bunuvi://dictate?request=invalid")!))
    }

    func testHandoffStoreBeginWriteConsumeAndExpiry() {
        let store = DictationHandoffStore(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_000)

        let request = store.beginRequest(languageRawValue: "en", returnURLScheme: nil, now: now)
        XCTAssertEqual(store.currentSnapshot(now: now).state, .recording)
        XCTAssertEqual(store.currentSnapshot(now: now).pendingRequest?.id, request.id)

        store.markState(.transcribing, requestID: request.id, now: now.addingTimeInterval(5))
        XCTAssertEqual(store.currentSnapshot(now: now.addingTimeInterval(5)).state, .transcribing)

        let result = store.writeResult(
            requestID: request.id,
            text: "  Hola Bunuvi  ",
            languageLabel: "ES",
            now: now.addingTimeInterval(10)
        )
        XCTAssertEqual(result.text, "Hola Bunuvi")

        let consumed = store.consumePendingResult(maxAge: 300, now: now.addingTimeInterval(20))
        XCTAssertEqual(consumed?.text, "Hola Bunuvi")
        XCTAssertEqual(consumed?.languageLabel, "ES")
        XCTAssertNil(store.consumePendingResult(maxAge: 300, now: now.addingTimeInterval(21)))
        XCTAssertEqual(store.currentSnapshot(now: now.addingTimeInterval(21)).state, .idle)

        // Stale handoff expires cleanly rather than inserting old dictation hours later.
        _ = store.writeResult(requestID: UUID(), text: "Stale text", now: now)
        XCTAssertNil(store.consumePendingResult(maxAge: 60, now: now.addingTimeInterval(120)))
    }

    func testSharedVocabularyStoreNormalizesDeduplicatesAndApplies() {
        let store = SharedVocabularyStore(defaults: defaults)
        XCTAssertEqual(store.addWord("  Antigravity  SDK "), "Antigravity SDK")
        XCTAssertNil(store.addWord("antigravity sdk"))
        XCTAssertNil(store.addWord("a"))

        let transformed = store.apply(to: "Using antigravity sdk with bunuvi.")
        XCTAssertEqual(transformed, "Using Antigravity SDK with bunuvi.")

        store.removeWord("Antigravity SDK")
        XCTAssertTrue(store.savedWords().isEmpty)
    }
}
