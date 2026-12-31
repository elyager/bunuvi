import AppKit
import SpeechCore

/// Watches configurable shortcuts system-wide and consumes matching non-modifier key events.
final class HotkeyMonitor {
    var onHoldPress: () -> Void = {}
    var onHoldRelease: () -> Void = {}
    var onHandsFreeToggle: () -> Void = {}
    var onTeachWord: () -> Void = {}
    var onShortcutCaptured: (KeyboardShortcut?) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onUserInteraction: () -> Void = {}

    private let stateLock = NSLock()
    private var _holdShortcut: KeyboardShortcut = .rightOption
    private var _handsFreeShortcut: KeyboardShortcut = .functionSpace
    private var _teachWordShortcut: KeyboardShortcut = .controlOptionW
    private var _monitorsUserInteraction = true

    var holdShortcut: KeyboardShortcut {
        get { stateLock.withLock { _holdShortcut } }
        set { stateLock.withLock { _holdShortcut = newValue } }
    }
    var handsFreeShortcut: KeyboardShortcut {
        get { stateLock.withLock { _handsFreeShortcut } }
        set { stateLock.withLock { _handsFreeShortcut = newValue } }
    }
    var teachWordShortcut: KeyboardShortcut {
        get { stateLock.withLock { _teachWordShortcut } }
        set { stateLock.withLock { _teachWordShortcut = newValue } }
    }
    var monitorsUserInteraction: Bool {
        get { stateLock.withLock { _monitorsUserInteraction } }
        set { stateLock.withLock { _monitorsUserInteraction = newValue } }
    }

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var pressedModifiers: Set<UInt16> = []
    private var holdIsActive = false
    private var handsFreeIsActive = false
    private var teachWordIsActive = false
    private var suppressedKeyCodes: Set<UInt16> = []
    private var isCapturing = false
    private var capturedModifiers: Set<UInt16> = []
    private let dispatch: (@escaping () -> Void) -> Void

    init(dispatch: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.dispatch = dispatch
    }

    deinit {
        stop()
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
        if stateLock.withLock({ eventTap != nil }) { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)

        let ready = DispatchSemaphore(value: 0)
        var started = false
        let thread = Thread { [weak self] in
            guard let self else { ready.signal(); return }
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
                ready.signal()
                return
            }
            let runLoop = CFRunLoopGetCurrent()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.stateLock.withLock {
                self.eventTap = tap
                self.runLoopSource = source
                self.tapRunLoop = runLoop
            }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            started = true
            ready.signal()
            CFRunLoopRun()
            if let source { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        thread.name = "dev.elyager.bunuvi.hotkey-tap"
        thread.qualityOfService = .userInteractive
        stateLock.withLock { tapThread = thread }
        thread.start()
        ready.wait()
        if !started {
            stateLock.withLock { tapThread = nil }
        }
        return started
    }

    func stop() {
        let (tap, runLoop) = stateLock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            let currentTap = eventTap
            let currentLoop = tapRunLoop
            eventTap = nil
            runLoopSource = nil
            tapRunLoop = nil
            tapThread = nil
            pressedModifiers.removeAll()
            suppressedKeyCodes.removeAll()
            holdIsActive = false
            handsFreeIsActive = false
            teachWordIsActive = false
            isCapturing = false
            capturedModifiers.removeAll()
            return (currentTap, currentLoop)
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop { CFRunLoopStop(runLoop) }
    }

    func captureNextShortcut() {
        stateLock.withLock {
            isCapturing = true
            capturedModifiers.removeAll()
        }
    }

    func cancelCapture() {
        stateLock.withLock {
            isCapturing = false
            capturedModifiers.removeAll()
        }
        dispatch { self.onShortcutCaptured(nil) }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = stateLock.withLock({ eventTap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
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

        var actions: [() -> Void] = []
        let consumed: Bool = stateLock.withLock {
            if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .scrollWheel {
                if _monitorsUserInteraction {
                    actions.append { self.onUserInteraction() }
                }
                return false
            }

            if type == .flagsChanged, let flag = Self.modifierFlags[keyCode] {
                if pressedModifiers.contains(keyCode) { pressedModifiers.remove(keyCode) }
                else if flags.contains(flag) { pressedModifiers.insert(keyCode) }
                if isCapturing { return captureModifierChangeLocked(keyCode, actions: &actions) }
                updateHoldStateLocked(actions: &actions)
                return false
            }

            guard type == .keyDown || type == .keyUp else { return false }
            if isCapturing { return captureKeyLocked(type: type, keyCode: keyCode, actions: &actions) }

            if type == .keyDown, keyCode == 9, flags.contains(.maskCommand) {
                actions.append { self.onPaste() }
            }
            if type == .keyUp {
                let wasSuppressed = suppressedKeyCodes.remove(keyCode) != nil
                releaseKeyLocked(keyCode, actions: &actions)
                return wasSuppressed
            }

            let isHold = _holdShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
            let isHandsFree = _handsFreeShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
            let isTeach = _teachWordShortcut.matches(modifiers: pressedModifiers, keyCode: keyCode)
            let matched = isHold || isHandsFree || isTeach
            if !matched {
                if _monitorsUserInteraction {
                    actions.append { self.onUserInteraction() }
                }
                return false
            }

            suppressedKeyCodes.insert(keyCode)
            if isTeach, !teachWordIsActive { teachWordIsActive = true; actions.append { self.onTeachWord() } }
            if isHandsFree, !handsFreeIsActive { handsFreeIsActive = true; actions.append { self.onHandsFreeToggle() } }
            if isHold, !holdIsActive { holdIsActive = true; actions.append { self.onHoldPress() } }
            return true
        }

        for action in actions {
            dispatch(action)
        }
        return consumed
    }

    private func releaseKeyLocked(_ keyCode: UInt16, actions: inout [() -> Void]) {
        if _handsFreeShortcut.keyCode == keyCode { handsFreeIsActive = false }
        if _teachWordShortcut.keyCode == keyCode { teachWordIsActive = false }
        if _holdShortcut.keyCode == keyCode, holdIsActive {
            holdIsActive = false
            actions.append { self.onHoldRelease() }
        }
    }

    private func updateHoldStateLocked(actions: inout [() -> Void]) {
        guard _holdShortcut.keyCode == nil else {
            if holdIsActive, !_holdShortcut.modifierKeyCodes.isSubset(of: pressedModifiers) {
                holdIsActive = false
                actions.append { self.onHoldRelease() }
            }
            return
        }
        let active = _holdShortcut.matches(modifiers: pressedModifiers, keyCode: nil)
        if active != holdIsActive {
            holdIsActive = active
            actions.append { active ? self.onHoldPress() : self.onHoldRelease() }
        }
    }

    private func captureModifierChangeLocked(_ keyCode: UInt16, actions: inout [() -> Void]) -> Bool {
        if pressedModifiers.contains(keyCode) {
            capturedModifiers.insert(keyCode)
        } else if pressedModifiers.isEmpty, !capturedModifiers.isEmpty {
            finishCaptureLocked(KeyboardShortcut(modifierKeyCodes: capturedModifiers, keyCode: nil), actions: &actions)
        }
        return false
    }

    private func captureKeyLocked(type: CGEventType, keyCode: UInt16, actions: inout [() -> Void]) -> Bool {
        guard type == .keyDown else { return true }
        if keyCode == 53 {
            isCapturing = false
            capturedModifiers.removeAll()
            actions.append { self.onShortcutCaptured(nil) }
            return true
        }
        if !pressedModifiers.isEmpty {
            finishCaptureLocked(KeyboardShortcut(modifierKeyCodes: pressedModifiers, keyCode: keyCode), actions: &actions)
        }
        return true
    }

    private func finishCaptureLocked(_ shortcut: KeyboardShortcut, actions: inout [() -> Void]) {
        isCapturing = false
        capturedModifiers.removeAll()
        actions.append { self.onShortcutCaptured(shortcut) }
    }
}
