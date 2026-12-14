import Foundation

struct DictationHistoryEntry: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let languageLabel: String?
    let createdAt: Date

    init(id: UUID = UUID(), text: String, languageLabel: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.languageLabel = languageLabel
        self.createdAt = createdAt
    }
}

enum DictationHistoryStore {
    static let storageKey = "dictationHistoryEntries"
    static let defaultVisibleCount = 5

    static func load(from defaults: UserDefaults, limit: DictationHistoryLimit) -> [DictationHistoryEntry] {
        guard limit != .off else {
            defaults.removeObject(forKey: storageKey)
            return []
        }
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([DictationHistoryEntry].self, from: data) else {
            return []
        }
        let capped = Array(decoded.prefix(limit.rawValue))
        if capped.count != decoded.count {
            save(capped, to: defaults)
        }
        return capped
    }

    static func record(
        text: String,
        languageLabel: String?,
        into existing: [DictationHistoryEntry],
        limit: DictationHistoryLimit,
        defaults: UserDefaults,
        now: Date = Date()
    ) -> [DictationHistoryEntry] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit != .off else {
            defaults.removeObject(forKey: storageKey)
            return []
        }
        guard !trimmed.isEmpty else { return Array(existing.prefix(limit.rawValue)) }

        var updated = existing.filter { $0.text != trimmed }
        let entry = DictationHistoryEntry(text: trimmed, languageLabel: languageLabel, createdAt: now)
        updated.insert(entry, at: 0)
        if updated.count > limit.rawValue {
            updated = Array(updated.prefix(limit.rawValue))
        }
        save(updated, to: defaults)
        return updated
    }

    static func enforcingLimit(
        _ limit: DictationHistoryLimit,
        on existing: [DictationHistoryEntry],
        defaults: UserDefaults
    ) -> [DictationHistoryEntry] {
        guard limit != .off else {
            defaults.removeObject(forKey: storageKey)
            return []
        }
        let capped = Array(existing.prefix(limit.rawValue))
        save(capped, to: defaults)
        return capped
    }

    static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: storageKey)
    }

    private static func save(_ entries: [DictationHistoryEntry], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
