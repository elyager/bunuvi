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

    struct Configuration {
        var pollInterval: Duration = .milliseconds(500)
        var verifyWindow: TimeInterval = 3
        var stabilityWindow: TimeInterval = 3
        var clipboardWarmup: TimeInterval = 1
        var maxWatchDuration: TimeInterval = 120
        var pasteboard: NSPasteboard = .general
        var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var readDestination: (Destination) -> String? = { $0.insertedText() }
        var now: () -> Date = Date.init
    }

    private let dictionary: CorrectionDictionary
    private let config: Configuration
    var onLearned: ((String) -> Void)?
    private var task: Task<Void, Never>?
    private var original = ""
    private var destination: Destination?
    private var verifiedInsertion = false

    init(dictionary: CorrectionDictionary, configuration: Configuration = Configuration()) {
        self.dictionary = dictionary
        self.config = configuration
    }

    func stop() {
        if verifiedInsertion, let dest = destination, let text = config.readDestination(dest),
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
        let appPID = config.frontmostPID()
        let pasteboard = config.pasteboard
        var clipboardCount = pasteboard.changeCount
        var lastCandidate: String?
        var stableSince = config.now()
        let started = config.now()

        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do { try await Task.sleep(for: self.config.pollInterval) } catch { return }
                let now = self.config.now()
                let elapsed = now.timeIntervalSince(started)
                guard self.dictionary.learnsCorrections, elapsed <= self.config.maxWatchDuration else { self.stop(); return }

                if !self.verifiedInsertion, let dest = self.destination,
                   self.config.readDestination(dest) == self.original {
                    self.verifiedInsertion = true
                }
                if !self.verifiedInsertion, elapsed > self.config.verifyWindow { self.destination = nil }

                if self.verifiedInsertion, let dest = self.destination,
                   let candidate = self.config.readDestination(dest) {
                    if lastCandidate != candidate {
                        lastCandidate = candidate
                        stableSince = now
                    } else if now.timeIntervalSince(stableSince) >= self.config.stabilityWindow,
                              let learned = self.dictionary.learn(original: self.original, corrected: candidate, allowSingleWord: true) {
                        self.onLearned?(learned)
                    }
                }

                if elapsed < self.config.clipboardWarmup { clipboardCount = pasteboard.changeCount }
                if pasteboard.changeCount != clipboardCount {
                    clipboardCount = pasteboard.changeCount
                    if self.config.frontmostPID() == appPID,
                       let copied = pasteboard.string(forType: .string),
                       let learned = self.dictionary.learn(original: self.original, corrected: copied) {
                        self.onLearned?(learned)
                    }
                }
            }
        }
    }
}
