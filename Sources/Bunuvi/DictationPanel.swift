import SpeechCore
import AppKit
import SwiftUI

/// Keep everyday actions compact; secondary tools replace the main content.
struct DictationPanel: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var updater: UpdaterController
    var onCheckForUpdates: () -> Void = {}
    @State private var page: PanelPage = .home

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.bunuviAccent)
                    .frame(width: 40, height: 40)
                    .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Bunuvi")
                        .font(.system(size: 17, weight: .semibold))
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.bunuviSecondaryText)
                        .accessibilityIdentifier("dictation-status")
                }
                Spacer()
                if page == .home {
                    Button { page = .settings } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 15))
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show settings")
                    .help("Settings")
                } else {
                    Button {
                        controller.cancelShortcutCapture()
                        page = .home
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to main menu")
                }
            }

            if let error = controller.lastError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(Color.bunuviWarning)
                        .fixedSize(horizontal: false, vertical: true)
                    if !controller.modelReady {
                        Button("Try again") { controller.retryModelPreparation() }
                            .disabled(!controller.canEditSettings)
                    }
                }
            }
            if !controller.microphoneGranted || !controller.accessibilityGranted {
                permissions
            }

            Divider()
            switch page {
            case .home:
                DictationHome(controller: controller) {
                    controller.cancelShortcutCapture()
                    page = .words
                }
                .onDisappear { controller.cancelShortcutCapture() }
            case .settings:
                DictationSettings(
                    controller: controller,
                    updater: updater,
                    words: {
                        controller.cancelShortcutCapture()
                        page = .words
                    },
                    checkForUpdates: onCheckForUpdates
                )
            case .words:
                Text("My words").font(.headline)
                MyWordsView(dictionary: controller.dictionary)
            }
            Divider()
            HStack {
                Label("On-device dictation", systemImage: "lock.shield")
                    .foregroundStyle(Color.bunuviSecondaryText)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Quit Bunuvi")
            }
            .font(.system(size: 11))
        }
        .padding(18)
        .frame(width: 368)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Color.bunuviText)
        .background(Color.bunuviSurface)
        .tint(.bunuviAccent)
        .onDisappear {
            page = .home
            controller.cancelShortcutCapture()
        }
    }

    private var status: String {
        switch controller.phase {
        case .loadingModel:
            return "Preparing dictation…"
        case .recording: return controller.mode == .live ? "Streaming…" : "Listening…"
        case .transcribing: return "Transcribing…"
        case .idle:
            if controller.lastError != nil { return "Needs attention" }
            if !controller.microphoneGranted || !controller.accessibilityGranted { return "Finish setup below" }
            return controller.modelReady ? "Ready to dictate" : "Preparing dictation…"
        }
    }

    private var permissions: some View {
        VStack(spacing: 12) {
            if !controller.microphoneGranted {
                permissionRow("Microphone", detail: "To hear your voice.") {
                    if Permissions.microphoneUndetermined {
                        Permissions.requestMicrophone()
                    } else {
                        Permissions.openMicrophoneSettings()
                    }
                }
            }
            if !controller.accessibilityGranted {
                permissionRow("Accessibility", detail: "To use shortcuts and insert text.") {
                    _ = Permissions.accessibilityGranted(prompt: true)
                    Permissions.openAccessibilitySettings()
                }
            }
        }
    }

    private func permissionRow(_ title: String, detail: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.bunuviSecondaryText)
            }
            Spacer()
            Button("Enable", action: action)
                .controlSize(.small)
                .accessibilityLabel("Enable \(title)")
        }
    }

}

private enum PanelPage { case home, settings, words }

private struct DictationHome: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var dictionary: CorrectionDictionary
    @State private var newWord = ""
    let showWords: () -> Void

    init(controller: DictationController, showWords: @escaping () -> Void) {
        self.controller = controller
        self.dictionary = controller.dictionary
        self.showWords = showWords
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Your voice, into words.")
                .font(.system(size: 14, weight: .medium))
            Text("Click a text field, then use a shortcut.")
                .font(.system(size: 12))
                .foregroundStyle(Color.bunuviSecondaryText)
            VStack(spacing: 14) {
                ShortcutControl(title: controller.mode == .live ? "Live dictation" : "Hold to talk",
                                detail: controller.mode == .live ? "Press to start and stop" : "Release to insert",
                                shortcut: controller.holdShortcut.displayName,
                                isCapturing: controller.shortcutCaptureTarget == .hold,
                                canCapture: controller.canCaptureShortcut) {
                    controller.captureShortcut(for: .hold)
                }
                ShortcutControl(title: "Hands-free", detail: "Press to start and stop",
                                shortcut: controller.handsFreeShortcut.displayName,
                                isCapturing: controller.shortcutCaptureTarget == .handsFree,
                                canCapture: controller.canCaptureShortcut) {
                    controller.captureShortcut(for: .handsFree)
                }
                ShortcutControl(title: "Remember word", detail: "Highlight a word in any app",
                                shortcut: controller.teachWordShortcut.displayName,
                                isCapturing: controller.shortcutCaptureTarget == .teachWord,
                                canCapture: controller.canCaptureShortcut) {
                    controller.captureShortcut(for: .teachWord)
                }
            }
            .padding(14)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Text("Click a shortcut to change it.")
                    .font(.caption)
                    .foregroundStyle(Color.bunuviSecondaryText)
                Spacer()
                Button("Reset") { controller.restoreDefaultShortcuts() }
                    .controlSize(.mini)
                    .disabled(!controller.canEditSettings)
            }
            if controller.shortcutCaptureTarget != nil {
                HStack {
                    Text("Press your new shortcut.").font(.caption)
                    Spacer()
                    Button("Cancel") { controller.cancelShortcutCapture() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            if let error = controller.shortcutError {
                Text(error).font(.caption).foregroundStyle(Color.bunuviWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    TextField("Add a word to remember…", text: $newWord)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)
                        .onSubmit { addWord() }
                    Button("Add") { addWord() }
                        .controlSize(.small)
                        .disabled(CorrectionDictionary.cleanWord(newWord).count < 2)
                }
                Button(action: showWords) {
                    HStack {
                        Label("My words", systemImage: "text.badge.checkmark")
                        Spacer()
                        Text("\(dictionary.savedWords.count)")
                            .foregroundStyle(Color.bunuviSecondaryText)
                        Image(systemName: "chevron.right").font(.caption)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func addWord() {
        guard dictionary.addVocabulary(newWord) != nil else { return }
        newWord = ""
    }
}

private struct ShortcutControl: View {
    let title: String
    let detail: String
    let shortcut: String
    let isCapturing: Bool
    let canCapture: Bool
    let change: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            Button(action: change) {
                Text(isCapturing ? "Press keys…" : shortcut)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .disabled(!canCapture)
            .accessibilityLabel("Change \(title.lowercased()) shortcut")
            .help("Change shortcut")
        }
    }
}

private struct DictationSettings: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var updater: UpdaterController
    let words: () -> Void
    let checkForUpdates: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings").font(.headline)
            VStack(alignment: .leading, spacing: 12) {
                Picker("Dictation", selection: $controller.mode) {
                    ForEach(DictationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Text(controller.mode == .live
                     ? "Automatic language & model selection (Cohere 2.0 Nano live)."
                     : "Automatic language & model selection (Cohere 2.0 Nano + Parakeet Ultra).")
                    .font(.caption)
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.mode == .live {
                    Text("Press either shortcut to start and stop. If the field refuses an update or focus changes, listening continues and the final text stays in Bunuvi.")
                        .font(.caption)
                        .foregroundStyle(Color.bunuviSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!controller.canEditSettings)
            Divider()
            Button(action: words) {
                HStack {
                    Label("My words", systemImage: "text.badge.checkmark")
                    Spacer()
                    Text("\(controller.dictionary.savedWords.count)")
                        .font(.caption)
                        .foregroundStyle(Color.bunuviSecondaryText)
                    Image(systemName: "chevron.right").font(.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Check for updates…", action: checkForUpdates)
                        .controlSize(.small)
                        .disabled(!updater.canCheckForUpdates)
                    Spacer()
                    Text(updater.versionSummary)
                        .font(.caption)
                        .foregroundStyle(Color.bunuviSecondaryText)
                }
                Toggle("Automatically check for updates", isOn: $updater.automaticallyChecksForUpdates)
                    .font(.callout)
                    .disabled(!updater.isAvailable)
                Toggle("Include beta updates", isOn: $updater.includesBetaUpdates)
                    .font(.callout)
            }
        }
    }
}

private struct MyWordsView: View {
    @ObservedObject var dictionary: CorrectionDictionary
    @State private var newWord = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Words here are boosted during speech recognition.")
                .font(.caption)
                .foregroundStyle(Color.bunuviSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                TextField("Add a word or phrase…", text: $newWord)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .onSubmit { addWord() }
                Button("Add") { addWord() }
                    .controlSize(.small)
                    .disabled(CorrectionDictionary.cleanWord(newWord).count < 2)
            }
            if dictionary.savedWords.isEmpty {
                Text("No saved words yet. Highlight a word in any app and press your Remember Word shortcut, or add one above.")
                    .font(.caption)
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(dictionary.savedWords, id: \.self) { word in
                            HStack {
                                Text(word)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                Spacer()
                                Button { dictionary.removeWord(word) } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove \(word)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
            Divider()
            Toggle("Auto-save when I fix pasted text", isOn: $dictionary.learnsCorrections)
                .font(.callout)
        }
    }

    private func addWord() {
        guard dictionary.addVocabulary(newWord) != nil else { return }
        newWord = ""
    }
}
