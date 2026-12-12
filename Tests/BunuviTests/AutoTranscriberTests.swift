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

    func testPrepareLoadsOnlyCohereNanoWhenAvailable() async throws {
        let nano = StubTranscriber(output: "Testing SwiftUI and ChatGPT integration.")
        let ultra = StubTranscriber(output: "Should not be loaded")
        let router = AutoTranscriber(nano: nano, ultra: ultra)

        try await router.prepare()

        let nanoPrepares = await nano.prepareCount
        let ultraPrepares = await ultra.prepareCount
        XCTAssertEqual(nanoPrepares, 1)
        XCTAssertEqual(ultraPrepares, 0)
    }

    func testShortAndLongClipsRouteDirectlyToCohereNanoWithoutLoadingParakeet() async throws {
        let nano = StubTranscriber(output: "This is a longer English recording about software architecture and performance benchmarks.")
        let ultra = StubTranscriber(output: "Should not be called")
        let router = AutoTranscriber(nano: nano, ultra: ultra)

        try await router.prepare()
        let shortOutcome = try await router.transcribeAuto(Array(repeating: Float(0.1), count: 16_000 * 10))
        let longOutcome = try await router.transcribeAuto(Array(repeating: Float(0.1), count: 16_000 * 120))

        XCTAssertEqual(shortOutcome.engine, .cohereTranscribe2Nano)
        XCTAssertEqual(shortOutcome.detectedLanguage, .english)
        XCTAssertEqual(longOutcome.engine, .cohereTranscribe2Nano)
        XCTAssertEqual(longOutcome.detectedLanguage, .english)
        let nanoCalls = await nano.transcribeCalls
        let ultraCalls = await ultra.transcribeCalls
        let ultraPrepares = await ultra.prepareCount
        XCTAssertEqual(nanoCalls.count, 2)
        XCTAssertEqual(nanoCalls[0].language, .auto)
        XCTAssertEqual(nanoCalls[1].language, .auto)
        XCTAssertEqual(ultraCalls.count, 0)
        XCTAssertEqual(ultraPrepares, 0)
    }

    func testFallbackToParakeetWhenCohereNanoUnavailable() async throws {
        let nano = StubTranscriber(shouldFailPrepare: true)
        let ultra = StubTranscriber(output: "Fallback transcription works cleanly.")
        let router = AutoTranscriber(nano: nano, ultra: ultra)

        try await router.prepare()
        let samples = Array(repeating: Float(0.1), count: 16_000 * 5)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .parakeetUltra)
        XCTAssertEqual(outcome.text, "Fallback transcription works cleanly.")
        let ultraPrepares = await ultra.prepareCount
        XCTAssertEqual(ultraPrepares, 1)
    }

    func testLazyFallbackToParakeetWhenCohereNanoInferenceFails() async throws {
        let nano = StubTranscriber(shouldFailTranscribe: true)
        let ultra = StubTranscriber(output: "Recovered via Parakeet Ultra.")
        let router = AutoTranscriber(nano: nano, ultra: ultra)

        try await router.prepare()
        let ultraPreparesBefore = await ultra.prepareCount
        XCTAssertEqual(ultraPreparesBefore, 0)

        let samples = Array(repeating: Float(0.1), count: 16_000 * 5)
        let outcome = try await router.transcribeAuto(samples)

        XCTAssertEqual(outcome.engine, .parakeetUltra)
        XCTAssertEqual(outcome.text, "Recovered via Parakeet Ultra.")
        let ultraPreparesAfter = await ultra.prepareCount
        XCTAssertEqual(ultraPreparesAfter, 1)
    }

    func testThrowsWhenBothModelsFailPrepare() async {
        let nano = StubTranscriber(shouldFailPrepare: true)
        let ultra = StubTranscriber(shouldFailPrepare: true)
        let router = AutoTranscriber(nano: nano, ultra: ultra)

        do {
            try await router.prepare()
            XCTFail("Expected prepare() to throw when both models fail")
        } catch {
            let nanoPrepares = await nano.prepareCount
            let ultraPrepares = await ultra.prepareCount
            XCTAssertEqual(nanoPrepares, 1)
            XCTAssertEqual(ultraPrepares, 1)
        }
    }
}
