import Foundation

public enum DictationHandoffState: String, Codable, Equatable, Sendable {
    case idle
    case recording
    case transcribing
    case ready
    case failed
}

public struct DictationHandoffRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let languageRawValue: String
    public let returnURLScheme: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        languageRawValue: String = "auto",
        returnURLScheme: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.languageRawValue = languageRawValue
        self.returnURLScheme = returnURLScheme
        self.createdAt = createdAt
    }
}

public struct DictationHandoffResult: Codable, Equatable, Sendable {
    public let requestID: UUID
    public let text: String
    public let languageLabel: String?
    public let errorMessage: String?
    public let completedAt: Date

    public init(
        requestID: UUID,
        text: String,
        languageLabel: String? = nil,
        errorMessage: String? = nil,
        completedAt: Date = Date()
    ) {
        self.requestID = requestID
        self.text = text
        self.languageLabel = languageLabel
        self.errorMessage = errorMessage
        self.completedAt = completedAt
    }
}

public struct DictationHandoffSnapshot: Codable, Equatable, Sendable {
    public var state: DictationHandoffState
    public var pendingRequest: DictationHandoffRequest?
    public var pendingResult: DictationHandoffResult?
    public var updatedAt: Date

    public init(
        state: DictationHandoffState = .idle,
        pendingRequest: DictationHandoffRequest? = nil,
        pendingResult: DictationHandoffResult? = nil,
        updatedAt: Date = Date()
    ) {
        self.state = state
        self.pendingRequest = pendingRequest
        self.pendingResult = pendingResult
        self.updatedAt = updatedAt
    }
}

/// Lightweight App Group handoff store coordinating dictation requests and transcripts
/// between the Bunuvi iOS companion app and custom keyboard extension (~50 MB RAM budget).
public final class DictationHandoffStore {
    public static let storageKey = "bunuvi.handoff.snapshot"

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(defaults: UserDefaults = UserDefaults(suiteName: BunuviSharedConstants.appGroupIdentifier) ?? .standard) {
        self.defaults = defaults
    }

    @discardableResult
    public func beginRequest(
        id: UUID = UUID(),
        languageRawValue: String = "auto",
        returnURLScheme: String? = nil,
        now: Date = Date()
    ) -> DictationHandoffRequest {
        let request = DictationHandoffRequest(
            id: id,
            languageRawValue: languageRawValue,
            returnURLScheme: returnURLScheme,
            createdAt: now
        )
        let snapshot = DictationHandoffSnapshot(
            state: .recording,
            pendingRequest: request,
            pendingResult: nil,
            updatedAt: now
        )
        save(snapshot)
        BunuviDarwinNotifier.post(name: BunuviSharedConstants.darwinStatusNotification)
        return request
    }

    public func markState(
        _ state: DictationHandoffState,
        requestID: UUID? = nil,
        errorMessage: String? = nil,
        now: Date = Date()
    ) {
        var snapshot = loadRawSnapshot() ?? DictationHandoffSnapshot()
        snapshot.state = state
        snapshot.updatedAt = now
        if state == .failed, let requestID {
            snapshot.pendingResult = DictationHandoffResult(
                requestID: requestID,
                text: "",
                languageLabel: nil,
                errorMessage: errorMessage ?? "Dictation failed",
                completedAt: now
            )
        }
        save(snapshot)
        BunuviDarwinNotifier.post(name: BunuviSharedConstants.darwinStatusNotification)
    }

    @discardableResult
    public func writeResult(
        requestID: UUID,
        text: String,
        languageLabel: String? = nil,
        errorMessage: String? = nil,
        now: Date = Date()
    ) -> DictationHandoffResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = DictationHandoffResult(
            requestID: requestID,
            text: trimmed,
            languageLabel: languageLabel,
            errorMessage: errorMessage,
            completedAt: now
        )
        let nextState: DictationHandoffState = errorMessage != nil ? .failed : .ready
        var snapshot = loadRawSnapshot() ?? DictationHandoffSnapshot()
        snapshot.state = nextState
        snapshot.pendingRequest = nil
        snapshot.pendingResult = result
        snapshot.updatedAt = now
        save(snapshot)
        BunuviDarwinNotifier.post(name: BunuviSharedConstants.darwinResultNotification)
        return result
    }

    public func currentSnapshot(now: Date = Date(), maxAge: TimeInterval = 300) -> DictationHandoffSnapshot {
        guard let snapshot = loadRawSnapshot() else { return DictationHandoffSnapshot(updatedAt: now) }
        if now.timeIntervalSince(snapshot.updatedAt) > maxAge {
            clear()
            return DictationHandoffSnapshot(updatedAt: now)
        }
        return snapshot
    }

    public func consumePendingResult(maxAge: TimeInterval = 300, now: Date = Date()) -> DictationHandoffResult? {
        guard var snapshot = loadRawSnapshot() else { return nil }
        if now.timeIntervalSince(snapshot.updatedAt) > maxAge {
            clear()
            return nil
        }
        guard let result = snapshot.pendingResult else { return nil }
        snapshot.pendingResult = nil
        if snapshot.state == .ready || snapshot.state == .failed {
            snapshot.state = .idle
        }
        snapshot.updatedAt = now
        save(snapshot)
        return result
    }

    public func clear() {
        defaults.removeObject(forKey: Self.storageKey)
    }

    private func loadRawSnapshot() -> DictationHandoffSnapshot? {
        guard let data = defaults.data(forKey: Self.storageKey) else { return nil }
        return try? decoder.decode(DictationHandoffSnapshot.self, from: data)
    }

    private func save(_ snapshot: DictationHandoffSnapshot) {
        guard let data = try? encoder.encode(snapshot) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
