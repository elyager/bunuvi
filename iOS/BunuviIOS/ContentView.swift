import SpeechCore
import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var viewModel: IOSDictationViewModel
    @State private var newWord = ""

    var body: some View {
        NavigationStack {
            List {
                if let banner = viewModel.handoffBannerMessage {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: viewModel.isRecording ? "waveform.circle.fill" : "keyboard")
                                .foregroundStyle(.teal)
                            Text(banner)
                                .font(.subheadline)
                        }
                    }
                }

                Section("Dictate") {
                    Picker("Language", selection: $viewModel.selectedLanguage) {
                        Text("Auto-detect (14 languages)").tag(DictationLanguage.auto)
                        ForEach(DictationLanguage.supportedLanguages) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }

                    VStack(spacing: 12) {
                        Button {
                            viewModel.toggleRecording()
                        } label: {
                            Label(
                                buttonTitle,
                                systemImage: viewModel.isRecording ? "stop.circle.fill" : "mic.circle.fill"
                            )
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(viewModel.isRecording ? .red : .teal)
                        .disabled(viewModel.isTranscribing)

                        if viewModel.isRecording {
                            ProgressView(value: min(1, max(0, Double(viewModel.audioLevel))))
                                .tint(.teal)
                        }

                        if viewModel.isPreparing {
                            Label("Preparing on-device speech model…", systemImage: "arrow.down.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if viewModel.isTranscribing {
                            Label("Transcribing locally…", systemImage: "waveform")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    if let error = viewModel.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if !viewModel.lastTranscript.isEmpty {
                    Section("Last Dictation") {
                        VStack(alignment: .leading, spacing: 8) {
                            if let label = viewModel.lastLanguageLabel {
                                Text(label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.teal)
                            }
                            Text(viewModel.lastTranscript)
                                .textSelection(.enabled)
                            Button {
                                UIPasteboard.general.string = viewModel.lastTranscript
                            } label: {
                                Label("Copy Text", systemImage: "doc.on.doc")
                                    .font(.caption)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("My Words") {
                    HStack {
                        TextField("Add word or phrase", text: $newWord)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Add") {
                            viewModel.addWord(newWord)
                            newWord = ""
                        }
                        .disabled(newWord.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
                    }

                    ForEach(viewModel.savedWords, id: \.self) { word in
                        HStack {
                            Text(word)
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.removeWord(word)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                Section("Custom Keyboard Setup") {
                    Text("1. Open Settings -> General -> Keyboard -> Keyboards -> Add New Keyboard -> Bunuvi.\n2. Tap the Globe key in any app to switch to Bunuvi, then tap Dictate.\n3. Audio stays on-device; only short text handoffs move over the shared App Group.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Bunuvi")
            .task {
                viewModel.prepareIfNeeded()
            }
        }
    }

    private var buttonTitle: String {
        if viewModel.isRecording { return "Stop & Transcribe" }
        if viewModel.isTranscribing { return "Transcribing…" }
        return "Start Dictation"
    }
}
