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
                Text(updater.shortVersion)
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
                showOnboarding: onShowOnboarding,
                checkForUpdates: onCheckForUpdates
            )
        case .words:
            MyWordsView(
                dictionary: controller.dictionary,
                teachWordShortcut: controller.teachWordShortcut.displayName
            )
        }
    }

    private var headerTitle: String {
        switch page {
        case .home: "Bunuvi"
        case .settings: "Settings"
        case .words: "My words"
        }
    }

    private var isReadyStatus: Bool {
        controller.phase == .idle
            && controller.lastError == nil
            && controller.microphoneGranted
            && controller.accessibilityGranted
            && controller.modelReady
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
                Text(headerTitle).font(.system(size: 17, weight: .semibold))
                HStack(spacing: 5) {
                    if isReadyStatus {
                        Circle()
                            .fill(Color.bunuviAccent)
                            .frame(width: 6, height: 6)
                    }
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.bunuviSecondaryText)
                        .accessibilityIdentifier("dictation-status")
                }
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
        case .loadingModel: "Preparing…"
        case .recording: controller.mode == .live ? "Streaming…" : "Listening…"
        case .transcribing: "Transcribing…"
        case .idle:
            if controller.lastError != nil { "Needs attention" }
            else if !controller.microphoneGranted || !controller.accessibilityGranted { "Finish setup" }
            else { controller.modelReady ? "Ready" : "Preparing…" }
        }
    }

    private var permissions: some View {
        VStack(spacing: 12) {
            if !controller.microphoneGranted {
                permissionRow("Microphone", detail: "Hear your voice") {
                    if Permissions.microphoneUndetermined { Permissions.requestMicrophone() }
                    else { Permissions.openMicrophoneSettings() }
                }
            }
            if !controller.accessibilityGranted {
                permissionRow("Accessibility", detail: "Shortcuts & text insertion") {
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
            VStack(spacing: 10) {
                shortcutRow(controller.mode == .live ? "Live dictation" : "Hold to talk",
                            helpText: controller.mode == .live ? "Press to start and stop. Click to change." : "Hold, speak, release. Click to change.",
                            shortcut: controller.holdShortcut, target: .hold)
                shortcutRow("Hands-free", helpText: "Press to start and stop. Click to change.",
                            shortcut: controller.handsFreeShortcut, target: .handsFree)
                shortcutRow("Remember word", helpText: "Highlight a word in any app. Click to change.",
                            shortcut: controller.teachWordShortcut, target: .teachWord)
            }
            .padding(14)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
            if controller.shortcutCaptureTarget != nil {
                HStack {
                    Text("Press new shortcut…").font(.caption)
                    Spacer()
                    Button("Cancel") { controller.cancelShortcutCapture() }.keyboardShortcut(.cancelAction)
                }
            } else if controller.hasCustomShortcuts {
                HStack {
                    Spacer()
                    Button("Reset shortcuts") { controller.restoreDefaultShortcuts() }
                        .controlSize(.mini).disabled(!controller.canEditSettings)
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
            MyWordsLink(count: dictionary.savedWords.count, action: showWords)
                .font(.system(size: 12, weight: .medium))
                .padding(.vertical, 2)
        }
    }

    private var displayedHistoryEntries: [DictationHistoryEntry] {
        if !controller.dictationHistory.isEmpty {
            return controller.dictationHistory
        }
        guard !controller.lastTranscription.isEmpty else { return [] }
        return [DictationHistoryEntry(text: controller.lastTranscription, languageLabel: controller.lastTranscriptionMeta?.displaySummary)]
    }

    private func shortcutRow(_ title: String, helpText: String, shortcut: KeyboardShortcut,
                             target: DictationController.ShortcutTarget) -> some View {
        HStack(spacing: 0) {
            Text(title).font(.system(size: 12, weight: .medium))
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
            .help(helpText)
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
                Text("Recent")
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
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.text)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.bunuviText)
                        .lineLimit(isLatest ? 3 : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(OptionalAccessibilityID(id: isLatest ? "last-transcription-text" : nil))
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
    let showOnboarding: () -> Void
    let checkForUpdates: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSection("Dictation") {
                Picker("Mode", selection: $controller.mode) {
                    ForEach(DictationMode.allCases) { Text($0.displayName).tag($0) }
                }
                .font(.callout)
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Picker("Language", selection: $controller.language) {
                        Text("Auto-detect").tag(DictationLanguage.auto)
                        Divider()
                        ForEach(DictationLanguage.supportedLanguages) {
                            Text($0.displayName).tag($0)
                        }
                    }
                    .font(.callout)
                    Text(controller.language == .auto
                         ? "Lock one for short phrases."
                         : "Locked to \(controller.language.englishName).")
                        .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                }
                if controller.usingEuropeanOnlyFallback {
                    Text("Fallback engine: European languages only.")
                        .font(.caption).foregroundStyle(Color.bunuviWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                Picker("Silence auto-stop", selection: $controller.silenceTimeoutOption) {
                    ForEach(SilenceTimeoutOption.allCases) { Text($0.displayName).tag($0) }
                }
                .font(.callout)
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Voice isolation", isOn: $controller.voiceIsolationEnabled)
                        .font(.callout)
                    Text("Cuts noise; may lower other audio.")
                        .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                }
            }
            .disabled(!controller.canEditSettings)

            settingsSection("History") {
                Picker("Keep recent", selection: $controller.historyLimit) {
                    ForEach(DictationHistoryLimit.allCases) { Text($0.displayName).tag($0) }
                }
                .font(.callout)
                .disabled(!controller.canEditSettings)
                Divider()
                Toggle("Clear on quit", isOn: $controller.clearHistoryOnQuit)
                    .font(.callout)
                    .disabled(!controller.canEditSettings)
                Divider()
                HStack {
                    Button("Clear history", role: .destructive) {
                        controller.clearDictationHistory()
                    }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(
                        controller.dictationHistory.isEmpty && controller.lastTranscription.isEmpty
                            ? Color.bunuviSecondaryText : Color.red
                    )
                    .disabled(controller.dictationHistory.isEmpty && controller.lastTranscription.isEmpty)
                    Spacer()
                    let count = controller.dictationHistory.count
                    if count > 0 {
                        Text("\(count) saved")
                            .font(.caption)
                            .foregroundStyle(Color.bunuviSecondaryText)
                    }
                }
            }

            settingsSection("Updates") {
                Toggle("Auto-update", isOn: $updater.automaticallyChecksForUpdates)
                    .font(.callout).disabled(!updater.isAvailable)
                Divider()
                Toggle("Beta channel", isOn: $updater.includesBetaUpdates)
                    .font(.callout)
                Divider()
                HStack {
                    Button("Check now", action: checkForUpdates)
                        .controlSize(.small).disabled(!updater.canCheckForUpdates)
                    Spacer()
                    Text(updater.versionSummary).font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                }
            }

            Button(action: showOnboarding) {
                HStack {
                    Label("Welcome guide", systemImage: "sparkles")
                    Spacer()
                    Image(systemName: "arrow.up.forward").font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.bunuviSecondaryText)
                .padding(.leading, 2)
            VStack(alignment: .leading, spacing: 9) {
                content()
            }
            .padding(11)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

private struct MyWordsView: View {
    @ObservedObject var dictionary: CorrectionDictionary
    let teachWordShortcut: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            WordInputRow(placeholder: "Add word or phrase…", dictionary: dictionary)
            if dictionary.savedWords.isEmpty {
                Text("No words yet. Add one above or press \(teachWordShortcut) on any highlighted word.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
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
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Learn from edits", isOn: $dictionary.learnsCorrections).font(.callout)
                Text("Saves fixes made within 2 min.")
                    .font(.caption).foregroundStyle(Color.bunuviSecondaryText)
            }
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
