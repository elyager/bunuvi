import SpeechCore
import Foundation

enum DictationMode: String, CaseIterable, Identifiable {
    case standard
    case live

    var id: String { rawValue }
    var displayName: String { self == .live ? "Live streaming" : "After recording" }
}

enum SettingsKeys {
    static let dictationMode = "dictationMode"
    static let engine = "engine"
    static let language = "language"
    static let holdShortcut = "holdShortcut"
    static let handsFreeShortcut = "handsFreeShortcut"
    static let hasCompletedOnboarding = "hasCompletedOnboarding"
}

extension UserDefaults {
    var dictationMode: DictationMode {
        get { DictationMode(rawValue: string(forKey: SettingsKeys.dictationMode) ?? "") ?? .standard }
        set { set(newValue.rawValue, forKey: SettingsKeys.dictationMode) }
    }

    var engine: Engine {
        get { Engine(rawValue: string(forKey: SettingsKeys.engine) ?? "") ?? .parakeetUltra }
        set { set(newValue.rawValue, forKey: SettingsKeys.engine) }
    }

    var language: DictationLanguage {
        get { DictationLanguage(rawValue: string(forKey: SettingsKeys.language) ?? "") ?? .auto }
        set { set(newValue.rawValue, forKey: SettingsKeys.language) }
    }

    var holdShortcut: KeyboardShortcut {
        get { shortcut(forKey: SettingsKeys.holdShortcut) ?? .rightOption }
        set { setShortcut(newValue, forKey: SettingsKeys.holdShortcut) }
    }

    var handsFreeShortcut: KeyboardShortcut {
        get { shortcut(forKey: SettingsKeys.handsFreeShortcut) ?? .functionSpace }
        set { setShortcut(newValue, forKey: SettingsKeys.handsFreeShortcut) }
    }

    var hasCompletedOnboarding: Bool {
        get { bool(forKey: SettingsKeys.hasCompletedOnboarding) }
        set { set(newValue, forKey: SettingsKeys.hasCompletedOnboarding) }
    }

    private func shortcut(forKey key: String) -> KeyboardShortcut? {
        guard let data = data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(KeyboardShortcut.self, from: data)
    }

    private func setShortcut(_ shortcut: KeyboardShortcut, forKey key: String) {
        guard let data = try? JSONEncoder().encode(shortcut) else { return }
        set(data, forKey: key)
    }
}
