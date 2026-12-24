import Foundation
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum CavemanStyle: String, Sendable, CaseIterable, Equatable {
    /// Deletion-only, 100%-parity-focused compression (~10–25% reduction).
    case light
    /// Telegraphic Caveman (~30–55% reduction): deletes articles, "let's", "that", and grammar glue while keeping every noun, verb, negation, and constraint in order.
    case medium
    /// Aggressive compression (~50–65% reduction): strips articles and grammar glue into ultra-terse caveman style.
    case aggressive
}

public struct CavemanCompressionResult: Sendable, Equatable {
    public enum Backend: String, Sendable, Equatable {
        case appleFoundationModels
        case surgicalFillerCleanup
        case ruleBasedFallback
        case passthrough
    }

    public let original: String
    public let compressed: String
    public let backend: Backend
    public let latencyMs: Int
    public let guardRetried: Bool

    public init(
        original: String,
        compressed: String,
        backend: Backend,
        latencyMs: Int,
        guardRetried: Bool = false
    ) {
        self.original = original
        self.compressed = compressed
        self.backend = backend
        self.latencyMs = latencyMs
        self.guardRetried = guardRetried
    }
}

public enum CavemanCompressor {
    public static func instructions(for style: CavemanStyle) -> String {
        switch style {
        case .light:
            return """
                Compress the user's dictated prompt ONLY by deleting unnecessary words. Do NOT rewrite, reorder, or invent words.
                Rules:
                - DELETE ONLY: spoken fillers ("um", "uh", "erm", "like", "okay", "so", "well", "basically", "actually", "you know"), spoken stutters/repetitions ("the, the", "my my", "what I what I"), redundant filler phrases ("kind of", "sort of", "or something", "I mean"), and clearly unnecessary articles or connectors where meaning is 100% unchanged.
                - NEVER add new words, NEVER change verb tense, NEVER change pronouns ("my"/"your"/"I"), NEVER turn a statement, status update, or goal into an imperative command, and NEVER turn a command into a question.
                - KEEP verbatim in original order: all nouns, verbs, questions ("?"), negations ("don't", "not", "no", "never", "without"), scope/exclusivity words ("just", "only", "other", "all", "every", "before", "keep"), modals ("can", "could", "should", "would like"), uncertainty cues ("I think", "maybe"), demonstratives ("these", "those", "this"), numbers, URLs, file paths, and product/technical names.
                - Output ONLY the trimmed prompt as plain text, with no quotes or explanation.
                """
        case .medium:
            return """
                Compress the user's dictated prompt into telegraphic "caveman" style ONLY by deleting grammar glue. Do NOT rewrite, reorder, or invent words.
                Rules:
                - DELETE ONLY: spoken fillers ("um", "uh", "like", "okay", "so", "yeah", "well", "basically", "actually", "you know"), spoken stutters/repetitions, conversational openers ("let's", "I want you to", "could you please", "I would like to"), articles ("a", "an", "the"), relative pronouns ("that", "which"), and redundant prepositions/auxiliaries ("to do", "that are", "for", "in") where the meaning stays crystal clear.
                - NEVER add new words, NEVER change verb tense, NEVER swap pronouns ("my"/"your"), and NEVER turn a question into a command or a command into a question.
                - KEEP verbatim in original order: EVERY noun, main verb, adjective, question mark ("?"), negation ("don't", "not", "no", "never", "without"), scope/exclusivity word ("just", "only", "other", "all", "every", "before", "after", "keep"), numbers, URLs, file paths, and product/technical names.
                - Example: "Yeah, let's run the let's try to do apples to apples comparison. Let's run the same test that I can run for Bonobi. Let's try to run the same test that are similar in other solutions." -> "run apples to apples comparison. run same test Bonobi. try same test similar other solutions."
                - Output ONLY the trimmed prompt as plain text, with no quotes or explanation.
                """
        case .aggressive:
            return """
                Rewrite the user's dictated prompt into ultra-terse "caveman" style for an AI coding assistant.
                Rules:
                - Remove spoken fillers ("um", "uh", "like", "so", "okay", "basically", "I mean"), pleasantries, articles ("a", "an", "the"), and unnecessary connectors or grammar glue.
                - Keep core nouns, action verbs, negations ("don't", "no", "not", "never", "without"), constraints, numbers, URLs, file paths, and technical or product names verbatim.
                - Collapse spoken repetitions and false starts into a single clear phrase.
                - Do NOT answer the prompt, do NOT add new ideas, and do NOT invent extra questions.
                - Output ONLY the compressed prompt as plain text, with no quotes, prefix, or explanation.
                """
        }
    }

    public static var isAppleFoundationModelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    public static func compress(
        _ text: String,
        style: CavemanStyle = .light,
        allowFallback: Bool = true
    ) async -> CavemanCompressionResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CavemanCompressionResult(original: text, compressed: trimmed, backend: .passthrough, latencyMs: 0)
        }

        let start = ContinuousClock.now
        let cleanedStage1 = surgicalFillerCleanup(trimmed)
        let wordCount = cleanedStage1.split(whereSeparator: \.isWhitespace).count

        let minWords = style == .light ? 9 : (style == .medium ? 6 : 3)
        if wordCount <= minWords {
            let changed = cleanedStage1 != trimmed
            return CavemanCompressionResult(
                original: text,
                compressed: cleanedStage1,
                backend: changed ? .surgicalFillerCleanup : .passthrough,
                latencyMs: elapsedMs(since: start)
            )
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), case .available = SystemLanguageModel.default.availability {
            do {
                let session = LanguageModelSession(instructions: instructions(for: style))
                let options = GenerationOptions(
                    temperature: 0.0,
                    maximumResponseTokens: max(48, wordCount * 2)
                )
                let response = try await session.respond(to: cleanedStage1, options: options)
                var candidate = sanitizeModelOutput(response.content, fallback: cleanedStage1)

                if style == .light || style == .medium {
                    let violations = IntentPreservationGuard.check(original: cleanedStage1, candidate: candidate, style: style)
                    if violations.isEmpty && candidate.count <= cleanedStage1.count {
                        return CavemanCompressionResult(
                            original: text,
                            compressed: candidate,
                            backend: .appleFoundationModels,
                            latencyMs: elapsedMs(since: start)
                        )
                    }

                    let repairPrompt = """
                        Trim ONLY unnecessary grammar glue and filler words WITHOUT adding, reordering, or rewriting any words.
                        Fix these exact violations: \(violations.joined(separator: "; ")).
                        Prompt: \(cleanedStage1)
                        """
                    let retrySession = LanguageModelSession(instructions: instructions(for: style))
                    if let retryResp = try? await retrySession.respond(to: repairPrompt, options: options) {
                        let retryCandidate = sanitizeModelOutput(retryResp.content, fallback: cleanedStage1)
                        let retryViolations = IntentPreservationGuard.check(original: cleanedStage1, candidate: retryCandidate, style: style)
                        if retryViolations.isEmpty && retryCandidate.count <= cleanedStage1.count {
                            return CavemanCompressionResult(
                                original: text,
                                compressed: retryCandidate,
                                backend: .appleFoundationModels,
                                latencyMs: elapsedMs(since: start),
                                guardRetried: true
                            )
                        }
                    }

                    let safeFallback = style == .medium ? telegraphicGlueStrip(cleanedStage1) : cleanedStage1
                    return CavemanCompressionResult(
                        original: text,
                        compressed: safeFallback,
                        backend: safeFallback != trimmed ? .surgicalFillerCleanup : .passthrough,
                        latencyMs: elapsedMs(since: start),
                        guardRetried: true
                    )
                }

                if candidate.count > trimmed.count {
                    candidate = cleanedStage1
                }
                return CavemanCompressionResult(
                    original: text,
                    compressed: candidate,
                    backend: .appleFoundationModels,
                    latencyMs: elapsedMs(since: start)
                )
            } catch {
                if !allowFallback {
                    return CavemanCompressionResult(
                        original: text,
                        compressed: cleanedStage1,
                        backend: cleanedStage1 != trimmed ? .surgicalFillerCleanup : .passthrough,
                        latencyMs: elapsedMs(since: start)
                    )
                }
            }
        }
        #endif

        if allowFallback {
            let reduced = style == .light ? cleanedStage1 : ruleBasedCompress(cleanedStage1)
            return CavemanCompressionResult(
                original: text,
                compressed: reduced,
                backend: style == .light ? (reduced != trimmed ? .surgicalFillerCleanup : .passthrough) : .ruleBasedFallback,
                latencyMs: elapsedMs(since: start)
            )
        }

        return CavemanCompressionResult(
            original: text,
            compressed: trimmed,
            backend: .passthrough,
            latencyMs: elapsedMs(since: start)
        )
    }

    /// Stage 1: Deterministic spoken-filler, stutter, and redundant-hedge stripper (<1 ms, 0% intent loss).
    public static func surgicalFillerCleanup(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        let patterns: [(String, String)] = [
            // Leading spoken openers ("Okay, so...", "Well, um...")
            (#"^(?:okay|ok|so|well|yeah|alright)(?:,\s*|\s+)(?:so\s+|um,?\s+|uh,?\s+)*"#, ""),
            // Mid-sentence comma-wrapped fillers (preserve comma!)
            (#"(?i),\s*\b(?:um|uh|erm|hmm|you know)\b,\s*"#, ", "),
            // Mid-sentence space/comma fillers
            (#"(?i)(?:,\s*|\s+)\b(?:um|uh|erm|hmm|you know)\b,?(?=\s|[.?!]|$)"#, " "),
            (#"(?i)\b(?:um|uh|erm|hmm),\s*"#, ""),
            (#"(?i),\s*like,\s*"#, ", "),
            (#"(?i)\b(?:in order to)\b"#, "to"),
            // Trailing empty spoken filler ("So.")
            (#"(?i)\s+\b(?:so|um|uh)\.?$"#, ""),
            // Immediate word stutters ("the, the", "my my", "some, some, some")
            (#"(?i)\b([a-z]{2,})(?:,\s*|\s+)\1(?:\b(?:,\s*|\s+)\1)*\b"#, "$1"),
            // Immediate 2-word phrase stutters ("what I what I", "how the, how the")
            (#"(?i)\b([a-z']+\s+[a-z']+)(?:,\s*|\s+)\1\b"#, "$1"),
            // Immediate 3-word phrase stutters ("there was not enough, there was not enough")
            (#"(?i)\b([a-z']+\s+[a-z']+\s+[a-z']+)(?:,\s*|\s+)\1\b"#, "$1"),
        ]

        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(s.startIndex..<s.endIndex, in: s)
                s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: template)
            }
        }

        if let ws = try? NSRegularExpression(pattern: #"\s+"#) {
            s = ws.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s), withTemplate: " ")
        }
        s = s.replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: " .", with: ".")
            .replacingOccurrences(of: " ?", with: "?")
            .replacingOccurrences(of: ",,", with: ",")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let first = s.first, first.isLowercase, text.first?.isUppercase == true {
            s = first.uppercased() + s.dropFirst()
        }

        return s.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : s
    }

    /// Deterministic telegraphic grammar-glue stripper for Medium fallback (<1 ms, never drops nouns/verbs/negations/scope).
    public static func telegraphicGlueStrip(_ text: String) -> String {
        var s = surgicalFillerCleanup(text)
        let hasQuestion = s.contains("?")
        var patterns: [(String, String)] = [
            (#"(?i)^(?:basically|actually|literally|honestly|well|yeah|okay|ok|so)(?:,\s*|\s+)+"#, ""),
            (#"(?i)\b(?:basically|actually|literally|you know),?\s+"#, ""),
            (#"(?i)\b(?:let's|lets)\s+"#, ""),
            (#"(?i)\b(?:what\s+i\s+want\s+to\s+(?:do\s+)?is\s+)"#, ""),
            (#"(?i)\b(?:i\s+want\s+you\s+to|i\s+would\s+like\s+you\s+to|could\s+you\s+please|can\s+you\s+please|please)\s+"#, ""),
            (#"(?i)\b(?:i\s+(?:also\s+)?want\s+to|i\s+need\s+to)\s+"#, ""),
            (#"(?i)\b(?:we,\s+i\s+)"#, "I "),
            (#"(?i)\b(?:like)\s+(?=(?:some|to|a|an|the|very|really|this|that|my|your)\b)"#, ""),
            (#"(?i),\s*like\s+"#, " "),
            (#"(?i)\b(?:to\s+be)\s+"#, ""),
            (#"(?i)\b(?:a|an|the)\s+"#, ""),
            (#"(?i)\bthat\s+(?:is|are|was|were)\b"#, ""),
            (#"(?i)(?<=\s)\bthat\b(?=\s+(?:i|we|you|are|is|was|were|can|could|will|would)\b)"#, ""),
            (#"(?i)\b(?:very|really)\s+"#, ""),
            (#"(?i)\b(?:i\s+have)\s+(?=\S+\s+\S+\s+(?:activated|enabled|disabled|running|open|installed)\b)"#, ""),
            (#"(?i)\bbut\s+it\s+(?=doesn't|doesnt|isn't|isnt|won't|wont|can't|cant)\b"#, ""),
        ]
        if !hasQuestion {
            patterns.append((#"(?i)\b(?:i\s+would\s+like\s+to)\s+"#, ""))
        }
        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s), withTemplate: template)
            }
        }
        if let ws = try? NSRegularExpression(pattern: #"\s+"#) {
            s = ws.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s), withTemplate: " ")
        }
        s = s.replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: " .", with: ".")
            .replacingOccurrences(of: " ?", with: "?")
            .replacingOccurrences(of: ",,", with: ",")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = s.first, first.isLowercase, text.first?.isUppercase == true {
            s = first.uppercased() + s.dropFirst()
        }
        return s.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : s
    }

    public static func ruleBasedCompress(_ text: String) -> String {
        let fillers: Set<String> = [
            "um", "uh", "erm", "hmm", "like", "okay", "ok", "basically",
            "actually", "literally", "well", "please", "thanks", "thank",
            "just", "really", "very", "kind", "sort"
        ]
        let keepAlways: Set<String> = [
            "no", "not", "never", "don't", "dont", "doesn't", "doesnt",
            "won't", "wont", "can't", "cant", "cannot", "without", "only",
            "all", "every", "none", "if", "when", "why", "how", "what", "which"
        ]
        let dropTags: Set<NLTag> = [
            .determiner, .conjunction, .preposition, .interjection, .particle, .pronoun
        ]

        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text

        var kept: [String] = []
        let nsText = text as NSString
        let regex = try? NSRegularExpression(pattern: #"\S+"#)
        let matches = regex?.matches(in: text, range: NSRange(location: 0, length: nsText.length)) ?? []

        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let token = String(text[range])
            let lower = token.lowercased().trimmingCharacters(in: .punctuationCharacters)

            if lower.isEmpty { continue }
            if keepAlways.contains(lower) { kept.append(token); continue }
            if fillers.contains(lower) { continue }
            if token.contains("/") || token.contains("://") || token.contains("_")
                || token.contains("-") || token.rangeOfCharacter(from: .decimalDigits) != nil
                || (token.contains(".") && !token.hasSuffix(".") && !token.hasPrefix("."))
            {
                kept.append(token)
                continue
            }
            let (tag, _) = tagger.tag(at: range.lowerBound, unit: .word, scheme: .lexicalClass)
            if let tag, dropTags.contains(tag) { continue }
            kept.append(token)
        }

        var deduped: [String] = []
        for word in kept {
            if let last = deduped.last, last.lowercased() == word.lowercased() { continue }
            deduped.append(word)
        }

        let result = deduped.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : result
    }

    private static func sanitizeModelOutput(_ raw: String, fallback: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\"") && text.hasSuffix("\"") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip a spurious trailing '?' if the original prompt was not a question (common 3B quirk)
        if !fallback.contains("?") && text.hasSuffix("?") {
            text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? fallback : text
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}

/// Deterministic, zero-latency verifier enforcing deletion-only subsequence integrity,
/// modality/scope/negation/question preservation, and concrete noun recall.
public enum IntentPreservationGuard {
    private static let negationWords: Set<String> = [
        "no", "not", "never", "don't", "dont", "doesn't", "doesnt",
        "won't", "wont", "can't", "cant", "cannot", "without", "avoid", "neither"
    ]

    /// Scope, exclusivity, modality, epistemic, causal, and pronoun markers for Light mode.
    private static let lightProtectedSemantics: Set<String> = [
        "just", "only", "other", "before", "after", "keep", "can", "could", "should",
        "would", "think", "maybe", "these", "those", "my", "your", "i", "we", "you", "plan"
    ]

    /// Core intent-critical scope/exclusivity/conditional/causal markers for Medium mode (allows dropping "let's", "I", "we", "that", articles).
    private static let mediumProtectedSemantics: Set<String> = [
        "just", "only", "other", "before", "after", "keep", "think", "maybe", "these", "those",
        "my", "your", "plan", "if", "or", "we're", "i'm"
    ]

    private static let stopWords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "in", "on", "at", "to", "for", "of", "with",
        "by", "from", "as", "is", "are", "was", "were", "be", "been", "being", "have", "has",
        "had", "do", "does", "did", "will", "would", "could", "should", "may", "might", "can",
        "this", "that", "these", "those", "it", "its", "i", "me", "my", "we", "our", "you",
        "your", "they", "their", "he", "she", "him", "her", "there", "here", "then", "than",
        "so", "if", "when", "what", "which", "who", "how", "why", "just", "very", "really",
        "some", "any", "all", "more", "most", "much", "many", "also", "too", "like", "um", "uh",
        "okay", "ok", "well", "yeah", "basically", "actually", "want", "need", "think", "know",
        "make", "get", "go", "see", "let", "lets", "let's", "going", "gonna", "something", "thing", "things"
    ]

    public static func check(original: String, candidate: String, style: CavemanStyle = .light) -> [String] {
        var issues: [String] = []
        let candLower = candidate.lowercased()

        let origTokens = tokenize(original)
        let candTokens = tokenize(candidate)
        guard !candTokens.isEmpty else { return ["empty output"] }

        // 1. Strict in-order subsequence check (deletion-only: zero invented words, zero tense/pronoun rewrites)
        let origNorm = origTokens.map { normalize($0) }.filter { !$0.isEmpty }
        let candNorm = candTokens.map { normalize($0) }.filter { !$0.isEmpty }
        if !isSubsequence(candNorm, of: origNorm) {
            issues.append("deletion-only violation: do NOT invent, rewrite, or reorder words")
        }

        // 2. Compression floor
        let minRetention = style == .medium ? 0.34 : 0.55
        let wordRetention = Double(candTokens.count) / Double(max(1, origTokens.count))
        if wordRetention < minRetention {
            issues.append("over-compressed (keep at least \(Int(minRetention * 100))% of words)")
        }

        // 3. Exact question count preservation
        let origQCount = original.filter { $0 == "?" }.count
        let candQCount = candidate.filter { $0 == "?" }.count
        if origQCount != candQCount {
            issues.append("preserve exact question count (\(origQCount))")
        }

        // 4. Preserve sentence punctuation
        let origPunctCount = original.filter { ".?!,".contains($0) }.count
        let candPunctCount = candidate.filter { ".?!,".contains($0) }.count
        if origPunctCount >= 2 && candPunctCount == 0 {
            issues.append("preserve sentence punctuation")
        }

        // 5. Exact negation count preservation
        let origNegCount = origNorm.filter { negationWords.contains($0) }.count
        let candNegCount = candNorm.filter { negationWords.contains($0) }.count
        if origNegCount != candNegCount {
            issues.append("preserve all negations verbatim")
        }

        // 6. Protected scope, modality, epistemic, causal, and pronoun markers (multiset counts)
        let protectedSet = style == .medium ? mediumProtectedSemantics : lightProtectedSemantics
        var origProtCounts: [String: Int] = [:]
        var candProtCounts: [String: Int] = [:]
        for w in origNorm where protectedSet.contains(w) { origProtCounts[w, default: 0] += 1 }
        for w in candNorm where protectedSet.contains(w) { candProtCounts[w, default: 0] += 1 }
        var droppedProtected = origProtCounts.keys.filter { (candProtCounts[$0] ?? 0) < (origProtCounts[$0] ?? 0) }.sorted()

        // Medium-mode contextual modality guards: prevent turning optional/goal/capability prompts into commands
        if style == .medium {
            let origWouldCount = origNorm.filter { $0 == "would" }.count
            let candWouldCount = candNorm.filter { $0 == "would" }.count
            if origQCount > 0 && origWouldCount > 0 && candWouldCount < origWouldCount {
                droppedProtected.append("would")
            }
            let origCanCount = origNorm.filter { $0 == "can" }.count
            let candCanCount = candNorm.filter { $0 == "can" }.count
            let hasYouOrWeCan = zip(origNorm, origNorm.dropFirst()).contains { ($0 == "you" || $0 == "we") && $1 == "can" }
            if (origQCount > 0 || hasYouOrWeCan) && origCanCount > 0 && candCanCount < origCanCount {
                droppedProtected.append("can")
            }
        }
        if !droppedProtected.isEmpty {
            issues.append("do not drop scope/modality/pronoun words: \(droppedProtected.prefix(5).joined(separator: ", "))")
        }

        // 7. Preserve numbers, URLs, file paths, and backticked identifiers verbatim
        let specialMissing = origTokens.filter { tok in
            let isSpecial = tok.contains("/") || tok.contains("://") || tok.contains("`")
                || tok.rangeOfCharacter(from: .decimalDigits) != nil
            guard isSpecial else { return false }
            let clean = tok.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:?!\"'()"))
            return !clean.isEmpty && !candLower.contains(clean.lowercased())
        }
        if !specialMissing.isEmpty {
            issues.append("keep verbatim: \(specialMissing.prefix(4).joined(separator: ", "))")
        }

        // 8. Preserve mid-sentence proper nouns
        var missingProper: [String] = []
        for (idx, tok) in origTokens.enumerated() where idx > 0 {
            let prev = origTokens[idx - 1]
            if prev.hasSuffix(".") || prev.hasSuffix("?") || prev.hasSuffix("!") { continue }
            let clean = tok.trimmingCharacters(in: .punctuationCharacters)
            guard clean.count >= 2, let first = clean.first, first.isUppercase, clean != "I", !clean.hasPrefix("I'") else {
                continue
            }
            if !candLower.contains(clean.lowercased()) {
                missingProper.append(clean)
            }
        }
        if !missingProper.isEmpty {
            issues.append("keep proper nouns: \(missingProper.prefix(4).joined(separator: ", "))")
        }

        // 9. Concrete noun & verb recall via NLTagger (at least 85% of distinct nouns/verbs >= 4 chars must survive)
        let origNouns = extractByPOS(original, target: .noun)
        if origNouns.count >= 3 {
            let preservedNouns = origNouns.filter { candLower.contains($0) }
            if Double(preservedNouns.count) / Double(origNouns.count) < 0.85 {
                let missing = origNouns.subtracting(preservedNouns).sorted().prefix(4)
                issues.append("keep nouns: \(missing.joined(separator: ", "))")
            }
        }
        let origVerbs = extractByPOS(original, target: .verb)
        if origVerbs.count >= 2 {
            let preservedVerbs = origVerbs.filter { candLower.contains($0) }
            if Double(preservedVerbs.count) / Double(origVerbs.count) < 0.85 {
                let missing = origVerbs.subtracting(preservedVerbs).sorted().prefix(4)
                issues.append("keep verbs: \(missing.joined(separator: ", "))")
            }
        }

        // 10. Content-word recall (at least 75% of distinct non-stopword stems must survive)
        let origContent = Set(origTokens.compactMap { stem($0) })
        if origContent.count >= 4 {
            let candContent = Set(candTokens.compactMap { stem($0) })
            let preserved = origContent.filter { candContent.contains($0) || candLower.contains($0) }
            if Double(preserved.count) / Double(origContent.count) < 0.75 {
                let missing = origContent.subtracting(preserved).sorted().prefix(5)
                issues.append("keep key concepts: \(missing.joined(separator: ", "))")
            }
        }

        return issues
    }

    private static func isSubsequence(_ sub: [String], of full: [String]) -> Bool {
        var i = 0
        for tok in full {
            if i < sub.count && tok == sub[i] {
                i += 1
            }
        }
        return i == sub.count
    }

    private static func normalize(_ tok: String) -> String {
        tok.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    private static func extractByPOS(_ text: String, target: NLTag) -> Set<String> {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        var found = Set<String>()
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass, options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            if tag == target {
                let w = text[range].lowercased()
                if w.count >= 4 && !stopWords.contains(w) {
                    found.insert(String(w.prefix(5)))
                }
            }
            return true
        }
        return found
    }

    private static func tokenize(_ s: String) -> [String] {
        s.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func stem(_ raw: String) -> String? {
        let clean = raw.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard clean.count >= 4, !stopWords.contains(clean) else { return nil }
        return String(clean.prefix(5))
    }
}
