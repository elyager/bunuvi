import SpeechCore
import Foundation

/// Lab choices are independent of the production dictation model preference.
enum ComparisonModel: String, CaseIterable, Identifiable {
    case parakeetUltra, qwen, phonon25
    case streamAppleEnglish, streamAppleSpanish, streamNemotron

    var id: String { rawValue }
    var isStreaming: Bool {
        switch self {
        case .streamAppleEnglish, .streamAppleSpanish, .streamNemotron: return true
        default: return false
        }
    }
    var displayName: String {
        if let batch = Engine(rawValue: rawValue) { return batch.displayName }
        switch self {
        case .phonon25: return "Phonon-2.5"
        case .streamAppleEnglish: return "Apple Speech · Live English"
        case .streamAppleSpanish: return "Apple Speech · Live Español"
        case .streamNemotron: return "Nemotron 3.5 · Live"
        default: return rawValue
        }
    }
    var detail: String {
        switch self {
        case .phonon25: return "Automatic / mixed language · ignores the batch language hint · run make setup-phonon once."
        case .streamAppleEnglish: return "Fixed English locale · macOS 26+ · Apple-managed speech assets."
        case .streamAppleSpanish: return "Fixed Mexican Spanish locale · macOS 26+ · Apple-managed speech assets."
        case .streamNemotron: return "Automatic / mixed language · same adapter as Bunuvi’s mixed-language live dictation."
        default: return "Uses the selected language hint."
        }
    }
    var available: Bool {
        if self == .streamAppleEnglish || self == .streamAppleSpanish {
            if #available(macOS 26, *) { return true }
            return false
        }
        return true
    }

    func makeStreamingEngine() throws -> any StreamingTranscriber {
        switch self {
        case .streamNemotron: return NemotronStreamingTranscriber()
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
