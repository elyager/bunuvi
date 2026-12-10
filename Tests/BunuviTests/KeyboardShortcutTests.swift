@testable import SpeechCore
import XCTest
@testable import Bunuvi

final class KeyboardShortcutTests: XCTestCase {
    func testDefaults() {
        XCTAssertEqual(KeyboardShortcut.rightOption.displayName, "Right Option")
        XCTAssertEqual(KeyboardShortcut.functionSpace.displayName, "Fn+Space")
        XCTAssertTrue(KeyboardShortcut.rightOption.isValid)
        XCTAssertTrue(KeyboardShortcut.functionSpace.isValid)
    }

    func testMatchingRequiresExactModifiersAndKey() {
        let shortcut = KeyboardShortcut.functionSpace
        XCTAssertTrue(shortcut.matches(modifiers: [63], keyCode: 49))
        XCTAssertFalse(shortcut.matches(modifiers: [63, 59], keyCode: 49))
        XCTAssertFalse(shortcut.matches(modifiers: [63], keyCode: 36))
        XCTAssertFalse(shortcut.matches(modifiers: [63], keyCode: nil))
    }

    func testCodingRoundTrip() throws {
        let original = KeyboardShortcut(modifierKeyCodes: [55, 58], keyCode: 0)
        let encoded = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(KeyboardShortcut.self, from: encoded), original)
    }

    func testShortcutWithoutModifierIsInvalid() {
        XCTAssertFalse(KeyboardShortcut(modifierKeyCodes: [], keyCode: 49).isValid)
    }

    func testUserDefaultsFallBackToDefaults() {
        let suiteName = "KeyboardShortcutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(defaults.holdShortcut, .rightOption)
        XCTAssertEqual(defaults.handsFreeShortcut, .functionSpace)

        let custom = KeyboardShortcut(modifierKeyCodes: [59], keyCode: 49)
        defaults.handsFreeShortcut = custom
        XCTAssertEqual(defaults.handsFreeShortcut, custom)
    }

    func testUnavailableSavedModelFallsBackToSupportedBunuviEngine() {
        let suiteName = "RetiredModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for retiredModel in ["parakeet", "parakeetRedux", "whistle", "whisper", "qwen", "retired-model"] {
            defaults.set(retiredModel, forKey: SettingsKeys.engine)
            XCTAssertEqual(defaults.engine, .parakeetUltra, retiredModel)
        }
        defaults.set("cohereTranscribe2", forKey: SettingsKeys.engine)
        XCTAssertEqual(defaults.engine, .cohereTranscribe2Nano)

        defaults.engine = .cohereTranscribe2Nano
        XCTAssertEqual(defaults.engine, .cohereTranscribe2Nano)
    }
}
