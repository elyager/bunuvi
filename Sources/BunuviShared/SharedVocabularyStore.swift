import Foundation

/// App-Group-backed shared vocabulary ("My words") accessible to both the iOS companion app
/// and keyboard UI / extension surfaces without loading speech recognition weights.
public final class SharedVocabularyStore {
    public static let storageKey = "sharedVocabularyWords"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = UserDefaults(suiteName: BunuviSharedConstants.appGroupIdentifier) ?? .standard) {
        self.defaults = defaults
    }

    public static func cleanWord(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    public func savedWords() -> [String] {
        defaults.stringArray(forKey: Self.storageKey) ?? []
    }

    @discardableResult
    public func addWord(_ raw: String) -> String? {
        let cleaned = Self.cleanWord(raw)
        guard cleaned.count >= 2 else { return nil }
        var current = savedWords()
        guard !current.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) else {
            return nil
        }
        current.append(cleaned)
        defaults.set(current, forKey: Self.storageKey)
        return cleaned
    }

    public func removeWord(_ word: String) {
        var current = savedWords()
        current.removeAll { $0 == word }
        defaults.set(current, forKey: Self.storageKey)
    }

    public func apply(to text: String) -> String {
        let words = savedWords().sorted { $0.count > $1.count }
        guard !text.isEmpty, !words.isEmpty else { return text }
        var result = text
        for word in words {
            let escaped = NSRegularExpression.escapedPattern(for: word)
            guard let regex = try? NSRegularExpression(
                pattern: "(?<!\\p{L})\(escaped)(?!\\p{L})",
                options: [.caseInsensitive]
            ) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: word)
            )
        }
        return result
    }
}
