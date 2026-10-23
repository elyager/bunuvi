import AppKit
import ApplicationServices

/// Pastes live revisions into only this dictation's range, preserving the clipboard.
@MainActor
final class LiveTextInsertion {
    private(set) var destination: CorrectionMonitor.Destination?
    private let applicationPID: pid_t
    private var expectedValue = ""
    private var expectedSelection = CFRange()
    private var replacement = CFRange()
    private var pendingUpdate: Task<Bool, Never>?
    private var revision = 0
    private var hasDelivered = false
    private var keyboardFocus: AXUIElement?
    private var keyboardWindow: AXUIElement?
    private var insertedText = ""
    private(set) var isActive = true

    init?() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let focused = TextInserter.focusedElement() else { return nil }
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(focused, &elementPID) == .success,
              elementPID == app.processIdentifier else { return nil }
        applicationPID = elementPID
        if let destination = CorrectionMonitor.Destination.capture(),
           let value = Self.value(destination.element),
           let selection = Self.selection(destination.element) {
            self.destination = destination
            expectedValue = value
            expectedSelection = selection
            replacement = selection
        } else {
            guard elementPID != getpid() else { return nil }
            var rawRole: CFTypeRef?
            AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &rawRole)
            let role = rawRole as? String
            let isTextField = role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXComboBoxRole
            let isSublimeEditor = role == kAXWindowRole
                && app.bundleIdentifier?.hasPrefix("com.sublimetext.") == true
            guard isTextField || isSublimeEditor else { return nil }
            // Custom editors such as Sublime expose a window, but no readable
            // text/selection. Retain that focus and revise via ordinary keys.
            keyboardFocus = focused
            keyboardWindow = Self.focusedWindow(applicationPID)
        }
    }

    @discardableResult
    func update(_ text: String) async -> Bool {
        revision += 1
        let currentRevision = revision
        let previous = pendingUpdate
        let update = Task { @MainActor in
            _ = await previous?.value
            // Keep the newest cumulative hypothesis if updates arrive during a paste.
            guard currentRevision == self.revision else { return self.isActive }
            return await self.performUpdate(text)
        }
        pendingUpdate = update
        return await update.value
    }

    /// Only focus identity is checked here: a paste may temporarily change its
    /// own selection/value while the controller is deciding whether to rebind.
    var hasSameFocus: Bool {
        guard isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == applicationPID else { return false }
        guard let destination else { return keyboardStillFocused() }
        guard let focused = TextInserter.focusedEditableElement() else { return false }
        return CFEqual(focused, destination.element)
    }

    func cancel() {
        isActive = false
        revision += 1
    }

    func waitForPendingUpdate() async {
        _ = await pendingUpdate?.value
    }

    private func performUpdate(_ text: String) async -> Bool {
        guard isActive else { return false }
        guard let destination else { return await performKeyboardUpdate(text) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == applicationPID,
              let focused = TextInserter.focusedEditableElement(), CFEqual(focused, destination.element),
              Self.value(focused) == expectedValue,
              let selection = Self.selection(focused),
              selection.location == expectedSelection.location, selection.length == expectedSelection.length else {
            isActive = false
            return false
        }
        let nextValue = destination.prefix + text + destination.suffix
        if nextValue == expectedValue { return true }
        var range = replacement
        guard let selectedRange = AXValueCreate(.cfRange, &range),
              AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, selectedRange) == .success else {
            isActive = false
            return false
        }
        // Empty web editors can expose their placeholder as AXValue. The first
        // paste removes it, so verify the actual inserted text before adopting
        // the field's real surrounding text for subsequent revisions.
        var deliveredValue: String?
        // Selection and paste can be asynchronous in a web-backed editor.
        guard await waitForSelection(range, on: focused),
              isActive, Self.value(focused) == expectedValue,
              await TextInserter.pasteLive(text, into: focused, delivered: {
                  guard let actual = Self.value(focused),
                        Self.verifiesDelivery(actual: actual, expected: nextValue, text: text,
                                              firstPasteAtStart: !self.hasDelivered
                                                && self.replacement.location == 0
                                                && self.replacement.length == 0) else { return false }
                  deliveredValue = actual
                  return true
              }) else {
            // Restore the caret if the field rejected replacement without changing its value.
            if isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == applicationPID,
               let current = TextInserter.focusedEditableElement(), CFEqual(current, focused),
               Self.value(focused) == expectedValue,
               let previous = AXValueCreate(.cfRange, &expectedSelection) {
                AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, previous)
            }
            isActive = false
            return false
        }
        guard isActive, let deliveredValue else { return false }
        if deliveredValue != nextValue {
            self.destination = CorrectionMonitor.Destination(element: focused, prefix: "",
                suffix: (deliveredValue as NSString).substring(from: text.utf16.count))
        }
        replacement = CFRange(location: destination.prefix.utf16.count, length: text.utf16.count)
        var caret = CFRange(location: replacement.location + replacement.length, length: 0)
        guard let caretValue = AXValueCreate(.cfRange, &caret),
              AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, caretValue) == .success,
              await waitForSelection(caret, on: focused) else {
            isActive = false
            return false
        }
        expectedValue = deliveredValue
        expectedSelection = caret
        hasDelivered = true
        return true
    }

    private func keyboardStillFocused() -> Bool {
        guard isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == applicationPID,
              let keyboardFocus, let focused = TextInserter.focusedElement(),
              CFEqual(focused, keyboardFocus) else { return false }
        if let keyboardWindow {
            guard let current = Self.focusedWindow(applicationPID),
                  CFEqual(current, keyboardWindow) else { return false }
        }
        return true
    }

    private func performKeyboardUpdate(_ text: String) async -> Bool {
        guard keyboardStillFocused() else { cancel(); return false }
        if text == insertedText { return true }
        // Leave the stable prefix alone. Select only the previous hypothesis's
        // changed suffix, using composed characters rather than UTF-16 units.
        let shared = zip(insertedText, text).prefix { $0 == $1 }.count
        let removed = insertedText.count - shared
        for index in 0..<removed {
            guard keyboardStillFocused() else { cancel(); return false }
            TextInserter.liveKey(123, flags: .maskShift) // Shift + Left
            if index % 8 == 7 {
                do { try await Task.sleep(for: .milliseconds(10)) }
                catch { cancel(); return false }
            }
        }
        let suffix = String(text.dropFirst(shared))
        guard keyboardStillFocused() else { cancel(); return false }
        let delivered: Bool
        if suffix.isEmpty {
            TextInserter.liveKey(51) // Delete the selected suffix.
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { cancel(); return false }
            delivered = keyboardStillFocused()
        } else {
            delivered = await TextInserter.pasteLiveUnverified(suffix, stillFocused: keyboardStillFocused)
        }
        guard delivered else { cancel(); return false }
        insertedText = text
        return true
    }

    private static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
            kAXFocusedWindowAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private func waitForSelection(_ expected: CFRange, on element: AXUIElement) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(250) {
            guard isActive,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == applicationPID,
                  let focused = TextInserter.focusedEditableElement(), CFEqual(focused, element) else { return false }
            if let actual = Self.selection(element), actual.location == expected.location,
               actual.length == expected.length { return true }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return false
    }

    /// Accept only an exact replacement, or the verified first insertion into
    /// an empty editor whose placeholder/newline representation disappeared.
    /// Never relax surrounding-text verification after the first delivery.
    nonisolated static func verifiesDelivery(actual: String, expected: String, text: String,
                                             firstPasteAtStart: Bool) -> Bool {
        if actual == expected { return true }
        guard firstPasteAtStart else { return false }
        return actual == text || actual == text + "\n"
    }

    private static func value(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func selection(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        return AXValueGetValue(axValue, .cfRange, &range) ? range : nil
    }
}
