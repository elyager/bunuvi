import AppKit
import SpeechCore

/// Watches configurable shortcuts system-wide and consumes matching non-modifier key events.
final class HotkeyMonitor {
    var onHoldPress: () -> Void = {}
    var onHoldRelease: () -> Void = {}
    var onHandsFreeToggle: () -> Void = {}
    var onAICompactToggle: () -> Void = {}
    var onTeachWord: () -> Void = {}
    var onShortcutCaptured: (KeyboardShortcut?) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onUserInteraction: () -> Void = {}

    var holdShortcut: KeyboardShortcut = .rightOption
    var handsFreeShortcut: KeyboardShortcut = .functionSpace
    var aiCompactShortcut: KeyboardShortcut = .controlOptionCommandSpace
    var teachWordShortcut: KeyboardShortcut = .controlOptionW

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pressedModifiers: Set<UInt16> = []
    private var holdIsActive = false
    private var handsFreeIsActive = false
    private var aiCompactIsActive = false
    private var teachWordIsActive = false
    private var suppressedKeyCodes: Set<UInt16> = []
    private var isCapturing = false
    private var capturedModifiers: Set<UInt16> = []
    private let dispatch: (@escaping () -> Void) -> Void

    init(dispatch: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.dispatch = dispatch
    }

    private static let modifierFlags: [UInt16: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand,
        56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn,
    ]

    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
            return monitor.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask), callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.app.error("could not create keyboard event tap; Accessibility permission may be missing")
            return false
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: false) }
        runLoopSource = nil; eventTap = nil
        pressedModifiers.removeAll(); suppressedKeyCodes.removeAll()
        holdIsActive = false; handsFreeIsActive = false; aiCompactIsActive = false; teachWordIsActive = false; isCapturing = false
    }

    func captureNextShortcut() { isCapturing = true; capturedModifiers.removeAll() }

    func cancelCapture() {
        isCapturing = false
        capturedModifiers.removeAll()
        onShortcutCaptured(nil)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return false
        }
        return handleEvent(
            type: type,
            keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags,
            userData: event.getIntegerValueField(.eventSourceUserData)
        )
    }

    func handleEvent(type: CGEventType, keyCode: UInt16 = 0, flags: CGEventFlags = [], userData: Int64 = 0) -> Bool {
        if userData == TextInserter.liveEventTag { return false }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .scrollWheel {
            onUserInteraction()
            return false
        }

        if type == .flagsChanged, let flag = Self.modifierFlags[keyCode] {
            if pressedModifiers.contains(keyCode) { pressedModifiers.remove(keyCode) }
            else if flags.contains(flag) { pressedModifiers.insert(keyCode) }
            if isCapturing { return captureModifierChange(keyCode) }
            updateHoldState()
            return false
        }

        guard type == .keyDown || type == .keyUp else { return false }
        if isCapturing { return captureKey(type: type, keyCode: keyCode) }

        if type == .keyDown, keyCode == 9, flags.contains(.maskCommand) {
            dispatch { self.onPaste() }
        }
        if type == .keyUp {
            let wasSuppressed = suppressedKeyCodes.remove(keyCode) != nil
            releaseKey(keyCode)
            return wasSuppressed
        }

        let isHold = holdShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
        let isHandsFree = handsFreeShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
        let isAICompact = aiCompactShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
        let isTeach = teachWordShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
        let matched = isHold || isHandsFree || isAICompact || isTeach
        if !matched { onUserInteraction(); return false }

        suppressedKeyCodes.insert(keyCode)
        if isTeach, !teachWordIsActive { teachWordIsActive = true; dispatch { self.onTeachWord() } }
        if isHandsFree, !handsFreeIsActive { handsFreeIsActive = true; dispatch { self.onHandsFreeToggle() } }
        if isAICompact, !aiCompactIsActive { aiCompactIsActive = true; dispatch { self.onAICompactToggle() } }
        if isHold, !holdIsActive { holdIsActive = true; dispatch { self.onHoldPress() } }
        return true
    }

    private func releaseKey(_ keyCode: UInt16) {
        if handsFreeShortcut.keyCode == keyCode { handsFreeIsActive = false }
        if aiCompactShortcut.keyCode == keyCode { aiCompactIsActive = false }
        if teachWordShortcut.keyCode == keyCode { teachWordIsActive = false }
        if holdShortcut.keyCode == keyCode, holdIsActive {
            holdIsActive = false
            dispatch { self.onHoldRelease() }
        }
    }

    private func updateHoldState() {
        guard holdShortcut.keyCode == nil else {
            if holdIsActive, !holdShortcut.modifierKeyCodes.isSubset(of: pressedModifiers) {
                holdIsActive = false
                dispatch { self.onHoldRelease() }
            }
            return
        }
        let active = holdShortcut.matches(modifiers: pressedModifiers, keyCode: nil)
        if active != holdIsActive {
            holdIsActive = active
            dispatch { active ? self.onHoldPress() : self.onHoldRelease() }
        }
    }

    private func captureModifierChange(_ keyCode: UInt16) -> Bool {
        if pressedModifiers.contains(keyCode) {
            capturedModifiers.insert(keyCode)
        } else if pressedModifiers.isEmpty, !capturedModifiers.isEmpty {
            finishCapture(KeyboardShortcut(modifierKeyCodes: capturedModifiers, keyCode: nil))
        }
        return false
    }

    private func captureKey(type: CGEventType, keyCode: UInt16) -> Bool {
        guard type == .keyDown else { return true }
        if keyCode == 53 { cancelCapture(); return true }
        if !pressedModifiers.isEmpty {
            finishCapture(KeyboardShortcut(modifierKeyCodes: pressedModifiers, keyCode: keyCode))
        }
        return true
    }

    private func finishCapture(_ shortcut: KeyboardShortcut) {
        isCapturing = false
        capturedModifiers.removeAll()
        dispatch { self.onShortcutCaptured(shortcut) }
    }
}
