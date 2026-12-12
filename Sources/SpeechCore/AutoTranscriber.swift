import Foundation
import NaturalLanguage

package enum DetectedLanguage: String, Sendable, Equatable {
    case english, spanish, mixed, unknown

    package var shortLabel: String {
        switch self {
        case .english: "EN"
        case .spanish: "ES"
        case .mixed: "ES/EN"
        case .unknown: "Auto"
        }
    }

    package var displayName: String {
        switch self {
        case .english: "English"
        case .spanish: "Spanish"
        case .mixed: "Mixed ES/EN"
        case .unknown: "Auto"
        }
    }
}

package struct TranscriptionOutcome: Sendable, Equatable {
    package let text: String
    package let engine: Engine
    package let detectedLanguage: DetectedLanguage

    package init(text: String, engine: Engine, detectedLanguage: DetectedLanguage) {
        self.text = text; self.engine = engine; self.detectedLanguage = detectedLanguage
    }
}

/// Fast (< 1 ms) on-device English / Spanish / Mixed ES-EN detector using NaturalLanguage.
package enum LanguageDetector {
    package static func detect(in text: String) -> DetectedLanguage {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown }

        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .spanish]

        func scores(_ string: String) -> (en: Double, es: Double) {
            recognizer.reset()
            recognizer.processString(string)
            let h = recognizer.languageHypotheses(withMaximum: 2)
            return (h[.english] ?? 0, h[.spanish] ?? 0)
        }

        var hasEnglish = false, hasSpanish = false
        for segment in segments(from: trimmed) {
            let (en, es) = scores(segment)
            if en >= 0.70 { hasEnglish = true } else if es >= 0.70 { hasSpanish = true }
            if hasEnglish && hasSpanish { return .mixed }
        }

        let (en, es) = scores(trimmed)
        let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count
        if wordCount >= 4 && en >= 0.25 && es >= 0.25 { return .mixed }
        if es > en && es >= 0.50 { return .spanish }
        if en >= 0.50 { return .english }
        return .unknown
    }

    private static func segments(from text: String) -> [String] {
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: ".!?;:\n,"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return clauses.flatMap { clause -> [String] in
            let words = clause.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.count <= 7 {
                return (words.count >= 2 || clause.count >= 8) ? [clause] : []
            }
            return stride(from: 0, to: words.count, by: 5).compactMap { start in
                let chunk = words[start..<min(start + 5, words.count)]
                return chunk.count >= 2 ? chunk.joined(separator: " ") : nil
            }
        }
    }
}

/// Routes batch dictation between Cohere 2.0 Nano (< 45s or Spanish/mixed) and Parakeet Ultra (>= 45s English).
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
        let needNano = !nanoReady, needUltra = !ultraReady
        async let nErr = needNano ? tryPrepare(nano, name: "Cohere 2.0 Nano") : nil
        async let uErr = needUltra ? tryPrepare(ultra, name: "Parakeet Ultra") : nil
        let (nanoError, ultraError) = await (nErr, uErr)
        if needNano { nanoReady = (nanoError == nil) }
        if needUltra { ultraReady = (ultraError == nil) }
        if !nanoReady && !ultraReady {
            throw nanoError ?? ultraError ?? TranscriberError.modelLoadFailed("No dictation model could be loaded.")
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
        if !nanoReady && !ultraReady { try await prepare() }

        let isLong = Double(samples.count) / sampleRate >= longClipThresholdSeconds
        return isLong ? try await transcribeLong(samples) : try await transcribeShort(samples)
    }

    private func transcribeShort(_ samples: [Float]) async throws -> TranscriptionOutcome {
        guard nanoReady else { return try await run(ultra, engine: .parakeetUltra, samples: samples) }
        do {
            return try await run(nano, engine: .cohereTranscribe2Nano, samples: samples)
        } catch {
            Log.asr.error("AutoTranscriber: Cohere Nano failed, falling back to Parakeet Ultra: \(error.localizedDescription, privacy: .public)")
            guard ultraReady else { throw error }
            return try await run(ultra, engine: .parakeetUltra, samples: samples)
        }
    }

    private func transcribeLong(_ samples: [Float]) async throws -> TranscriptionOutcome {
        guard ultraReady else { return try await run(nano, engine: .cohereTranscribe2Nano, samples: samples) }
        do {
            let outcome = try await run(ultra, engine: .parakeetUltra, samples: samples)
            guard (outcome.detectedLanguage == .spanish || outcome.detectedLanguage == .mixed), nanoReady else {
                return outcome
            }
            do {
                let escalated = try await run(nano, engine: .cohereTranscribe2Nano, samples: samples)
                if !escalated.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return TranscriptionOutcome(
                        text: escalated.text,
                        engine: .cohereTranscribe2Nano,
                        detectedLanguage: escalated.detectedLanguage == .unknown ? outcome.detectedLanguage : escalated.detectedLanguage
                    )
                }
            } catch {
                Log.asr.error("AutoTranscriber: Cohere Nano escalation failed, keeping Parakeet Ultra transcript: \(error.localizedDescription, privacy: .public)")
            }
            return outcome
        } catch {
            Log.asr.error("AutoTranscriber: Parakeet Ultra failed on long clip, falling back to Cohere Nano: \(error.localizedDescription, privacy: .public)")
            guard nanoReady else { throw error }
            return try await run(nano, engine: .cohereTranscribe2Nano, samples: samples)
        }
    }

    private func run(_ model: any Transcriber, engine: Engine, samples: [Float]) async throws -> TranscriptionOutcome {
        let text = try await model.transcribe(samples, language: .auto)
        return TranscriptionOutcome(text: text, engine: engine, detectedLanguage: LanguageDetector.detect(in: text))
    }

    private func tryPrepare(_ model: any Transcriber, name: String) async -> Error? {
        do { try await model.prepare(); return nil }
        catch {
            Log.asr.error("AutoTranscriber: \(name, privacy: .public) unavailable: \(error.localizedDescription, privacy: .public)")
            return error
        }
    }
}
