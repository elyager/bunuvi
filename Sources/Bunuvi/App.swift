import AppKit
import Combine
import FluidAudio
import SpeechCore
import SwiftUI

@main
@MainActor
enum BunuviApp {
    static func main() {
        if LiveInsertionBenchmark.runIfRequested() {
            NSApplication.shared.run()
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let controller = DictationController()
    private let updater = UpdaterController()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var phaseSubscription: AnyCancellable?
    private var destinationApplication: NSRunningApplication?
    private var clickMonitors: [Any] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if SelfTest.runIfRequested() { return }
        NSApp.setActivationPolicy(.accessory)

        let host = NSHostingController(rootView: DictationPanel(
            controller: controller,
            updater: updater,
            onCheckForUpdates: { [weak self] in
                self?.popover.performClose(nil)
                self?.updater.checkForUpdates()
            }
        ))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.setAccessibilityLabel("Bunuvi")
        statusItem = item
        phaseSubscription = controller.$phase.sink { [weak self] in self?.updateStatusIcon($0) }

        controller.start()
        if !UserDefaults.standard.hasCompletedOnboarding
            || !controller.microphoneGranted || !controller.accessibilityGranted {
            showPanel()
        }
    }

    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil) } else { showPanel() }
    }

    private func showPanel() {
        guard let button = statusItem?.button else { return }
        if let app = NSWorkspace.shared.frontmostApplication, app != .current { destinationApplication = app }
        controller.refreshPermissions()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        if clickMonitors.isEmpty {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
                self?.popover.performClose(nil)
            }) { clickMonitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
                if let self, event.window != self.popover.contentViewController?.view.window,
                   event.window != self.statusItem?.button?.window {
                    self.popover.performClose(nil)
                }
                return event
            }) { clickMonitors.append(local) }
        }
        UserDefaults.standard.hasCompletedOnboarding = true
    }

    func popoverDidClose(_ notification: Notification) {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors.removeAll()
        controller.cancelShortcutCapture()
    }

    private func updateStatusIcon(_ phase: DictationController.Phase) {
        let symbol = switch phase {
        case .loadingModel: "hourglass"
        case .idle: "text.bubble"
        case .recording: "text.bubble.fill"
        case .transcribing: "waveform"
        }
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Bunuvi")
        statusItem?.button?.image?.isTemplate = true
        if phase == .recording, popover.isShown {
            popover.performClose(nil)
            destinationApplication?.activate(options: [])
        }
    }
}

/// Headless verification: `Bunuvi --transcribe file.wav [--cohere-nano|--ultra] [--lang en|es|auto]`
enum SelfTest {
    @MainActor
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flagIndex = args.firstIndex(of: "--transcribe"), args.count > flagIndex + 1 else { return false }
        let engineFlags = ["--cohere-nano", "--ultra"]
        let supportedFlags = Set(["--transcribe", "--lang"] + engineFlags)
        guard args.dropFirst().filter({ $0.hasPrefix("--") }).allSatisfy(supportedFlags.contains),
              engineFlags.filter(args.contains).count <= 1 else {
            fputs("Use --transcribe file.wav [--cohere-nano|--ultra] [--lang en|es|auto]\n", stderr)
            exit(2)
        }
        let fileURL = URL(fileURLWithPath: args[flagIndex + 1])
        let engine: Engine = args.contains("--cohere-nano") ? .cohereTranscribe2Nano : .parakeetUltra
        let language = args.firstIndex(of: "--lang").flatMap { args.indices.contains($0 + 1) ? DictationLanguage(rawValue: args[$0 + 1]) : nil } ?? .auto

        Task {
            do {
                let transcriber = makeTranscriber(for: engine)
                var clock = ContinuousClock.now
                try await transcriber.prepare()
                print("prepare(\(engine.rawValue)): \(ContinuousClock.now - clock)")
                let samples = try AudioConverter().resampleAudioFile(fileURL)
                print("audio: \(Double(samples.count) / AudioRecorder.sampleRate)s")
                clock = ContinuousClock.now
                let text = try await transcriber.transcribe(samples, language: language)
                print("transcribe: \(ContinuousClock.now - clock)")
                print("text: \(text)")
                exit(0)
            } catch {
                print("selftest error: \(error)")
                exit(1)
            }
        }
        return true
    }
}
