import AppKit
import SwiftUI

/// The floating pill shown at the bottom-center of the screen while
/// recording or transcribing. Non-activating, click-through, all Spaces.
@MainActor
final class RecordingOverlay {
    private var panel: NSPanel?
    private let model = OverlayModel()

    func show(phase: OverlayModel.Phase, live: Bool = false) {
        model.phase = phase
        model.isStreaming = live
        if panel == nil {
            panel = makePanel()
        }
        position()
        panel?.orderFrontRegardless()
    }

    func update(level: Float) {
        model.level = level
    }

    func hide() {
        panel?.orderOut(nil)
    }

    /// Shows a transient message in the pill, then hides it.
    func flash(_ message: String, seconds: TimeInterval = 2.2) {
        show(phase: .notice(message))
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.model.phase == .notice(message) else { return }
            self.hide()
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 52),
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

    private func position() {
        guard let panel, let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.minY + 28
        ))
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case recording
        case transcribing
        /// Transient feedback ("Copied — grant Accessibility…", "Heard nothing").
        case notice(String)
    }

    @Published var phase: Phase = .recording
    @Published var level: Float = 0
    @Published var isStreaming = false
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .recording:
                Image(systemName: "mic.fill")
                    .foregroundStyle(Color.bunuviAccent)
                LevelBars(level: model.level)
                Text(model.isStreaming ? "Streaming…" : "Listening…")
                    .foregroundStyle(Color.bunuviText)
            case .transcribing:
                ProgressView()
                    .controlSize(.small)
                Text("Transcribing…")
                    .foregroundStyle(Color.bunuviText)
            case .notice(let message):
                Image(systemName: "info.circle")
                    .foregroundStyle(Color.bunuviAccent)
                Text(message)
                    .foregroundStyle(Color.bunuviText)
                    .lineLimit(2)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.bunuviSurface, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.bunuviBorder))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LevelBars: View {
    var level: Float
    private let barCount = 5

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<barCount, id: \.self) { index in
                Capsule()
                    .fill(Color.bunuviAccent)
                    .frame(width: 3, height: barHeight(index))
            }
        }
        .animation(.easeOut(duration: 0.1), value: level)
    }

    private func barHeight(_ index: Int) -> CGFloat {
        let center = Double(barCount - 1) / 2
        let falloff = 1 - abs(Double(index) - center) / (center + 1)
        return 4 + CGFloat(Double(level) * falloff) * 14
    }
}
