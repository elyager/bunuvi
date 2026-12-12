import FluidAudio
import Foundation

/// Zero-extra-model, confidence-guided BK-Tree vocabulary rescorer for Parakeet Ultra.
package struct ConfidenceVocabularyRescorer: Sendable {
    private let exactFolded: [String: String]
    private let exactCompact: [String: String]
    private let bkTree: BKTree?
    private let maxWordSpan: Int

    package var isEmpty: Bool { exactFolded.isEmpty }

    package init(terms: [String]) {
        var foldedMap: [String: String] = [:]
        var compactMap: [String: String] = [:]
        var bkTerms: [CustomVocabularyTerm] = []
        var maxSpan = 2

        for raw in terms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { continue }
            let folded = Self.fold(trimmed)
            guard !folded.isEmpty, foldedMap[folded] == nil else { continue }
            let compact = Self.compact(folded)
            guard compact.count >= 3 else { continue }
            maxSpan = max(maxSpan, min(folded.split(separator: " ").count, 4))
            foldedMap[folded] = trimmed
            if compactMap[compact] == nil {
                compactMap[compact] = trimmed
                bkTerms.append(CustomVocabularyTerm(text: compact))
            }
        }

        exactFolded = foldedMap
        exactCompact = compactMap
        bkTree = bkTerms.isEmpty ? nil : BKTree(terms: bkTerms)
        maxWordSpan = maxSpan
    }

    package func rescore(text: String, tokenTimings: [TokenTiming]?) -> String {
        guard !isEmpty, !text.isEmpty else { return text }
        let nsText = text as NSString
        let tokens = Self.extractWordSpans(in: text)
        guard !tokens.isEmpty else { return text }

        let confidences = Self.alignConfidences(words: tokens, timings: Self.wordConfidences(from: tokenTimings))
        var replacements: [(range: NSRange, text: String)] = []
        var index = 0

        while index < tokens.count {
            var advance = 1
            for spanLen in stride(from: min(maxWordSpan, tokens.count - index), through: 1, by: -1) {
                let slice = tokens[index..<(index + spanLen)]
                if spanLen >= 2, !Self.isContiguousSpan(slice, in: nsText) { continue }

                let joinedFolded = slice.map(\.folded).joined(separator: " ")
                let joinedCompact = slice.map(\.compact).joined()
                let range = Self.unionRange(slice)

                if let canonical = exactFolded[joinedFolded] ?? (spanLen >= 2 ? exactCompact[joinedCompact] : nil) {
                    if nsText.substring(with: range) != canonical { replacements.append((range, canonical)) }
                    advance = spanLen
                    break
                }

                guard spanLen == 1, let bkTree, joinedCompact.count >= 4, confidences[index] < 0.85 else { continue }
                let confidence = confidences[index]
                let minSimilarity = confidence < 0.78 ? 0.66 : 0.75
                let best = bkTree.search(query: joinedCompact, maxDistance: joinedCompact.count >= 6 ? 2 : 1)
                    .compactMap { candidate -> (canonical: String, score: Double)? in
                        guard candidate.distance > 0 else { return nil }
                        let target = candidate.normalizedText
                        let similarity = 1.0 - Double(candidate.distance) / Double(max(joinedCompact.count, target.count))
                        guard similarity >= minSimilarity,
                              Self.sameInitialClass(joinedCompact, target),
                              let canonical = exactCompact[target] else { return nil }
                        return (canonical, similarity)
                    }
                    .max(by: { $0.score < $1.score })

                if let best {
                    replacements.append((range, best.canonical))
                    break
                }
            }
            index += advance
        }

        guard !replacements.isEmpty else { return text }
        let output = NSMutableString(string: text)
        for item in replacements.reversed() { output.replaceCharacters(in: item.range, with: item.text) }
        return output as String
    }

    // MARK: - Helpers

    private struct WordSpan { let range: NSRange; let folded: String; let compact: String }
    private struct TimedWord { let folded: String; let confidence: Float }

    private static let wordRegex = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}\\p{N}]+)*")
    private static let phoneticGroups: [Set<Character>] = [
        ["c", "k", "q"], ["j", "y", "g", "h"], ["b", "v"], ["s", "z", "c"], ["f", "p"], ["i", "y", "e"],
    ]

    private static func extractWordSpans(in text: String) -> [WordSpan] {
        let source = text as NSString
        return wordRegex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            let folded = fold(source.substring(with: match.range))
            return WordSpan(range: match.range, folded: folded, compact: compact(folded))
        }
    }

    private static func isContiguousSpan(_ slice: ArraySlice<WordSpan>, in source: NSString) -> Bool {
        zip(slice, slice.dropFirst()).allSatisfy { prev, next in
            let end = prev.range.location + prev.range.length
            let between = source.substring(with: NSRange(location: end, length: next.range.location - end))
            return !between.isEmpty && between.allSatisfy { $0 == " " || $0 == "-" }
        }
    }

    private static func unionRange(_ slice: ArraySlice<WordSpan>) -> NSRange {
        guard let first = slice.first, let last = slice.last else { return NSRange(location: 0, length: 0) }
        return NSRange(location: first.range.location, length: last.range.location + last.range.length - first.range.location)
    }

    private static func wordConfidences(from timings: [TokenTiming]?) -> [TimedWord] {
        guard let timings, !timings.isEmpty else { return [] }
        var result: [TimedWord] = []
        var currentText = ""
        var currentMin: Float = 1.0

        func flush() {
            let folded = fold(currentText.trimmingCharacters(in: .punctuationCharacters))
            if !folded.isEmpty { result.append(TimedWord(folded: folded, confidence: currentMin)) }
            currentText = ""; currentMin = 1.0
        }

        for timing in timings where !timing.token.isEmpty && timing.token != "<blank>" && timing.token != "<pad>" {
            if (timing.token.hasPrefix(" ") || timing.token.hasPrefix("\u{2581}")) && !currentText.isEmpty { flush() }
            let stripped = timing.token.trimmingCharacters(in: CharacterSet(charactersIn: " \u{2581}"))
            if !stripped.isEmpty {
                currentText += stripped
                currentMin = min(currentMin, timing.confidence)
            }
        }
        if !currentText.isEmpty { flush() }
        return result
    }

    private static func alignConfidences(words: [WordSpan], timings: [TimedWord]) -> [Float] {
        var result = Array(repeating: Float(1.0), count: words.count)
        guard !timings.isEmpty else { return result }
        var tIndex = 0
        for (wIndex, word) in words.enumerated() {
            let limit = min(timings.count, tIndex + 4)
            if let found = (tIndex..<limit).first(where: { timings[$0].folded == word.folded || timings[$0].folded.contains(word.folded) }) {
                result[wIndex] = timings[found].confidence
                tIndex = found + 1
            }
        }
        return result
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func compact(_ folded: String) -> String {
        String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func sameInitialClass(_ a: String, _ b: String) -> Bool {
        guard let ca = a.first, let cb = b.first else { return false }
        return ca == cb || phoneticGroups.contains { $0.contains(ca) && $0.contains(cb) }
    }
}
