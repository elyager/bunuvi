import Foundation

/// Separates a cumulative recognition stream from the text owned by the current cursor.
struct LiveTranscriptSegments {
    private var words: [String] = []
    private var boundary = 0
    private var needsLeadingSpace = false
    private(set) var currentText = ""

    mutating func beginSegment() {
        boundary = words.count
        needsLeadingSpace = false
        currentText = ""
    }

    /// Freezes everything recognized so far in the current cursor without clearing focus,
    /// so subsequent words in the same field start with a separating space.
    mutating func commitCurrentSegment() {
        let hadContent = !currentText.isEmpty || needsLeadingSpace
        boundary = words.count
        needsLeadingSpace = hadContent
        currentText = ""
    }

    mutating func receive(_ text: String) -> String {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        let next = tokens.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        boundary = Self.mapBoundary(boundary, from: words, to: next)
        words = next
        let raw = boundary < tokens.count ? String(text[tokens[boundary].startIndex...]) : ""
        currentText = raw.isEmpty ? "" : (needsLeadingSpace ? " \(raw)" : raw)
        return currentText
    }

    private static func mapBoundary(_ boundary: Int, from old: [String], to new: [String]) -> Int {
        guard boundary > 0 else { return 0 }
        var prefix = 0
        let maxPrefix = min(old.count, new.count)
        while prefix < maxPrefix, old[prefix] == new[prefix] {
            prefix += 1
        }
        if boundary <= prefix { return boundary }

        let oldTail = Array(old[prefix...])
        let newTail = Array(new[prefix...])
        let localBoundary = boundary - prefix
        if oldTail.count > maxDPTokens || newTail.count > maxDPTokens {
            return mappedLargeDivergence(
                boundary: boundary,
                prefix: prefix,
                old: old,
                new: new
            )
        }
        return prefix + alignBoundaryWithDP(oldTail: oldTail, newTail: newTail, localBoundary: localBoundary)
    }

    private static let maxDPTokens = 256
    private static let anchorWindow = 8

    private static func mappedLargeDivergence(
        boundary: Int,
        prefix: Int,
        old: [String],
        new: [String]
    ) -> Int {
        // First look for a trailing committed anchor phrase when a long session drifts or compacts.
        let availableBeforeBoundary = boundary - prefix
        if availableBeforeBoundary >= anchorWindow {
            let anchor = old[(boundary - anchorWindow)..<boundary]
            if new.count >= prefix + anchorWindow {
                let searchEnd = new.count - anchorWindow
                if searchEnd >= prefix {
                    for start in stride(from: searchEnd, through: prefix, by: -1) {
                        if new[start..<(start + anchorWindow)].elementsEqual(anchor) {
                            return start + anchorWindow
                        }
                    }
                }
            }
        }
        // Otherwise align only a bounded window near the end of the old transcript so DP stays O(1) memory.
        let windowOldStart = max(prefix, old.count - maxDPTokens)
        let windowNewStart = max(prefix, new.count - maxDPTokens)
        if boundary <= windowOldStart {
            return min(boundary, new.count)
        }
        let clippedOld = Array(old[windowOldStart...])
        let clippedNew = Array(new[windowNewStart...])
        return windowNewStart + alignBoundaryWithDP(
            oldTail: clippedOld,
            newTail: clippedNew,
            localBoundary: boundary - windowOldStart
        )
    }

    private static func alignBoundaryWithDP(oldTail: [String], newTail: [String], localBoundary: Int) -> Int {
        var costs = Array(repeating: Array(repeating: 0, count: newTail.count + 1), count: oldTail.count + 1)
        for i in 0...oldTail.count { costs[i][0] = i }
        for j in 0...newTail.count { costs[0][j] = j }
        for i in 1..<(oldTail.count + 1) where !oldTail.isEmpty && !newTail.isEmpty {
            for j in 1...newTail.count {
                costs[i][j] = min(
                    costs[i - 1][j] + 1,
                    costs[i][j - 1] + 1,
                    costs[i - 1][j - 1] + (oldTail[i - 1] == newTail[j - 1] ? 0 : 1)
                )
            }
        }
        var i = oldTail.count, j = newTail.count, mapped = j
        while i > 0 || j > 0 {
            if i == localBoundary { mapped = j }
            if i > 0, j > 0, oldTail[i - 1] == newTail[j - 1], costs[i][j] == costs[i - 1][j - 1] {
                i -= 1; j -= 1
            } else if j > 0, costs[i][j] == costs[i][j - 1] + 1 {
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
