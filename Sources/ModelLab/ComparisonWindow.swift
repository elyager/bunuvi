import SpeechCore
import AppKit
import SwiftUI

@MainActor
final class ComparisonWindow: NSObject, NSWindowDelegate {
    let controller = ComparisonController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: ComparisonView(controller: controller))
            let window = NSWindow(contentViewController: host)
            window.title = "Model Lab"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 1180, height: 820))
            window.minSize = NSSize(width: 960, height: 650)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if controller.recording { controller.finishRecording(); return false }
        if controller.busy { controller.cancel(); return false }
        return true
    }
}

private struct ComparisonView: View {
    @Bindable var controller: ComparisonController
    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading) {
                Text("MODEL LAB").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal)
                Button("New comparison", systemImage: "plus") { controller.selectedID = nil }
                    .padding(.horizontal).disabled(controller.busy || controller.recording)
                List(selection: $controller.selectedID) {
                    ForEach(controller.runs) { run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.title).lineLimit(1)
                            Text(run.date, format: .dateTime.month().day().hour().minute()).font(.caption)
                            Text("\(run.status) · \(run.mode)").font(.caption).foregroundStyle(.secondary)
                        }.tag(run.id)
                    }
                }.disabled(controller.busy || controller.recording)
                Button("Import benchmark report…") { controller.importBenchmark() }
                    .padding().disabled(controller.busy || controller.recording)
            }.padding(.top)
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Model Lab").font(.largeTitle.bold())
                            Text("One recording. Two models. A repeatable comparison.").foregroundStyle(.secondary)
                        }
                        Spacer()
                        if controller.busy { Button("Cancel test", role: .cancel) { controller.cancel() } }
                    }
                    if let error = controller.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                    if controller.busy {
                        ProgressView(controller.status).frame(maxWidth: .infinity, alignment: .leading)
                        StreamingLivePreview(partials: controller.livePartials)
                    }
                    if let run = controller.selectedRun {
                        ComparisonRunDetail(run: run, controller: controller)
                    } else {
                        ComparisonSetup(controller: controller).disabled(controller.busy)
                    }
                }.padding(28)
            }
        }
    }
}

private struct ComparisonSetup: View {
    @Bindable var controller: ComparisonController
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            GroupBox("1. Configure the comparison") {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Run name", text: $controller.title)
                    HStack {
                        ComparisonModelPicker(title: "Model A", selection: $controller.first)
                        ComparisonModelPicker(title: "Model B", selection: $controller.second)
                    }
                    HStack {
                        Picker("Execution", selection: $controller.mode) {
                            Text("Individual + simultaneous").tag("Both")
                            Text("Individual only").tag("Individual")
                            Text("Simultaneous only").tag("Simultaneous")
                        }
                        Picker("Language", selection: $controller.language) {
                            ForEach(DictationLanguage.allCases) { Text($0.displayName).tag($0) }
                        }.disabled(controller.first.isStreaming && controller.second.isStreaming
                            && controller.first != .streamCohereNano && controller.second != .streamCohereNano)
                    }
                    if controller.first.isStreaming || controller.second.isStreaming {
                        Text("Streaming tests replay the saved recording at speaking speed and display partial text while running. Each streaming pass takes at least the recording’s duration.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if controller.first.isStreaming || controller.second.isStreaming ||
                       Engine(rawValue: controller.first.rawValue) == nil ||
                       Engine(rawValue: controller.second.rawValue) == nil {
                        Text("A: \(controller.first.detail)\nB: \(controller.second.detail)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Stepper("\(controller.repetitions) repetitions per model, per mode", value: $controller.repetitions, in: 2...7)
                    Text("First inference is reported separately; remaining repetitions measure warm performance. Model loading is timed separately and may include first-use downloads. Each simultaneous repetition waits for both models. Output comes directly from the adapters, before learned corrections or text insertion.")
                        .font(.caption).foregroundStyle(.secondary)
                    if controller.first == controller.second { Text("Choose two different models.").foregroundStyle(.orange) }
                }.padding(10)
            }.disabled(controller.recording || controller.busy)

            GroupBox("2. Read the reference") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Picker("Passage", selection: $controller.passage) {
                            ForEach(ComparisonPassages.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Button("Use passage") { controller.reference = controller.passage.text }
                    }.disabled(controller.recording)
                    TextEditor(text: $controller.reference).font(.system(size: 19)).lineSpacing(7)
                        .frame(minHeight: 230).padding(8)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                        .disabled(controller.recording)
                        .accessibilityLabel("Reference passage")
                    Text("\(TranscriptScore.words(controller.reference).count) words · Read numbers as written. Edit this text to match what you actually said before testing. Scores ignore case and punctuation; accents and numbers remain significant.")
                        .font(.caption).foregroundStyle(.secondary)
                    if controller.reference.count > 12_000 { Text("Limit the reference to 12,000 characters.").foregroundStyle(.red) }
                    HStack {
                        Button(controller.recording ? "Stop recording" : "Record reading", systemImage: controller.recording ? "stop.circle.fill" : "mic.fill") {
                            if controller.recording { controller.finishRecording() } else { controller.startRecording() }
                        }.buttonStyle(.borderedProminent)
                        if let start = controller.recordingStarted { Text(start, style: .timer).monospacedDigit() }
                        Button("Import audio…") { controller.importAudio() }.disabled(controller.recording)
                        if controller.audioURL != nil {
                            Button("Listen", systemImage: "play.fill") { controller.play() }.disabled(controller.recording)
                            Text("\(controller.audioSeconds, specifier: "%.1f") s").foregroundStyle(.secondary)
                        }
                    }
                    Text(controller.status).font(.callout).foregroundStyle(.secondary)
                }.padding(10)
            }
            HStack {
                Text("Audio and results are saved locally in Application Support/Bunuvi/Comparisons.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Run full comparison", systemImage: "play.rectangle") { controller.run() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!controller.canRun)
            }
        }
    }
}

private struct ComparisonModelPicker: View {
    let title: String
    @Binding var selection: ComparisonModel
    var body: some View {
        Picker(title, selection: $selection) {
            Section("After recording · Recommended") {
                ForEach(ComparisonModel.allCases.filter { !$0.isStreaming && !$0.isLegacy }) { Text($0.displayName).tag($0) }
            }
            Section("After recording · Legacy") {
                ForEach(ComparisonModel.allCases.filter { !$0.isStreaming && $0.isLegacy }) { Text($0.displayName).tag($0) }
            }
            Section("Live streaming") {
                ForEach(ComparisonModel.allCases.filter(\.isStreaming)) { Text($0.displayName).tag($0).disabled(!$0.available) }
            }
        }
    }
}

private struct ComparisonRunDetail: View {
    let run: ComparisonRun
    let controller: ComparisonController
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(run.title).font(.title2.bold())
                    Text("\(run.status) · \(run.audioSeconds, specifier: "%.1f") seconds · \(run.repetitions) repetitions · \(run.language)")
                        .foregroundStyle(.secondary)
                    Text(run.date, format: .dateTime.year().month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Files", systemImage: "folder") { controller.reveal(run) }
                if run.importedReport == nil {
                    Button("Listen") { controller.playRun(run) }.disabled(controller.busy)
                    Button("Retest audio") { controller.useRun(run) }.disabled(controller.busy)
                }
            }
            if let report = run.importedReport {
                Text(report).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            } else {
                GroupBox("Reference") {
                    Text(run.reference).frame(maxWidth: .infinity, alignment: .leading).padding(8).textSelection(.enabled)
                }
                HStack(alignment: .top, spacing: 16) {
                    ForEach(run.models, id: \.self) { model in
                        ComparisonModelResults(reference: run.reference, model: model, results: run.results.filter { $0.model == model }, audioSeconds: run.audioSeconds)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
                if run.results.contains(where: { $0.streaming != nil }) {
                    Text("Streaming totals include real-time audio pacing. Compare first-text latency, final delay, and backlog to assess responsiveness; stream wall/audio ratios are not batch inference RTF. First-text latency is measured from the start of audio. Model/session preparation is excluded. Streaming model locales are fixed by the selected adapter; the batch language hint does not change them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("WER = (substitutions + deletions + insertions) ÷ reference words; lower is better and can exceed 100%. CER compares normalized characters. RTF = inference time ÷ audio duration; below 1 means faster than real time. Peak RSS is cumulative per worker and does not represent total GPU/Neural Engine memory. Simultaneous timings include contention; individual timings measure each worker alone. Models already resident in Bunuvi can still consume memory.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("\(run.chip ?? run.hardwareModel ?? "Mac") · \(run.system) · \(run.processorCount) logical CPUs · \(Double(run.physicalMemory) / 1_073_741_824, specifier: "%.0f") GB physical memory")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(run.errors.enumerated()), id: \.offset) { _, error in
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }
}

private struct ComparisonModelResults: View {
    let reference: String
    let model: String
    let results: [ComparisonResult]
    let audioSeconds: Double
    var body: some View {
        GroupBox(ComparisonModel(rawValue: model)?.displayName ?? model) {
            VStack(alignment: .leading, spacing: 16) {
                if results.isEmpty { Text("Waiting for results…").foregroundStyle(.secondary) }
                ForEach(["Individual", "Simultaneous"], id: \.self) { mode in
                    ComparisonModeResults(reference: reference, mode: mode, results: results.filter { $0.mode == mode }, audioSeconds: audioSeconds)
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ComparisonModeResults: View {
    let reference: String
    let mode: String
    let results: [ComparisonResult]
    let audioSeconds: Double
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let first = results.first {
                let warm = results.dropFirst().map(\.seconds).sorted()
                let median = warm.isEmpty ? first.seconds : (warm[(warm.count - 1) / 2] + warm[warm.count / 2]) / 2
                Text(mode).font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 12) {
                    LabMetric(name: "First WER", value: String(format: "%.1f%%", first.score.wer * 100))
                    LabMetric(name: first.streaming == nil ? "First inference" : "First stream total", value: String(format: "%.2f s", first.seconds))
                    LabMetric(name: first.streaming == nil ? "Warm median" : "Warm stream median", value: String(format: "%.2f s", median))
                    LabMetric(name: first.streaming == nil ? "Warm RTF" : "Wall / audio", value: String(format: "%.3f", median / max(0.001, audioSeconds)))
                    LabMetric(name: "Peak process", value: String(format: "%.0f MB", Double(results.map(\.peakRSS).max() ?? 0) / 1_048_576))
                }
                Text("Load / prepare: \(first.loadSeconds, specifier: "%.2f") s · \(results.count) completed repetitions")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(results) { result in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Pass \(result.iteration + 1) · WER \(String(format: "%.1f%%", result.score.wer * 100)) · CER \(String(format: "%.1f%%", result.score.cer * 100)) · \(String(format: "%.2f s", result.seconds))").font(.subheadline.weight(.medium))
                        VStack(alignment: .leading, spacing: 6) {
                            if let streaming = result.streaming { StreamingPassDetail(metrics: streaming) }
                            HighlightedTranscript(reference: reference, transcript: result.text)
                            Text("\(result.score.substitutions) substitutions · \(result.score.deletions) omissions · \(result.score.insertions) additions · Exact match: \(result.score.exactMatch ? "yes" : "no")")
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                    }
                }
            }
        }
    }
}

private struct LabMetric: View {
    let name: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title3.monospacedDigit().weight(.semibold))
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }
}


private struct HighlightedTranscript: View {
    let reference: String
    let transcript: String
    @State private var highlighted: AttributedString?
    private struct Input: Hashable { let reference: String; let transcript: String }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(highlighted ?? AttributedString(transcript.isEmpty ? "(empty transcript)" : transcript))
                .textSelection(.enabled)
                .lineSpacing(5)
            Text("Wrong → expected · [missing: word] · +added")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Original transcript") {
                Text(transcript.isEmpty ? "(empty transcript)" : transcript)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.font(.caption)
        }
        .task(id: Input(reference: reference, transcript: transcript)) {
            let reference = reference, transcript = transcript
            let pieces = await Task.detached(priority: .userInitiated) {
                TranscriptDiff.pieces(reference: reference, transcript: transcript)
            }.value
            guard !Task.isCancelled else { return }
            var rendered = AttributedString()
            for piece in pieces {
                var part = AttributedString(piece.text)
                switch piece.kind {
                case .unchanged: break
                case .substitution:
                    part.strikethroughStyle = .single
                    part.foregroundColor = .red
                    part.backgroundColor = .red.opacity(0.12)
                    rendered.append(part)
                    part = AttributedString(" → \(piece.expected ?? "")")
                    part.foregroundColor = .red
                    part.backgroundColor = .red.opacity(0.12)
                case .missing:
                    part = AttributedString(" [missing: \(piece.expected ?? "")] ")
                    part.foregroundColor = .orange
                    part.backgroundColor = .orange.opacity(0.15)
                case .added:
                    part = AttributedString("+" + piece.text)
                    part.underlineStyle = .single
                    part.foregroundColor = .blue
                    part.backgroundColor = .blue.opacity(0.12)
                }
                rendered.append(part)
            }
            highlighted = rendered
        }
    }
}


private struct StreamingLivePreview: View {
    let partials: [String: String]
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(partials.keys.sorted(), id: \.self) { model in
                GroupBox(ComparisonModel(rawValue: model)?.displayName ?? model) {
                    Text(partials[model] ?? "").textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }
        }
    }
}

private struct StreamingPassDetail: View {
    let metrics: StreamingMetrics
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 10) {
                LabMetric(name: "First text", value: metrics.firstPartialSeconds.map { String(format: "%.2f s", $0) } ?? "No partial")
                LabMetric(name: "Final delay", value: String(format: "%.2f s", metrics.finalDelaySeconds))
                LabMetric(name: "Updates before end", value: "\(metrics.updatesDuringAudio)")
                LabMetric(name: "Max backlog", value: String(format: "%.2f s", metrics.maxBacklogSeconds))
            }
            Text("Session preparation: \(metrics.sessionPrepareSeconds, specifier: "%.2f") s · Final flush: \(metrics.flushSeconds, specifier: "%.2f") s")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Partial transcript timeline (\(metrics.partials.count) updates)") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(metrics.partials.enumerated()), id: \.offset) { _, partial in
                        Text("\(partial.seconds, specifier: "%.2f") s · \(partial.text)")
                            .font(.caption).textSelection(.enabled)
                    }
                }
            }.font(.caption)
        }
    }
}
