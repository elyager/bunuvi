import Foundation
import SpeechCore

enum DictationMode: String, CaseIterable, Identifiable {
    case standard, live

    var id: String { rawValue }
    var displayName: String { self == .live ? "Live streaming" : "After recording" }
}

enum SilenceTimeoutOption: Int, CaseIterable, Identifiable {
    case thirtySeconds = 30
    case oneMinute = 60
    case twoMinutes = 120
    case fiveMinutes = 300
    case off = 0

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .thirtySeconds: "30 seconds"
        case .oneMinute: "1 minute"
        case .twoMinutes: "2 minutes"
        case .fiveMinutes: "5 minutes"
        case .off: "Off"
        }
    }

    var duration: Duration? {
        rawValue > 0 ? .seconds(rawValue) : nil
    }
}

enum DictationHistoryLimit: Int, CaseIterable, Identifiable {
    case off = 0
    case ten = 10
    case twentyFive = 25
    case fifty = 50

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .off: "Off (0)"
        case .ten: "10"
        case .twentyFive: "25 (default)"
        case .fifty: "50"
        }
    }
}

extension UserDefaults {
    var dictationMode: DictationMode {
        get { DictationMode(rawValue: string(forKey: "dictationMode") ?? "") ?? .standard }
        set { set(newValue.rawValue, forKey: "dictationMode") }
    }

    var dictationLanguage: DictationLanguage {
        get { DictationLanguage(rawValue: string(forKey: "dictationLanguage") ?? "") ?? .auto }
        set { set(newValue.rawValue, forKey: "dictationLanguage") }
    }

    var silenceTimeout: SilenceTimeoutOption {
        get {
            guard object(forKey: "silenceTimeoutSeconds") != nil else { return .oneMinute }
            return SilenceTimeoutOption(rawValue: integer(forKey: "silenceTimeoutSeconds")) ?? .oneMinute
        }
        set { set(newValue.rawValue, forKey: "silenceTimeoutSeconds") }
    }

    var voiceIsolationEnabled: Bool {
        get { bool(forKey: "voiceIsolationEnabled") }
        set { set(newValue, forKey: "voiceIsolationEnabled") }
    }

    var inputDeviceUID: String? {
        get {
            guard let uid = string(forKey: "inputDeviceUID"), !uid.isEmpty else { return nil }
            return uid
        }
        set {
            if let newValue, !newValue.isEmpty {
                set(newValue, forKey: "inputDeviceUID")
            } else {
                removeObject(forKey: "inputDeviceUID")
            }
        }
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

    var dictationHistoryLimit: DictationHistoryLimit {
        get {
            guard object(forKey: "dictationHistoryLimit") != nil else { return .twentyFive }
            return DictationHistoryLimit(rawValue: integer(forKey: "dictationHistoryLimit")) ?? .twentyFive
        }
        set { set(newValue.rawValue, forKey: "dictationHistoryLimit") }
    }

    var clearHistoryOnQuit: Bool {
        get { bool(forKey: "clearHistoryOnQuit") }
        set { set(newValue, forKey: "clearHistoryOnQuit") }
    }

    private func shortcut(forKey key: String) -> KeyboardShortcut? {
        data(forKey: key).flatMap { try? JSONDecoder().decode(KeyboardShortcut.self, from: $0) }
    }

    private func setShortcut(_ shortcut: KeyboardShortcut, forKey key: String) {
        if let data = try? JSONEncoder().encode(shortcut) { set(data, forKey: key) }
    }
}
