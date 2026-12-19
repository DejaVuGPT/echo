import EchoCore
import Foundation

private actor Signal {
    private var signalled = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if !signalled {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    func signal() {
        signalled = true
        waiter?.resume()
        waiter = nil
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private struct TestASR: RealtimeASRSession {
    var text = "离线"
    var confirmed = true
    var dropped = 0
    var transportError = false
    var started: Flag?
    var send: @Sendable (Data) async -> Void = { _ in }
    var onFinish: @Sendable () async throws -> Void = {}
    var onCancel: @Sendable () async -> Void = {}

    var currentLiveCharCount: Int { text.count }
    func start() async throws { started?.set() }
    func sendAudioChunk(_ pcmChunk: Data) async { await send(pcmChunk) }
    func cancel() async { await onCancel() }
    func finish(waitTimeoutSeconds: Double) async throws -> ASRResult {
        try await onFinish()
        return ASRResult(
            transcript: text, segmentCount: 1, reconnectCount: 0, finishLatencyMs: 1,
            serverConfirmedFinish: confirmed, droppedAudioBytes: dropped, encounteredTransportError: transportError
        )
    }
}

private struct RecordingFixture: Sendable {
    let recordings: URL
    let file: URL
    let store: HistoryStore
    var config: EchoConfig
    let pcm = Data([1, 2, 3, 4])

    init(_ root: URL, keep: Int = 0) throws {
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        recordings = dir.appendingPathComponent("recordings")
        file = dir.appendingPathComponent("entries.jsonl")
        store = HistoryStore(fileURL: file, recordingsDir: recordings, keepRecordings: keep)
        config = EchoConfig(vocabPath: dir.appendingPathComponent("vocab.txt").path)
    }

    func pipeline(
        asr: TestASR = TestASR(),
        polish: @escaping PolishHandler = { raw, _, _, _ in PolishResult(text: raw + "。", latencyMs: 2) }
    ) -> RecordingPipeline {
        RecordingPipeline(
            config: config, historyStore: store, recordingsDirectory: recordings,
            asrFactory: { _, _, _, _ in asr }, polisherFactory: { _, _ in polish }
        )
    }

    func record(_ pipe: RecordingPipeline) async throws {
        try await pipe.start(activeApp: "Echo")
        await pipe.appendAudio(pcm)
    }

    func diskEntry() throws -> HistoryEntry {
        let reopened = HistoryStore(fileURL: file, recordingsDir: recordings)
        guard let saved = reopened.recent().first else { throw TestFailure(description: "missing disk entry") }
        return saved
    }

    func wavs() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
    }

    func verifyAudio(_ entry: HistoryEntry) throws {
        guard let path = entry.audioPath else { throw TestFailure(description: "missing WAV path") }
        try expect(try AudioFormat.readPCM16(from: URL(fileURLWithPath: path)) == pcm, "lost recorded audio")
    }
}

private func expectedFailure<T>(_ body: () async throws -> T) async throws -> Error {
    do {
        _ = try await body()
    } catch {
        return error
    }
    throw TestFailure(description: "expected operation to fail")
}

extension TestRunner {
    func recordingPipelineTests() async {
        await runTest("injectedRecordingAndRetry") {
            let recordings = root.appendingPathComponent("injected-recordings")
            let history = HistoryStore(fileURL: root.appendingPathComponent("entries.jsonl"), recordingsDir: recordings)
            let config = EchoConfig(vocabPath: root.appendingPathComponent("pipeline-vocab.txt").path)
            let pipeline = RecordingPipeline(
                config: config, historyStore: history, recordingsDirectory: recordings,
                asrFactory: { _, _, _, _ in TestASR() },
                polisherFactory: { _, _ in
                    { raw, app, _, _ in PolishResult(text: raw + (app ?? ""), latencyMs: 1) }
                }
            )
            try await pipeline.start(activeApp: "Echo")
            let pcm = Data(repeating: 0, count: 320)
            await pipeline.appendAudio(pcm)
            guard let result = try await pipeline.finishAndPolish() else {
                throw TestFailure(description: "expected injected result")
            }
            try expect(result.textToOutput == "离线Echo", "injected polisher was not called")
            let wav = recordings.appendingPathComponent(result.entry.id + ".wav")
            try expect(try AudioFormat.readPCM16(from: wav) == pcm, "recording directory injection failed")
            let updated = try await RecordingPipeline.retryPolish(
                entry: result.entry, config: config, historyStore: history,
                polisherFactory: { _, _ in
                    { raw, _, _, _ in PolishResult(text: raw + "重试", latencyMs: 2) }
                }
            )
            try expect(updated.polishedText == "离线重试", "retry did not use injected polisher")
            let reopened = HistoryStore(fileURL: root.appendingPathComponent("entries.jsonl"), recordingsDir: recordings)
            try expect(reopened.recent().first?.preferredText == "离线重试", "retry not saved")
        }

        await runTest("pipelinePublicStartRejectsMissingKeyAndCleansRecording") {
            var f = try RecordingFixture(root)
            f.config.asr.apiKeyEnv = "ECHO_UNSET_\(UUID())"
            let pipe = RecordingPipeline(config: f.config, historyStore: f.store)
            for _ in 0..<2 {
                let error = try await expectedFailure { try await pipe.start(activeApp: "Echo") }
                guard case ASRError.missingAPIKey(let env) = error else {
                    throw TestFailure(description: "failed start left a busy pipeline or lost its error")
                }
                try expect(env == f.config.asr.apiKeyEnv, "wrong missing key hint")
                try expect(try f.wavs().isEmpty && f.store.recent().isEmpty, "failed start left an empty draft")
            }
        }

        await runTest("pipelinePublicRetryFailsBeforeTransportWithoutCredentials") {
            var f = try RecordingFixture(root)
            f.config.llm.apiKeyEnv = "ECHO_UNSET_\(UUID())"
            let entry = HistoryEntry(rawText: "保留这份原文")
            try f.store.upsert(entry)
            let error = try await expectedFailure {
                try await RecordingPipeline.retryPolish(entry: entry, config: f.config, historyStore: f.store)
            }
            guard case PolishError.missingAPIKey(let env) = error else {
                throw TestFailure(description: "missing polish key was not reported")
            }
            let disk = try f.diskEntry()
            try expect(env == f.config.llm.apiKeyEnv && disk.errorMessage == error.localizedDescription, "missing retry hint")
            try expect(disk.status == .polishFailed && disk.preferredText == entry.rawText, "lost raw draft after retry")
        }

        await runTest("pipelinePublishesUpdatedContextAndOrderedProgress") {
            let f = try RecordingFixture(root)
            let rawSaved = Flag()
            let progressed = Flag()
            let progress = PolishProgress(generatedChars: 1, totalSourceChars: 2, previewText: "离",
                                          chunkCount: 1, completedChunks: 0)
            let pipe = f.pipeline { raw, app, _, publish in
                try expect(app == "Echo - 标题", "late window title did not reach polisher")
                publish?(progress)
                return PolishResult(text: raw + "。", latencyMs: 2)
            }
            try await f.record(pipe)
            let duplicate = try await expectedFailure { try await pipe.start(activeApp: "other") }
            try expect(duplicate.localizedDescription == "录音尚未结束", "second start replaced active pipeline")
            await pipe.updateActiveApp("Echo - 标题")
            let result = try await pipe.finishAndPolish { stage in
                if case .rawSaved(let entry) = stage, entry.activeApp == "Echo - 标题" { rawSaved.set() }
                if case .polishing(let value) = stage, rawSaved.isSet, value == progress { progressed.set() }
            }
            try expect(progressed.isSet && result?.textToOutput == "离线。", "missing or out-of-order progress")
            try expect(try f.diskEntry().activeApp == "Echo - 标题", "history did not retain updated window title")
        }

        await runTest("pipelineDefaultsToHistoryStoreRecordingDirectory") {
            let f = try RecordingFixture(root, keep: 1)
            let pipe = RecordingPipeline(
                config: f.config, historyStore: f.store,
                asrFactory: { _, _, _, _ in TestASR() },
                polisherFactory: { _, _ in { raw, _, _, _ in PolishResult(text: raw, latencyMs: 0) } }
            )
            try await f.record(pipe)
            _ = try await pipe.finishAndPolish(skipPolish: true)
            let saved = try f.diskEntry()
            let wav = f.recordings.appendingPathComponent(saved.id + ".wav")
            try expect(saved.audioPath == wav.path, "replay escaped its isolated store")
            try f.verifyAudio(saved)
        }

        await runTest("pipelineRetrySessionDoesNotStartRecording") {
            let f = try RecordingFixture(root)
            let started = Flag()
            let pipe = f.pipeline(asr: TestASR(started: started))
            let entry = HistoryEntry(rawText: "原文")
            try f.store.upsert(entry)
            let updated = try await pipe.retryPolish(entry: entry)
            try expect(updated.preferredText == "原文。", "retry used the wrong polisher")
            try expect(!started.isSet && !FileManager.default.fileExists(atPath: f.recordings.path),
                       "history retry started a recording")
        }

        await runTest("pipelineSynchronousTerminationFlush") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline()
            try await f.record(pipe)
            let tail = Data([5, 6])
            await pipe.appendAudio(tail)
            guard let wav = try f.wavs().first else { throw TestFailure(description: "no active recording") }
            // No await or actor hop between termination and the strict WAV read.
            try pipe.flushActiveWAVForTermination()
            try expect(try AudioFormat.readPCM16(from: wav) == f.pcm + tail, "termination lost the final PCM")
            try pipe.flushActiveWAVForTermination()
            await pipe.cancel(keepingAudio: true)
            try f.store.upsert(HistoryEntry(rawText: "next"))
            try expect(try AudioFormat.readPCM16(from: wav) == f.pcm + tail, "cleanup deleted terminated WAV")
        }

        await runTest("pipelineCaptureInterruptionKeepsAudioEvenWithConfirmedSilence") {
            for text in ["", "中断前的原文"] {
                let f = try RecordingFixture(root)
                let called = Flag()
                let pipe = f.pipeline(asr: TestASR(text: text)) { _, _, _, _ in
                    called.set()
                    return PolishResult(text: "unexpected", latencyMs: 0)
                }
                try await f.record(pipe)
                if text.isEmpty {
                    let error = try await expectedFailure { try await pipe.finishAndPolish(captureInterrupted: true) }
                    try expect(error.localizedDescription.contains("采集中断"), "missing interruption reason")
                } else {
                    let result = try await pipe.finishAndPolish(captureInterrupted: true)
                    try expect(result?.entry.asrWarning?.contains("采集中断") == true, "missing capture warning")
                }
                let saved = try f.diskEntry()
                try expect(saved.rawText == text && !called.isSet, "interrupted draft changed")
                try expect(saved.status == (text.isEmpty ? .asrFailed : .completed), "incorrect interrupted status")
                try f.store.upsert(HistoryEntry(rawText: "next"))
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineRawSavedOnDiskBeforePolishAndLateCancellation") {
            let f = try RecordingFixture(root)
            let stageSeen = Flag()
            let entered = Signal()
            let release = Signal()
            let pipe = f.pipeline { _, _, _, _ in
                await entered.signal()
                await release.wait() // Deliberately ignore Task.cancel() until explicitly released.
                return PolishResult(text: "迟到整理稿", latencyMs: 3)
            }
            try await f.record(pipe)
            let task = Task {
                defer { Task { await entered.signal() } }
                return try await pipe.finishAndPolish { stage in
                    if case .rawSaved(let entry) = stage, entry.status == .rawSaved,
                       (try? f.diskEntry().id) == entry.id {
                        stageSeen.set()
                    }
                }
            }
            await entered.wait()
            defer { Task { await release.signal() } }
            let saved = try f.diskEntry()
            try expect(stageSeen.isSet && saved.status == .rawSaved, "polish started before rawSaved callback")
            try expect(saved.rawText == "离线" && saved.polishedText == nil, "wrong persisted raw transcript")
            try f.verifyAudio(saved)
            task.cancel()
            await release.signal()
            let error = try await expectedFailure { try await task.value }
            try expect(error is CancellationError, "ignored cancellation")
            try expect(try f.diskEntry() == saved, "late finish replaced the raw draft")
            try f.verifyAudio(saved)
        }

        await runTest("pipelinePolishFailureFallbackAndRethrow") {
            for fallback in [true, false] {
                var f = try RecordingFixture(root)
                f.config.fallbackToRawOnPolishError = fallback
                let pipe = f.pipeline { _, _, _, _ in throw URLError(.timedOut) }
                try await f.record(pipe)
                if fallback {
                    let result = try await pipe.finishAndPolish()
                    try expect(result?.usedRawFallback == true && result?.textToOutput == "离线", "missing fallback")
                } else {
                    let error = try await expectedFailure { try await pipe.finishAndPolish() }
                    try expect((error as? URLError)?.code == .timedOut, "wrong polish error")
                }
                let saved = try f.diskEntry()
                try expect(saved.status == .polishFailed && saved.errorMessage != nil, "polish failure not saved")
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineOnlyDeletesConfirmedSilence") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline(asr: TestASR(text: "  \n"))
            try await f.record(pipe)
            let result = try await pipe.finishAndPolish()
            try expect(result == nil && f.store.recent().isEmpty, "silence produced a history record")
            try expect(try f.wavs().isEmpty, "confirmed silence was retained")
        }

        await runTest("pipelineFailedASRRetainsWAVAndHistory") {
            for asr in [
                TestASR(text: "", confirmed: false),
                TestASR(text: "", dropped: 32),
                TestASR(text: "", transportError: true),
                TestASR(onFinish: { throw URLError(.networkConnectionLost) })
            ] {
                let f = try RecordingFixture(root)
                let pipe = f.pipeline(asr: asr)
                try await f.record(pipe)
                let error = try await expectedFailure { try await pipe.finishAndPolish() }
                try expect(error.localizedDescription.contains("录音已留底"), "missing recovery hint")
                let saved = try f.diskEntry()
                try expect(saved.status == .asrFailed && saved.errorMessage != nil && saved.rawText.isEmpty,
                           "ASR failure not persisted")
                try f.store.upsert(HistoryEntry(rawText: "后续记录"))
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineCancellationDuringSendOrASRFinishPreservesWAV") {
            for duringSend in [true, false] {
                let f = try RecordingFixture(root)
                let entered = Signal()
                let finalizing = Signal()
                let release = Signal()
                let cancelled = Flag()
                let senderCancelled = Flag()
                let finishCalled = Flag()
                let asr = TestASR(
                    text: "",
                    send: { _ in
                        guard duringSend else { return }
                        await entered.signal()
                        await release.wait()
                        if Task.isCancelled { senderCancelled.set() }
                    },
                    onFinish: {
                        finishCalled.set()
                        await entered.signal()
                        // Only explicit ASR cancellation releases this non-cooperative wait.
                        await release.wait()
                        throw CancellationError()
                    },
                    onCancel: {
                        cancelled.set()
                        await release.signal()
                    }
                )
                let pipe = f.pipeline(asr: asr)
                try await f.record(pipe)
                let task = Task {
                    try await pipe.finishAndPolish { stage in
                        if case .finalizingASR = stage { Task { await finalizing.signal() } }
                    }
                }
                await finalizing.wait()
                await entered.wait()
                task.cancel()
                let error = try await expectedFailure { try await task.value }
                try expect(error is CancellationError && cancelled.isSet, "ASR cancellation did not propagate")
                try expect(finishCalled.isSet == !duringSend, "finish ran after sender cancellation")
                try expect(!duringSend || senderCancelled.isSet, "sender task was not cancelled")
                try expect(f.store.recent().isEmpty && !FileManager.default.fileExists(atPath: f.file.path),
                           "cancellation was recorded as ASR failure")
                try f.store.upsert(HistoryEntry(rawText: "next"))
                guard let wav = try f.wavs().first else { throw TestFailure(description: "cancelled WAV pruned") }
                try expect(try AudioFormat.readPCM16(from: wav) == f.pcm, "cancelled WAV was not finalized")
            }
        }

        await runTest("pipelinePreservesASRServerFailureReason") {
            let f = try RecordingFixture(root)
            let failure = ASRError.serverError(code: "QuotaExceeded", message: "测试配额不足")
            let pipe = f.pipeline(asr: TestASR(onFinish: { throw failure }))
            try await f.record(pipe)
            let error = try await expectedFailure { try await pipe.finishAndPolish() }
            let saved = try f.diskEntry()
            try expect(saved.status == .asrFailed && saved.errorMessage == failure.localizedDescription,
                       "lost ASR server error in history")
            try expect(error.localizedDescription.contains(failure.localizedDescription)
                       && error.localizedDescription.contains("录音已留底"), "missing server reason or recovery hint")
            try f.verifyAudio(saved)
        }

        await runTest("pipelineIncompleteTranscriptSurvivesPolishAndPruning") {
            for asr in [TestASR(dropped: 16), TestASR(transportError: true), TestASR(confirmed: false)] {
                let f = try RecordingFixture(root)
                let pipe = f.pipeline(asr: asr)
                try await f.record(pipe)
                let result = try await pipe.finishAndPolish()
                try expect(result?.entry.asrWarning?.contains("不完整") == true, "missing ASR warning")
                let saved = try f.diskEntry()
                try expect(saved.status == .completed && saved.asrWarning != nil, "polish erased warning")
                let reopened = HistoryStore(fileURL: f.file, recordingsDir: f.recordings, keepRecordings: 0)
                try reopened.upsert(HistoryEntry(rawText: "next"))
                try f.verifyAudio(saved)
            }
        }

        await runTest("pipelineWAVCreationFailureStopsASR") {
            let f = try RecordingFixture(root)
            try Data([1]).write(to: f.recordings)
            let started = Flag()
            let pipe = f.pipeline(asr: TestASR(started: started))
            let error = try await expectedFailure { try await pipe.start(activeApp: nil) }
            try expect(error is AudioError && !started.isSet, "ASR started without a WAV")
        }

        await runTest("pipelineHistoryFailureStopsPolishAndPrune") {
            let f = try RecordingFixture(root)
            let called = Flag()
            let pipe = f.pipeline { _, _, _, _ in
                called.set()
                return PolishResult(text: "不应调用", latencyMs: 0)
            }
            try await f.record(pipe)
            try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: false)
            let error = try await expectedFailure { try await pipe.finishAndPolish() }
            try expect(error.localizedDescription.contains("历史写入失败") && !called.isSet, "polished unsaved transcript")
            try expect(f.store.recent().isEmpty, "failed save published an entry")
            try FileManager.default.removeItem(at: f.file)
            try f.store.upsert(HistoryEntry(rawText: "next"))
            guard let wav = try f.wavs().first else { throw TestFailure(description: "unsaved WAV deleted") }
            try expect(try AudioFormat.readPCM16(from: wav) == f.pcm, "unsaved WAV not readable")
        }

        await runTest("pipelineCompletionSaveFailureIsNotPolishFailure") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline { _, _, _, _ in
                try FileManager.default.moveItem(at: f.file, to: f.file.appendingPathExtension("backup"))
                try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: false)
                return PolishResult(text: "成功", latencyMs: 1)
            }
            try await f.record(pipe)
            let error = try await expectedFailure { try await pipe.finishAndPolish() }
            try expect(error.localizedDescription.contains("历史写入失败"), "unexpected fallback on history error")
            try expect(f.store.recent().first?.status == .rawSaved, "failed final write mutated raw record")
            try expect(try f.wavs().count == 1, "failed final write pruned WAV")
        }

        await runTest("pipelineCancelCleansOnlyUnfinishedWAV") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline()
            try await f.record(pipe)
            try f.store.upsert(HistoryEntry(rawText: "other"))
            try expect(try f.wavs().count == 1, "active WAV pruned by unrelated upsert")
            await pipe.cancel()
            try expect(try f.wavs().isEmpty, "cancel did not remove unfinished WAV")
            let empty = try await pipe.finishAndPolish()
            try expect(empty == nil && f.store.recent().count == 1, "cancelled session produced history")
        }

        await runTest("pipelineLocalAudioContinuesWhenNetworkStalls") {
            let f = try RecordingFixture(root)
            let entered = Signal()
            let release = Signal()
            let asr = TestASR(send: { _ in
                await entered.signal()
                await release.wait()
            })
            let pipe = f.pipeline(asr: asr)
            try await f.record(pipe)
            await entered.wait()
            defer { Task { await release.signal() } }
            var pcm = f.pcm
            for i in 0..<105 {
                let chunk = Data([UInt8(i), 0])
                await pipe.appendAudio(chunk)
                pcm.append(chunk)
            }
            guard let wav = try f.wavs().first else { throw TestFailure(description: "missing in-flight WAV") }
            try expect(try AudioFormat.readPCM16AllowingUnfinalizedHeader(from: wav) == pcm, "network blocked disk")
            await release.signal()
            let result = try await pipe.finishAndPolish(skipPolish: true)
            try expect(result?.entry.asrWarning != nil, "feed overflow went unreported")
            try expect(try AudioFormat.readPCM16(from: wav) == pcm, "local WAV lost queued bytes")
        }

        await runTest("pipelineSuccessfulSkipHonoursZeroRetention") {
            let f = try RecordingFixture(root)
            let pipe = f.pipeline()
            try await f.record(pipe)
            let result = try await pipe.finishAndPolish(skipPolish: true)
            try expect(result?.textToOutput == "离线" && result?.entry.status == .completed, "skip failed")
            try expect(try f.wavs().isEmpty, "completed audio ignored zero retention")
        }

        await runTest("retryPolishIgnoresLateSuccessAfterCancellation") {
            let f = try RecordingFixture(root)
            let original = HistoryEntry(rawText: "原文", polishedText: "原有整理稿", status: .completed)
            try f.store.upsert(original)
            let task = Task {
                try await RecordingPipeline.retryPolish(
                    entry: original, config: f.config, historyStore: f.store,
                    polisherFactory: { _, _ in
                        { _, _, _, _ in
                            withUnsafeCurrentTask { $0?.cancel() }
                            return PolishResult(text: "迟到的结果", latencyMs: 3)
                        }
                    }
                )
            }
            let error = try await expectedFailure { try await task.value }
            try expect(error is CancellationError, "retry ignored cancellation")
            try expect(try f.diskEntry().preferredText == "原有整理稿", "late retry replaced successful text")
        }

        await runTest("retryPolishPreservesSuccessfulTextOnFailureAndCancellation") {
            for previous in [nil, "旧整理稿"] as [String?] {
                for cancelled in [false, true] {
                    let f = try RecordingFixture(root)
                    let original = HistoryEntry(rawText: "原文", polishedText: previous,
                                                status: previous == nil ? .rawSaved : .completed)
                    try f.store.upsert(original)
                    let error = try await expectedFailure {
                        try await RecordingPipeline.retryPolish(
                            entry: original, config: f.config, historyStore: f.store,
                            polisherFactory: { _, _ in
                                { _, _, _, _ in
                                    if cancelled { throw CancellationError() }
                                    throw URLError(.timedOut)
                                }
                            }
                        )
                    }
                    try expect((error is CancellationError) == cancelled, "wrong retry failure")
                    let updated = try f.diskEntry()
                    try expect(updated.polishedText == previous && updated.preferredText == original.preferredText,
                               "lost preferred text")
                    try expect(updated.status == (previous == nil ? .polishFailed : .completed), "wrong retry status")
                }
            }
        }
    }
}
