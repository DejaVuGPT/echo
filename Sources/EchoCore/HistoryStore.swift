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
    public var audioWarning: String?

    // A clean pass-through can enter the WAV quota without having a polished draft.
    var isCleanCompletion: Bool {
        status == .completed && asrWarning == nil && audioWarning == nil && errorMessage == nil
    }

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

    var hasPolishedText: Bool {
        !(polishedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Compare mutable fields, not createdAt: ISO 8601 persistence drops fractional seconds.
    func matchesSnapshot(_ other: HistoryEntry) -> Bool {
        rawText == other.rawText && polishedText == other.polishedText && status == other.status &&
        activeApp == other.activeApp && audioPath == other.audioPath && asrWarning == other.asrWarning &&
        audioWarning == other.audioWarning && errorMessage == other.errorMessage &&
        polishLatencyMs == other.polishLatencyMs &&
        asrLatencyMs == other.asrLatencyMs && durationSeconds == other.durationSeconds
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
    let recordingsDir: URL
    // Writers may briefly take snapshotLock, never the reverse. No I/O under snapshotLock.
    private let transactionLock = NSLock()
    private var activeAudioPaths: Set<String> = []
    private let snapshotLock = NSLock()
    private var entries: [HistoryEntry] = []
    private var limit: Int
    private var keepRecordings: Int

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
        limit: Int = 1000,
        keepRecordings: Int = 1000
    ) {
        self.fileURL = fileURL
        self.recordingsDir = recordingsDir
        self.limit = max(1, limit)
        self.keepRecordings = max(0, keepRecordings)
        // Writes always reload under flock and propagate read errors before replacing anything.
        entries = (try? loadFromDisk()) ?? []
    }

    public func recent(limit maxCount: Int? = nil) -> [HistoryEntry] {
        recentPage(limit: maxCount ?? .max).items
    }

    public func recentPage(limit pageSize: Int) -> (items: [HistoryEntry], totalCount: Int) {
        let (snapshot, cap) = snapshotLock.withLock { (entries, limit) }
        let total = min(snapshot.count, cap)
        return (Array(snapshot.prefix(min(total, max(0, pageSize)))), total)
    }

    private func publish(_ snapshot: [HistoryEntry]) {
        snapshotLock.withLock { entries = snapshot }
    }

    public func updateRetention(limit: Int, keepRecordings: Int) {
        snapshotLock.withLock {
            self.limit = max(1, limit)
            self.keepRecordings = max(0, keepRecordings)
        }
    }

    public func registerActiveAudioPath(_ path: String) {
        transactionLock.withLock { _ = activeAudioPaths.insert(path) }
    }

    public func unregisterActiveAudioPath(_ path: String) {
        transactionLock.withLock { _ = activeAudioPaths.remove(path) }
    }

    public func upsert(_ entry: HistoryEntry) throws {
        _ = try commit(entry)
    }

    // The sibling lock survives atomic replacement of entries.jsonl. No network work under either lock.
    @discardableResult
    package func commit(
        _ proposed: HistoryEntry, replacing original: HistoryEntry? = nil,
        beforeFileLock: (() -> Void)? = nil
    ) throws -> HistoryEntry {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let fd = open(fileURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        beforeFileLock?()
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw posixError() }
        }
        defer { flock(fd, LOCK_UN) }

        if original != nil { try Task.checkCancellation() }
        let (snapshot, limit, keepRecordings) = snapshotLock.withLock { (entries, self.limit, self.keepRecordings) }
        var disk = try loadFromDisk()
        try recoverPromotionLocked(disk)
        var entry = proposed
        let index = disk.firstIndex { $0.id == entry.id }
        if let index {
            let current = disk[index]
            let base = original ?? snapshot.first(where: { $0.id == entry.id })
            let stale = base?.matchesSnapshot(current) != true
            let writesSuccess = entry.status == .completed && entry.hasPolishedText
            // Compare against the input snapshot, even if a concurrent writer refreshed our cache.
            // A successful result may supersede a failure, but never a newer successful result.
            if (current.hasPolishedText && !writesSuccess) || (stale && (current.hasPolishedText || !writesSuccess)) {
                publish(disk)
                return current
            }
            // A successful retry may race a pass-through that already moved the WAV.
            // Text updates must not undo that move or clear persisted recording warnings.
            if stale && writesSuccess { entry.audioPath = current.audioPath }
            entry.audioWarning = current.audioWarning ?? entry.audioWarning
            entry.asrWarning = current.asrWarning ?? entry.asrWarning
            disk.remove(at: index)
        } else if original != nil {
            // First polish and retries are updates only. Do not promote audio for an evicted draft.
            publish(disk)
            throw CocoaError(.fileNoSuchFile)
        }

        let pending = try promoteIfCleanLocked(&entry)
        disk.insert(entry, at: min(index ?? 0, limit - 1))
        let next = Array(disk.prefix(limit))
        do {
            try saveToDiskLocked(next, isConditionalUpdate: original != nil)
            publish(next)
        } catch {
            if let pending, let path = entry.audioPath {
                // Leave the marker in place if rollback fails; the next writer must recover before pruning.
                if renamex_np(path, pending.path, UInt32(RENAME_EXCL)) == 0 {
                    try? fm.removeItem(at: promotionMarker)
                }
            }
            throw error
        }
        if pending != nil { try? fm.removeItem(at: promotionMarker) }
        pruneOldRecordingsLocked(entries: next, keepRecordings: keepRecordings)
        return entry
    }

    private var pendingDir: URL { recordingsDir.appendingPathComponent("pending", isDirectory: true) }
    private var promotionMarker: URL { pendingDir.appendingPathComponent(".promoting") }

    private func promoteIfCleanLocked(_ entry: inout HistoryEntry) throws -> URL? {
        guard entry.isCleanCompletion, let path = entry.audioPath,
              !entry.id.isEmpty, !entry.id.contains("/"), !entry.id.contains("\0") else { return nil }
        let name = entry.id + ".wav"
        let source = pendingDir.appendingPathComponent(name)
        guard URL(fileURLWithPath: path).standardizedFileURL == source.standardizedFileURL else {
            return nil // Legacy recordings already live at the top level.
        }
        let target = recordingsDir.appendingPathComponent(name)
        try Data(entry.id.utf8).write(to: promotionMarker, options: .atomic)
        guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = posixError()
            try? FileManager.default.removeItem(at: promotionMarker)
            throw error
        }
        entry.audioPath = target.path
        return source
    }

    // A crash between the two atomic renames must not turn the only WAV into a prune candidate.
    private func recoverPromotionLocked(_ disk: [HistoryEntry]) throws {
        let id: String
        do { id = try String(contentsOf: promotionMarker, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return }
        guard !id.isEmpty, !id.contains("/"), !id.contains("\0") else { throw CocoaError(.fileReadCorruptFile) }
        let source = pendingDir.appendingPathComponent(id + ".wav")
        let target = recordingsDir.appendingPathComponent(id + ".wav")
        let committed = disk.contains {
            $0.id == id && $0.isCleanCompletion && $0.audioPath == target.path
        }
        if !committed && !FileManager.default.fileExists(atPath: source.path) {
            guard renamex_np(target.path, source.path, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
        }
        try FileManager.default.removeItem(at: promotionMarker)
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func loadFromDisk() throws -> [HistoryEntry] {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        // Decode per line: a damaged record (even invalid UTF-8) must not hide its neighbours.
        return data.split(separator: 0x0A).compactMap { line in
            guard var entry = try? decoder.decode(HistoryEntry.self, from: Data(line)) else { return nil }
            // Older raw drafts stored WAV close failures only in errorMessage.
            if entry.status == .rawSaved, entry.audioWarning == nil,
               let error = entry.errorMessage, error != entry.asrWarning {
                entry.audioWarning = error
            }
            return entry
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveToDiskLocked(_ next: [HistoryEntry], isConditionalUpdate: Bool) throws {
        var data = Data()
        for entry in next {
            data.append(try encoder.encode(entry))
            data.append(0x0A)
        }
        // Apply permissions before publishing. A failure must not leave a new snapshot pointing
        // at a WAV that the caller will move back to pending.
        let temp = fileURL.appendingPathExtension(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        if isConditionalUpdate { try Task.checkCancellation() }
        guard rename(temp.path, fileURL.path) == 0 else { throw posixError() }
    }

    private func pruneOldRecordingsLocked(entries: [HistoryEntry], keepRecordings: Int) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: recordingsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var protected = activeAudioPaths
        for entry in entries where !entry.isCleanCompletion {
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
