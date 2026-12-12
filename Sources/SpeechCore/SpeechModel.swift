import Foundation

package enum Engine: String, CaseIterable, Identifiable {
    case cohereTranscribe2
    case cohereTranscribe2Nano
    case parakeetUltra
    case qwen

    package var id: String { rawValue }
    package var isLegacy: Bool { self == .parakeetUltra || self == .qwen }

    package var displayName: String {
        switch self {
        case .cohereTranscribe2: "Cohere 2.0 (8-bit)"
        case .cohereTranscribe2Nano: "Cohere 2.0 Nano (8-bit)"
        case .parakeetUltra: "Parakeet Ultra (Legacy)"
        case .qwen: "Qwen3-ASR 1.7B (Legacy)"
        }
    }

    package var shortDisplayName: String {
        switch self {
        case .cohereTranscribe2: "Cohere 2.0"
        case .cohereTranscribe2Nano: "Cohere 2.0 Nano"
        case .parakeetUltra: "Parakeet Ultra"
        case .qwen: "Qwen3-ASR 1.7B"
        }
    }
}

package enum DictationLanguage: String, CaseIterable, Identifiable {
    case auto, en, es

    package var id: String { rawValue }

    package var displayName: String {
        switch self {
        case .auto: "Auto-detect"
        case .en: "English"
        case .es: "Español"
        }
    }
}
