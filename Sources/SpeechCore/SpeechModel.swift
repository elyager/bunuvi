import Foundation

package enum Engine: String, CaseIterable, Identifiable {
    case cohereTranscribe2
    case cohereTranscribe2Nano
    case parakeetUltra
    case qwen

    package var id: String { rawValue }

    package var isLegacy: Bool {
        switch self {
        case .parakeetUltra, .qwen: return true
        case .cohereTranscribe2, .cohereTranscribe2Nano: return false
        }
    }

    package var displayName: String {
        switch self {
        case .cohereTranscribe2: return "Cohere 2.0 (8-bit)"
        case .cohereTranscribe2Nano: return "Cohere 2.0 Nano (8-bit)"
        case .parakeetUltra: return "Parakeet Ultra (Legacy)"
        case .qwen: return "Qwen3-ASR 1.7B (Legacy)"
        }
    }

    package var shortDisplayName: String {
        switch self {
        case .cohereTranscribe2: return "Cohere 2.0"
        case .cohereTranscribe2Nano: return "Cohere 2.0 Nano"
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
