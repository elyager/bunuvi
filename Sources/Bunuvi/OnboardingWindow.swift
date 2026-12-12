import AppKit
import SpeechCore
import SwiftUI

/// Centered, non-transient Welcome Window for interactive first-launch onboarding.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let controller: DictationController
    private let onFinish: () -> Void
    private var didFinish = false

    init(controller: DictationController, onFinish: @escaping () -> Void) {
        self.controller = controller
        self.onFinish = onFinish

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 610),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to Bunuvi"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.backgroundColor = NSColor(Color.bunuviSurface)
        self.window = window

        super.init()
        window.delegate = self

        let rootView = OnboardingView(
            controller: controller,
            onFinish: { [weak self] in self?.finishAndClose() }
        )
        let host = NSHostingController(rootView: rootView)
        window.contentViewController = host
        window.setContentSize(NSSize(width: 520, height: 610))
        window.center()
    }

    func show() {
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        notifyFinishedIfNeeded()
    }

    private func finishAndClose() {
        notifyFinishedIfNeeded()
        window.close()
    }

    private func notifyFinishedIfNeeded() {
        guard !didFinish else { return }
        didFinish = true
        controller.resetToStandardMode()
        onFinish()
    }
}

private enum OnboardingStep: Int, CaseIterable, Identifiable {
    case setup = 0
    case sandbox = 1
    case vocabulary = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .setup: "Setup"
        case .sandbox: "Try it"
        case .vocabulary: "My words"
        }
    }
}

private struct OnboardingView: View {
    @ObservedObject var controller: DictationController
    let onFinish: () -> Void
    @State private var step: OnboardingStep = .setup

    var body: some View {
        VStack(spacing: 0) {
            OnboardingHeader(step: $step, onSkip: onFinish)
            Divider()
            Group {
                switch step {
                case .setup:
                    SetupStepView(controller: controller)
                case .sandbox:
                    SandboxStepView(controller: controller)
                case .vocabulary:
                    VocabularyStepView(controller: controller)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(24)
            Divider()
            OnboardingFooter(
                step: step,
                onBack: goBack,
                onNext: goNext
            )
        }
        .frame(width: 520, height: 610)
        .foregroundStyle(Color.bunuviText)
        .background(Color.bunuviSurface)
        .tint(.bunuviAccent)
    }

    private func goBack() {
        guard let previous = OnboardingStep(rawValue: step.rawValue - 1) else { return }
        withAnimation(.easeInOut(duration: 0.18)) { step = previous }
    }

    private func goNext() {
        if let next = OnboardingStep(rawValue: step.rawValue + 1) {
            withAnimation(.easeInOut(duration: 0.18)) { step = next }
        } else {
            onFinish()
        }
    }
}

private struct OnboardingHeader: View {
    @Binding var step: OnboardingStep
    let onSkip: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.bunuviAccent)
                    .frame(width: 30, height: 30)
                    .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text("Bunuvi")
                    .font(.system(size: 15, weight: .semibold))
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(OnboardingStep.allCases) { item in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { step = item }
                    } label: {
                        HStack(spacing: 5) {
                            Text("\(item.rawValue + 1)")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 16, height: 16)
                                .background(
                                    item == step ? Color.bunuviAccent : Color.bunuviBorder.opacity(0.45),
                                    in: Circle()
                                )
                                .foregroundStyle(item == step ? Color.bunuviSurface : Color.bunuviText)
                            Text(item.label)
                                .font(.system(size: 11, weight: item == step ? .semibold : .regular))
                                .foregroundStyle(item == step ? Color.bunuviText : Color.bunuviSecondaryText)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            item == step ? Color.bunuviControl : Color.clear,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()
            if step != .vocabulary {
                Button("Skip", action: onSkip)
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.bunuviSecondaryText)
            } else {
                Color.clear.frame(width: 28, height: 1)
            }
        }
        .padding(.leading, 76) // Clear macOS traffic-light close button
        .padding(.trailing, 20)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}

private struct OnboardingFooter: View {
    let step: OnboardingStep
    let onBack: () -> Void
    let onNext: () -> Void

    var body: some View {
        HStack {
            if step != .setup {
                Button("Back", action: onBack)
                    .controlSize(.large)
            } else {
                Label("100% on-device", systemImage: "lock.shield")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.bunuviSecondaryText)
            }
            Spacer()
            Button(step == .vocabulary ? "Start dictating" : "Continue", action: onNext)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }
}

// MARK: - Step 1: Permissions & Model Prep

private struct SetupStepView: View {
    @ObservedObject var controller: DictationController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Private, on-device dictation.")
                    .font(.system(size: 22, weight: .semibold))
                Text("Grant two macOS permissions while Bunuvi prepares on-device dictation.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                PermissionCard(
                    icon: "mic.fill",
                    title: "Microphone",
                    detail: "To hear your voice locally on your Mac.",
                    granted: controller.microphoneGranted
                ) {
                    if Permissions.microphoneUndetermined {
                        Permissions.requestMicrophone()
                    } else {
                        Permissions.openMicrophoneSettings()
                    }
                }

                PermissionCard(
                    icon: "keyboard",
                    title: "Accessibility",
                    detail: "To detect global shortcuts and insert text at your cursor.",
                    granted: controller.accessibilityGranted
                ) {
                    _ = Permissions.accessibilityGranted(prompt: true)
                    Permissions.openAccessibilitySettings()
                }

                ModelStatusCard(controller: controller)
            }

            if controller.microphoneGranted && controller.accessibilityGranted {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.bunuviAccent)
                    Text(controller.modelReady
                         ? "Everything is ready—head to the next step to try it out."
                         : "Permissions granted! You can continue while dictation finishes preparing.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.bunuviSecondaryText)
                }
                .padding(.top, 4)
            }
        }
    }
}

private struct PermissionCard: View {
    let icon: String
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(granted ? Color.bunuviAccent : Color.bunuviSecondaryText)
                .frame(width: 34, height: 34)
                .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.bunuviAccent)
            } else {
                Button("Enable", action: action)
                    .controlSize(.small)
                    .accessibilityLabel("Enable \(title)")
            }
        }
        .padding(14)
        .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ModelStatusCard: View {
    @ObservedObject var controller: DictationController

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "cpu")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(controller.modelReady ? Color.bunuviAccent : Color.bunuviSecondaryText)
                .frame(width: 34, height: 34)
                .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Speech recognition")
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(controller.lastError != nil ? Color.bunuviWarning : Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            if controller.modelReady {
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.bunuviAccent)
            } else if controller.lastError != nil {
                Button("Try again") { controller.retryModelPreparation() }
                    .controlSize(.small)
                    .disabled(!controller.canEditSettings)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(14)
        .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
    }

    private var subtitle: String {
        if let error = controller.lastError { return error }
        if controller.modelReady {
            return controller.usingEuropeanOnlyFallback
                ? "Downloaded and ready for European languages."
                : "Downloaded and ready for 14 languages with auto-detect."
        }
        return "Preparing on-device speech recognition (downloads once)…"
    }
}

// MARK: - Step 2: Interactive Dictation Sandbox

private struct SandboxStepView: View {
    @ObservedObject var controller: DictationController
    @State private var sandboxText = ""
    @State private var didDictateInSandbox = false
    @FocusState private var isEditorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Try dictating right here.")
                    .font(.system(size: 22, weight: .semibold))
                Text("Click the box below, then use a shortcut to speak.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.bunuviSecondaryText)
            }

            HStack(spacing: 10) {
                ShortcutBadgeCard(
                    title: controller.mode == .live ? "Live dictation" : "Hold to talk",
                    detail: controller.mode == .live ? "Press to start & stop" : "Hold, speak, release",
                    keyLabel: controller.holdShortcut.displayName,
                    isActive: controller.phase == .recording
                )
                ShortcutBadgeCard(
                    title: "Hands-free",
                    detail: "Press once to start & stop",
                    keyLabel: controller.handsFreeShortcut.displayName,
                    isActive: controller.phase == .recording
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(sandboxStatusText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(statusTextColor)
                    Spacer()
                    if !sandboxText.isEmpty {
                        Button("Clear") {
                            sandboxText = ""
                            didDictateInSandbox = false
                            isEditorFocused = true
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.bunuviSecondaryText)
                    }
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $sandboxText)
                        .font(.system(size: 14))
                        .scrollContentBackground(.hidden)
                        .focused($isEditorFocused)
                        .padding(10)
                        .frame(height: 92)
                        .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(
                                    controller.phase == .recording ? Color.bunuviAccent : Color.bunuviBorder,
                                    lineWidth: controller.phase == .recording ? 2 : 1
                                )
                        )

                    if sandboxText.isEmpty {
                        Text("Try saying: “Hello Bunuvi, this is private on-device dictation.”")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.bunuviSecondaryText.opacity(0.7))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                    }
                }
            }
            .padding(12)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Mode")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Picker("Mode", selection: $controller.mode) {
                        ForEach(DictationMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    .disabled(!controller.canEditSettings)
                }
                Text(controller.mode == .live
                     ? "Live streaming types words as you speak."
                     : "After recording transcribes when you stop and pastes cleanly at your cursor.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.bunuviSecondaryText)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Language")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Picker("Language", selection: $controller.language) {
                        Text("Auto-detect (14 languages)").tag(DictationLanguage.auto)
                        Divider()
                        ForEach(DictationLanguage.supportedLanguages) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .disabled(!controller.canEditSettings)
                }
                Text(controller.language == .auto
                     ? "Auto-detects 14 languages as you speak. Lock a single language here or in Settings to improve short-phrase accuracy and avoid accidental script switching."
                     : "Locked to \(controller.language.englishName) for better short-phrase accuracy and consistent script. Switch back to Auto-detect anytime to mix languages.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isEditorFocused = true
            }
        }
        .onChange(of: controller.lastTranscription) { _, newValue in
            if !newValue.isEmpty { didDictateInSandbox = true }
        }
        .onChange(of: sandboxText) { _, newValue in
            if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                didDictateInSandbox = true
            }
        }
    }

    private var statusDotColor: Color {
        switch controller.phase {
        case .recording: .bunuviAccent
        case .transcribing, .loadingModel: .bunuviWarning
        case .idle: didDictateInSandbox ? .bunuviAccent : .bunuviBorder
        }
    }

    private var statusTextColor: Color {
        switch controller.phase {
        case .recording: .bunuviAccent
        case .transcribing, .loadingModel: .bunuviWarning
        case .idle: didDictateInSandbox ? .bunuviAccent : .bunuviSecondaryText
        }
    }

    private var sandboxStatusText: String {
        switch controller.phase {
        case .recording:
            controller.mode == .live ? "Streaming live…" : "Listening… release when done"
        case .transcribing:
            "Transcribing…"
        case .loadingModel:
            "Preparing dictation…"
        case .idle:
            if !controller.microphoneGranted || !controller.accessibilityGranted {
                "Enable Microphone & Accessibility in Step 1 to test shortcuts"
            } else if !controller.modelReady {
                "Waiting for dictation to finish preparing"
            } else if didDictateInSandbox {
                "Nice! That worked."
            } else {
                "Ready — press a shortcut to try it"
            }
        }
    }
}

private struct ShortcutBadgeCard: View {
    let title: String
    let detail: String
    let keyLabel: String
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(keyLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        isActive ? Color.bunuviAccent : Color.bunuviSurface,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .foregroundStyle(isActive ? Color.bunuviSurface : Color.bunuviText)
            }
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(Color.bunuviSecondaryText)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isActive ? Color.bunuviAccent : Color.clear, lineWidth: 1.5)
        )
    }
}

// MARK: - Step 3: My Words & Menu Bar Handoff

private struct VocabularyStepView: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var dictionary: CorrectionDictionary
    @State private var draftWord = ""

    init(controller: DictationController) {
        self.controller = controller
        self.dictionary = controller.dictionary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Teach Bunuvi your words.")
                    .font(.system(size: 22, weight: .semibold))
                Text("Boost names, brands, and jargon so they transcribe accurately every time.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("Highlight a word anywhere and press")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.bunuviSecondaryText)
                    Text(controller.teachWordShortcut.displayName)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 5))
                }

                HStack(spacing: 8) {
                    Text("Try highlighting:")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.bunuviSecondaryText)
                    Text("Bunuvi")
                        .font(.system(size: 13, weight: .semibold))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.bunuviSurface, in: RoundedRectangle(cornerRadius: 6))
                }

                HStack(spacing: 8) {
                    TextField("Or type a name or term to save…", text: $draftWord)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)
                        .onSubmit(addDraftWord)
                    Button("Add", action: addDraftWord)
                        .controlSize(.small)
                        .disabled(CorrectionDictionary.cleanWord(draftWord).count < 2)
                }

                if !dictionary.savedWords.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(dictionary.savedWords.suffix(8), id: \.self) { word in
                                HStack(spacing: 4) {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Color.bunuviAccent)
                                    Text(word)
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.bunuviSurface, in: Capsule())
                            }
                        }
                    }
                }
            }
            .padding(14)
            .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 10) {
                FeatureHintRow(
                    icon: "sparkles",
                    title: "Auto-learns your fixes",
                    detail: "Edit a pasted word within 2 minutes and Bunuvi remembers the correction."
                )
                FeatureHintRow(
                    icon: "menubar.arrow.up.rectangle",
                    title: "Always in your menu bar",
                    detail: "Click the Bunuvi icon at the top of your screen to rebind shortcuts or adjust settings."
                )
            }
        }
    }

    private func addDraftWord() {
        if dictionary.addVocabulary(draftWord) != nil {
            draftWord = ""
        }
    }
}

private struct FeatureHintRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.bunuviAccent)
                .frame(width: 24, height: 24)
                .background(Color.bunuviControl, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.bunuviSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
