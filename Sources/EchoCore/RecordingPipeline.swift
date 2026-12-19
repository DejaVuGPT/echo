import Foundation

public enum PipelineStage: Sendable, Equatable {
    case finalizingASR(liveChars: Int)
    case polishing(PolishProgress)
}

public struct PipelineCompletion: Sendable {
    public let entry: HistoryEntry
    public let textToOutput: String
    public let usedRawFallback: Bool
    public let chunkCount: Int

    public init(entry: HistoryEntry, textToOutput: String, usedRawFallback: Bool, chunkCount: Int = 1) {
        self.entry = entry
        self.textToOutput = textToOutput
        self.usedRawFallback = usedRawFallback
        self.chunkCount = chunkCount
    }
}

package protocol RealtimeASRSession: Sendable {
    var currentLiveCharCount: Int { get async }
    func start() async throws
    func sendAudioChunk(_ pcmChunk: Data) async
    func finish(waitTimeoutSeconds: Double) async throws -> ASRResult
    func cancel() async
}

extension DashScopeRealtimeASR: RealtimeASRSession {}

package typealias PolishHandler = @Sendable (
    String, String?, String?, (@Sendable (PolishProgress) -> Void)?
) async throws -> PolishResult

package typealias ASRFactory = @Sendable (
    ASRConfig, String, (@Sendable (String) -> Void)?, (@Sendable (String) -> Void)?
) -> any RealtimeASRSession

package typealias PolisherFactory = @Sendable (LLMConfig, Vocab) -> PolishHandler

/// Manages one recording -> realtime ASR -> raw persistence -> LLM polish lifecycle.
public actor RecordingPipeline {
    private let config: EchoConfig
    private let historyStore: HistoryStore
    private let onLiveText: (@Sendable (String) -> Void)?
    private let onLog: (@Sendable (String) -> Void)?

    private let recordingsDirectory: URL
    private let asrFactory: ASRFactory
    private let polisherFactory: PolisherFactory

    private var asrClient: (any RealtimeASRSession)?
    private var wavWriter: WAVWriter?
    private var currentVocab: Vocab = Vocab()
    private var currentActiveApp: String?
    private var currentEntryID: String = ""
    private var startedAt: Date?

    public init(
        config: EchoConfig,
        historyStore: HistoryStore,
        onLiveText: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            config: config, historyStore: historyStore, recordingsDirectory: EchoPaths.recordingsDirectory,
            onLiveText: onLiveText, onLog: onLog,
            asrFactory: { DashScopeRealtimeASR(config: $0, corpusText: $1, onUpdate: $2, onLog: $3) },
            polisherFactory: Self.defaultPolisherFactory
        )
    }

    private static let defaultPolisherFactory: PolisherFactory = { config, vocab in
        let polisher = OpenAICompatiblePolisher(config: config, vocab: vocab)
        return { raw, app, history, progress in
            try await polisher.polish(rawTranscript: raw, activeApp: app, recentHistory: history, onProgress: progress)
        }
    }

    package init(
        config: EchoConfig,
        historyStore: HistoryStore,
        recordingsDirectory: URL,
        onLiveText: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil,
        asrFactory: @escaping ASRFactory,
        polisherFactory: @escaping PolisherFactory
    ) {
        self.recordingsDirectory = recordingsDirectory
        self.asrFactory = asrFactory
        self.polisherFactory = polisherFactory
        self.config = config
        self.historyStore = historyStore
        self.onLiveText = onLiveText
        self.onLog = onLog
    }

    public func start(activeApp: String?) async throws {
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        self.currentVocab = vocab
        self.currentActiveApp = activeApp
        self.currentEntryID = UUID().uuidString
        self.startedAt = Date()

        let audioURL = recordingsDirectory.appendingPathComponent("\(currentEntryID).wav")
        self.wavWriter = try? WAVWriter(url: audioURL)

        let asr = asrFactory(config.asr, vocab.asrCorpusText(), onLiveText, onLog)
        self.asrClient = asr
        try await asr.start()
    }

    public func updateActiveApp(_ activeApp: String?) {
        self.currentActiveApp = activeApp
    }

    public func appendAudio(_ pcmChunk: Data) async {
        wavWriter?.append(pcmChunk)
        if let asr = asrClient {
            await asr.sendAudioChunk(pcmChunk)
        }
    }

    public func cancel() async {
        if let asr = asrClient {
            await asr.cancel()
        }
        asrClient = nil
        if let writer = wavWriter {
            writer.close()
            try? FileManager.default.removeItem(at: writer.url)
        }
        wavWriter = nil
    }

    public func finishAndPolish(
        skipPolish: Bool = false,
        onStage: (@Sendable (PipelineStage) -> Void)? = nil
    ) async throws -> PipelineCompletion? {
        guard let asr = asrClient else { return nil }
        defer {
            asrClient = nil
            wavWriter = nil
        }

        let audioPath = wavWriter?.url.path
        let audioDuration = wavWriter?.durationSeconds ?? Date().timeIntervalSince(startedAt ?? Date())
        wavWriter?.close()

        let liveChars = await asr.currentLiveCharCount
        onStage?(.finalizingASR(liveChars: liveChars))

        let asrResult = try await asr.finish(waitTimeoutSeconds: 6.0)
        let raw = asrResult.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            if let path = audioPath {
                try? FileManager.default.removeItem(atPath: path)
            }
            return nil
        }

        // Persist raw ASR transcript immediately BEFORE calling LLM so long monologues are never lost.
        var entry = HistoryEntry(
            id: currentEntryID,
            createdAt: startedAt ?? Date(),
            durationSeconds: audioDuration,
            activeApp: currentActiveApp,
            rawText: raw,
            polishedText: nil,
            audioPath: audioPath,
            asrLatencyMs: asrResult.finishLatencyMs,
            polishLatencyMs: nil,
            status: .rawSaved,
            errorMessage: nil
        )
        historyStore.upsert(entry)

        if skipPolish || !config.llm.enabled {
            entry.polishedText = raw
            entry.status = .completed
            historyStore.upsert(entry)
            return PipelineCompletion(entry: entry, textToOutput: raw, usedRawFallback: false, chunkCount: 1)
        }

        try Task.checkCancellation()

        let recentHistory = RecentHistoryContext.build(
            rawTranscript: raw,
            activeApp: currentActiveApp,
            entries: historyStore.recent(),
            excludeEntryID: currentEntryID
        )

        let polish = polisherFactory(config.llm, currentVocab)
        do {
            let polishResult = try await polish(raw, currentActiveApp, recentHistory) { progress in
                onStage?(.polishing(progress))
            }
            entry.polishedText = polishResult.text
            entry.polishLatencyMs = polishResult.latencyMs
            entry.status = .completed
            entry.errorMessage = nil
            historyStore.upsert(entry)
            return PipelineCompletion(
                entry: entry,
                textToOutput: polishResult.text,
                usedRawFallback: false,
                chunkCount: polishResult.chunkCount
            )
        } catch is CancellationError {
            // Keep entry cleanly persisted as `rawSaved` in history so user never loses raw speech.
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            entry.status = .polishFailed
            entry.errorMessage = error.localizedDescription
            historyStore.upsert(entry)
            if config.fallbackToRawOnPolishError {
                return PipelineCompletion(entry: entry, textToOutput: raw, usedRawFallback: true, chunkCount: 1)
            }
            throw error
        }
    }

    public static func retryPolish(
        entry: HistoryEntry,
        config: EchoConfig,
        historyStore: HistoryStore,
        onProgress: (@Sendable (PolishProgress) -> Void)? = nil
    ) async throws -> HistoryEntry {
        try await retryPolish(
            entry: entry, config: config, historyStore: historyStore, onProgress: onProgress,
            polisherFactory: defaultPolisherFactory
        )
    }

    package static func retryPolish(
        entry: HistoryEntry,
        config: EchoConfig,
        historyStore: HistoryStore,
        onProgress: (@Sendable (PolishProgress) -> Void)? = nil,
        polisherFactory: PolisherFactory
    ) async throws -> HistoryEntry {
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let recentHistory = RecentHistoryContext.build(
            rawTranscript: entry.rawText,
            activeApp: entry.activeApp,
            entries: historyStore.recent(),
            now: entry.createdAt,
            excludeEntryID: entry.id
        )
        let polish = polisherFactory(config.llm, vocab)
        var updated = entry
        do {
            let result = try await polish(entry.rawText, entry.activeApp, recentHistory, onProgress)
            updated.polishedText = result.text
            updated.polishLatencyMs = result.latencyMs
            updated.status = .completed
            updated.errorMessage = nil
            historyStore.upsert(updated)
            return updated
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            updated.status = .polishFailed
            updated.errorMessage = error.localizedDescription
            historyStore.upsert(updated)
            throw error
        }
    }
}
