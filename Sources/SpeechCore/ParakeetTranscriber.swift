import CoreML
import FluidAudio
import Foundation

/// Core ML decoder for the pinned Parakeet Ultra components.
package final class ParakeetTranscriber: Transcriber {
    private var manager: AsrManager?
    private let modelDirectory: URL
    private let rescorerLock = NSLock()
    private var vocabularyTerms: [String] = []
    private var rescorer = ConfidenceVocabularyRescorer(terms: [])

    package init(modelDirectory: URL) { self.modelDirectory = modelDirectory }

    package func updateVocabulary(_ terms: [String]) async {
        rescorerLock.withLock {
            guard terms != vocabularyTerms else { return }
            vocabularyTerms = terms
            rescorer = ConfidenceVocabularyRescorer(terms: terms)
        }
    }

    package func prepare() async throws {
        guard manager == nil else { return }
        func load(_ name: String, computeUnits: MLComputeUnits? = nil) throws -> MLModel {
            let config = AsrModels.defaultConfiguration()
            if let computeUnits { config.computeUnits = computeUnits }
            return try MLModel(contentsOf: modelDirectory.appendingPathComponent(name), configuration: config)
        }
        let tokens = try JSONDecoder().decode(
            [String: String].self,
            from: Data(contentsOf: modelDirectory.appendingPathComponent("parakeet_v3_vocab.json"))
        )
        let vocabulary = try Dictionary(uniqueKeysWithValues: tokens.map { key, token -> (Int, String) in
            guard let index = Int(key) else {
                throw TranscriberError.modelLoadFailed("Invalid local vocabulary token: \(key)")
            }
            return (index, token)
        })
        guard !vocabulary.isEmpty else {
            throw TranscriberError.modelLoadFailed("Empty local vocabulary")
        }
        let models = try AsrModels(
            encoder: load("Encoder.mlmodelc"),
            preprocessor: load("Preprocessor.mlmodelc", computeUnits: .cpuOnly),
            decoder: load("Decoder.mlmodelc"),
            joint: load("JointDecisionv3.mlmodelc"),
            configuration: AsrModels.defaultConfiguration(),
            vocabulary: vocabulary,
            version: .v3
        )
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let manager else { throw TranscriberError.modelLoadFailed("Speech recognition is not ready") }
        var decoderState = try TdtDecoderState()
        let hint: Language? = switch language {
        case .en: .english
        case .es: .spanish
        case .fr: .french
        case .de: .german
        case .it: .italian
        case .pt: .portuguese
        case .nl: .dutch
        case .pl: .polish
        case .el: .greek
        case .auto, .ar, .ja, .ko, .vi, .zh: nil
        }
        let result = try await manager.transcribe(samples, decoderState: &decoderState, language: hint)
        let rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeRescorer = rescorerLock.withLock { rescorer }
        return activeRescorer.isEmpty ? rawText : activeRescorer.rescore(text: rawText, tokenTimings: result.tokenTimings)
    }
}
