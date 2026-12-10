import Foundation
import Combine

struct CorrectionRule: Codable, Equatable, Identifiable {
    var original: String
    var replacement: String
    var id: String { original.lowercased() }
}

/// Local, literal replacements shared by every speech engine.
@MainActor
final class CorrectionDictionary: ObservableObject {
    @Published private(set) var rules: [CorrectionRule]
    @Published private(set) var vocabulary: [String]
    @Published var learnsCorrections: Bool {
        didSet { defaults.set(learnsCorrections, forKey: "learnsCorrections") }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rules = defaults.data(forKey: "correctionRules")
            .flatMap { try? JSONDecoder().decode([CorrectionRule].self, from: $0) } ?? []
        vocabulary = defaults.stringArray(forKey: "customVocabulary") ?? []
        learnsCorrections = defaults.object(forKey: "learnsCorrections") as? Bool ?? true
    }

    /// Combined deduplicated list of manually added vocabulary terms and learned correction targets,
    /// fed into the speech engines for decoder-time boosting and rescoring.
    var effectiveVocabulary: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for term in vocabulary + rules.map(\.replacement) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Unified user-facing list of remembered words (newest first).
    var savedWords: [String] {
        effectiveVocabulary
    }

    @discardableResult
    func addVocabulary(_ term: String) -> String? {
        let trimmed = Self.cleanWord(term)
        guard trimmed.count >= 2 else { return nil }
        let key = trimmed.lowercased()
        vocabulary.removeAll { $0.lowercased() == key }
        vocabulary.append(trimmed)
        defaults.set(vocabulary, forKey: "customVocabulary")
        return trimmed
    }

    func removeVocabulary(_ term: String) {
        let key = term.lowercased()
        vocabulary.removeAll { $0.lowercased() == key }
        defaults.set(vocabulary, forKey: "customVocabulary")
    }

    /// Removes a word from both manual vocabulary and any learned correction rules targeting it.
    func removeWord(_ word: String) {
        let key = word.lowercased()
        vocabulary.removeAll { $0.lowercased() == key }
        defaults.set(vocabulary, forKey: "customVocabulary")
        let previousCount = rules.count
        rules.removeAll { $0.replacement.lowercased() == key }
        if rules.count != previousCount {
            save()
        }
    }

    nonisolated static func cleanWord(_ raw: String) -> String {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return raw.trimmingCharacters(in: trimChars)
    }

    @discardableResult
    func learn(original: String, corrected: String, allowSingleWord: Bool = false) -> String? {
        guard learnsCorrections,
              let rule = Self.inferCorrection(original: original, corrected: corrected, allowSingleWord: allowSingleWord) else { return nil }
        guard !rules.contains(rule) else { return nil }
        // If the user corrects a previously learned output, update its source
        // rule too, without requiring cascading replacements at insertion time.
        for index in rules.indices where rules[index].replacement.caseInsensitiveCompare(rule.original) == .orderedSame {
            rules[index].replacement = rule.replacement
        }
        rules.removeAll { $0.id == rule.id }
        rules.append(rule)
        save()
        return rule.replacement
    }

    func remove(_ rule: CorrectionRule) {
        rules.removeAll { $0.id == rule.id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: "correctionRules")
        }
    }

    func apply(to text: String) -> String {
        // One regex pass avoids cascading A → B → C replacements.
        let ordered = rules.sorted { $0.original.count > $1.original.count }
        guard !ordered.isEmpty else { return text }
        let alternatives = ordered.map { NSRegularExpression.escapedPattern(for: $0.original) }
        let pattern = "(?<![\\p{L}\\p{N}_])(?:" + alternatives.joined(separator: "|") + ")(?![\\p{L}\\p{N}_’'])"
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

    /// Learn one small substitution with unchanged words around it. Never infer
    /// rules from a deletion, appended text, punctuation edits, or a rewrite.
    nonisolated static func inferCorrection(original: String, corrected: String, allowSingleWord: Bool = false) -> CorrectionRule? {
        guard original != corrected, original.count <= 8_000, corrected.count <= 8_000 else { return nil }
        guard let regex = try? NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}\\p{N}]+)*") else { return nil }
        func tokens(_ text: String) -> [String] {
            let source = text as NSString
            return regex.matches(in: text, range: NSRange(location: 0, length: source.length))
                .map { source.substring(with: $0.range) }
        }
        let before = tokens(original), after = tokens(corrected)
        var prefix = 0
        while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(before.count, after.count) - prefix,
              before[before.count - suffix - 1] == after[after.count - suffix - 1] { suffix += 1 }
        let oldWords = Array(before[prefix..<(before.count - suffix)])
        let newWords = Array(after[prefix..<(after.count - suffix)])
        guard (1...3).contains(oldWords.count), (1...3).contains(newWords.count),
              (prefix + suffix >= max(1, (max(before.count, after.count) + 1) / 2)
               || (allowSingleWord && before.count == 1 && after.count == 1)),
              oldWords.allSatisfy({ $0.rangeOfCharacter(from: .letters) != nil }),
              newWords.allSatisfy({ $0.rangeOfCharacter(from: .letters) != nil }) else { return nil }
        let wrong = oldWords.joined(separator: " "), right = newWords.joined(separator: " ")
        guard wrong != right else { return nil }
        return CorrectionRule(original: wrong, replacement: right)
    }
}
