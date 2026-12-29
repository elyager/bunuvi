import AppKit
import SpeechCore
import SwiftUI
import TipKit

struct DictationPanel: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var updater: UpdaterController
    var onCheckForUpdates: () -> Void = {}
    var onShowOnboarding: () -> Void = {}
    var onReinsertHistory: (String) -> Void = { _ in }
    @State private var page: PanelPage = .home
    @State private var pageContentHeight: CGFloat = 0

    private var maxPageContentHeight: CGFloat {
        let visibleHeight = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        return max(260, floor(visibleHeight - 200))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let error = controller.lastError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error).font(.callout).foregroundStyle(Color.bunuviWarning)
                        .fixedSize(horizontal: false, vertical: true)
                    if !controller.modelReady {
                        Button("Try again") { controller.retryModelPreparation() }
                            .disabled(!controller.canEditSettings)
                    }
                }
            }
            if !controller.microphoneGranted || !controller.accessibilityGranted { permissions }
            Divider()
            ScrollView(.vertical) {
                pageContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: PageContentHeightKey.self, value: ceil(proxy.size.height))
                        }
                    )
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: pageContentHeight > 0 ? min(pageContentHeight, maxPageContentHeight) : nil)
            .onPreferenceChange(PageContentHeightKey.self) { height in
                if abs(pageContentHeight - height) > 0.5 {
                    pageContentHeight = height
                }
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
        .onDisappear { page = .home; controller.cancelShortcutCapture() }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .home:
            DictationHome(
                controller: controller,
                showWords: { controller.cancelShortcutCapture(); page = .words },
                showSettings: { controller.cancelShortcutCapture(); page = .settings },
                onReinsertHistory: onReinsertHistory
            )
            .onDisappear { controller.cancelShortcutCapture() }
        case .settings:
            DictationSettings(
                controller: controller,
                updater: updater,
                words: { controller.cancelShortcutCapture(); page = .words },
                showOnboarding: onShowOnboarding,
                checkForUpdates: onCheckForUpdates
            )
        case .words:
            VStack(alignment: .leading, spacing: 16) {
                Text("My words").font(.headline)
                MyWordsView(dictionary: controller.dictionary)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.bunuviAccent)
                .frame(width: 40, height: 40)
                .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Bunuvi").font(.system(size: 17, weight: .semibold))
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .accessibilityIdentifier("dictation-status")
            }
            Spacer()
            if page == .home {
                Button { page = .settings } label: {
                    Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Show settings").help("Settings")
            } else {
                Button { controller.cancelShortcutCapture(); page = .home } label: {
                    Label("Back", systemImage: "chevron.left").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain).accessibilityLabel("Back to main menu")
            }
        }
    }

    private var status: String {
        switch controller.phase {
        case .loadingModel: "Preparing dictation…"
        case .recording: controller.mode == .live ? "Streaming…" : "Listening…"
        case .transcribing: "Transcribing…"
        case .idle:
            if controller.lastError != nil { "Needs attention" }
            else if !controller.microphoneGranted || !controller.accessibilityGranted { "Finish setup below" }
            else { controller.modelReady ? "Ready to dictate" : "Preparing dictation…" }
        }
    }

    private var permissions: some View {
        VStack(spacing: 12) {
            if !controller.microphoneGranted {
                permissionRow("Microphone", detail: "To hear your voice.") {
                    if Permissions.microphoneUndetermined { Permissions.requestMicrophone() }
                    else { Permissions.openMicrophoneSettings() }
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
            Button("Enable", action: action).controlSize(.small).accessibilityLabel("Enable \(title)")
        }
    }
}

private enum PanelPage { case home, settings, words }

private struct PageContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct DictationHome: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var dictionary: CorrectionDictionary
    let showWords: () -> Void
    let showSettings: () -> Void
    let onReinsertHistory: (String) -> Void

    private let liveStreamingTip = LiveStreamingTip()
    private let rebindShortcutTip = RebindShortcutTip()

    init(
        controller: DictationController,
        showWords: @escaping () -> Void,
        showSettings: @escaping () -> Void,
        onReinsertHistory: @escaping (String) -> Void
    ) {
        self.controller = controller
        self.dictionary = controller.dictionary
        self.showWords = showWords
        self.showSettings = showSettings
        self.onReinsertHistory = onReinsertHistory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Your voice, into words.").font(.system(size: 14, weight: .medium))
            Text("Click a text field, then use a shortcut.")
                .font(.system(size: 12)).foregroundStyle(Color.bunuviSecondaryText)
            VStack(spacing: 14) {
                shortcutRow(controller.mode == .live ? "Live dictation" : "Hold to talk",
                            detail: controller.mode == .live ? "Press to start and stop" : "Release to insert",
                            shortcut: controller.holdShortcut, target: .hold)
                shortcutRow("Hands-free", detail: "Press to start and stop",
                            shortcut: controller.handsFreeShortcut, target: .handsFree)
                shortcutRow("Remember word", detail: "Highlight a word in any app",
                            shortcut: controller.teachWordShortcut, target: .teachWord)
            }
            .padding(14)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Text("Click a shortcut to change it.").font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                Spacer()
                Button("Reset") { controller.restoreDefaultShortcuts() }
                    .controlSize(.mini).disabled(!controller.canEditSettings)
            }
            if controller.shortcutCaptureTarget != nil {
                HStack {
                    Text("Press your new shortcut.").font(.caption)
                    Spacer()
                    Button("Cancel") { controller.cancelShortcutCapture() }.keyboardShortcut(.cancelAction)
                }
            }
            if let error = controller.shortcutError {
                Text(error).font(.caption).foregroundStyle(Color.bunuviWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TipView(liveStreamingTip) { action in
                if action.id == "open-settings" {
                    liveStreamingTip.invalidate(reason: .actionPerformed)
                    showSettings()
                }
            }
            TipView(rebindShortcutTip)
            if !displayedHistoryEntries.isEmpty {
                Divider()
                RecentDictationsSection(
                    entries: displayedHistoryEntries,
                    onCopy: { controller.copyHistoryEntry($0) },
                    onReinsert: { onReinsertHistory($0.text) },
                    onClear: { controller.clearDictationHistory() }
                )
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                WordInputRow(placeholder: "Add a word to remember…", dictionary: dictionary)
                MyWordsLink(count: dictionary.savedWords.count, action: showWords)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.vertical, 2)
            }
        }
    }

    private var displayedHistoryEntries: [DictationHistoryEntry] {
        if !controller.dictationHistory.isEmpty {
            return controller.dictationHistory
        }
        guard !controller.lastTranscription.isEmpty else { return [] }
        return [DictationHistoryEntry(text: controller.lastTranscription, languageLabel: controller.lastTranscriptionMeta?.displaySummary)]
    }

    private func shortcutRow(_ title: String, detail: String, shortcut: KeyboardShortcut,
                             target: DictationController.ShortcutTarget) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            Button { controller.captureShortcut(for: target) } label: {
                Text(controller.shortcutCaptureTarget == target ? "Press keys…" : shortcut.displayName)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain).layoutPriority(1)
            .disabled(!controller.canCaptureShortcut)
            .accessibilityLabel("Change \(title.lowercased()) shortcut")
            .help("Change shortcut")
        }
    }
}

private struct RecentDictationsSection: View {
    let entries: [DictationHistoryEntry]
    let onCopy: (DictationHistoryEntry) -> Void
    let onReinsert: (DictationHistoryEntry) -> Void
    let onClear: () -> Void

    private var visibleEntries: [DictationHistoryEntry] {
        Array(entries.prefix(DictationHistoryStore.defaultVisibleCount))
    }

    private var overflowEntries: [DictationHistoryEntry] {
        Array(entries.dropFirst(DictationHistoryStore.defaultVisibleCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(entries.count > 1 ? "Recent dictations (\(entries.count))" : "Last dictation")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.bunuviSecondaryText)
                Spacer()
                Button("Clear", action: onClear)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear dictation history")
            }

            VStack(spacing: 6) {
                ForEach(Array(visibleEntries.enumerated()), id: \.element.id) { index, entry in
                    HistoryEntryRow(
                        entry: entry,
                        isLatest: index == 0,
                        onCopy: { onCopy(entry) },
                        onReinsert: { onReinsert(entry) }
                    )
                }
            }

            if !overflowEntries.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(overflowEntries) { entry in
                            HistoryEntryRow(
                                entry: entry,
                                isLatest: false,
                                onCopy: { onCopy(entry) },
                                onReinsert: { onReinsert(entry) }
                            )
                        }
                    }
                }
                .frame(maxHeight: 132)
            }
        }
    }
}

private struct HistoryEntryRow: View {
    let entry: DictationHistoryEntry
    let isLatest: Bool
    let onCopy: () -> Void
    let onReinsert: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onReinsert) {
                VStack(alignment: .leading, spacing: 4) {
                    if isLatest || entry.languageLabel != nil {
                        HStack(spacing: 6) {
                            if let summary = entry.languageLabel {
                                Text(summary)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.bunuviAccent)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.bunuviSurface, in: Capsule())
                                    .modifier(OptionalAccessibilityID(id: isLatest ? "last-transcription-language" : nil))
                            }
                            if isLatest {
                                Text("Click to re-insert")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.bunuviSecondaryText)
                            }
                        }
                    }
                    Text(entry.text)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.bunuviText)
                        .lineLimit(isLatest ? 3 : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(OptionalAccessibilityID(id: isLatest ? "last-transcription-text" : nil))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to re-insert at cursor")
            .accessibilityLabel("Re-insert dictation: \(entry.text)")

            Button {
                onCopy()
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied ? Color.bunuviAccent : Color.bunuviSecondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? "Copied dictation" : "Copy dictation")
            .help(copied ? "Copied" : "Copy dictation")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, isLatest ? 10 : 7)
        .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

private struct DictationSettings: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var updater: UpdaterController
    let words: () -> Void
    let showOnboarding: () -> Void
    let checkForUpdates: () -> Void

    @State private var showSupportedLanguages = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings").font(.headline)
            VStack(alignment: .leading, spacing: 12) {
                Picker("Dictation", selection: $controller.mode) {
                    ForEach(DictationMode.allCases) { Text($0.displayName).tag($0) }
                }
                Text(controller.mode == .live
                     ? "Types words as you speak."
                     : "Transcribes when you stop and pastes at your cursor.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.mode == .live {
                    Text("Press either shortcut to start and stop. If the field refuses an update or focus changes, listening continues and the final text stays in Bunuvi.")
                        .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker("Language", selection: $controller.language) {
                    Text("Auto-detect (14 languages)").tag(DictationLanguage.auto)
                    Divider()
                    ForEach(DictationLanguage.supportedLanguages) {
                        Text($0.displayName).tag($0)
                    }
                }
                Text(languageGuidance)
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.usingEuropeanOnlyFallback {
                    Text("Fallback engine active: supports European languages only (not Arabic, Chinese, Japanese, Korean, or Vietnamese).")
                        .font(.caption).foregroundStyle(Color.bunuviWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DisclosureGroup("Supported languages (14)", isExpanded: $showSupportedLanguages) {
                    Text(DictationLanguage.supportedLanguages.map(\.englishName).joined(separator: " · "))
                        .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(Color.bunuviSecondaryText)
                Picker("Auto-stop on silence", selection: $controller.silenceTimeoutOption) {
                    ForEach(SilenceTimeoutOption.allCases) { Text($0.displayName).tag($0) }
                }
                Text(controller.silenceTimeoutOption == .off
                     ? "Hands-free and live sessions keep listening until you stop them."
                     : "Stops hands-free and live dictation after \(controller.silenceTimeoutOption.displayName) without speech.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Picker("Microphone", selection: $controller.inputDeviceUID) {
                    Text("System default").tag(String?.none)
                    if !controller.availableInputDevices.isEmpty {
                        Divider()
                        ForEach(controller.availableInputDevices) { device in
                            Text(device.name).tag(Optional(device.uid))
                        }
                    }
                    if let selectedUID = controller.inputDeviceUID,
                       !controller.availableInputDevices.contains(where: { $0.uid == selectedUID }) {
                        Divider()
                        Text("Disconnected microphone").tag(Optional(selectedUID))
                    }
                }
                Text(controller.inputDeviceUID == nil
                     ? "Uses macOS’s default input. Pick a built-in or wired mic to keep Bluetooth headphones from cutting music."
                     : "Always records from this microphone. Falls back to system default if disconnected.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Voice isolation", isOn: $controller.voiceIsolationEnabled)
                    .font(.callout)
                Text("Reduces background noise in loud environments. May briefly lower other playing audio while recording.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!controller.canEditSettings)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Picker("Dictation history", selection: $controller.historyLimit) {
                    ForEach(DictationHistoryLimit.allCases) { Text($0.displayName).tag($0) }
                }
                .disabled(!controller.canEditSettings)
                Toggle("Clear history on quit", isOn: $controller.clearHistoryOnQuit)
                    .font(.callout)
                    .disabled(!controller.canEditSettings)
                HStack {
                    Text(controller.historyLimit == .off
                         ? "History storage is turned off."
                         : "Keeps up to \(controller.historyLimit.rawValue) recent transcripts locally.")
                        .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    Spacer()
                    Button("Clear History", role: .destructive) {
                        controller.clearDictationHistory()
                    }
                    .controlSize(.small)
                    .disabled(controller.dictationHistory.isEmpty && controller.lastTranscription.isEmpty)
                }
            }
            Divider()
            MyWordsLink(count: controller.dictionary.savedWords.count, action: words)
            Button(action: showOnboarding) {
                HStack {
                    Label("Welcome guide", systemImage: "sparkles")
                    Spacer()
                    Image(systemName: "arrow.up.forward").font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Check for updates…", action: checkForUpdates)
                        .controlSize(.small).disabled(!updater.canCheckForUpdates)
                    Spacer()
                    Text(updater.versionSummary).font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                }
                Toggle("Automatically check for updates", isOn: $updater.automaticallyChecksForUpdates)
                    .font(.callout).disabled(!updater.isAvailable)
                Toggle("Include beta updates", isOn: $updater.includesBetaUpdates).font(.callout)
            }
        }
        .onAppear { controller.refreshInputDevices() }
    }

    private var languageGuidance: String {
        if controller.language == .auto {
            return "Detects 14 languages automatically as you speak. Pick a specific language to improve short-phrase accuracy and avoid accidental language or script switching."
        }
        return "Locked to \(controller.language.englishName) for better short-phrase accuracy and consistent script. Switch back to Auto-detect anytime to mix languages."
    }
}

private struct MyWordsView: View {
    @ObservedObject var dictionary: CorrectionDictionary
    private let autoLearnTip = AutoLearnWordsTip()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Words here are boosted during speech recognition.")
                .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
            TipView(autoLearnTip)
            WordInputRow(placeholder: "Add a word or phrase…", dictionary: dictionary)
            if dictionary.savedWords.isEmpty {
                Text("No saved words yet. Highlight a word in any app and press your Remember Word shortcut, or add one above.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(dictionary.savedWords, id: \.self) { word in
                            HStack {
                                Text(word).font(.callout).textSelection(.enabled)
                                Spacer()
                                Button { dictionary.removeWord(word) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).accessibilityLabel("Remove \(word)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
            Divider()
            Toggle("Auto-save when I fix pasted text", isOn: $dictionary.learnsCorrections).font(.callout)
        }
    }
}

private struct WordInputRow: View {
    let placeholder: String
    let dictionary: CorrectionDictionary
    @State private var text = ""

    var body: some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder).font(.callout)
                .onSubmit(submit)
            Button("Add", action: submit)
                .controlSize(.small)
                .disabled(CorrectionDictionary.cleanWord(text).count < 2)
        }
    }

    private func submit() {
        if dictionary.addVocabulary(text) != nil { text = "" }
    }
}

private struct MyWordsLink: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label("My words", systemImage: "text.badge.checkmark")
                Spacer()
                Text("\(count)").foregroundStyle(Color.bunuviSecondaryText)
                Image(systemName: "chevron.right").font(.caption)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
