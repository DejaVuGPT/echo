import Foundation

public enum HistoryStatus: String, Codable, Sendable {
    case asrFailed = "asr_failed"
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
    /// Persists independently of polish success, including after retries.
    public var asrWarning: String?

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
    private var limit: Int
    private var keepRecordings: Int
    private var activeAudioPaths: Set<String> = []
    private var unsavedAudioPaths: Set<String> = []
    private var loadError: Error?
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
        do {
            entries = try loadFromDisk()
        } catch CocoaError.fileReadNoSuchFile {
            // First launch.
        } catch {
            // Never replace an unreadable history with an empty snapshot.
            loadError = error
        }
    }

    public func recent() -> [HistoryEntry] {
        lock.withLock { Array(entries.prefix(limit)) }
    }

    public func updateRetention(limit: Int, keepRecordings: Int) {
        lock.withLock {
            self.limit = max(1, limit)
            self.keepRecordings = max(0, keepRecordings)
        }
    }

    public func registerActiveAudioPath(_ path: String) {
        lock.withLock { _ = activeAudioPaths.insert(path) }
    }

    public func unregisterActiveAudioPath(_ path: String) {
        lock.withLock { _ = activeAudioPaths.remove(path) }
    }

    // A cancelled ASR finish leaves no history entry to protect its finalized recording.
    func protectUnsavedAudioPath(_ path: String) {
        lock.withLock { _ = unsavedAudioPaths.insert(path) }
    }

    public func upsert(_ entry: HistoryEntry) throws {
        lock.lock()
        defer { lock.unlock() }

        var next = Array(entries.prefix(limit))
        if let idx = next.firstIndex(where: { $0.id == entry.id }) {
            next[idx] = entry
        } else {
            next.insert(entry, at: 0)
            if next.count > limit { next.removeLast() }
        }
        do {
            if let loadError { throw loadError }
            try saveToDiskLocked(next)
        } catch {
            if let path = entry.audioPath { unsavedAudioPaths.insert(path) }
            throw error
        }
        entries = next
        if let path = entry.audioPath { unsavedAudioPaths.remove(path) }
        pruneOldRecordingsLocked()
    }

    private func loadFromDisk() throws -> [HistoryEntry] {
        let data = try Data(contentsOf: fileURL)
        // Decode per line: a damaged record (even invalid UTF-8) must not hide its neighbours.
        return data.split(separator: 0x0A).compactMap { line in
            try? decoder.decode(HistoryEntry.self, from: Data(line))
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveToDiskLocked(_ next: [HistoryEntry]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var data = Data()
        for entry in next {
            data.append(try encoder.encode(entry))
            data.append(0x0A)
        }
        try data.write(to: fileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        let attributes = try fm.attributesOfItem(atPath: fileURL.path)
        guard attributes[.posixPermissions] as? Int == 0o600 else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
    }

    private func pruneOldRecordingsLocked() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: recordingsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var protected = activeAudioPaths.union(unsavedAudioPaths)
        for entry in entries where entry.status != .completed || entry.asrWarning != nil {
            if let path = entry.audioPath { protected.insert(path) }
        }
        // Directory enumeration on macOS can return /private/var/... for /var/... inputs.
        let protectedPaths = Set(protected.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let wavs = files.filter {
            $0.pathExtension.lowercased() == "wav" && !protectedPaths.contains($0.standardizedFileURL.path)
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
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
