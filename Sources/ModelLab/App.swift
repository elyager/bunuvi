import AppKit

@main
@MainActor
enum ModelLabApp {
    static func main() {
        if StreamingExperiment.runIfRequested() || BenchmarkWorker.runIfRequested() {
            RunLoop.main.run()
            return
        }
        let app = NSApplication.shared
        let delegate = ModelLabDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class ModelLabDelegate: NSObject, NSApplicationDelegate {
    private let comparisonWindow = ComparisonWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let menu = NSMenu()
        let application = NSMenuItem()
        application.submenu = NSMenu(title: "Model Lab")
        application.submenu?.addItem(withTitle: "Quit Model Lab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(application)
        let edit = NSMenuItem()
        edit.submenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"),
                                     ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
                                     ("Select All", "selectAll:", "a")] {
            edit.submenu?.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        menu.addItem(edit)
        NSApp.mainMenu = menu
        comparisonWindow.show()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { comparisonWindow.show() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if comparisonWindow.controller.recording { comparisonWindow.controller.finishRecording() }
        guard comparisonWindow.controller.busy else { return .terminateNow }
        comparisonWindow.controller.cancel()
        Task {
            while comparisonWindow.controller.busy { try? await Task.sleep(for: .milliseconds(200)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
