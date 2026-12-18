import Foundation

public enum HistoryStatus: String, Codable, Sendable {
    case rawSaved = "raw_saved"
    case completed = "completed"
    case polishFailed = "polish_failed"
}

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let createdAt: Date
    public var durationSeconds: Double
    public var activeApp: String?
    public var rawText: String
    public var polishedText: String?
    public var audioPath: String?
    public var asrLatencyMs: Int?
    public var polishLatencyMs: Int?
    public var status: HistoryStatus
    public var errorMessage: String?

    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        durationSeconds: Double = 0,
        activeApp: String? = nil,
        rawText: String,
        polishedText: String? = nil,
        audioPath: String? = nil,
        asrLatencyMs: Int? = nil,
        polishLatencyMs: Int? = nil,
        status: HistoryStatus = .rawSaved,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.activeApp = activeApp
        self.rawText = rawText
        self.polishedText = polishedText
        self.audioPath = audioPath
        self.asrLatencyMs = asrLatencyMs
        self.polishLatencyMs = polishLatencyMs
        self.status = status
        self.errorMessage = errorMessage
    }

    public var preferredText: String {
        if let polished = polishedText, !polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return polished
        }
        return rawText
    }

    public var preview: String {
        let oneLine = preferredText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if oneLine.count <= 36 { return oneLine }
        return String(oneLine.prefix(36)) + "…"
    }
}

public final class HistoryStore: @unchecked Sendable {
    private let fileURL: URL
    private let recordingsDir: URL
    private let limit: Int
    private let keepRecordings: Int
    private let lock = NSLock()
    private var entries: [HistoryEntry] = []

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(
        fileURL: URL = EchoPaths.historyFile,
        recordingsDir: URL = EchoPaths.recordingsDirectory,
        limit: Int = 20,
        keepRecordings: Int = 5
    ) {
        self.fileURL = fileURL
        self.recordingsDir = recordingsDir
        self.limit = max(1, limit)
        self.keepRecordings = max(0, keepRecordings)
        self.entries = loadFromDisk()
    }

    public func recent() -> [HistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func upsert(_ entry: HistoryEntry) {
        lock.lock()
        defer { lock.unlock() }

        if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[idx] = entry
        } else {
            entries.insert(entry, at: 0)
        }
        if entries.count > limit {
            entries = Array(entries.prefix(limit))
        }
        saveToDiskLocked()
        pruneOldRecordingsLocked()
    }

    private func loadFromDisk() -> [HistoryEntry] {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }
        var parsed: [HistoryEntry] = []
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(HistoryEntry.self, from: data) {
                parsed.append(entry)
            }
        }
        parsed.sort { $0.createdAt > $1.createdAt }
        return Array(parsed.prefix(limit))
    }

    private func saveToDiskLocked() {
        let fm = FileManager.default
        let parent = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true)

        var lines: [String] = []
        for entry in entries {
            if let data = try? encoder.encode(entry),
               let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        let body = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        try? body.data(using: .utf8)?.write(to: fileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private func pruneOldRecordingsLocked() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: recordingsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let wavs = files.filter { $0.pathExtension.lowercased() == "wav" }
        guard wavs.count > keepRecordings else { return }

        let sorted = wavs.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        for old in sorted.dropFirst(keepRecordings) {
            try? fm.removeItem(at: old)
        }
    }
}
