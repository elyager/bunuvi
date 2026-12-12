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

package enum DictationLanguage: String, CaseIterable, Identifiable, Sendable {
    case auto
    case en, es, fr, de, it, pt, nl, pl, el
    case ar, ja, ko, vi, zh

    package static let supportedLanguages: [DictationLanguage] = allCases.filter { $0 != .auto }

    package var id: String { rawValue }

    package var shortCode: String {
        self == .auto ? "Auto" : rawValue.uppercased()
    }

    package var englishName: String {
        switch self {
        case .auto: "Auto-detect"
        case .en: "English"
        case .es: "Spanish"
        case .fr: "French"
        case .de: "German"
        case .it: "Italian"
        case .pt: "Portuguese"
        case .nl: "Dutch"
        case .pl: "Polish"
        case .el: "Greek"
        case .ar: "Arabic"
        case .ja: "Japanese"
        case .ko: "Korean"
        case .vi: "Vietnamese"
        case .zh: "Chinese"
        }
    }

    package var displayName: String {
        switch self {
        case .auto: "Auto-detect"
        case .en: "English"
        case .es: "Spanish (Español)"
        case .fr: "French (Français)"
        case .de: "German (Deutsch)"
        case .it: "Italian (Italiano)"
        case .pt: "Portuguese (Português)"
        case .nl: "Dutch (Nederlands)"
        case .pl: "Polish (Polski)"
        case .el: "Greek (Ελληνικά)"
        case .ar: "Arabic (العربية)"
        case .ja: "Japanese (日本語)"
        case .ko: "Korean (한국어)"
        case .vi: "Vietnamese (Tiếng Việt)"
        case .zh: "Chinese (中文)"
        }
    }

    /// Parakeet Ultra (v3) covers 25 European languages including these 9 of Cohere's 14.
    package var supportedByParakeetFallback: Bool {
        switch self {
        case .ar, .ja, .ko, .vi, .zh: false
        default: true
        }
    }

    /// Nemotron 3.5's prompt dictionary uses locale keys for ja/zh/vi and 2-letter codes for the rest.
    package var nemotronPromptCode: String {
        switch self {
        case .ja: "ja-JP"
        case .zh: "zh-CN"
        case .vi: "vi-VN"
        default: rawValue
        }
    }
}
