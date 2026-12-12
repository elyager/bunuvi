import Combine
import Foundation

struct CorrectionRule: Codable, Equatable, Identifiable {
    var original: String
    var replacement: String
    var id: String { original.lowercased() }
}

/// Local vocabulary and literal replacement rules shared by every speech engine.
@MainActor
final class CorrectionDictionary: ObservableObject {
    @Published private(set) var rules: [CorrectionRule]
    @Published private(set) var vocabulary: [String]
    @Published var learnsCorrections: Bool {
        didSet { defaults.set(learnsCorrections, forKey: "learnsCorrections") }
    }

    private let defaults: UserDefaults
    private nonisolated static let wordRegex = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}\\p{N}]+)*")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rules = defaults.data(forKey: "correctionRules")
            .flatMap { try? JSONDecoder().decode([CorrectionRule].self, from: $0) } ?? []
        vocabulary = defaults.stringArray(forKey: "customVocabulary") ?? []
        learnsCorrections = defaults.object(forKey: "learnsCorrections") as? Bool ?? true
    }

    /// Deduplicated list of manual vocabulary terms and learned correction targets.
    var effectiveVocabulary: [String] {
        var seen = Set<String>()
        return (vocabulary + rules.map(\.replacement)).compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
    }

    var savedWords: [String] { effectiveVocabulary }

    @discardableResult
    func addVocabulary(_ term: String) -> String? {
        let trimmed = Self.cleanWord(term)
        guard trimmed.count >= 2 else { return nil }
        vocabulary.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        vocabulary.append(trimmed)
        defaults.set(vocabulary, forKey: "customVocabulary")
        return trimmed
    }

    /// Removes a word from both manual vocabulary and any learned correction rules targeting it.
    func removeWord(_ word: String) {
        vocabulary.removeAll { $0.caseInsensitiveCompare(word) == .orderedSame }
        defaults.set(vocabulary, forKey: "customVocabulary")
        let previousCount = rules.count
        rules.removeAll { $0.replacement.caseInsensitiveCompare(word) == .orderedSame }
        if rules.count != previousCount { saveRules() }
    }

    nonisolated static func cleanWord(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }

    @discardableResult
    func learn(original: String, corrected: String, allowSingleWord: Bool = false) -> String? {
        guard learnsCorrections,
              let rule = Self.inferCorrection(original: original, corrected: corrected, allowSingleWord: allowSingleWord),
              !rules.contains(rule) else { return nil }
        for i in rules.indices where rules[i].replacement.caseInsensitiveCompare(rule.original) == .orderedSame {
            rules[i].replacement = rule.replacement
        }
        rules.removeAll { $0.id == rule.id }
        rules.append(rule)
        saveRules()
        return rule.replacement
    }

    func apply(to text: String) -> String {
        let ordered = rules.sorted { $0.original.count > $1.original.count }
        guard !ordered.isEmpty else { return text }
        let pattern = "(?<![\\p{L}\\p{N}_])(?:" + ordered.map { NSRegularExpression.escapedPattern(for: $0.original) }.joined(separator: "|") + ")(?![\\p{L}\\p{N}_’'])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
        let source = text as NSString
        let output = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let word = source.substring(with: match.range)
            if let rule = ordered.first(where: { $0.original.caseInsensitiveCompare(word) == .orderedSame }) {
                output.replaceCharacters(in: match.range, with: rule.replacement)
            }
        }
        return output as String
    }

    /// Learn one small substitution with unchanged words around it.
    nonisolated static func inferCorrection(original: String, corrected: String, allowSingleWord: Bool = false) -> CorrectionRule? {
        guard original != corrected, original.count <= 8_000, corrected.count <= 8_000 else { return nil }
        func tokens(_ text: String) -> [String] {
            let ns = text as NSString
            return wordRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
        }
        let before = tokens(original), after = tokens(corrected)
        let commonLen = min(before.count, after.count)
        let prefix = (0..<commonLen).prefix { before[$0] == after[$0] }.count
        let suffix = (0..<(commonLen - prefix)).prefix { before[before.count - $0 - 1] == after[after.count - $0 - 1] }.count
        let oldWords = before[prefix..<(before.count - suffix)]
        let newWords = after[prefix..<(after.count - suffix)]
        guard (1...3).contains(oldWords.count), (1...3).contains(newWords.count),
              (prefix + suffix >= max(1, (max(before.count, after.count) + 1) / 2)
               || (allowSingleWord && before.count == 1 && after.count == 1)),
              oldWords.allSatisfy({ $0.rangeOfCharacter(from: .letters) != nil }),
              newWords.allSatisfy({ $0.rangeOfCharacter(from: .letters) != nil }) else { return nil }
        let wrong = oldWords.joined(separator: " "), right = newWords.joined(separator: " ")
        return wrong == right ? nil : CorrectionRule(original: wrong, replacement: right)
    }

    private func saveRules() {
        if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: "correctionRules") }
    }
}
