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

/// Manages one recording -> realtime ASR -> raw persistence -> LLM polish lifecycle.
public actor RecordingPipeline {
    private let config: EchoConfig
    private let historyStore: HistoryStore
    private let onLiveText: (@Sendable (String) -> Void)?
    private let onLog: (@Sendable (String) -> Void)?

    private var asrClient: DashScopeRealtimeASR?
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

        let audioURL = EchoPaths.recordingsDirectory.appendingPathComponent("\(currentEntryID).wav")
        self.wavWriter = try? WAVWriter(url: audioURL)

        let asr = DashScopeRealtimeASR(
            config: config.asr,
            corpusText: vocab.asrCorpusText(),
            onUpdate: onLiveText,
            onLog: onLog
        )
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

        let asrResult = try await asr.finish()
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

        let polisher = OpenAICompatiblePolisher(config: config.llm, vocab: currentVocab)
        do {
            let polishResult = try await polisher.polish(
                rawTranscript: raw,
                activeApp: currentActiveApp,
                recentHistory: recentHistory,
                onProgress: { progress in
                    onStage?(.polishing(progress))
                }
            )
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
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let recentHistory = RecentHistoryContext.build(
            rawTranscript: entry.rawText,
            activeApp: entry.activeApp,
            entries: historyStore.recent(),
            now: entry.createdAt,
            excludeEntryID: entry.id
        )
        let polisher = OpenAICompatiblePolisher(config: config.llm, vocab: vocab)
        var updated = entry
        do {
            let result = try await polisher.polish(
                rawTranscript: entry.rawText,
                activeApp: entry.activeApp,
                recentHistory: recentHistory,
                onProgress: onProgress
            )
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
