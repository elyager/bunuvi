import Foundation

package enum Engine: String, CaseIterable, Identifiable {
    case parakeetUltra
    case qwen

    package var id: String { rawValue }

    package var displayName: String {
        switch self {
        case .parakeetUltra: return "Parakeet Ultra"
        case .qwen: return "Qwen3-ASR 1.7B"
        }
    }
}

package enum DictationLanguage: String, CaseIterable, Identifiable {
    case auto
    case en
    case es

    package var id: String { rawValue }

    package var displayName: String {
        switch self {
        case .auto: return "Auto-detect"
        case .en: return "English"
        case .es: return "Español"
        }
    }
}
