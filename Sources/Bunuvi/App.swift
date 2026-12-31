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
    private var onboardingWindow: OnboardingWindowController?
    private var statusItem: NSStatusItem?
    private var phaseSubscription: AnyCancellable?
    private var destinationApplication: NSRunningApplication?
    private var clickMonitors: [Any] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if SelfTest.runIfRequested() { return }
        NSApp.setActivationPolicy(.accessory)
        installEditMenu()
        BunuviTips.configure()

        let host = NSHostingController(rootView: DictationPanel(
            controller: controller,
            updater: updater,
            onCheckForUpdates: { [weak self] in
                self?.popover.performClose(nil)
                self?.updater.checkForUpdates()
            },
            onShowOnboarding: { [weak self] in
                self?.popover.performClose(nil)
                self?.showOnboarding()
            },
            onReinsertHistory: { [weak self] text in
                self?.reinsertFromPanel(text)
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
        if !UserDefaults.standard.hasCompletedOnboarding {
            showOnboarding()
        } else if !controller.microphoneGranted || !controller.accessibilityGranted {
            showPanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.clearHistoryIfConfiguredOnQuit()
    }

    private func reinsertFromPanel(_ text: String) {
        let targetApp = destinationApplication
        popover.performClose(nil)
        targetApp?.activate(options: [])
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            self?.controller.reinsertTextFromHistory(text)
        }
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    private func showOnboarding() {
        if onboardingWindow == nil {
            onboardingWindow = OnboardingWindowController(controller: controller) { [weak self] in
                UserDefaults.standard.hasCompletedOnboarding = true
                self?.onboardingWindow = nil
            }
        }
        onboardingWindow?.show()
    }

    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil) } else { showPanel() }
    }

    private func showPanel() {
        guard let button = statusItem?.button else { return }
        if let app = NSWorkspace.shared.frontmostApplication, app != .current { destinationApplication = app }
        controller.refreshPermissions()
        popover.contentViewController?.view.layoutSubtreeIfNeeded()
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

/// Headless verification: `Bunuvi --transcribe file.wav [--cohere-nano|--ultra] [--incremental] [--lang en|es|auto]`
enum SelfTest {
    @MainActor
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flagIndex = args.firstIndex(of: "--transcribe"), args.count > flagIndex + 1 else { return false }
        let engineFlags = ["--cohere-nano", "--ultra"]
        let supportedFlags = Set(["--transcribe", "--lang", "--incremental"] + engineFlags)
        guard args.dropFirst().filter({ $0.hasPrefix("--") }).allSatisfy(supportedFlags.contains),
              engineFlags.filter(args.contains).count <= 1 else {
            fputs("Use --transcribe file.wav [--cohere-nano|--ultra] [--incremental] [--lang en|es|auto]\n", stderr)
            exit(2)
        }
        let fileURL = URL(fileURLWithPath: args[flagIndex + 1])
        let engine: Engine = args.contains("--cohere-nano") ? .cohereTranscribe2Nano : .parakeetUltra
        let incremental = args.contains("--incremental")
        let language = args.firstIndex(of: "--lang").flatMap { args.indices.contains($0 + 1) ? DictationLanguage(rawValue: args[$0 + 1]) : nil } ?? .auto

        Task {
            do {
                let transcriber = makeTranscriber(for: engine)
                var clock = ContinuousClock.now
                try await transcriber.prepare()
                print("prepare(\(engine.rawValue)): \(ContinuousClock.now - clock)")
                let samples = try AudioConverter().resampleAudioFile(fileURL)
                print("audio: \(Double(samples.count) / AudioRecorder.sampleRate)s")
                if incremental {
                    // Warmup 1s so first-run Metal shader compilation doesn't skew comparison.
                    _ = try await transcriber.transcribe(Array(samples.prefix(16000)), language: language)
                    let router = AutoTranscriber(nano: transcriber, ultra: transcriber)
                    try await router.prepare()

                    // 1. Baseline: full-audio batch after stop.
                    clock = ContinuousClock.now
                    let baseline = try await router.transcribeAuto(samples, language: language)
                    let baselineDuration = ContinuousClock.now - clock
                    print("baseline_transcribe: \(baselineDuration)")

                    // 2. Incremental: feed 100ms packets in real-time pace, then measure stop-to-text latency.
                    let session = IncrementalBatchTranscriber(router: router, language: language)
                    let packetSize = 1600 // 100 ms at 16 kHz
                    var offset = 0
                    while offset < samples.count {
                        let end = min(offset + packetSize, samples.count)
                        await session.append(Array(samples[offset..<end]))
                        offset = end
                        // Yield briefly so background chunk tasks execute during recording just like real-time speech.
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    clock = ContinuousClock.now
                    let inc = try await session.finish(fallbackAudio: RecordedAudio(samples: samples))
                    let incDuration = ContinuousClock.now - clock
                    let bgChunks = await session.backgroundChunkCount
                    print("incremental_stop_to_text: \(incDuration) (background_chunks=\(bgChunks))")
                    print("baseline_text: \(baseline.text)")
                    print("incremental_text: \(inc.text)")
                } else {
                    clock = ContinuousClock.now
                    let text = try await transcriber.transcribe(samples, language: language)
                    print("transcribe: \(ContinuousClock.now - clock)")
                    print("text: \(text)")
                }
                exit(0)
            } catch {
                print("selftest error: \(error)")
                exit(1)
            }
        }
        return true
    }
}
