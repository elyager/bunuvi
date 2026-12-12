import Foundation

package protocol Transcriber: AnyObject {
    func prepare() async throws
    func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String
    func transcribe(_ audio: RecordedAudio, language: DictationLanguage) async throws -> String
    func updateVocabulary(_ terms: [String]) async
}

package extension Transcriber {
    func updateVocabulary(_ terms: [String]) async {}

    func transcribe(_ audio: RecordedAudio, language: DictationLanguage) async throws -> String {
        guard !audio.isEmpty else { return "" }
        return try await transcribe(try audio.loadSamples(), language: language)
    }
}

package enum TranscriberError: LocalizedError {
    case modelLoadFailed(String)
    case inferenceFailed(String)

    package var errorDescription: String? {
        switch self {
        case .modelLoadFailed(let detail): "Dictation setup failed: \(detail)"
        case .inferenceFailed(let detail): "Transcription failed: \(detail)"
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
    case .cohereTranscribe2: CohereTranscriber(variant: .standard)
    case .cohereTranscribe2Nano: CohereTranscriber(variant: .nano)
    case .parakeetUltra: UltraTranscriber()
    case .qwen: QwenTranscriber()
    }
}
