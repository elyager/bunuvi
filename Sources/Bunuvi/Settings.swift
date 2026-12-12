import Foundation

enum DictationMode: String, CaseIterable, Identifiable {
    case standard, live

    var id: String { rawValue }
    var displayName: String { self == .live ? "Live streaming" : "After recording" }
}

extension UserDefaults {
    var dictationMode: DictationMode {
        get { DictationMode(rawValue: string(forKey: "dictationMode") ?? "") ?? .standard }
        set { set(newValue.rawValue, forKey: "dictationMode") }
    }

    var holdShortcut: KeyboardShortcut {
        get { shortcut(forKey: "holdShortcut") ?? .rightOption }
        set { setShortcut(newValue, forKey: "holdShortcut") }
    }

    var handsFreeShortcut: KeyboardShortcut {
        get { shortcut(forKey: "handsFreeShortcut") ?? .functionSpace }
        set { setShortcut(newValue, forKey: "handsFreeShortcut") }
    }

    var teachWordShortcut: KeyboardShortcut {
        get { shortcut(forKey: "teachWordShortcut") ?? .controlOptionW }
        set { setShortcut(newValue, forKey: "teachWordShortcut") }
    }

    var hasCompletedOnboarding: Bool {
        get { bool(forKey: "hasCompletedOnboarding") }
        set { set(newValue, forKey: "hasCompletedOnboarding") }
    }

    var includesBetaUpdates: Bool {
        get {
            if object(forKey: "includesBetaUpdates") != nil { return bool(forKey: "includesBetaUpdates") }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            return version.contains("-")
        }
        set { set(newValue, forKey: "includesBetaUpdates") }
    }

    private func shortcut(forKey key: String) -> KeyboardShortcut? {
        data(forKey: key).flatMap { try? JSONDecoder().decode(KeyboardShortcut.self, from: $0) }
    }

    private func setShortcut(_ shortcut: KeyboardShortcut, forKey key: String) {
        if let data = try? JSONEncoder().encode(shortcut) { set(data, forKey: key) }
    }
}
