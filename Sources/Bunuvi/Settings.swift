import SpeechCore
import Foundation

enum DictationMode: String, CaseIterable, Identifiable {
    case standard
    case live

    var id: String { rawValue }
    var displayName: String { self == .live ? "Live streaming" : "After recording" }
}

enum LiveEngine: String, CaseIterable, Identifiable {
    case cohereTranscribe2Nano
    case native

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cohereTranscribe2Nano: return "Cohere 2.0 Nano (8-bit)"
        case .native: return "Apple Speech / Nemotron 3.5"
        }
    }

    func summary(for language: DictationLanguage) -> String {
        switch self {
        case .cohereTranscribe2Nano:
            let lang = language == .auto ? "Mixed Spanish / English" : language.displayName
            return "Cohere 2.0 Nano (8-bit) · \(lang)"
        case .native:
            return language == .auto
                ? "Nemotron 3.5 · Mixed Spanish / English"
                : "Apple SpeechTranscriber · \(language.displayName)"
        }
    }
}

enum SettingsKeys {
    static let dictationMode = "dictationMode"
    static let engine = "engine"
    static let liveEngine = "liveEngine"
    static let language = "language"
    static let holdShortcut = "holdShortcut"
    static let handsFreeShortcut = "handsFreeShortcut"
    static let teachWordShortcut = "teachWordShortcut"
    static let hasCompletedOnboarding = "hasCompletedOnboarding"
    static let includesBetaUpdates = "includesBetaUpdates"
}

extension Engine {
    static let bunuviAvailable: [Engine] = [.cohereTranscribe2Nano, .parakeetUltra]

    static func resolvedForBunuvi(_ engine: Engine?) -> Engine {
        guard let engine else { return .parakeetUltra }
        if bunuviAvailable.contains(engine) { return engine }
        return engine == .cohereTranscribe2 ? .cohereTranscribe2Nano : .parakeetUltra
    }
}

extension UserDefaults {
    var dictationMode: DictationMode {
        get { DictationMode(rawValue: string(forKey: SettingsKeys.dictationMode) ?? "") ?? .standard }
        set { set(newValue.rawValue, forKey: SettingsKeys.dictationMode) }
    }

    var engine: Engine {
        get { Engine.resolvedForBunuvi(Engine(rawValue: string(forKey: SettingsKeys.engine) ?? "")) }
        set { set(Engine.resolvedForBunuvi(newValue).rawValue, forKey: SettingsKeys.engine) }
    }

    var liveEngine: LiveEngine {
        get { LiveEngine(rawValue: string(forKey: SettingsKeys.liveEngine) ?? "") ?? .native }
        set { set(newValue.rawValue, forKey: SettingsKeys.liveEngine) }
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

    var teachWordShortcut: KeyboardShortcut {
        get { shortcut(forKey: SettingsKeys.teachWordShortcut) ?? .controlOptionW }
        set { setShortcut(newValue, forKey: SettingsKeys.teachWordShortcut) }
    }

    var hasCompletedOnboarding: Bool {
        get { bool(forKey: SettingsKeys.hasCompletedOnboarding) }
        set { set(newValue, forKey: SettingsKeys.hasCompletedOnboarding) }
    }

    var includesBetaUpdates: Bool {
        get {
            if object(forKey: SettingsKeys.includesBetaUpdates) != nil {
                return bool(forKey: SettingsKeys.includesBetaUpdates)
            }
            let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            return Self.isPrereleaseVersion(shortVersion)
        }
        set { set(newValue, forKey: SettingsKeys.includesBetaUpdates) }
    }

    static func isPrereleaseVersion(_ version: String) -> Bool {
        version.contains("-")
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
