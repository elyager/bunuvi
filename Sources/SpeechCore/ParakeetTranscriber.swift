import Foundation
import FluidAudio
import CoreML

/// Core ML decoder for the pinned Parakeet Ultra components.
/// Supports 25 languages including English and Spanish with automatic
/// language detection; the `language` setting is passed as a decoding hint.
package final class ParakeetTranscriber: Transcriber {
    private var manager: AsrManager?
    private let modelDirectory: URL
    private let rescorerLock = NSLock()
    private var vocabularyTerms: [String] = []
    private var rescorer = ConfidenceVocabularyRescorer(terms: [])

    package init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    package func updateVocabulary(_ terms: [String]) async {
        rescorerLock.lock()
        defer { rescorerLock.unlock() }
        guard terms != vocabularyTerms else { return }
        vocabularyTerms = terms
        rescorer = ConfidenceVocabularyRescorer(terms: terms)
    }

    private func currentRescorer() -> ConfidenceVocabularyRescorer {
        rescorerLock.lock()
        defer { rescorerLock.unlock() }
        return rescorer
    }

    package func prepare() async throws {
        guard manager == nil else { return }
        let configuration = AsrModels.defaultConfiguration()
        func load(_ name: String, computeUnits: MLComputeUnits? = nil) throws -> MLModel {
            let config = AsrModels.defaultConfiguration()
            if let computeUnits { config.computeUnits = computeUnits }
            return try MLModel(contentsOf: modelDirectory.appendingPathComponent(name), configuration: config)
        }
        let data = try Data(contentsOf: modelDirectory.appendingPathComponent("parakeet_v3_vocab.json"))
        let tokens = try JSONDecoder().decode([String: String].self, from: data)
        var vocabulary: [Int: String] = [:]
        for (key, token) in tokens {
            guard let index = Int(key) else {
                throw TranscriberError.modelLoadFailed("Invalid local Parakeet vocabulary token: \(key)")
            }
            vocabulary[index] = token
        }
        guard !vocabulary.isEmpty else {
            throw TranscriberError.modelLoadFailed("Empty local Parakeet vocabulary")
        }
        let models = try AsrModels(
            encoder: load("Encoder.mlmodelc"),
            preprocessor: load("Preprocessor.mlmodelc", computeUnits: .cpuOnly),
            decoder: load("Decoder.mlmodelc"),
            joint: load("JointDecisionv3.mlmodelc"),
            configuration: configuration, vocabulary: vocabulary, version: .v3)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let manager else { throw TranscriberError.modelLoadFailed("Parakeet not prepared") }
        var decoderState = try TdtDecoderState()
        // `Language` here is FluidAudio's script-hint enum, not ours.
        let hint: Language? = switch language {
        case .auto: nil
        case .en: .english
        case .es: .spanish
        }
        let result = try await manager.transcribe(samples, decoderState: &decoderState, language: hint)
        let rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeRescorer = currentRescorer()
        guard !activeRescorer.isEmpty else { return rawText }
        return activeRescorer.rescore(text: rawText, tokenTimings: result.tokenTimings)
    }
}
