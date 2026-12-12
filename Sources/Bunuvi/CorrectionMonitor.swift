import AppKit

/// Tracks only the latest insertion for two minutes so user edits become dictionary rules.
@MainActor
final class CorrectionMonitor {
    struct Destination {
        let element: AXUIElement
        let prefix: String
        let suffix: String

        static func capture() -> Destination? {
            guard let element = TextInserter.focusedEditableElement(),
                  let value = element.axString(kAXValueAttribute), value.utf16.count <= 100_000,
                  let range = element.axSelectedRange() else { return nil }
            let text = value as NSString
            guard range.location >= 0, range.length >= 0,
                  range.location <= text.length, range.length <= text.length - range.location else { return nil }
            return Destination(
                element: element,
                prefix: text.substring(to: range.location),
                suffix: text.substring(from: range.location + range.length)
            )
        }

        func insertedText() -> String? {
            element.axString(kAXValueAttribute).flatMap(insertedText(in:))
        }

        func insertedText(in value: String) -> String? {
            guard value.utf16.starts(with: prefix.utf16),
                  value.utf16.reversed().starts(with: suffix.utf16.reversed()),
                  value.utf16.count >= prefix.utf16.count + suffix.utf16.count else { return nil }
            return (value as NSString).substring(with: NSRange(
                location: prefix.utf16.count,
                length: value.utf16.count - prefix.utf16.count - suffix.utf16.count
            ))
        }
    }

    private let dictionary: CorrectionDictionary
    var onLearned: ((String) -> Void)?
    private var task: Task<Void, Never>?
    private var original = ""
    private var destination: Destination?
    private var verifiedInsertion = false

    init(dictionary: CorrectionDictionary) { self.dictionary = dictionary }

    func stop() {
        if verifiedInsertion, let text = destination?.insertedText(),
           let learned = dictionary.learn(original: original, corrected: text, allowSingleWord: true) {
            onLearned?(learned)
        }
        task?.cancel()
        task = nil; destination = nil; verifiedInsertion = false; original = ""
    }

    func watch(_ text: String, destination: Destination?) {
        stop()
        guard dictionary.learnsCorrections else { return }
        original = text
        self.destination = destination
        let appPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var clipboardCount = NSPasteboard.general.changeCount
        var lastCandidate: String?
        var stableSince = Date()
        let started = Date()

        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self else { return }
                let elapsed = Date().timeIntervalSince(started)
                guard self.dictionary.learnsCorrections, elapsed <= 120 else { self.stop(); return }

                if !self.verifiedInsertion, self.destination?.insertedText() == self.original {
                    self.verifiedInsertion = true
                }
                if !self.verifiedInsertion, elapsed > 3 { self.destination = nil }

                if self.verifiedInsertion, let candidate = self.destination?.insertedText() {
                    if lastCandidate != candidate {
                        lastCandidate = candidate
                        stableSince = Date()
                    } else if Date().timeIntervalSince(stableSince) >= 3,
                              let learned = self.dictionary.learn(original: self.original, corrected: candidate, allowSingleWord: true) {
                        self.onLearned?(learned)
                    }
                }

                let pasteboard = NSPasteboard.general
                if elapsed < 1 { clipboardCount = pasteboard.changeCount }
                if pasteboard.changeCount != clipboardCount {
                    clipboardCount = pasteboard.changeCount
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == appPID,
                       let copied = pasteboard.string(forType: .string),
                       let learned = self.dictionary.learn(original: self.original, corrected: copied) {
                        self.onLearned?(learned)
                    }
                }
            }
        }
    }
}
