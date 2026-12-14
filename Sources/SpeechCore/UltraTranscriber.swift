import Foundation

/// Pinned Core ML Parakeet Ultra model used for long-clip and fallback batch dictation.
package actor UltraTranscriber: Transcriber {
    package static let revision = "95eaa59a39d4394f047a4dc5cce480388a60d1b6"
    package static var modelDirectory: URL {
        ModelStorage.directory.appendingPathComponent("parakeet-ultra-\(revision)", isDirectory: true)
    }

    private var transcriber: ParakeetTranscriber?
    private var vocabulary: [String] = []
    package init() {}

    package func prepare() async throws {
        guard transcriber == nil else { return }
        let directory = Self.modelDirectory
        let files = ["Encoder", "Decoder", "JointDecisionv3", "Preprocessor"].flatMap { component in
            ["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"]
                .map { "\(component).mlmodelc/\($0)" }
        } + ["Preprocessor.mlmodelc/metadata.json", "parakeet_v3_vocab.json"]
        do {
            for file in files {
                let dest = directory.appendingPathComponent(file)
                guard !FileManager.default.fileExists(atPath: dest.path) else { continue }
                let url = URL(string: "https://huggingface.co/FluidInference/parakeet-ultra-coreml/resolve/\(Self.revision)/\(file)")!
                let (tmp, response) = try await URLSession.shared.download(from: url)
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw TranscriberError.modelLoadFailed("Download failed: \(file). Try again.")
                }
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.moveItem(at: tmp, to: dest)
                }
            }
            guard transcriber == nil else { return }
            let model = ParakeetTranscriber(modelDirectory: directory)
            try await model.prepare()
            if !vocabulary.isEmpty { await model.updateVocabulary(vocabulary) }
            transcriber = model
        } catch let error as TranscriberError {
            throw error
        } catch {
            throw TranscriberError.modelLoadFailed(error.localizedDescription)
        }
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let transcriber else { throw TranscriberError.modelLoadFailed("Speech recognition is not ready") }
        return try await transcriber.transcribe(samples, language: language)
    }

    package func updateVocabulary(_ terms: [String]) async {
        vocabulary = terms
        await transcriber?.updateVocabulary(terms)
    }
}
