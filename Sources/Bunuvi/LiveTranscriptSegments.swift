import Foundation

/// Separates a cumulative recognition stream from the text owned by the current
/// cursor. Edits to earlier hypotheses must not replay already committed words.
struct LiveTranscriptSegments {
    private var words: [String] = []
    private var boundary = 0
    private(set) var currentText = ""

    mutating func beginSegment() {
        boundary = words.count
        currentText = ""
    }

    mutating func receive(_ text: String) -> String {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        let next = tokens.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        boundary = Self.mapBoundary(boundary, from: words, to: next)
        words = next
        currentText = boundary < tokens.count ? String(text[tokens[boundary].startIndex...]) : ""
        return currentText
    }

    private static func mapBoundary(_ boundary: Int, from old: [String], to new: [String]) -> Int {
        guard boundary > 0 else { return 0 }
        // Align words so punctuation/case changes and corrections before the
        // segment boundary don't shift old speech into the new input field.
        var costs = Array(repeating: Array(repeating: 0, count: new.count + 1), count: old.count + 1)
        for i in 0...old.count { costs[i][0] = i }
        for j in 0...new.count { costs[0][j] = j }
        if !old.isEmpty, !new.isEmpty {
            for i in 1...old.count {
                for j in 1...new.count {
                    costs[i][j] = min(costs[i - 1][j] + 1, costs[i][j - 1] + 1,
                                      costs[i - 1][j - 1] + (old[i - 1] == new[j - 1] ? 0 : 1))
                }
            }
        }
        var i = old.count
        var j = new.count
        var mapped = j
        while i > 0 || j > 0 {
            if i == boundary { mapped = j }
            if i > 0, j > 0, old[i - 1] == new[j - 1], costs[i][j] == costs[i - 1][j - 1] {
                i -= 1; j -= 1
            } else if j > 0, costs[i][j] == costs[i][j - 1] + 1 {
                // Prefer trailing additions over substituting the old last word
                // with a newly appended word when both alignments cost the same.
                j -= 1
            } else if i > 0, j > 0, costs[i][j] == costs[i - 1][j - 1] + 1 {
                i -= 1; j -= 1
            } else {
                i -= 1
            }
        }
        return mapped
    }
}
