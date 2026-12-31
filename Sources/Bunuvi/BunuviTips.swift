import SwiftUI
import TipKit

/// Native macOS 14+ TipKit tips for progressive feature discovery inside the menu bar panel.
@MainActor
enum BunuviTips {
    private static var isConfigured = false

    static func configure() {
        guard !isConfigured else { return }
        do {
            try Tips.configure([
                .displayFrequency(.immediate),
                .datastoreLocation(.applicationDefault),
            ])
            isConfigured = true
        } catch {
            // TipKit is strictly progressive enhancement; never block launch if datastore setup fails.
        }
    }

    static func recordDictationCompleted(mode: DictationMode) {
        guard isConfigured else { return }
        if mode == .live {
            LiveStreamingTip.hasUsedLiveMode = true
        } else {
            LiveStreamingTip.standardDictationCompleted.sendDonation()
        }
    }

    static func recordLiveModeUsed() {
        guard isConfigured else { return }
        LiveStreamingTip.hasUsedLiveMode = true
    }
}

struct LiveStreamingTip: Tip {
    static let standardDictationCompleted = Event(id: "bunuvi.standardDictationCompleted")
    @Parameter static var hasUsedLiveMode: Bool = false

    var title: Text {
        Text("Try Live mode")
    }

    var message: Text? {
        Text("Types words as you speak.")
    }

    var image: Image? {
        Image(systemName: "waveform")
    }

    var actions: [Action] {
        Action(id: "open-settings", title: "Settings")
    }

    var rules: [Rule] {
        #Rule(Self.standardDictationCompleted) { $0.donations.count >= 3 }
        #Rule(Self.$hasUsedLiveMode) { !$0 }
    }
}
