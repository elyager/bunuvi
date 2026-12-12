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
        RebindShortcutTip.dictationCompleted.sendDonation()
    }

    static func recordLiveModeUsed() {
        guard isConfigured else { return }
        LiveStreamingTip.hasUsedLiveMode = true
    }

    static func recordShortcutCustomized() {
        guard isConfigured else { return }
        RebindShortcutTip.hasCustomizedShortcut = true
    }
}

struct LiveStreamingTip: Tip {
    static let standardDictationCompleted = Event(id: "bunuvi.standardDictationCompleted")
    @Parameter static var hasUsedLiveMode: Bool = false

    var title: Text {
        Text("Try Live streaming")
    }

    var message: Text? {
        Text("See words appear as you speak. Switch modes anytime in Settings.")
    }

    var image: Image? {
        Image(systemName: "waveform")
    }

    var actions: [Action] {
        Action(id: "open-settings", title: "Open Settings")
    }

    var rules: [Rule] {
        #Rule(Self.standardDictationCompleted) { $0.donations.count >= 3 }
        #Rule(Self.$hasUsedLiveMode) { !$0 }
    }
}

struct RebindShortcutTip: Tip {
    static let dictationCompleted = Event(id: "bunuvi.dictationCompleted")
    @Parameter static var hasCustomizedShortcut: Bool = false

    var title: Text {
        Text("Make shortcuts yours")
    }

    var message: Text? {
        Text("Click any shortcut above to rebind it to keys that feel natural.")
    }

    var image: Image? {
        Image(systemName: "keyboard")
    }

    var rules: [Rule] {
        #Rule(Self.dictationCompleted) { $0.donations.count >= 5 }
        #Rule(Self.$hasCustomizedShortcut) { !$0 }
    }
}

struct AutoLearnWordsTip: Tip {
    var title: Text {
        Text("Learns from your edits")
    }

    var message: Text? {
        Text("Fix a pasted word within 2 minutes and Bunuvi saves the correction automatically.")
    }

    var image: Image? {
        Image(systemName: "sparkles")
    }
}
