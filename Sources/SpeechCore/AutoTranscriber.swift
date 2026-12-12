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

/// Uses Cohere 2.0 Nano for batch dictation and lazily falls back to Parakeet Ultra only if Cohere Nano is unavailable or fails.
package actor AutoTranscriber: Transcriber {
    private let nano: any Transcriber
    private let ultra: any Transcriber
    private var nanoReady = false
    private var ultraReady = false

    package init(
        nano: (any Transcriber)? = nil,
        ultra: (any Transcriber)? = nil
    ) {
        self.nano = nano ?? CohereTranscriber(variant: .nano)
        self.ultra = ultra ?? UltraTranscriber()
    }

    package func prepare() async throws {
        if nanoReady || ultraReady { return }
        if let nanoError = await tryPrepare(nano, name: "Cohere 2.0 Nano") {
            let ultraError = await tryPrepare(ultra, name: "Parakeet Ultra")
            ultraReady = (ultraError == nil)
            if !ultraReady {
                throw nanoError
            }
        } else {
            nanoReady = true
        }
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        try await transcribeAuto(samples).text
    }

    package func transcribe(_ audio: RecordedAudio, language: DictationLanguage) async throws -> String {
        try await transcribeAuto(audio).text
    }

    package func updateVocabulary(_ terms: [String]) async {
        await nano.updateVocabulary(terms)
        await ultra.updateVocabulary(terms)
    }

    package func transcribeAuto(_ samples: [Float]) async throws -> TranscriptionOutcome {
        try await transcribeAuto(RecordedAudio(samples: samples))
    }

    package func transcribeAuto(_ audio: RecordedAudio) async throws -> TranscriptionOutcome {
        guard !audio.isEmpty else {
            return TranscriptionOutcome(text: "", engine: nanoReady ? .cohereTranscribe2Nano : .parakeetUltra, detectedLanguage: .unknown)
        }
        if !nanoReady && !ultraReady { try await prepare() }

        if nanoReady {
            do {
                return try await run(nano, engine: .cohereTranscribe2Nano, audio: audio)
            } catch {
                Log.asr.error("AutoTranscriber: Cohere Nano failed, falling back to Parakeet Ultra: \(error.localizedDescription, privacy: .public)")
                if !ultraReady {
                    ultraReady = (await tryPrepare(ultra, name: "Parakeet Ultra") == nil)
                }
                guard ultraReady else { throw error }
                return try await run(ultra, engine: .parakeetUltra, audio: audio)
            }
        }
        return try await run(ultra, engine: .parakeetUltra, audio: audio)
    }

    private func run(_ model: any Transcriber, engine: Engine, audio: RecordedAudio) async throws -> TranscriptionOutcome {
        let text = try await model.transcribe(audio, language: .auto)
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
