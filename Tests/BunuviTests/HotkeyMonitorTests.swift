import CoreGraphics
import XCTest
@testable import Bunuvi

final class HotkeyMonitorTests: XCTestCase {
    private func makeMonitor() -> HotkeyMonitor {
        HotkeyMonitor(dispatch: { $0() })
    }

    func testModifierOnlyHoldPressAndRelease() {
        let monitor = makeMonitor()
        monitor.holdShortcut = .rightOption // keyCode 61, modifier-only

        var presses = 0, releases = 0
        monitor.onHoldPress = { presses += 1 }
        monitor.onHoldRelease = { releases += 1 }

        // Press Right Option (61, .maskAlternate) -> press fires, flagsChanged is never consumed.
        XCTAssertFalse(monitor.handleEvent(type: .flagsChanged, keyCode: 61, flags: .maskAlternate))
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(releases, 0)

        // Pressing an additional modifier (Command 55) breaks exact match -> release fires.
        XCTAssertFalse(monitor.handleEvent(type: .flagsChanged, keyCode: 55, flags: [.maskAlternate, .maskCommand]))
        XCTAssertEqual(releases, 1)

        // Releasing Command restores exact Right Option match -> press fires again.
        XCTAssertFalse(monitor.handleEvent(type: .flagsChanged, keyCode: 55, flags: .maskAlternate))
        XCTAssertEqual(presses, 2)

        // Releasing Right Option -> release fires.
        XCTAssertFalse(monitor.handleEvent(type: .flagsChanged, keyCode: 61, flags: []))
        XCTAssertEqual(releases, 2)
    }

    func testModifierPlusKeyShortcutsSuppressKeyDownAndKeyUpAndDebounceRepeat() {
        let monitor = makeMonitor()
        monitor.holdShortcut = KeyboardShortcut(modifierKeyCodes: [59], keyCode: 36) // Control+Return
        monitor.handsFreeShortcut = .functionSpace // Fn (63) + Space (49)
        monitor.teachWordShortcut = .controlOptionW // Control (59) + Option (58) + W (13)

        var holdPresses = 0, holdReleases = 0, handsFreeToggles = 0, teachWords = 0
        monitor.onHoldPress = { holdPresses += 1 }
        monitor.onHoldRelease = { holdReleases += 1 }
        monitor.onHandsFreeToggle = { handsFreeToggles += 1 }
        monitor.onTeachWord = { teachWords += 1 }

        // Hands-free: Fn down, Space down (consumed), key-repeat Space down (still consumed, no double-toggle), Space up (consumed).
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn)
        XCTAssertTrue(monitor.handleEvent(type: .keyDown, keyCode: 49, flags: .maskSecondaryFn))
        XCTAssertTrue(monitor.handleEvent(type: .keyDown, keyCode: 49, flags: .maskSecondaryFn))
        XCTAssertEqual(handsFreeToggles, 1)
        XCTAssertTrue(monitor.handleEvent(type: .keyUp, keyCode: 49, flags: .maskSecondaryFn))
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 63, flags: [])

        // Hold with modifier+key: releasing modifier before key still triggers onHoldRelease.
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 59, flags: .maskControl)
        XCTAssertTrue(monitor.handleEvent(type: .keyDown, keyCode: 36, flags: .maskControl))
        XCTAssertEqual(holdPresses, 1)
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 59, flags: [])
        XCTAssertEqual(holdReleases, 1)
        // Releasing key 36 afterwards is still suppressed (it was suppressed on keyDown), and does not double-release.
        XCTAssertTrue(monitor.handleEvent(type: .keyUp, keyCode: 36, flags: []))
        XCTAssertEqual(holdReleases, 1)

        // Teach word: Control + Option + W.
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 59, flags: .maskControl)
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 58, flags: [.maskControl, .maskAlternate])
        XCTAssertTrue(monitor.handleEvent(type: .keyDown, keyCode: 13, flags: [.maskControl, .maskAlternate]))
        XCTAssertEqual(teachWords, 1)
        XCTAssertTrue(monitor.handleEvent(type: .keyUp, keyCode: 13, flags: [.maskControl, .maskAlternate]))
    }

    func testCaptureModeCapturesModifierOnlyModifierPlusKeyAndCancelsOnEscape() {
        let monitor = makeMonitor()
        var captured: [KeyboardShortcut?] = []
        monitor.onShortcutCaptured = { captured.append($0) }

        // 1. Modifier-only capture completes when all modifiers are released.
        monitor.captureNextShortcut()
        XCTAssertFalse(monitor.handleEvent(type: .flagsChanged, keyCode: 61, flags: .maskAlternate))
        XCTAssertTrue(captured.isEmpty)
        XCTAssertFalse(monitor.handleEvent(type: .flagsChanged, keyCode: 61, flags: []))
        XCTAssertEqual(captured, [KeyboardShortcut(modifierKeyCodes: [61], keyCode: nil)])

        // 2. Modifier + key capture consumes the keyDown and finishes immediately.
        monitor.captureNextShortcut()
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 55, flags: .maskCommand)
        XCTAssertTrue(monitor.handleEvent(type: .keyDown, keyCode: 0, flags: .maskCommand))
        XCTAssertEqual(captured.last ?? nil, KeyboardShortcut(modifierKeyCodes: [55], keyCode: 0))
        _ = monitor.handleEvent(type: .flagsChanged, keyCode: 55, flags: [])

        // 3. Escape (53) cancels capture and delivers nil.
        monitor.captureNextShortcut()
        XCTAssertTrue(monitor.handleEvent(type: .keyDown, keyCode: 53, flags: []))
        XCTAssertEqual(captured.count, 3)
        XCTAssertNil(captured[2])
    }

    func testLiveEventTagIsIgnoredAndUserInteractionAndPasteFire() {
        let monitor = makeMonitor()
        var interactions = 0, pastes = 0
        monitor.onUserInteraction = { interactions += 1 }
        monitor.onPaste = { pastes += 1 }

        // Synthetic live-insertion events tagged with liveEventTag are completely ignored.
        XCTAssertFalse(monitor.handleEvent(type: .keyDown, keyCode: 9, flags: .maskCommand, userData: TextInserter.liveEventTag))
        XCTAssertFalse(monitor.handleEvent(type: .leftMouseDown, userData: TextInserter.liveEventTag))
        XCTAssertEqual(interactions, 0)
        XCTAssertEqual(pastes, 0)

        // Mouse clicks and normal keystrokes trigger onUserInteraction without consuming events.
        XCTAssertFalse(monitor.handleEvent(type: .leftMouseDown))
        XCTAssertFalse(monitor.handleEvent(type: .scrollWheel))
        XCTAssertFalse(monitor.handleEvent(type: .keyDown, keyCode: 0, flags: []))
        XCTAssertEqual(interactions, 3)

        // Real Cmd+V triggers onPaste (and also counts as user interaction).
        XCTAssertFalse(monitor.handleEvent(type: .keyDown, keyCode: 9, flags: .maskCommand))
        XCTAssertEqual(pastes, 1)

        // When monitorsUserInteraction is false (idle / standard mode), mouse & scroll do not fire onUserInteraction.
        monitor.monitorsUserInteraction = false
        let before = interactions
        XCTAssertFalse(monitor.handleEvent(type: .leftMouseDown))
        XCTAssertFalse(monitor.handleEvent(type: .scrollWheel))
        XCTAssertFalse(monitor.handleEvent(type: .keyDown, keyCode: 0, flags: []))
        XCTAssertEqual(interactions, before)
    }
}
