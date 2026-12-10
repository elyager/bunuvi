@testable import SpeechCore
import XCTest

final class AutoTranscriberTests: XCTestCase {
    private actor StubTranscriber: Transcriber {
        let shouldFailPrepare: Bool
        let shouldFailTranscribe: Bool
        let output: String
        private(set) var prepareCount = 0
        private(set) var transcribeCalls: [(sampleCount: Int, language: DictationLanguage)] = []

        init(output: String = "", shouldFailPrepare: Bool = false, shouldFailTranscribe: Bool = false) {
            self.output = output
            self.shouldFailPrepare = shouldFailPrepare
            self.shouldFailTranscribe = shouldFailTranscribe
        }

        func prepare() async throws {
            prepareCount += 1
            if shouldFailPrepare {
                throw TranscriberError.modelLoadFailed("stub prepare failure")
            }
        }

        func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
            transcribeCalls.append((samples.count, language))
            if shouldFailTranscribe {
                throw TranscriberError.inferenceFailed("stub inference failure")
            }
            return output
        }
    }

    func testLanguageDetectorClassifiesEnglishSpanishAndMixed() {
        XCTAssertEqual(
            LanguageDetector.detect(in: "We should deploy the updated SwiftUI build to GitHub after lunch."),
            .english
        )
        XCTAssertEqual(
            LanguageDetector.detect(in: "Necesito revisar los cambios antes de enviar el correo al equipo."),
            .spanish
        )
        XCTAssertEqual(
            LanguageDetector.detect(in: "Necesito revisar el pull request. Please check the build status on GitHub."),
            .mixed
        )
        XCTAssertEqual(LanguageDetector.detect(in: "   "), .unknown)
    }

    func testShortClipRoutesDirectlyToCohereNano() async throws {
        let nano = StubTranscriber(output: "Testing SwiftUI and ChatGPT integration.")
        let ultra = StubTranscriber(output: "Should not be called")
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 10)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .cohereTranscribe2Nano)
        XCTAssertEqual(outcome.detectedLanguage, .english)
        XCTAssertEqual(outcome.text, "Testing SwiftUI and ChatGPT integration.")
        let nanoCalls = await nano.transcribeCalls
        let ultraCalls = await ultra.transcribeCalls
        XCTAssertEqual(nanoCalls.count, 1)
        XCTAssertEqual(nanoCalls[0].language, .auto)
        XCTAssertEqual(ultraCalls.count, 0)
    }

    func testLongEnglishClipStaysOnParakeetUltra() async throws {
        let nano = StubTranscriber(output: "Should not be called")
        let ultra = StubTranscriber(output: "This is a longer English recording about software architecture and performance benchmarks.")
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 60)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .parakeetUltra)
        XCTAssertEqual(outcome.detectedLanguage, .english)
        let nanoCalls = await nano.transcribeCalls
        let ultraCalls = await ultra.transcribeCalls
        XCTAssertEqual(ultraCalls.count, 1)
        XCTAssertEqual(nanoCalls.count, 0)
    }

    func testLongSpanishClipEscalatesToCohereNano() async throws {
        let nano = StubTranscriber(output: "Esta es una grabación larga en español sobre el proyecto de dictado.")
        let ultra = StubTranscriber(output: "Esta es una grabacion larga en espanol sobre el proyecto de dictado.")
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 60)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .cohereTranscribe2Nano)
        XCTAssertEqual(outcome.detectedLanguage, .spanish)
        XCTAssertEqual(outcome.text, "Esta es una grabación larga en español sobre el proyecto de dictado.")
        let nanoCalls = await nano.transcribeCalls
        let ultraCalls = await ultra.transcribeCalls
        XCTAssertEqual(ultraCalls.count, 1)
        XCTAssertEqual(nanoCalls.count, 1)
    }

    func testLongMixedClipEscalatesToCohereNano() async throws {
        let nano = StubTranscriber(output: "Primero vamos a revisar el código en GitHub. Then we will ship the release build.")
        let ultra = StubTranscriber(output: "Primero vamos a revisar el codigo en github. Then we will ship the release build.")
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 50)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .cohereTranscribe2Nano)
        XCTAssertEqual(outcome.detectedLanguage, .mixed)
        let nanoCalls = await nano.transcribeCalls
        let ultraCalls = await ultra.transcribeCalls
        XCTAssertEqual(ultraCalls.count, 1)
        XCTAssertEqual(nanoCalls.count, 1)
    }

    func testFallbackToParakeetWhenCohereNanoUnavailable() async throws {
        let nano = StubTranscriber(shouldFailPrepare: true)
        let ultra = StubTranscriber(output: "Fallback transcription works cleanly.")
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 5)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .parakeetUltra)
        XCTAssertEqual(outcome.text, "Fallback transcription works cleanly.")
    }

    func testFallbackToParakeetWhenCohereNanoInferenceFails() async throws {
        let nano = StubTranscriber(shouldFailTranscribe: true)
        let ultra = StubTranscriber(output: "Recovered via Parakeet Ultra.")
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 5)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .parakeetUltra)
        XCTAssertEqual(outcome.text, "Recovered via Parakeet Ultra.")
    }

    func testFallbackToCohereNanoWhenParakeetUnavailableOnLongClip() async throws {
        let nano = StubTranscriber(output: "Handled long clip via Cohere Nano.")
        let ultra = StubTranscriber(shouldFailPrepare: true)
        let router = AutoTranscriber(nano: nano, ultra: ultra, longClipThresholdSeconds: 45, sampleRate: 16_000)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 60)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .cohereTranscribe2Nano)
        XCTAssertEqual(outcome.text, "Handled long clip via Cohere Nano.")
    }
}
