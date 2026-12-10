import FluidAudio
import Foundation

/// Zero-extra-model, confidence-guided BK-Tree vocabulary rescorer for Parakeet Ultra.
/// Uses the `TokenTiming.confidence` scores already produced by `AsrManager.transcribe`
/// together with FluidAudio's `BKTree` to snap uncertain or split-token spans to custom
/// vocabulary terms in sub-millisecond time.
package struct ConfidenceVocabularyRescorer: Sendable {
    private struct Entry: Sendable {
        let canonical: String
        let folded: String
        let compact: String
        let wordCount: Int
    }

    private let entries: [Entry]
    private let exactFolded: [String: String]
    private let exactCompact: [String: String]
    private let bkTree: BKTree?
    private let compactToCanonical: [String: String]
    private let maxWordSpan: Int

    package var isEmpty: Bool { entries.isEmpty }

    package init(terms: [String]) {
        var built: [Entry] = []
        var foldedMap: [String: String] = [:]
        var compactMap: [String: String] = [:]
        var bkTerms: [CustomVocabularyTerm] = []
        var seen = Set<String>()
        var maxSpan = 1

        for raw in terms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { continue }
            let folded = Self.fold(trimmed)
            guard !folded.isEmpty, seen.insert(folded).inserted else { continue }
            let compact = Self.compact(folded)
            guard compact.count >= 3 else { continue }
            let words = folded.split(separator: " ").count
            maxSpan = max(maxSpan, min(words, 4))
            built.append(Entry(canonical: trimmed, folded: folded, compact: compact, wordCount: words))
            foldedMap[folded] = trimmed
            if compactMap[compact] == nil {
                compactMap[compact] = trimmed
                bkTerms.append(CustomVocabularyTerm(text: compact))
            }
        }

        self.entries = built
        self.exactFolded = foldedMap
        self.exactCompact = compactMap
        self.compactToCanonical = compactMap
        self.bkTree = bkTerms.isEmpty ? nil : BKTree(terms: bkTerms)
        self.maxWordSpan = max(maxSpan, 2)
    }

    package func rescore(text: String, tokenTimings: [TokenTiming]?) -> String {
        guard !entries.isEmpty, !text.isEmpty else { return text }

        let nsText = text as NSString
        let tokens = Self.extractWordSpans(in: text)
        guard !tokens.isEmpty else { return text }

        let timingWords = Self.wordConfidences(from: tokenTimings)
        let alignedConfidences = Self.alignConfidences(words: tokens, timings: timingWords)
        var replacements: [(range: NSRange, replacement: String)] = []
        var index = 0

        while index < tokens.count {
            var matched = false
            let maxLen = min(maxWordSpan, tokens.count - index)

            // Longest-span-first ensures multi-word terms ("déjà vu") and split compounds
            // ("Swift UI" → "SwiftUI") take precedence over single-word matches.
            for spanLen in stride(from: maxLen, through: 1, by: -1) {
                let slice = tokens[index..<(index + spanLen)]

                // Never merge across punctuation or newline boundaries (e.g. "JavaScript. Lo").
                if spanLen >= 2, !Self.isContiguousWhitespaceSpan(slice, in: nsText) {
                    continue
                }

                let joinedFolded = slice.map(\.folded).joined(separator: " ")
                let joinedCompact = slice.map(\.compact).joined()

                // 1. Exact folded match (fixes accents & casing, e.g. "Deja Vu" → "déjà vu").
                if let canonical = exactFolded[joinedFolded] {
                    let combinedRange = Self.unionRange(slice)
                    if nsText.substring(with: combinedRange) != canonical {
                        replacements.append((combinedRange, canonical))
                    }
                    index += spanLen
                    matched = true
                    break
                }

                // 2. Exact space-stripped match (fixes split compounds, e.g. "Swift UI" → "SwiftUI", "chat GPT" → "ChatGPT").
                if spanLen >= 2, let canonical = exactCompact[joinedCompact] {
                    let combinedRange = Self.unionRange(slice)
                    if nsText.substring(with: combinedRange) != canonical {
                        replacements.append((combinedRange, canonical))
                    }
                    index += spanLen
                    matched = true
                    break
                }

                // 3. Confidence-guided BK-Tree fuzzy match — single words only so adjacent
                // words are never swallowed, and gated on real acoustic uncertainty (< 0.85).
                guard spanLen == 1, let bkTree, joinedCompact.count >= 4 else { continue }
                let confidence = alignedConfidences[index]
                guard confidence < 0.85 else { continue }

                let maxDistance = joinedCompact.count >= 6 ? 2 : 1
                let candidates = bkTree.search(query: joinedCompact, maxDistance: maxDistance)
                var best: (canonical: String, score: Double)?
                for candidate in candidates where candidate.distance > 0 {
                    let target = candidate.normalizedText
                    let maxChars = max(joinedCompact.count, target.count)
                    let similarity = 1.0 - (Double(candidate.distance) / Double(maxChars))
                    let minSimilarity = confidence < 0.78 ? 0.66 : 0.75
                    guard similarity >= minSimilarity else { continue }
                    guard Self.sameInitialClass(joinedCompact, target) else { continue }
                    guard let canonical = compactToCanonical[target] else { continue }
                    if best == nil || similarity > best!.score {
                        best = (canonical, similarity)
                    }
                }

                if let best {
                    let combinedRange = Self.unionRange(slice)
                    replacements.append((combinedRange, best.canonical))
                    index += spanLen
                    matched = true
                    break
                }
            }

            if !matched {
                index += 1
            }
        }

        guard !replacements.isEmpty else { return text }
        let output = NSMutableString(string: text)
        for item in replacements.reversed() {
            output.replaceCharacters(in: item.range, with: item.replacement)
        }
        return output as String
    }

    // MARK: - Helpers

    private struct WordSpan {
        let range: NSRange
        let folded: String
        let compact: String
    }

    private struct TimedWord {
        let folded: String
        let confidence: Float
    }

    private static let wordRegex = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}\\p{N}]+)*")

    private static func extractWordSpans(in text: String) -> [WordSpan] {
        let source = text as NSString
        return wordRegex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            let raw = source.substring(with: match.range)
            let folded = fold(raw)
            return WordSpan(range: match.range, folded: folded, compact: compact(folded))
        }
    }

    private static func isContiguousWhitespaceSpan(_ slice: ArraySlice<WordSpan>, in source: NSString) -> Bool {
        var prevEnd: Int?
        for span in slice {
            if let prevEnd {
                let gap = NSRange(location: prevEnd, length: span.range.location - prevEnd)
                let between = source.substring(with: gap)
                if between.isEmpty || !between.allSatisfy({ $0 == " " || $0 == "-" }) {
                    return false
                }
            }
            prevEnd = span.range.location + span.range.length
        }
        return true
    }

    private static func unionRange(_ slice: ArraySlice<WordSpan>) -> NSRange {
        guard let first = slice.first, let last = slice.last else { return NSRange(location: 0, length: 0) }
        let start = first.range.location
        let end = last.range.location + last.range.length
        return NSRange(location: start, length: end - start)
    }

    private static func wordConfidences(from timings: [TokenTiming]?) -> [TimedWord] {
        guard let timings, !timings.isEmpty else { return [] }
        var result: [TimedWord] = []
        var currentText = ""
        var currentMin: Float = 1.0

        func flush() {
            let folded = fold(currentText.trimmingCharacters(in: .punctuationCharacters))
            if !folded.isEmpty {
                result.append(TimedWord(folded: folded, confidence: currentMin))
            }
            currentText = ""
            currentMin = 1.0
        }

        for timing in timings {
            let token = timing.token
            if token.isEmpty || token == "<blank>" || token == "<pad>" { continue }
            let startsNew = token.hasPrefix(" ") || token.hasPrefix("\u{2581}")
            let stripped = token.trimmingCharacters(in: CharacterSet(charactersIn: " \u{2581}"))
            if startsNew && !currentText.isEmpty {
                flush()
            }
            if !stripped.isEmpty {
                currentText += stripped
                currentMin = min(currentMin, timing.confidence)
            }
        }
        if !currentText.isEmpty {
            flush()
        }
        return result
    }

    /// Aligns extracted words to `TimedWord` entries by folded text (monotonic forward scan).
    /// Words with no timing match default to high confidence (`1.0`) so fuzzy snapping never fires blindly.
    private static func alignConfidences(words: [WordSpan], timings: [TimedWord]) -> [Float] {
        guard !timings.isEmpty else {
            return Array(repeating: 1.0, count: words.count)
        }
        var result = Array(repeating: Float(1.0), count: words.count)
        var tIndex = 0
        for (wIndex, word) in words.enumerated() {
            let searchLimit = min(timings.count, tIndex + 4)
            var found: Int?
            for candidate in tIndex..<searchLimit {
                if timings[candidate].folded == word.folded || timings[candidate].folded.contains(word.folded) {
                    found = candidate
                    break
                }
            }
            if let found {
                result[wIndex] = timings[found].confidence
                tIndex = found + 1
            }
        }
        return result
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func compact(_ folded: String) -> String {
        String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func sameInitialClass(_ a: String, _ b: String) -> Bool {
        guard let ca = a.first, let cb = b.first else { return false }
        if ca == cb { return true }
        let groups: [Set<Character>] = [
            ["c", "k", "q"],
            ["j", "y", "g", "h"],
            ["b", "v"],
            ["s", "z", "c"],
            ["f", "p"],
            ["i", "y", "e"],
        ]
        return groups.contains { $0.contains(ca) && $0.contains(cb) }
    }
}
