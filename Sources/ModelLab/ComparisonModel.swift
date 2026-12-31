import SpeechCore
import Foundation

/// Lab choices are independent of the production dictation model preference.
enum ComparisonModel: String, CaseIterable, Identifiable {
    case cohereTranscribe2, cohereTranscribe2Nano
    case parakeetUltra, qwen, phonon25, tinyASR
    case streamCohereNano, streamAppleEnglish, streamAppleSpanish, streamNemotron

    var id: String { rawValue }
    var isStreaming: Bool {
        switch self {
        case .streamCohereNano, .streamAppleEnglish, .streamAppleSpanish, .streamNemotron: return true
        default: return false
        }
    }
    var isLegacy: Bool {
        if let batch = Engine(rawValue: rawValue) { return batch.isLegacy }
        return self == .phonon25
    }
    var displayName: String {
        if let batch = Engine(rawValue: rawValue) { return batch.displayName }
        switch self {
        case .phonon25: return "Phonon-2.5 (Legacy)"
        case .tinyASR: return "TinyASR (INT4 Zipformer)"
        case .streamCohereNano: return "Cohere 2.0 Nano · Live"
        case .streamAppleEnglish: return "Apple Speech · Live English"
        case .streamAppleSpanish: return "Apple Speech · Live Español"
        case .streamNemotron: return "Nemotron 3.5 · Live"
        default: return rawValue
        }
    }
    var detail: String {
        switch self {
        case .phonon25: return "Legacy · automatic / mixed language · ignores the batch language hint · run make setup-phonon once."
        case .tinyASR: return "35 MB INT4 Zipformer (en/es/it/pt) · CPU-only · tinylid auto language · run make setup-tinyasr once."
        case .cohereTranscribe2: return "2B multilingual MLX model · supports auto + 14 language hints · run make setup-mlx-audio once."
        case .cohereTranscribe2Nano: return "450M multilingual MLX model · supports auto + 14 language hints · run make setup-mlx-audio once."
        case .streamCohereNano: return "Rolling-prefix live streaming · supports auto + 14 language hints · run make setup-mlx-audio once."
        case .streamAppleEnglish: return "Fixed English locale · macOS 26+ · Apple-managed speech assets."
        case .streamAppleSpanish: return "Fixed Mexican Spanish locale · macOS 26+ · Apple-managed speech assets."
        case .streamNemotron: return "Automatic / mixed language · same adapter as Bunuvi’s mixed-language live dictation."
        default: return "Legacy · uses the selected language hint."
        }
    }
    var available: Bool {
        if self == .streamAppleEnglish || self == .streamAppleSpanish {
            if #available(macOS 26, *) { return true }
            return false
        }
        return true
    }

    func makeStreamingEngine(language: DictationLanguage = .auto) throws -> any StreamingTranscriber {
        switch self {
        case .streamCohereNano: return CohereStreamingTranscriber(language: language)
        case .streamNemotron: return NemotronStreamingTranscriber(language: language)
        case .streamAppleEnglish, .streamAppleSpanish:
            guard #available(macOS 26, *) else {
                throw TranscriberError.modelLoadFailed("Apple live speech requires macOS 26 or newer")
            }
            return AppleStreamingTranscriber(language: self == .streamAppleSpanish ? "es" : "en")
        default: throw TranscriberError.modelLoadFailed("This model does not provide streaming transcription")
        }
    }
}

struct StreamingPartial: Codable, Equatable, Sendable, Identifiable {
    var id: Double { seconds }
    let seconds: Double
    let text: String
}

struct StreamingMetrics: Codable, Equatable, Sendable {
    let firstPartialSeconds: Double?
    let updatesDuringAudio: Int
    let finalDelaySeconds: Double
    let flushSeconds: Double
    let maxBacklogSeconds: Double
    let sessionPrepareSeconds: Double
    let partials: [StreamingPartial]
}
