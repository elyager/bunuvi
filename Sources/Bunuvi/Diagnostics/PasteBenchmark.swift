import SpeechCore
import AppKit
import ApplicationServices

/// Optional, controlled delivery probe. Events are sent only while our own editable view is focused.
enum PasteBenchmark {
    private struct Sample: Decodable {
        let id: String
        let text: String
    }

    @MainActor
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        let suiteIndex = args.firstIndex(of: "--benchmark-paste-suite")
        guard let index = suiteIndex ?? args.firstIndex(of: "--benchmark-paste") else { return false }
        guard args.count > index + 1,
              let outputIndex = args.firstIndex(of: "--benchmark-output"), args.count > outputIndex + 1 else {
            fputs("Expected --benchmark-paste reference.md --benchmark-output results.json\n", stderr)
            exit(2)
        }
        let input = args[index + 1]
        let output = args[outputIndex + 1]
        Task { @MainActor in
            var records: [[String: Any]] = []
            do {
                guard AXIsProcessTrusted() else {
                    throw TranscriberError.inferenceFailed("Accessibility permission unavailable; paste delivery unverified")
                }
                let samples: [Sample]
                if suiteIndex != nil {
                    samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: URL(fileURLWithPath: input)))
                } else {
                    let reference = try String(contentsOfFile: input, encoding: .utf8)
                    samples = [1, 4, 16].map { copies in
                        Sample(id: "copies-\(copies)", text: Array(repeating: reference, count: copies).joined(separator: "\n"))
                    }
                }
                guard !samples.isEmpty, samples.allSatisfy({ !$0.text.isEmpty }) else {
                    throw TranscriberError.inferenceFailed("Reference text is empty")
                }
                let app = NSApplication.shared
                app.setActivationPolicy(.regular)
                let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
                let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.title = "Bunuvi paste benchmark"
                window.contentView = view
                // AppKit routes Cmd-V through the Edit menu, as ordinary destination apps do.
                let menu = NSMenu()
                let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: "Edit")
                let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
                paste.target = view
                submenu.addItem(paste)
                edit.submenu = submenu
                menu.addItem(edit)
                app.mainMenu = menu
                window.center()
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
                app.activate(ignoringOtherApps: true)
                try await Task.sleep(for: .milliseconds(500))
                for sample in samples {
                    let text = sample.text
                    view.string = ""
                    window.makeFirstResponder(view)
                    // Never paste into an unrelated app if the user changes focus.
                    var focused: CFTypeRef?
                    let system = AXUIElementCreateSystemWide()
                    guard app.isActive, window.isKeyWindow,
                          AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                          let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
                        throw TranscriberError.inferenceFailed("Probe lost focus; no paste sent")
                    }
                    var pid: pid_t = 0
                    AXUIElementGetPid(unsafeBitCast(focused, to: AXUIElement.self), &pid)
                    guard pid == getpid() else { throw TranscriberError.inferenceFailed("Probe focus belongs to another process") }
                    let start = ContinuousClock.now
                    guard TextInserter.insert(text) else {
                        throw TranscriberError.inferenceFailed("No editable destination detected")
                    }
                    // Poll the actual text view, not just event dispatch. Resolution is approximately 5 ms.
                    while view.string != text, ContinuousClock.now - start < .seconds(2) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let elapsed = ContinuousClock.now - start
                    records.append(["id": sample.id, "characters": text.count, "delivered": view.string == text,
                                    "paste_seconds": view.string == text
                                        ? Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                                        : NSNull()])
                    // Allow the production inserter's clipboard restoration to finish.
                    try await Task.sleep(for: .milliseconds(600))
                }
                window.orderOut(nil)
                let data = try JSONSerialization.data(withJSONObject: ["records": records], options: [.prettyPrinted, .sortedKeys])
                try data.write(to: URL(fileURLWithPath: output))
                exit(records.allSatisfy { ($0["delivered"] as? Bool) == true } ? 0 : 1)
            } catch {
                let data = try? JSONSerialization.data(withJSONObject: ["records": records, "error": String(describing: error)], options: [.prettyPrinted])
                try? data?.write(to: URL(fileURLWithPath: output))
                fputs("Paste benchmark: \(error)\n", stderr)
                exit(1)
            }
        }
        return true
    }
}
