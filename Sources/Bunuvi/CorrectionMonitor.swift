import AppKit

/// Tracks only the latest insertion for two minutes. Surrounding text must stay
/// identical, so edits elsewhere in a document cannot become dictionary rules.
@MainActor
final class CorrectionMonitor {
    struct Destination {
        let element: AXUIElement
        let prefix: String
        let suffix: String

        static func capture() -> Destination? {
            guard let element = TextInserter.focusedEditableElement(),
                  let value = stringValue(element), value.utf16.count <= 100_000,
                  let range = selectedRange(element),
                  range.location >= 0, range.length >= 0,
                  range.location <= (value as NSString).length,
                  range.length <= (value as NSString).length - range.location else { return nil }
            let text = value as NSString
            return Destination(element: element, prefix: text.substring(to: range.location),
                               suffix: text.substring(from: range.location + range.length))
        }

        func insertedText() -> String? {
            guard let value = Self.stringValue(element) else { return nil }
            return insertedText(in: value)
        }

        func insertedText(in value: String) -> String? {
            guard value.utf16.starts(with: prefix.utf16),
                  value.utf16.reversed().starts(with: suffix.utf16.reversed()),
                  value.utf16.count >= prefix.utf16.count + suffix.utf16.count else { return nil }
            return (value as NSString).substring(with: NSRange(location: prefix.utf16.count,
                length: value.utf16.count - prefix.utf16.count - suffix.utf16.count))
        }

        private static func stringValue(_ element: AXUIElement) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
            return value as? String
        }

        private static func selectedRange(_ element: AXUIElement) -> CFRange? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            let axValue = unsafeBitCast(value, to: AXValue.self)
            guard AXValueGetType(axValue) == .cfRange else { return nil }
            var range = CFRange()
            return AXValueGetValue(axValue, .cfRange, &range) ? range : nil
        }
    }

    private let dictionary: CorrectionDictionary
    var onLearned: ((String) -> Void)?
    private var task: Task<Void, Never>?
    private var original = ""
    private var destination: Destination?
    private var verifiedInsertion = false
    private var applicationPID: pid_t?
    private var clipboardCount = 0
    private var lastCandidate: String?
    private var stableSince = Date()

    init(dictionary: CorrectionDictionary) { self.dictionary = dictionary }

    func stop() {
        if verifiedInsertion, let text = destination?.insertedText(),
           let learned = dictionary.learn(original: original, corrected: text, allowSingleWord: true) {
            onLearned?(learned)
        }
        task?.cancel()
        task = nil
        destination = nil
        verifiedInsertion = false
        original = ""
    }

    func watch(_ text: String, destination: Destination?) {
        stop()
        guard dictionary.learnsCorrections else { return }
        original = text
        self.destination = destination
        applicationPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        clipboardCount = NSPasteboard.general.changeCount
        lastCandidate = nil
        let started = Date()
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self else { return }
                guard self.dictionary.learnsCorrections else { self.stop(); return }
                let elapsed = Date().timeIntervalSince(started)
                if elapsed > 120 { self.stop(); return }
                // Wait for synthetic paste to finish and prove that we are
                // observing the exact insertion before learning any edits.
                if !self.verifiedInsertion, self.destination?.insertedText() == self.original {
                    self.verifiedInsertion = true
                }
                if !self.verifiedInsertion, elapsed > 3 { self.destination = nil }
                if self.verifiedInsertion, let candidate = self.destination?.insertedText() {
                    if self.lastCandidate != candidate {
                        self.lastCandidate = candidate
                        self.stableSince = Date()
                    } else if Date().timeIntervalSince(self.stableSince) >= 3 {
                        if let learned = self.dictionary.learn(original: self.original, corrected: candidate, allowSingleWord: true) {
                            self.onLearned?(learned)
                        }
                    }
                }
                let pasteboard = NSPasteboard.general
                if elapsed < 1 { self.clipboardCount = pasteboard.changeCount }
                if pasteboard.changeCount != self.clipboardCount {
                    self.clipboardCount = pasteboard.changeCount
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == self.applicationPID,
                       let copied = pasteboard.string(forType: .string),
                       let learned = self.dictionary.learn(original: self.original, corrected: copied) {
                        self.onLearned?(learned)
                    }
                }
            }
        }
    }
}
