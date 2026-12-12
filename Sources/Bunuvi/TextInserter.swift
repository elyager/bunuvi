import AppKit
import ApplicationServices

extension AXUIElement {
    func axElement(_ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    func axString(_ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    func axSelectedRange() -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        return AXValueGetValue(axValue, .cfRange, &range) ? range : nil
    }

    @discardableResult
    func setAXSelectedRange(_ range: CFRange) -> Bool {
        var mutable = range
        guard let axValue = AXValueCreate(.cfRange, &mutable) else { return false }
        return AXUIElementSetAttributeValue(self, kAXSelectedTextRangeAttribute as CFString, axValue) == .success
    }

    func axPID() -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }

    func axIsSettable(_ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, attribute as CFString, &settable) == .success && settable.boolValue
    }
}

/// Inserts text at the cursor of the frontmost app by swapping the pasteboard
/// and synthesizing ⌘V, then restoring the previous pasteboard contents.
enum TextInserter {
    static let liveEventTag: Int64 = 0x4D55524D5552
    private static let cKeyCode: CGKeyCode = 8
    private static let vKeyCode: CGKeyCode = 9
    private static var pendingClipboard: (items: [NSPasteboardItem], changeCount: Int)?

    @MainActor
    static func pasteLive(_ text: String, into element: AXUIElement, delivered: () -> Bool) async -> Bool {
        await pasteLive(text, stillFocused: { isEditableFocused(element) }, delivered: delivered)
    }

    @MainActor
    static func pasteLiveUnverified(_ text: String, stillFocused: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        return await pasteLive(text, stillFocused: stillFocused, delivered: { ContinuousClock.now - start >= .milliseconds(500) })
    }

    @MainActor
    private static func pasteLive(_ text: String, stillFocused: () -> Bool, delivered: () -> Bool) async -> Bool {
        guard stillFocused() else { return false }
        let pasteboard = NSPasteboard.general
        let savedItems = copyItems(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let pastedCount = pasteboard.changeCount
        defer { restore(items: savedItems, to: pasteboard, ifChangeCount: pastedCount) }
        guard stillFocused() else { return false }
        postKey(vKeyCode, flags: .maskCommand, tag: liveEventTag)
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(1) {
            guard stillFocused() else { return false }
            if delivered() { return true }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return stillFocused() && delivered()
    }

    /// Returns true when an editable element was focused and a paste was sent.
    /// Otherwise leaves the text on the pasteboard for the user to paste later.
    @discardableResult
    static func insert(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        guard focusedEditableElement() != nil else {
            if pendingClipboard?.changeCount != pasteboard.changeCount {
                pendingClipboard = (copyItems(from: pasteboard), pasteboard.changeCount)
            }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            pendingClipboard?.changeCount = pasteboard.changeCount
            return false
        }
        let savedItems = (pendingClipboard?.changeCount == pasteboard.changeCount)
            ? pendingClipboard!.items : copyItems(from: pasteboard)
        pendingClipboard = nil
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        postKey(vKeyCode, flags: .maskCommand)
        scheduleRestore(items: savedItems, after: 0.5)
        return true
    }

    static func restorePendingClipboardAfterPaste() {
        let pasteboard = NSPasteboard.general
        guard let pending = pendingClipboard, pending.changeCount == pasteboard.changeCount,
              focusedEditableElement() != nil else {
            if pendingClipboard?.changeCount != pasteboard.changeCount { pendingClipboard = nil }
            return
        }
        pendingClipboard = nil
        scheduleRestore(items: pending.items, after: 0.5)
    }

    static func focusedElement() -> AXUIElement? {
        AXUIElementCreateSystemWide().axElement(kAXFocusedUIElementAttribute)
    }

    static func focusedEditableElement() -> AXUIElement? {
        guard let focused = focusedElement() else { return nil }
        if focused.axIsSettable(kAXSelectedTextRangeAttribute) { return focused }
        guard let ancestor = focused.axElement("AXEditableAncestor"),
              ancestor.axIsSettable(kAXSelectedTextRangeAttribute) else { return nil }
        return ancestor
    }

    static func isEditableFocused(_ element: AXUIElement, pid: pid_t? = nil) -> Bool {
        guard let elementPID = pid ?? element.axPID(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == elementPID,
              let focused = focusedEditableElement() else { return false }
        return CFEqual(focused, element)
    }

    static func liveKey(_ keyCode: CGKeyCode, flags: CGEventFlags = []) {
        postKey(keyCode, flags: flags, tag: liveEventTag)
    }

    /// Reads highlighted text from the frontmost app via AX, falling back to tagged ⌘C + clipboard restore.
    @MainActor
    static func readSelectedText() async -> String? {
        if let selected = focusedElement()?.axString(kAXSelectedTextAttribute),
           !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return selected
        }
        let pasteboard = NSPasteboard.general
        let savedItems = copyItems(from: pasteboard)
        let beforeCount = pasteboard.changeCount
        defer {
            if pasteboard.changeCount != beforeCount {
                pasteboard.clearContents()
                if !savedItems.isEmpty { pasteboard.writeObjects(savedItems) }
            }
        }
        liveKey(cKeyCode, flags: .maskCommand)
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(250) {
            if pasteboard.changeCount != beforeCount { return pasteboard.string(forType: .string) }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return nil }
        }
        return nil
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags = [], tag: Int64 = 0) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down)
            event?.flags = flags
            if tag != 0 { event?.setIntegerValueField(.eventSourceUserData, value: tag) }
            event?.post(tap: .cghidEventTap)
        }
    }

    private static func copyItems(from pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        } ?? []
    }

    private static func restore(items: [NSPasteboardItem], to pasteboard: NSPasteboard, ifChangeCount expected: Int) {
        guard pasteboard.changeCount == expected else { return }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }

    private static func scheduleRestore(items: [NSPasteboardItem], after delay: TimeInterval) {
        let changeCount = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            restore(items: items, to: .general, ifChangeCount: changeCount)
        }
    }
}
