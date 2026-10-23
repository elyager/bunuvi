import SpeechCore
import Foundation

/// Benchmark-only simulated streaming. Each decode has fresh state; prefixes can revise text.
actor UltraStreamingProbe: StreamingTranscriber {
    private let transcriber: ParakeetTranscriber
    private let chunkSamples: Int
    private let cumulative: Bool
    private let language: DictationLanguage
    private var audio: [Float] = []
    private var decodedSamples = 0
    private var text = ""
    private var partial: (@Sendable (String) -> Void)?

    init(directory: URL, chunkSeconds: Double, cumulative: Bool, language: String) {
        transcriber = ParakeetTranscriber(modelDirectory: directory)
        chunkSamples = Int(chunkSeconds * 16000)
        self.cumulative = cumulative
        self.language = DictationLanguage(rawValue: language) ?? .auto
    }

    func prepare(partial: @escaping @Sendable (String) -> Void,
                 utterance: @escaping @Sendable (String) -> Void) async throws {
        try await transcriber.prepare()
        self.partial = partial
    }

    func append(_ samples: [Float]) async throws {
        audio.append(contentsOf: samples)
        while audio.count - decodedSamples >= chunkSamples {
            try await decode(through: decodedSamples + chunkSamples)
        }
    }

    private func decode(through end: Int) async throws {
        let start = cumulative ? 0 : decodedSamples
        let hypothesis = try await transcriber.transcribe(Array(audio[start..<end]), language: language)
        text = cumulative ? hypothesis : [text, hypothesis].filter { !$0.isEmpty }.joined(separator: " ")
        decodedSamples = end
        partial?(text)
    }

    func finish() async throws -> String {
        if decodedSamples < audio.count { try await decode(through: audio.count) }
        return text
    }

    func cleanup() {
        audio.removeAll()
        decodedSamples = 0
        text = ""
        partial = nil
    }
}
