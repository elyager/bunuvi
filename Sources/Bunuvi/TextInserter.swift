import AppKit

/// Inserts text at the cursor of the frontmost app by swapping the pasteboard
/// and synthesizing ⌘V, then restoring the previous pasteboard contents.
/// This is the only insertion method that works across native, Electron, and
/// web apps alike. Requires Accessibility permission to post the key event.
enum TextInserter {
    static let liveEventTag: Int64 = 0x4D55524D5552
    private static let cKeyCode: CGKeyCode = 8
    private static let vKeyCode: CGKeyCode = 9
    private static var pendingClipboard: (items: [NSPasteboardItem], changeCount: Int)?

    /// Live revisions must finish delivery before another paste can reuse the clipboard.
    @MainActor
    static func pasteLive(_ text: String, into element: AXUIElement,
                          delivered: () -> Bool) async -> Bool {
        func stillFocused() -> Bool {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let focused = focusedEditableElement() else { return false }
            return CFEqual(focused, element)
        }
        return await pasteLive(text, stillFocused: stillFocused, delivered: delivered)
    }

    /// Custom editors may not expose AX text. Give paste time to consume the
    /// clipboard, but do not claim text delivery was verified in those editors.
    @MainActor
    static func pasteLiveUnverified(_ text: String, stillFocused: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        return await pasteLive(text, stillFocused: stillFocused, delivered: {
            ContinuousClock.now - start >= .milliseconds(500)
        })
    }

    @MainActor
    private static func pasteLive(_ text: String, stillFocused: () -> Bool,
                                  delivered: () -> Bool) async -> Bool {
        guard stillFocused() else { return false }
        let pasteboard = NSPasteboard.general
        let savedItems = copyItems(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let pastedChangeCount = pasteboard.changeCount
        defer {
            // Preserve anything the user copies while a paste is in flight.
            if pasteboard.changeCount == pastedChangeCount {
                pasteboard.clearContents()
                if !savedItems.isEmpty { pasteboard.writeObjects(savedItems) }
            }
        }
        guard stillFocused() else { return false }
        paste(tag: liveEventTag)
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(1) {
            guard stillFocused() else { return false }
            if delivered() { return true }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return stillFocused() && delivered()
    }

    /// Returns true when an editable element was focused and a paste was sent.
    /// Otherwise, leaves the text on the pasteboard for the user to paste later.
    @discardableResult
    static func insert(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        guard hasFocusedEditableElement() else {
            if pendingClipboard?.changeCount != pasteboard.changeCount {
                pendingClipboard = (copyItems(from: pasteboard), pasteboard.changeCount)
            }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            pendingClipboard?.changeCount = pasteboard.changeCount
            return false
        }

        let savedItems: [NSPasteboardItem]
        if let pendingClipboard, pendingClipboard.changeCount == pasteboard.changeCount {
            savedItems = pendingClipboard.items
        } else {
            savedItems = copyItems(from: pasteboard)
        }
        pendingClipboard = nil

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        paste()
        restore(items: savedItems, after: 0.5)
        return true
    }

    /// Restores the clipboard saved when a transcription had nowhere to go.
    /// Called when the global event monitor sees the user paste it later.
    static func restorePendingClipboardAfterPaste() {
        let pasteboard = NSPasteboard.general
        guard let pendingClipboard,
              pendingClipboard.changeCount == pasteboard.changeCount,
              hasFocusedEditableElement()
        else {
            if pendingClipboard?.changeCount != pasteboard.changeCount {
                self.pendingClipboard = nil
            }
            return
        }
        self.pendingClipboard = nil
        restore(items: pendingClipboard.items, after: 0.5)
    }

    private static func copyItems(from pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        pasteboard.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []
    }

    private static func restore(items: [NSPasteboardItem], after delay: TimeInterval) {
        let changeCount = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let pasteboard = NSPasteboard.general
            guard pasteboard.changeCount == changeCount else { return }
            pasteboard.clearContents()
            if !items.isEmpty {
                pasteboard.writeObjects(items)
            }
        }
    }

    private static func hasFocusedEditableElement() -> Bool {
        focusedEditableElement() != nil
    }

    static func focusedElement() -> AXUIElement? {
        var focusedValue: CFTypeRef?
        let systemWideElement = AXUIElementCreateSystemWide()
        guard AXUIElementCopyAttributeValue(
            systemWideElement,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success,
        let focusedValue,
        CFGetTypeID(focusedValue) == AXUIElementGetTypeID()
        else { return nil }

        return unsafeBitCast(focusedValue, to: AXUIElement.self)
    }

    static func focusedEditableElement() -> AXUIElement? {
        guard let focusedElement = focusedElement() else { return nil }
        if selectedTextRangeIsSettable(on: focusedElement) { return focusedElement }

        var editableAncestorValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focusedElement,
            "AXEditableAncestor" as CFString,
            &editableAncestorValue
        ) == .success,
        let editableAncestorValue,
        CFGetTypeID(editableAncestorValue) == AXUIElementGetTypeID()
        else { return nil }

        let editableAncestor = unsafeBitCast(editableAncestorValue, to: AXUIElement.self)
        return selectedTextRangeIsSettable(on: editableAncestor) ? editableAncestor : nil
    }

    private static func selectedTextRangeIsSettable(on element: AXUIElement) -> Bool {
        var isSettable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &isSettable
        ) == .success && isSettable.boolValue
    }

    /// Only used for revisions of text that Bunuvi itself inserted. The event
    /// tag lets the existing hotkey monitor distinguish these from user edits.
    static func liveKey(_ keyCode: CGKeyCode, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: liveEventTag)
            event?.post(tap: .cghidEventTap)
        }
    }

    /// Reads the currently highlighted text from the frontmost app.
    /// Prefers Accessibility (`kAXSelectedTextAttribute`), falling back to a
    /// brief tagged ⌘C + clipboard restore so it works in Electron, web, and terminal apps.
    @MainActor
    static func readSelectedText() async -> String? {
        if let focused = focusedElement() {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &value) == .success,
               let selected = value as? String,
               !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return selected
            }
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
            if pasteboard.changeCount != beforeCount {
                return pasteboard.string(forType: .string)
            }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return nil }
        }
        return nil
    }

    private static func paste(tag: Int64 = 0) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.setIntegerValueField(.eventSourceUserData, value: tag)
        keyUp?.setIntegerValueField(.eventSourceUserData, value: tag)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}
