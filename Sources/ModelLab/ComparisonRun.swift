import Foundation

struct TranscriptScore: Codable, Equatable {
    let referenceWords: Int
    let substitutions: Int
    let deletions: Int
    let insertions: Int
    let characterErrors: Int
    let referenceCharacters: Int
    let exactMatch: Bool
    var wer: Double { Double(substitutions + deletions + insertions) / Double(max(1, referenceWords)) }
    var cer: Double { Double(characterErrors) / Double(max(1, referenceCharacters)) }

    static func words(_ text: String) -> [String] {
        text.precomposedStringWithCanonicalMapping.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func compare(reference: String, transcript: String) -> Self {
        let expected = words(reference), actual = words(transcript)
        struct Edits {
            var substitutions = 0, deletions = 0, insertions = 0
            var count: Int { substitutions + deletions + insertions }
        }
        var row = (0...actual.count).map { Edits(insertions: $0) }
        for (i, word) in expected.enumerated() {
            var next = [Edits(deletions: i + 1)]
            for (j, other) in actual.enumerated() {
                if word == other { next.append(row[j]); continue }
                var sub = row[j]; sub.substitutions += 1
                var del = row[j + 1]; del.deletions += 1
                var ins = next[j]; ins.insertions += 1
                next.append([sub, del, ins].min { $0.count < $1.count }!)
            }
            row = next
        }
        let edits = row.last!
        let ref = Array(expected.joined(separator: " ")), hyp = Array(actual.joined(separator: " "))
        var distances = Array(0...hyp.count)
        for (i, character) in ref.enumerated() {
            var next = [i + 1]
            for (j, other) in hyp.enumerated() {
                next.append(character == other ? distances[j] : 1 + min(distances[j], distances[j + 1], next[j]))
            }
            distances = next
        }
        return Self(referenceWords: expected.count, substitutions: edits.substitutions,
                    deletions: edits.deletions, insertions: edits.insertions,
                    characterErrors: distances.last!, referenceCharacters: ref.count,
                    exactMatch: reference.trimmingCharacters(in: .whitespacesAndNewlines) == transcript.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct ComparisonResult: Codable, Identifiable {
    let id: UUID
    let model: String
    let mode: String
    let iteration: Int
    let text: String
    let seconds: Double
    let loadSeconds: Double
    let peakRSS: Int64
    let score: TranscriptScore
    var streaming: StreamingMetrics? = nil
}

struct ComparisonRun: Codable, Identifiable {
    var schemaVersion = 1
    var id = UUID()
    var date = Date()
    var title: String
    var reference: String
    var language: String
    var models: [String]
    var mode: String
    var repetitions: Int
    var audioSeconds: Double
    var audioSHA256: String
    var executableSHA256: String
    var system: String
    var physicalMemory: UInt64
    var processorCount: Int
    var status = "Running"
    var results: [ComparisonResult] = []
    var errors: [String] = []
    var importedReport: String? = nil
    var hardwareModel: String? = nil
    var chip: String? = nil
    var thermalState: Int? = nil
    var lowPowerMode: Bool? = nil
}

struct ComparisonStore {
    static let defaultRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Model Lab/Comparisons", isDirectory: true)
    let root: URL
    private let legacyRoot: URL?

    init(root: URL = Self.defaultRoot, legacyRoot: URL? = nil) {
        self.root = root
        self.legacyRoot = legacyRoot ?? (root == Self.defaultRoot
            ? root.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Bunuvi/Comparisons", isDirectory: true)
            : nil)
    }

    func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func save(_ run: ComparisonRun) throws {
        let directory = directory(for: run.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(run).write(to: directory.appendingPathComponent("run.json"), options: .atomic)
    }
    func load() throws -> [ComparisonRun] {
        // Copy once on first launch. Keep the original history and never replace
        // an existing standalone history folder.
        if let legacyRoot, !FileManager.default.fileExists(atPath: root.path),
           FileManager.default.fileExists(atPath: legacyRoot.path) {
            try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: legacyRoot, to: root)
        }
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var runs: [ComparisonRun] = []
        for folder in folders {
            let file = folder.appendingPathComponent("run.json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            var run = try JSONDecoder().decode(ComparisonRun.self, from: Data(contentsOf: file))
            if run.status == "Running" { run.status = "Interrupted" }
            runs.append(run)
        }
        return runs.sorted { $0.date > $1.date }
    }
}

enum ComparisonPassages: String, CaseIterable, Identifiable {
    case english = "English", spanish = "Español", mixed = "Mixed Spanish / English"
    var id: String { rawValue }
    var text: String {
        switch self {
        case .english:
            return "Tomorrow at nine thirty, I have a meeting with Elena to review the project. We need to finish three tasks: update the design, check the microphone, and send the final report. The budget is two thousand five hundred dollars. Please save the document in the shared folder. I thought the delivery was on Thursday, but it is actually Friday. Can you confirm the address before we leave? After the meeting, I will buy coffee and call my brother."
        case .spanish:
            return "Mañana a las nueve y media tengo una reunión con Elena para revisar el proyecto. Necesitamos terminar tres tareas: actualizar el diseño, comprobar el micrófono y enviar el informe final. El presupuesto es de dos mil quinientos pesos. Por favor, guarda el documento en la carpeta compartida. Pensé que la entrega era el jueves, pero en realidad es el viernes. ¿Puedes confirmar la dirección antes de salir? Después de la reunión, voy a comprar café y llamar a mi hermano."
        case .mixed:
            return "Mañana tenemos una reunión para revisar el proyecto. Please check the microphone before we start. Elena va a presentar el diseño y después vamos a revisar los cambios. The deadline is Friday at nine thirty. Necesitamos guardar el documento en la carpeta compartida. I thought we had three tasks left, but there are actually five. ¿Puedes confirmar la dirección? After the meeting, voy a comprar café y llamar a mi hermano. Let me know when the final report is ready."
        }
    }
}
