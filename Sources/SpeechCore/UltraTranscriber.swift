import Foundation

/// The pinned Core ML model used for default batch dictation.
package actor UltraTranscriber: Transcriber {
    package init() {}
    package static let revision = "95eaa59a39d4394f047a4dc5cce480388a60d1b6"
    package static var modelDirectory: URL {
        ModelStorage.directory.appendingPathComponent("parakeet-ultra-\(revision)", isDirectory: true)
    }
    private var transcriber: ParakeetTranscriber?
    private var vocabulary: [String] = []

    package func prepare() async throws {
        guard transcriber == nil else { return }
        let directory = Self.modelDirectory
        let components = ["Encoder", "Decoder", "JointDecisionv3", "Preprocessor"]
        let files = components.flatMap { component in
            ["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"]
                .map { "\(component).mlmodelc/\($0)" }
        } + ["Preprocessor.mlmodelc/metadata.json", "parakeet_v3_vocab.json"]
        do {
            for file in files {
                let destination = directory.appendingPathComponent(file)
                guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
                let url = URL(string:
                    "https://huggingface.co/FluidInference/parakeet-ultra-coreml/resolve/\(Self.revision)/\(file)")!
                let (temporary, response) = try await URLSession.shared.download(from: url)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw TranscriberError.modelLoadFailed("Ultra download failed: \(file). Try again.")
                }
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Actor reentrancy permits another preparation to finish while downloading.
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }
            }
            guard transcriber == nil else { return }
            let model = ParakeetTranscriber(modelDirectory: directory)
            try await model.prepare()
            if !vocabulary.isEmpty {
                await model.updateVocabulary(vocabulary)
            }
            transcriber = model
        } catch let error as TranscriberError {
            throw error
        } catch {
            throw TranscriberError.modelLoadFailed(error.localizedDescription)
        }
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let transcriber else {
            throw TranscriberError.modelLoadFailed("Ultra not prepared")
        }
        return try await transcriber.transcribe(samples, language: language)
    }

    package func updateVocabulary(_ terms: [String]) async {
        vocabulary = terms
        if let transcriber {
            await transcriber.updateVocabulary(terms)
        }
    }
}
