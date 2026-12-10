import SpeechCore
import AppKit
import SwiftUI

/// Keep everyday actions compact; secondary tools replace the main content.
struct DictationPanel: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var updater: UpdaterController
    var onCheckForUpdates: () -> Void = {}
    @State private var page: PanelPage = .home
    @State private var correctedText = ""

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
                DictationHome(controller: controller) { page = .editor }
                    .onDisappear { controller.cancelShortcutCapture() }
            case .settings:
                DictationSettings(
                    controller: controller,
                    updater: updater,
                    dictionary: {
                        controller.cancelShortcutCapture()
                        page = .dictionary
                    },
                    checkForUpdates: onCheckForUpdates
                )
            case .dictionary:
                Text("Dictionary").font(.headline)
                CorrectionDictionaryView(dictionary: controller.dictionary)
            case .editor:
                DictationEditor(controller: controller, correctedText: $correctedText)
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
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Color.bunuviText)
        .background(Color.bunuviSurface)
        .tint(.bunuviAccent)
        .onReceive(controller.$lastTranscription) { correctedText = $0 }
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

private enum PanelPage { case home, settings, dictionary, editor }

private struct DictationHome: View {
    @ObservedObject var controller: DictationController
    let edit: () -> Void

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
            }
            .padding(14)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
            Text("Click a shortcut to change it.")
                .font(.caption)
                .foregroundStyle(Color.bunuviSecondaryText)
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
            Button("Reset shortcuts") { controller.restoreDefaultShortcuts() }
                .controlSize(.small)
                .disabled(!controller.canEditSettings)
            if !controller.lastTranscription.isEmpty {
                Button(action: edit) {
                    HStack {
                        Image(systemName: "square.and.pencil")
                        Text("Edit last dictation")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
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
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(Color.bunuviSecondaryText)
            }
            Spacer(minLength: 8)
            Button(action: change) {
                Text(isCapturing ? "Press keys…" : shortcut)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(!canCapture)
            .accessibilityLabel("Change \(title.lowercased()) shortcut")
            .help("Change shortcut")
        }
    }
}

private struct DictationSettings: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var updater: UpdaterController
    let dictionary: () -> Void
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
                Picker("Language", selection: $controller.language) {
                    ForEach(DictationLanguage.allCases) { language in
                        Text(controller.mode == .live && language == .auto ? "Mixed Spanish / English" : language.displayName).tag(language)
                    }
                }
                if controller.mode == .standard {
                    Picker("Speech model", selection: $controller.engine) {
                        Section("Recommended") {
                            ForEach(Engine.bunuviAvailable.filter { !$0.isLegacy }) { engine in
                                Text(engine.displayName).tag(engine)
                            }
                        }
                        Section("Legacy") {
                            ForEach(Engine.bunuviAvailable.filter(\.isLegacy)) { engine in
                                Text(engine.displayName).tag(engine)
                            }
                        }
                    }
                } else {
                    Picker("Speech model", selection: $controller.liveEngine) {
                        ForEach(LiveEngine.allCases) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }
                    Text(controller.liveEngine.summary(for: controller.language))
                        .font(.caption)
                        .foregroundStyle(Color.bunuviSecondaryText)
                    Text("Press either shortcut to start and stop. If the field refuses an update or focus changes, listening continues and the final text stays in Bunuvi.")
                        .font(.caption)
                        .foregroundStyle(Color.bunuviSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!controller.canEditSettings)
            Divider()
            Button(action: dictionary) {
                HStack {
                    Label("Dictionary", systemImage: "character.book.closed")
                    Spacer()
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

private struct DictationEditor: View {
    @ObservedObject var controller: DictationController
    @Binding var correctedText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Last dictation").font(.headline)
            TextEditor(text: $correctedText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 140)
                .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.bunuviBorder))
                .accessibilityLabel("Last dictation text")
            Text("Correct the text, then copy it to teach Bunuvi your words.")
                .font(.caption)
                .foregroundStyle(Color.bunuviSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                controller.dictionary.learn(original: controller.lastTranscription, corrected: correctedText, allowSingleWord: true)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(correctedText, forType: .string)
            } label: {
                Label("Copy edited text", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(correctedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

private struct CorrectionDictionaryView: View {
    @ObservedObject var dictionary: CorrectionDictionary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Learn from my corrections", isOn: $dictionary.learnsCorrections)
                .font(.callout)
            Text("Small word and phrase edits are remembered locally. Saved rules apply to future dictations.")
                .font(.caption)
                .foregroundStyle(Color.bunuviSecondaryText)
            if dictionary.rules.isEmpty {
                Text("No learned corrections yet.")
                    .font(.caption)
                    .foregroundStyle(Color.bunuviSecondaryText)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(dictionary.rules) { rule in
                            HStack {
                                Text("\(rule.original) → \(rule.replacement)")
                                    .font(.callout)
                                    .textSelection(.enabled)
                                Spacer()
                                Button { dictionary.remove(rule) } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Forget correction for \(rule.original)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
    }
}
