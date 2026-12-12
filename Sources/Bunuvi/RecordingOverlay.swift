import AppKit
import SwiftUI

/// Floating bottom-center pill shown while recording, transcribing, or displaying status.
@MainActor
final class RecordingOverlay {
    private var panel: NSPanel?
    private let model = OverlayModel()

    func show(phase: OverlayModel.Phase, live: Bool = false, detail: String? = nil) {
        model.phase = phase
        model.isStreaming = live
        model.detail = detail
        if phase == .recording {
            model.recordingStartedAt = Date()
        } else {
            model.recordingStartedAt = nil
        }
        if panel == nil { panel = makePanel() }
        if let panel, let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 28))
        }
        panel?.orderFrontRegardless()
    }

    func update(level: Float) { model.level = level }
    func hide() {
        model.recordingStartedAt = nil
        panel?.orderOut(nil)
    }

    func flash(_ message: String, detail: String? = nil, seconds: TimeInterval = 2.2) {
        flash(.notice(message, detail: detail), seconds: seconds)
    }

    func flashCompleted(_ summary: String, seconds: TimeInterval = 1.8) {
        flash(.completed(summary), seconds: seconds)
    }

    private func flash(_ phase: OverlayModel.Phase, seconds: TimeInterval) {
        show(phase: phase)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let self, self.model.phase == phase { self.hide() }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: OverlayView(model: model))
        return panel
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case recording, transcribing
        case completed(String)
        case notice(String, detail: String? = nil)
    }

    @Published var phase: Phase = .recording
    @Published var level: Float = 0
    @Published var isStreaming = false
    @Published var detail: String?
    @Published var recordingStartedAt: Date?
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .recording:
                Image(systemName: "mic.fill").foregroundStyle(Color.bunuviAccent)
                LevelBars(level: model.level)
                Text(model.isStreaming ? "Streaming…" : "Listening…").foregroundStyle(Color.bunuviText)
                if let startedAt = model.recordingStartedAt {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        Text(Self.formatElapsed(max(0, Int(context.date.timeIntervalSince(startedAt)))))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.bunuviSecondaryText)
                    }
                }
                detailText(model.detail)
            case .transcribing:
                ProgressView().controlSize(.small)
                Text("Transcribing…").foregroundStyle(Color.bunuviText)
            case .completed(let summary):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.bunuviAccent)
                Text(summary).foregroundStyle(Color.bunuviText).lineLimit(1)
            case .notice(let message, let detail):
                Image(systemName: "info.circle").foregroundStyle(Color.bunuviAccent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(message).foregroundStyle(Color.bunuviText).lineLimit(2)
                    detailText(detail)
                }
            }
        }
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.bunuviSurface, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.bunuviBorder))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func detailText(_ text: String?) -> some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.bunuviSecondaryText)
                .lineLimit(1)
        }
    }

    static func formatElapsed(_ totalSeconds: Int) -> String {
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private struct LevelBars: View {
    var level: Float

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                let falloff = 1 - abs(Double(index) - 2) / 3
                Capsule()
                    .fill(Color.bunuviAccent)
                    .frame(width: 3, height: 4 + CGFloat(Double(level) * falloff) * 14)
            }
        }
        .animation(.easeOut(duration: 0.1), value: level)
    }
}
