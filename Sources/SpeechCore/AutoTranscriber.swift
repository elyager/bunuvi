import Foundation
import NaturalLanguage

public enum DetectedLanguage: Sendable, Equatable {
    case single(DictationLanguage)
    case mixed(DictationLanguage, DictationLanguage)
    case unknown

    public static let english: Self = .single(.en)
    public static let spanish: Self = .single(.es)

    public var shortLabel: String {
        switch self {
        case .single(let lang): lang.shortCode
        case .mixed(let first, let second): "\(first.shortCode)/\(second.shortCode)"
        case .unknown: "Auto"
        }
    }

    public var displayName: String {
        switch self {
        case .single(let lang): lang.englishName
        case .mixed(let first, let second): "Mixed \(first.shortCode)/\(second.shortCode)"
        case .unknown: "Auto"
        }
    }
}

public struct TranscriptionOutcome: Sendable, Equatable {
    public let text: String
    public let engine: Engine
    public let detectedLanguage: DetectedLanguage

    public init(text: String, engine: Engine, detectedLanguage: DetectedLanguage) {
        self.text = text; self.engine = engine; self.detectedLanguage = detectedLanguage
    }
}

/// Fast (< 1 ms) on-device language detector across all 14 supported languages using NaturalLanguage.
public enum LanguageDetector {
    private static let supportedNLLanguages: [NLLanguage] = [
        .english, .spanish, .french, .german, .italian, .portuguese,
        .dutch, .polish, .greek, .arabic, .japanese, .korean,
        .vietnamese, .simplifiedChinese, .traditionalChinese,
    ]

    private static func dictationLanguage(for nlLanguage: NLLanguage) -> DictationLanguage? {
        switch nlLanguage {
        case .english: .en
        case .spanish: .es
        case .french: .fr
        case .german: .de
        case .italian: .it
        case .portuguese: .pt
        case .dutch: .nl
        case .polish: .pl
        case .greek: .el
        case .arabic: .ar
        case .japanese: .ja
        case .korean: .ko
        case .vietnamese: .vi
        case .simplifiedChinese, .traditionalChinese: .zh
        default: nil
        }
    }

    public static func detect(in text: String) -> DetectedLanguage {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown }

        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = supportedNLLanguages

        func rankedScores(_ string: String) -> [(language: DictationLanguage, score: Double)] {
            recognizer.reset()
            recognizer.processString(string)
            var totals: [DictationLanguage: Double] = [:]
            for (nlLang, score) in recognizer.languageHypotheses(withMaximum: 4) {
                if let mapped = dictationLanguage(for: nlLang) {
                    totals[mapped, default: 0] += score
                }
            }
            return totals
                .map { (language: $0.key, score: $0.value) }
                .sorted { lhs, rhs in
                    lhs.score != rhs.score ? lhs.score > rhs.score : lhs.language.rawValue < rhs.language.rawValue
                }
        }

        var detectedOrder: [DictationLanguage] = []
        for segment in segments(from: trimmed) {
            if let top = rankedScores(segment).first, top.score >= 0.70 {
                if !detectedOrder.contains(top.language) {
                    detectedOrder.append(top.language)
                    if detectedOrder.count == 2 {
                        return .mixed(detectedOrder[0], detectedOrder[1])
                    }
                }
            }
        }

        let overall = rankedScores(trimmed)
        let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count
        if wordCount >= 4, overall.count >= 2, overall[0].score >= 0.25, overall[1].score >= 0.25 {
            return .mixed(overall[0].language, overall[1].language)
        }
        if let top = overall.first, top.score >= 0.50 {
            return .single(top.language)
        }
        return .unknown
    }

    private static func segments(from text: String) -> [String] {
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: ".!?;:\n,。！？；："))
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
public actor AutoTranscriber: Transcriber {
    private let nano: any Transcriber
    private let ultra: any Transcriber
    private var nanoReady = false
    private var ultraReady = false

    public var activeEngine: Engine? {
        if nanoReady { return .cohereTranscribe2Nano }
        if ultraReady { return .parakeetUltra }
        return nil
    }

    public init(
        nano: (any Transcriber)? = nil,
        ultra: (any Transcriber)? = nil
    ) {
        self.nano = nano ?? CohereTranscriber(variant: .nano)
        self.ultra = ultra ?? UltraTranscriber()
    }

    public func prepare() async throws {
        if nanoReady || ultraReady { return }
        #if os(macOS)
        if let nanoError = await tryPrepare(nano, name: "Cohere 2.0 Nano") {
            let ultraError = await tryPrepare(ultra, name: "Parakeet Ultra")
            ultraReady = (ultraError == nil)
            if !ultraReady {
                throw nanoError
            }
        } else {
            nanoReady = true
        }
        #else
        if let ultraError = await tryPrepare(ultra, name: "Parakeet Ultra") {
            throw ultraError
        }
        ultraReady = true
        #endif
    }

    public func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        try await transcribeAuto(samples, language: language).text
    }

    public func transcribe(_ audio: RecordedAudio, language: DictationLanguage) async throws -> String {
        try await transcribeAuto(audio, language: language).text
    }

    public func updateVocabulary(_ terms: [String]) async {
        await nano.updateVocabulary(terms)
        await ultra.updateVocabulary(terms)
    }

    public func transcribeAuto(_ samples: [Float], language: DictationLanguage = .auto) async throws -> TranscriptionOutcome {
        try await transcribeAuto(RecordedAudio(samples: samples), language: language)
    }

    public func transcribeAuto(_ audio: RecordedAudio, language: DictationLanguage = .auto) async throws -> TranscriptionOutcome {
        guard !audio.isEmpty else {
            return TranscriptionOutcome(text: "", engine: nanoReady ? .cohereTranscribe2Nano : .parakeetUltra, detectedLanguage: .unknown)
        }
        if !nanoReady && !ultraReady { try await prepare() }

        if nanoReady {
            do {
                return try await run(nano, engine: .cohereTranscribe2Nano, audio: audio, language: language)
            } catch {
                Log.asr.error("AutoTranscriber: Cohere Nano failed, falling back to Parakeet Ultra: \(error.localizedDescription, privacy: .public)")
                if !ultraReady {
                    ultraReady = (await tryPrepare(ultra, name: "Parakeet Ultra") == nil)
                }
                guard ultraReady else { throw error }
                return try await run(ultra, engine: .parakeetUltra, audio: audio, language: language)
            }
        }
        return try await run(ultra, engine: .parakeetUltra, audio: audio, language: language)
    }

    private func run(_ model: any Transcriber, engine: Engine, audio: RecordedAudio, language: DictationLanguage) async throws -> TranscriptionOutcome {
        let text = try await model.transcribe(audio, language: language)
        let detected = LanguageDetector.detect(in: text)
        let resolved: DetectedLanguage = (detected == .unknown && language != .auto && !text.isEmpty)
            ? .single(language)
            : detected
        return TranscriptionOutcome(text: text, engine: engine, detectedLanguage: resolved)
    }

    private func tryPrepare(_ model: any Transcriber, name: String) async -> Error? {
        do { try await model.prepare(); return nil }
        catch {
            Log.asr.error("AutoTranscriber: \(name, privacy: .public) unavailable: \(error.localizedDescription, privacy: .public)")
            return error
        }
    }
}
