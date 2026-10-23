import Foundation

/// Uses the same normalization and edit priority as WER, retaining original text for display.
enum TranscriptDiff {
    enum Kind: Equatable, Sendable {
        case unchanged, substitution, missing, added
    }
    struct Piece: Equatable, Sendable {
        let kind: Kind
        let text: String
        var expected: String? = nil
    }
    private struct Token {
        let prefix: String
        let word: String
        var normalized: String { word.lowercased() }
    }

    private static func tokenize(_ text: String) -> (tokens: [Token], suffix: String) {
        let source = text.precomposedStringWithCanonicalMapping
        var tokens: [Token] = []
        var cursor = source.startIndex
        while let start = source.rangeOfCharacter(from: .alphanumerics, range: cursor..<source.endIndex)?.lowerBound {
            let end = source.rangeOfCharacter(from: .alphanumerics.inverted, range: start..<source.endIndex)?.lowerBound ?? source.endIndex
            tokens.append(Token(prefix: String(source[cursor..<start]), word: String(source[start..<end])))
            cursor = end
        }
        return (tokens, String(source[cursor...]))
    }

    static func pieces(reference: String, transcript: String) -> [Piece] {
        let expected = tokenize(reference).tokens
        let (actual, suffix) = tokenize(transcript)
        let width = actual.count + 1
        // Store only traceback directions; numeric distances need one row.
        var directions = [UInt8](repeating: 0, count: (expected.count + 1) * width)
        var row = Array(0...actual.count)
        for j in 1..<width { directions[j] = 3 }
        for (i, token) in expected.enumerated() {
            var next = [i + 1]
            directions[(i + 1) * width] = 2
            for (j, other) in actual.enumerated() {
                let offset = (i + 1) * width + j + 1
                if token.normalized == other.normalized {
                    next.append(row[j])
                } else {
                    let sub = row[j], missing = row[j + 1], added = next[j]
                    if sub <= missing && sub <= added { next.append(sub + 1); directions[offset] = 1 }
                    else if missing <= added { next.append(missing + 1); directions[offset] = 2 }
                    else { next.append(added + 1); directions[offset] = 3 }
                }
            }
            row = next
        }
        var i = expected.count, j = actual.count
        var reversed: [Piece] = []
        while i > 0 || j > 0 {
            switch directions[i * width + j] {
            case 0, 1:
                let changed = directions[i * width + j] == 1
                reversed.append(Piece(kind: changed ? .substitution : .unchanged,
                                      text: actual[j - 1].word, expected: changed ? expected[i - 1].word : nil))
                reversed.append(Piece(kind: .unchanged, text: actual[j - 1].prefix))
                i -= 1; j -= 1
            case 2:
                reversed.append(Piece(kind: .missing, text: "", expected: expected[i - 1].word))
                i -= 1
            default:
                reversed.append(Piece(kind: .added, text: actual[j - 1].word))
                reversed.append(Piece(kind: .unchanged, text: actual[j - 1].prefix))
                j -= 1
            }
        }
        return Array(reversed.reversed()) + [Piece(kind: .unchanged, text: suffix)]
    }
}
