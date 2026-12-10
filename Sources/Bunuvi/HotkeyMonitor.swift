import SpeechCore
import AppKit

/// Watches configurable shortcuts system-wide. Matching non-modifier key events
/// are consumed so the shortcut does not also reach the frontmost application.
final class HotkeyMonitor {
    var onHoldPress: () -> Void = {}
    var onHoldRelease: () -> Void = {}
    var onHandsFreeToggle: () -> Void = {}
    var onTeachWord: () -> Void = {}
    var onShortcutCaptured: (KeyboardShortcut?) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onUserInteraction: () -> Void = {}

    var holdShortcut: KeyboardShortcut = .rightOption
    var handsFreeShortcut: KeyboardShortcut = .functionSpace
    var teachWordShortcut: KeyboardShortcut = .controlOptionW

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pressedModifiers: Set<UInt16> = []
    private var holdIsActive = false
    private var handsFreeIsActive = false
    private var teachWordIsActive = false
    private var suppressedKeyCodes: Set<UInt16> = []
    private var isCapturing = false
    private var capturedModifiers: Set<UInt16> = []

    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }
        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
                ? nil
                : Unmanaged.passUnretained(event)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: context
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
        runLoopSource = nil
        eventTap = nil
        pressedModifiers.removeAll()
        holdIsActive = false
        handsFreeIsActive = false
        teachWordIsActive = false
        suppressedKeyCodes.removeAll()
        isCapturing = false
    }

    func captureNextShortcut() {
        isCapturing = true
        capturedModifiers.removeAll()
    }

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

        // Bunuvi's selection/paste events must not invalidate its own range.
        if event.getIntegerValueField(.eventSourceUserData) == TextInserter.liveEventTag { return false }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .scrollWheel {
            onUserInteraction()
            return false
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .flagsChanged, Self.isModifier(keyCode) {
            updateModifier(keyCode, flags: event.flags)
            if isCapturing { return captureModifierChange(keyCode) }
            updateHoldState()
            return false
        }

        guard type == .keyDown || type == .keyUp else { return false }
        if isCapturing { return captureKey(type: type, keyCode: keyCode) }

        if type == .keyDown, keyCode == 9, event.flags.contains(.maskCommand) {
            DispatchQueue.main.async { self.onPaste() }
        }

        if type == .keyUp, suppressedKeyCodes.remove(keyCode) != nil {
            if handsFreeShortcut.keyCode == keyCode { handsFreeIsActive = false }
            if teachWordShortcut.keyCode == keyCode { teachWordIsActive = false }
            if holdShortcut.keyCode == keyCode, holdIsActive {
                holdIsActive = false
                DispatchQueue.main.async { self.onHoldRelease() }
            }
            return true
        }

        let isHoldTrigger = holdShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
        let isHandsFreeTrigger = handsFreeShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
        let isTeachWordTrigger = teachWordShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)

        if type == .keyDown {
            if !isHoldTrigger && !isHandsFreeTrigger && !isTeachWordTrigger { onUserInteraction() }
            if isHoldTrigger || isHandsFreeTrigger || isTeachWordTrigger { suppressedKeyCodes.insert(keyCode) }
            if isTeachWordTrigger, !teachWordIsActive {
                teachWordIsActive = true
                DispatchQueue.main.async { self.onTeachWord() }
            }
            if isHandsFreeTrigger, !handsFreeIsActive {
                handsFreeIsActive = true
                DispatchQueue.main.async { self.onHandsFreeToggle() }
            }
            if isHoldTrigger, !holdIsActive {
                holdIsActive = true
                DispatchQueue.main.async { self.onHoldPress() }
            }
        } else {
            if handsFreeShortcut.keyCode == keyCode { handsFreeIsActive = false }
            if teachWordShortcut.keyCode == keyCode { teachWordIsActive = false }
            if holdShortcut.keyCode == keyCode, holdIsActive {
                holdIsActive = false
                DispatchQueue.main.async { self.onHoldRelease() }
            }
        }
        return isHoldTrigger || isHandsFreeTrigger || isTeachWordTrigger
    }

    private func updateHoldState() {
        guard holdShortcut.keyCode == nil else {
            if holdIsActive, !holdShortcut.modifierKeyCodes.isSubset(of: pressedModifiers) {
                holdIsActive = false
                DispatchQueue.main.async { self.onHoldRelease() }
            }
            return
        }
        let active = holdShortcut.matches(modifiers: pressedModifiers, keyCode: nil)
        if active, !holdIsActive {
            holdIsActive = true
            DispatchQueue.main.async { self.onHoldPress() }
        } else if !active, holdIsActive {
            holdIsActive = false
            DispatchQueue.main.async { self.onHoldRelease() }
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
        if keyCode == 53 {
            cancelCapture()
            return true
        }
        guard !pressedModifiers.isEmpty else { return true }
        finishCapture(KeyboardShortcut(modifierKeyCodes: pressedModifiers, keyCode: keyCode))
        return true
    }

    private func finishCapture(_ shortcut: KeyboardShortcut) {
        isCapturing = false
        capturedModifiers.removeAll()
        DispatchQueue.main.async { self.onShortcutCaptured(shortcut) }
    }

    private func updateModifier(_ keyCode: UInt16, flags: CGEventFlags) {
        let flag = Self.flag(for: keyCode)
        // flagsChanged reports aggregate flags, so use the key's previous state
        // to distinguish left/right variants of the same modifier.
        if pressedModifiers.contains(keyCode) {
            pressedModifiers.remove(keyCode)
        } else if flags.contains(flag) {
            pressedModifiers.insert(keyCode)
        }
    }

    private static func isModifier(_ keyCode: UInt16) -> Bool {
        [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(keyCode)
    }

    private static func flag(for keyCode: UInt16) -> CGEventFlags {
        switch keyCode {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 63: return .maskSecondaryFn
        default: return []
        }
    }
}
