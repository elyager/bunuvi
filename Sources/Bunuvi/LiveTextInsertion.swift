import AppKit
import ApplicationServices

/// Abstraction over live text insertion so DictationController can be tested without Accessibility APIs.
@MainActor
protocol LiveInsertionSession: AnyObject {
    var destination: CorrectionMonitor.Destination? { get }
    var hasSameFocus: Bool { get }
    @discardableResult func update(_ text: String) async -> Bool
    @discardableResult func commit(_ text: String) async -> Bool
    func cancel()
    func waitForPendingUpdate() async
}

extension LiveInsertionSession {
    @discardableResult func commit(_ text: String) async -> Bool {
        await update(text)
    }
}

/// Pastes live revisions into only this dictation's range, preserving the clipboard.
@MainActor
final class LiveTextInsertion: LiveInsertionSession {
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
              let focused = TextInserter.focusedElement(),
              let elementPID = focused.axPID(),
              elementPID == app.processIdentifier else { return nil }
        applicationPID = elementPID
        if let destination = CorrectionMonitor.Destination.capture(),
           let value = destination.element.axString(kAXValueAttribute),
           let selection = destination.element.axSelectedRange() {
            self.destination = destination
            expectedValue = value
            expectedSelection = selection
            replacement = selection
        } else {
            guard elementPID != getpid() else { return nil }
            let role = focused.axString(kAXRoleAttribute)
            let isTextField = role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXComboBoxRole
            let isSublime = role == kAXWindowRole && app.bundleIdentifier?.hasPrefix("com.sublimetext.") == true
            guard isTextField || isSublime else { return nil }
            keyboardFocus = focused
            keyboardWindow = AXUIElementCreateApplication(applicationPID).axElement(kAXFocusedWindowAttribute)
        }
    }

    @discardableResult
    func update(_ text: String) async -> Bool {
        await enqueueUpdate(text, freeze: false)
    }

    @discardableResult
    func commit(_ text: String) async -> Bool {
        await enqueueUpdate(text, freeze: true)
    }

    private func enqueueUpdate(_ text: String, freeze: Bool) async -> Bool {
        revision += 1
        let currentRevision = revision
        let previous = pendingUpdate
        let update = Task { @MainActor in
            _ = await previous?.value
            guard self.isActive, !Task.isCancelled, currentRevision == self.revision else { return false }
            return await self.performUpdate(text, freeze: freeze)
        }
        pendingUpdate = update
        return await update.value
    }

    var hasSameFocus: Bool {
        guard isActive else { return false }
        guard let destination else { return keyboardStillFocused() }
        return TextInserter.isEditableFocused(destination.element, pid: applicationPID)
    }

    func cancel() {
        isActive = false
        revision += 1
        pendingUpdate?.cancel()
    }
    func waitForPendingUpdate() async { _ = await pendingUpdate?.value }

    private func performUpdate(_ text: String, freeze: Bool) async -> Bool {
        guard isActive else { return false }
        guard let destination else { return await performKeyboardUpdate(text, freeze: freeze) }
        let element = destination.element
        guard TextInserter.isEditableFocused(element, pid: applicationPID),
              element.axString(kAXValueAttribute) == expectedValue,
              let selection = element.axSelectedRange(),
              selection.location == expectedSelection.location, selection.length == expectedSelection.length else {
            isActive = false
            return false
        }
        let nextValue = destination.prefix + text + destination.suffix
        if nextValue == expectedValue {
            if freeze {
                self.destination = CorrectionMonitor.Destination(
                    element: element, prefix: destination.prefix + text, suffix: destination.suffix
                )
                replacement = expectedSelection
            }
            return true
        }
        guard element.setAXSelectedRange(replacement) else { isActive = false; return false }

        var deliveredValue: String?
        let firstAtStart = !hasDelivered && replacement.location == 0 && replacement.length == 0
        guard await waitForSelection(replacement, on: element),
              isActive, !Task.isCancelled, element.axString(kAXValueAttribute) == expectedValue,
              await TextInserter.pasteLive(
                  text,
                  into: element,
                  stillActive: { [weak self] in
                      guard let self else { return false }
                      return self.isActive && !Task.isCancelled
                  },
                  delivered: {
                      guard let actual = element.axString(kAXValueAttribute),
                            Self.verifiesDelivery(actual: actual, expected: nextValue, text: text, firstPasteAtStart: firstAtStart) else {
                          return false
                      }
                      deliveredValue = actual
                      return true
                  }
              ) else {
            if isActive, TextInserter.isEditableFocused(element, pid: applicationPID),
               element.axString(kAXValueAttribute) == expectedValue {
                element.setAXSelectedRange(expectedSelection)
            }
            isActive = false
            return false
        }
        guard isActive, let deliveredValue else { return false }
        if deliveredValue != nextValue {
            self.destination = CorrectionMonitor.Destination(
                element: element, prefix: "", suffix: (deliveredValue as NSString).substring(from: text.utf16.count)
            )
        }
        let activeDestination = self.destination ?? destination
        replacement = CFRange(location: activeDestination.prefix.utf16.count, length: text.utf16.count)
        let caret = CFRange(location: replacement.location + replacement.length, length: 0)
        guard element.setAXSelectedRange(caret), await waitForSelection(caret, on: element) else {
            isActive = false
            return false
        }
        if freeze {
            self.destination = CorrectionMonitor.Destination(
                element: element,
                prefix: activeDestination.prefix + text,
                suffix: activeDestination.suffix
            )
            replacement = caret
        }
        expectedValue = deliveredValue
        expectedSelection = caret
        hasDelivered = true
        return true
    }

    private func keyboardStillFocused() -> Bool {
        guard isActive, !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == applicationPID,
              let keyboardFocus, let focused = TextInserter.focusedElement(),
              CFEqual(focused, keyboardFocus) else { return false }
        if let keyboardWindow {
            guard let current = AXUIElementCreateApplication(applicationPID).axElement(kAXFocusedWindowAttribute),
                  CFEqual(current, keyboardWindow) else { return false }
        }
        return true
    }

    private func performKeyboardUpdate(_ text: String, freeze: Bool) async -> Bool {
        guard keyboardStillFocused() else { cancel(); return false }
        if text == insertedText {
            if freeze { insertedText = "" }
            return true
        }
        let diff = Self.keyboardDiff(previous: insertedText, next: text)
        for index in 0..<diff.deleteCount {
            guard keyboardStillFocused() else { cancel(); return false }
            TextInserter.liveKey(123, flags: .maskShift) // Shift + Left
            if index % 8 == 7 {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { cancel(); return false }
            }
        }
        let suffix = diff.insertSuffix
        guard keyboardStillFocused() else { cancel(); return false }
        let delivered: Bool
        if suffix.isEmpty {
            TextInserter.liveKey(51) // Delete
            do { try await Task.sleep(for: .milliseconds(100)) } catch { cancel(); return false }
            delivered = keyboardStillFocused()
        } else {
            delivered = await TextInserter.pasteLiveUnverified(suffix, stillFocused: keyboardStillFocused)
        }
        guard delivered else { cancel(); return false }
        insertedText = freeze ? "" : text
        return true
    }

    private func waitForSelection(_ expected: CFRange, on element: AXUIElement) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(250) {
            guard isActive, !Task.isCancelled, TextInserter.isEditableFocused(element, pid: applicationPID) else { return false }
            if let actual = element.axSelectedRange(), actual.location == expected.location, actual.length == expected.length {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return false
    }

    nonisolated static func keyboardDiff(previous: String, next: String) -> (deleteCount: Int, insertSuffix: String) {
        let shared = zip(previous, next).prefix { $0 == $1 }.count
        return (previous.count - shared, String(next.dropFirst(shared)))
    }

    nonisolated static func verifiesDelivery(actual: String, expected: String, text: String, firstPasteAtStart: Bool) -> Bool {
        actual == expected || (firstPasteAtStart && (actual == text || actual == text + "\n"))
    }
}
