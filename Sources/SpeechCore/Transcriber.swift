import Foundation

package protocol Transcriber: AnyObject {
    /// Loads models into memory (downloading them first if needed). Safe to call repeatedly.
    func prepare() async throws
    /// Transcribes 16kHz mono Float32 samples.
    func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String
    /// Updates custom vocabulary terms used for decoder-time biasing or rescoring.
    func updateVocabulary(_ terms: [String]) async
}

package extension Transcriber {
    func updateVocabulary(_ terms: [String]) async {}
}

package enum TranscriberError: LocalizedError {
    case modelLoadFailed(String)
    case inferenceFailed(String)

    package var errorDescription: String? {
        switch self {
        case .modelLoadFailed(let detail): return "Model load failed: \(detail)"
        case .inferenceFailed(let detail): return "Transcription failed: \(detail)"
        }
    }
}

package enum ModelStorage {
    package static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Bunuvi/models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

package func makeTranscriber(for engine: Engine) -> Transcriber {
    switch engine {
    case .cohereTranscribe2: return CohereTranscriber(variant: .standard)
    case .cohereTranscribe2Nano: return CohereTranscriber(variant: .nano)
    case .parakeetUltra: return UltraTranscriber()
    case .qwen: return QwenTranscriber()
    }
}
