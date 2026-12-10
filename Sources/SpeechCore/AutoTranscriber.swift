import Foundation
import NaturalLanguage

package enum DetectedLanguage: String, Sendable, Equatable {
    case english
    case spanish
    case mixed
    case unknown

    package var shortLabel: String {
        switch self {
        case .english: return "EN"
        case .spanish: return "ES"
        case .mixed: return "ES/EN"
        case .unknown: return "Auto"
        }
    }

    package var displayName: String {
        switch self {
        case .english: return "English"
        case .spanish: return "Spanish"
        case .mixed: return "Mixed ES/EN"
        case .unknown: return "Auto"
        }
    }
}

package struct TranscriptionOutcome: Sendable, Equatable {
    package let text: String
    package let engine: Engine
    package let detectedLanguage: DetectedLanguage

    package init(text: String, engine: Engine, detectedLanguage: DetectedLanguage) {
        self.text = text
        self.engine = engine
        self.detectedLanguage = detectedLanguage
    }
}

/// Fast (< 1 ms) on-device English / Spanish / Mixed ES-EN detector using NaturalLanguage.
package enum LanguageDetector {
    package static func detect(in text: String) -> DetectedLanguage {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown }

        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .spanish]

        var englishSegments = 0
        var spanishSegments = 0

        for segment in segments(from: trimmed) {
            recognizer.reset()
            recognizer.processString(segment)
            let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
            let en = hypotheses[.english] ?? 0
            let es = hypotheses[.spanish] ?? 0
            if en >= 0.70 {
                englishSegments += 1
            } else if es >= 0.70 {
                spanishSegments += 1
            }
        }

        if englishSegments > 0 && spanishSegments > 0 {
            return .mixed
        }

        recognizer.reset()
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        let en = hypotheses[.english] ?? 0
        let es = hypotheses[.spanish] ?? 0
        let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count

        if wordCount >= 4 && en >= 0.25 && es >= 0.25 {
            return .mixed
        }
        if es > en && es >= 0.50 {
            return .spanish
        }
        if en >= 0.50 {
            return .english
        }
        return .unknown
    }

    private static func segments(from text: String) -> [String] {
        let separators = CharacterSet(charactersIn: ".!?;:\n,")
        let clauses = text
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var result: [String] = []
        for clause in clauses {
            let words = clause.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.count <= 7 {
                if words.count >= 2 || clause.count >= 8 {
                    result.append(clause)
                }
            } else {
                var index = 0
                while index < words.count {
                    let end = min(index + 5, words.count)
                    let chunk = words[index..<end]
                    if chunk.count >= 2 {
                        result.append(chunk.joined(separator: " "))
                    }
                    index += 5
                }
            }
        }
        return result
    }
}

/// Automatically routes batch dictation between Cohere 2.0 Nano (8-bit) and Parakeet Ultra.
/// - Short & medium clips (< 45s): Cohere 2.0 Nano (fast, 0% ES WER, 4/5 tech terms, strong mixed ES/EN).
/// - Long clips (>= 45s): Parakeet Ultra first (low memory, ~284 ms/60s for English);
///   if Spanish or mixed ES/EN is detected (< 1 ms), escalates to Cohere 2.0 Nano.
/// - Graceful fallback: if either model fails to load or transcribe, falls back to the other.
package actor AutoTranscriber: Transcriber {
    package static let defaultLongClipThresholdSeconds = 45.0

    private let nano: any Transcriber
    private let ultra: any Transcriber
    private let longClipThresholdSeconds: Double
    private let sampleRate: Double
    private var nanoReady = false
    private var ultraReady = false

    package init(
        nano: (any Transcriber)? = nil,
        ultra: (any Transcriber)? = nil,
        longClipThresholdSeconds: Double = defaultLongClipThresholdSeconds,
        sampleRate: Double = AudioRecorder.sampleRate
    ) {
        self.nano = nano ?? CohereTranscriber(variant: .nano)
        self.ultra = ultra ?? UltraTranscriber()
        self.longClipThresholdSeconds = longClipThresholdSeconds
        self.sampleRate = sampleRate
    }

    package func prepare() async throws {
        if nanoReady && ultraReady { return }

        let needNano = !nanoReady
        let needUltra = !ultraReady
        let nanoModel = nano
        let ultraModel = ultra

        async let nanoError: Error? = {
            guard needNano else { return nil }
            do {
                try await nanoModel.prepare()
                return nil
            } catch {
                return error
            }
        }()

        async let ultraError: Error? = {
            guard needUltra else { return nil }
            do {
                try await ultraModel.prepare()
                return nil
            } catch {
                return error
            }
        }()

        let (nErr, uErr) = await (nanoError, ultraError)
        if needNano { nanoReady = (nErr == nil) }
        if needUltra { ultraReady = (uErr == nil) }

        if let nErr {
            Log.asr.error("AutoTranscriber: Cohere 2.0 Nano unavailable: \(nErr.localizedDescription, privacy: .public)")
        }
        if let uErr {
            Log.asr.error("AutoTranscriber: Parakeet Ultra unavailable: \(uErr.localizedDescription, privacy: .public)")
        }

        if !nanoReady && !ultraReady {
            if let nErr { throw nErr }
            if let uErr { throw uErr }
            throw TranscriberError.modelLoadFailed("No dictation model could be loaded.")
        }
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        try await transcribeAuto(samples).text
    }

    package func updateVocabulary(_ terms: [String]) async {
        await nano.updateVocabulary(terms)
        await ultra.updateVocabulary(terms)
    }

    package func transcribeAuto(_ samples: [Float]) async throws -> TranscriptionOutcome {
        guard !samples.isEmpty else {
            return TranscriptionOutcome(text: "", engine: nanoReady ? .cohereTranscribe2Nano : .parakeetUltra, detectedLanguage: .unknown)
        }
        if !nanoReady && !ultraReady {
            try await prepare()
        }

        let durationSeconds = Double(samples.count) / sampleRate
        if durationSeconds >= longClipThresholdSeconds {
            return try await transcribeLongClip(samples)
        } else {
            return try await transcribeShortOrMediumClip(samples)
        }
    }

    private func transcribeShortOrMediumClip(_ samples: [Float]) async throws -> TranscriptionOutcome {
        if nanoReady {
            do {
                let text = try await nano.transcribe(samples, language: .auto)
                let detected = LanguageDetector.detect(in: text)
                return TranscriptionOutcome(text: text, engine: .cohereTranscribe2Nano, detectedLanguage: detected)
            } catch {
                Log.asr.error("AutoTranscriber: Cohere Nano failed, falling back to Parakeet Ultra: \(error.localizedDescription, privacy: .public)")
                if ultraReady {
                    let text = try await ultra.transcribe(samples, language: .auto)
                    let detected = LanguageDetector.detect(in: text)
                    return TranscriptionOutcome(text: text, engine: .parakeetUltra, detectedLanguage: detected)
                }
                throw error
            }
        }
        let text = try await ultra.transcribe(samples, language: .auto)
        let detected = LanguageDetector.detect(in: text)
        return TranscriptionOutcome(text: text, engine: .parakeetUltra, detectedLanguage: detected)
    }

    private func transcribeLongClip(_ samples: [Float]) async throws -> TranscriptionOutcome {
        if ultraReady {
            do {
                let ultraText = try await ultra.transcribe(samples, language: .auto)
                let detected = LanguageDetector.detect(in: ultraText)
                if (detected == .spanish || detected == .mixed), nanoReady {
                    do {
                        let nanoText = try await nano.transcribe(samples, language: .auto)
                        if !nanoText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let nanoDetected = LanguageDetector.detect(in: nanoText)
                            return TranscriptionOutcome(
                                text: nanoText,
                                engine: .cohereTranscribe2Nano,
                                detectedLanguage: nanoDetected == .unknown ? detected : nanoDetected
                            )
                        }
                    } catch {
                        Log.asr.error("AutoTranscriber: Cohere Nano escalation failed, keeping Parakeet Ultra transcript: \(error.localizedDescription, privacy: .public)")
                    }
                }
                return TranscriptionOutcome(text: ultraText, engine: .parakeetUltra, detectedLanguage: detected)
            } catch {
                Log.asr.error("AutoTranscriber: Parakeet Ultra failed on long clip, falling back to Cohere Nano: \(error.localizedDescription, privacy: .public)")
                if nanoReady {
                    let text = try await nano.transcribe(samples, language: .auto)
                    let detected = LanguageDetector.detect(in: text)
                    return TranscriptionOutcome(text: text, engine: .cohereTranscribe2Nano, detectedLanguage: detected)
                }
                throw error
            }
        }
        let text = try await nano.transcribe(samples, language: .auto)
        let detected = LanguageDetector.detect(in: text)
        return TranscriptionOutcome(text: text, engine: .cohereTranscribe2Nano, detectedLanguage: detected)
    }
}
