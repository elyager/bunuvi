import SpeechCore
import AppKit
import ApplicationServices
import Combine

/// Exercises production range replacement only in a temporary text view owned by this process.
@MainActor
enum LiveInsertionBenchmark {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.contains("--benchmark-live-insertion") else { return false }
        guard let outputIndex = args.firstIndex(of: "--benchmark-output"), args.count > outputIndex + 1 else {
            fputs("Expected --benchmark-live-insertion --benchmark-output results.json\n", stderr)
            exit(2)
        }
        let output = URL(fileURLWithPath: args[outputIndex + 1])
        Task { @MainActor in
            var records: [[String: Any]] = []
            do {
                guard AXIsProcessTrusted() else {
                    throw TranscriberError.inferenceFailed("Accessibility permission unavailable; live insertion unverified")
                }
                let app = NSApplication.shared
                app.setActivationPolicy(.regular)
                let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 240))
                let other = PasteOnlyTextView(frame: NSRect(x: 0, y: 240, width: 600, height: 60))
                let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
                content.addSubview(view)
                content.addSubview(other)
                let window = NSWindow(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.title = "Bunuvi live insertion verification"
                window.contentView = content
                window.center()
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
                app.activate(ignoringOtherApps: true)
                let menu = NSMenu()
                let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: "Edit")
                submenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
                edit.submenu = submenu
                menu.addItem(edit)
                app.mainMenu = menu
                try await Task.sleep(for: .milliseconds(500))

                func requireOwnFocus() throws {
                    guard app.isActive, window.isKeyWindow,
                          let element = TextInserter.focusedEditableElement() else {
                        throw TranscriberError.inferenceFailed("Verification window lost focus")
                    }
                    var pid: pid_t = 0
                    AXUIElementGetPid(element, &pid)
                    guard pid == getpid() else {
                        throw TranscriberError.inferenceFailed("Focused field belongs to another process")
                    }
                }
                func clipboardSnapshot() -> [[String: Data]] {
                    NSPasteboard.general.pasteboardItems?.map { item in
                        var values: [String: Data] = [:]
                        for type in item.types { values[type.rawValue] = item.data(forType: type) }
                        return values
                    } ?? []
                }
                let originalClipboard = clipboardSnapshot()
                view.string = "Before 👋: replace :after"
                let range = (view.string as NSString).range(of: "replace")
                view.setSelectedRange(range)
                try requireOwnFocus()
                guard let insertion = LiveTextInsertion() else {
                    throw TranscriberError.inferenceFailed("Temporary text view does not support live insertion")
                }
                for text in ["Hola", "Hola English", "Hola español — English 👋", "Final correction."] {
                    try requireOwnFocus()
                    let updated = await insertion.update(text)
                    records.append(["case": "revision", "text": text,
                                    "passed": updated && view.string == "Before 👋: \(text) :after"])
                    try await Task.sleep(for: .milliseconds(80))
                }
                let previous = view.string
                window.makeFirstResponder(other)
                try await Task.sleep(for: .milliseconds(80))
                records.append(["case": "focus-change", "passed": !(await insertion.update("must not appear"))
                                && view.string == previous && other.string.isEmpty])
                window.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
                guard let edited = LiveTextInsertion() else {
                    throw TranscriberError.inferenceFailed("Cannot capture edit test")
                }
                view.string += " user edit"
                let afterEdit = view.string
                records.append(["case": "user-edit", "passed": !(await edited.update("must not appear")) && view.string == afterEdit])
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
                guard let moved = LiveTextInsertion() else {
                    throw TranscriberError.inferenceFailed("Cannot capture caret test")
                }
                view.setSelectedRange(NSRange(location: 0, length: 0))
                records.append(["case": "caret-move", "passed": !(await moved.update("must not appear")) && view.string == afterEdit])
                records.append(["case": "clipboard-preserved", "passed": clipboardSnapshot() == originalClipboard])

                // Web-backed editors can expose a writable selection but refuse
                // AXSelectedText writes. They must still receive live paste updates.
                window.makeFirstResponder(other)
                other.string = "Before: replace :after"
                other.setSelectedRange((other.string as NSString).range(of: "replace"))
                try await Task.sleep(for: .milliseconds(80))
                try requireOwnFocus()
                if let pasteOnly = LiveTextInsertion() {
                    for text in ["Hola", "Hola English", "Hola español — English 👋"] {
                        let updated = await pasteOnly.update(text)
                        records.append(["case": "paste-only-live-revision", "text": text,
                                        "passed": updated && other.string == "Before: \(text) :after"])
                    }
                } else {
                    records.append(["case": "paste-only-live-revision", "passed": false,
                                    "error": "Live insertion rejects a field that supports ordinary paste"])
                }
                other.string = "Before: replace :after"
                other.setSelectedRange((other.string as NSString).range(of: "replace"))
                if let burst = LiveTextInsertion() {
                    let updates = (0..<6).map { index in
                        Task { @MainActor in await burst.update("Working revision \(index)") }
                    }
                    for update in updates { _ = await update.value }
                    let delivered = await burst.update("Final live words")
                    records.append(["case": "rapid-live-revisions", "passed": delivered && other.string == "Before: Final live words :after"])
                } else {
                    records.append(["case": "rapid-live-revisions", "passed": false])
                }
                records.append(["case": "clipboard-restored-after-live-pastes", "passed": clipboardSnapshot() == originalClipboard])

                // Exercise the real partial callback with refused delivery, then
                // key release and explicit stop. No microphone or event tap is opened.
                let suite = "LiveInsertionBenchmark.\(UUID().uuidString)"
                guard let defaults = UserDefaults(suiteName: suite) else {
                    throw TranscriberError.inferenceFailed("Cannot create temporary verification settings")
                }
                defer { defaults.removePersistentDomain(forName: suite) }
                defaults.dictationMode = .live
                let recorder = VerificationRecorder()
                let controller = DictationController(defaults: defaults, recorder: recorder, stopTailDuration: .zero, captureLiveInsertion: { nil })
                controller.phase = .recording
                await controller.receiveLiveTranscription("First words")
                records.append(["case": "refused-delivery-keeps-listening", "passed": controller.phase == .recording && recorder.stops == 0])
                controller.holdShortcutReleased()
                await controller.receiveLiveTranscription("First words and continued speech")
                records.append(["case": "key-release-keeps-listening", "passed": controller.phase == .recording && recorder.stops == 0
                                && controller.liveTranscription == "First words and continued speech"])
                controller.holdShortcutPressed()
                records.append(["case": "explicit-press-stops-listening", "passed": controller.phase == .idle && recorder.stops == 1])

                other.string = "Before: replace :after"
                other.setSelectedRange((other.string as NSString).range(of: "replace"))
                let liveRecorder = VerificationRecorder()
                let liveController = DictationController(defaults: defaults, recorder: liveRecorder, stopTailDuration: .zero)
                liveController.phase = .recording
                for text in ["Live", "Live text in the selected input"] {
                    await liveController.receiveLiveTranscription(text)
                    records.append(["case": "controller-live-paste-before-stop", "text": text,
                                    "passed": other.string == "Before: \(text) :after" && liveController.phase == .recording
                                        && liveRecorder.stops == 0])
                }
                liveController.holdShortcutPressed()
                window.orderOut(nil)
                let data = try JSONSerialization.data(withJSONObject: ["records": records], options: [.prettyPrinted, .sortedKeys])
                try data.write(to: output)
                exit(records.allSatisfy { $0["passed"] as? Bool == true } ? 0 : 1)
            } catch {
                let data = try? JSONSerialization.data(withJSONObject: ["records": records, "error": error.localizedDescription], options: [.prettyPrinted])
                try? data?.write(to: output)
                fputs("Live insertion verification: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        return true
    }

    private final class PasteOnlyTextView: NSTextView {
        override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
            if selector == NSSelectorFromString("setAccessibilitySelectedText:") { return false }
            return super.isAccessibilitySelectorAllowed(selector)
        }
    }

    private final class VerificationRecorder: DictationAudioRecording {
        var peak: Float { 0.1 }
        var levelPublisher: AnyPublisher<Float, Never> { Just(0).eraseToAnyPublisher() }
        private(set) var stops = 0
        func start(onSamples: (@Sendable ([Float]) -> Void)?) { }
        func stop() -> [Float] { stops += 1; return [] }
    }
}
